import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../telemetry/app_log.dart';
import '../update/updater.dart' show buildVersion, isNewer;

/// Putting jeansh-agent (agent/) on a host and keeping it current: issue
/// #483. The binary comes from the app's own release on GitHub, pinned to
/// the app's version, checked against the release's `jeansh-agent.SHA256SUMS`
/// by the app (over HTTPS) and again by the host, and installed 0700 under
/// `~/.local/share/jeansh/`. Nothing here is called by a screen yet: Chat and
/// Agent mode will call `ensureAgent` (agent_ensure.dart).

/// A host `uname -sm` maps to one of these, the four builds a release holds.
enum AgentTarget {
  linuxAmd64('linux', 'amd64'),
  linuxArm64('linux', 'arm64'),
  darwinArm64('darwin', 'arm64'),
  darwinAmd64('darwin', 'amd64');

  const AgentTarget(this.os, this.arch);
  final String os;
  final String arch;

  /// The file's name on the release.
  String get asset => 'jeansh-agent-$os-$arch';

  /// "linux/amd64", as the dialog names it.
  String get label => '$os/$arch';
}

/// The target for `uname -sm`'s [output], or null for any host the agent is
/// not built for (Windows, BSD, 32-bit, an unknown answer).
AgentTarget? agentTargetFor(String output) {
  final line = output
      .split('\n')
      .map((l) => l.trim())
      .lastWhere((l) => l.isNotEmpty, orElse: () => '');
  final parts = line.split(RegExp(r'\s+'));
  if (parts.length != 2) return null;
  final os = switch (parts[0]) {
    'Linux' => 'linux',
    'Darwin' => 'darwin',
    _ => null,
  };
  final arch = switch (parts[1]) {
    'x86_64' || 'amd64' => 'amd64',
    'aarch64' || 'arm64' => 'arm64',
    _ => null,
  };
  if (os == null || arch == null) return null;
  return AgentTarget.values.where((t) => t.os == os && t.arch == arch).first;
}

/// Names to their SHA-256 (lowercase hex), from `sha256sum`'s output: one
/// `<hash>  <name>` or `<hash> *<name>` a line. A line that is not one is
/// skipped rather than trusted.
Map<String, String> parseSha256Sums(String text) {
  final out = <String, String>{};
  final line = RegExp(r'^([0-9a-fA-F]{64}) [ *]([^\s/\\]+)$');
  for (final raw in const LineSplitter().convert(text)) {
    final m = line.firstMatch(raw.trim());
    if (m != null) out[m.group(2)!] = m.group(1)!.toLowerCase();
  }
  return out;
}

/// What a release says, and where it is: the version the app pins the agent
/// to and the folder its files are downloaded from. Built from the app's own
/// version; only a test hands another [baseUrl].
class AgentRelease {
  const AgentRelease({required this.version, required this.baseUrl});

  /// `X.Y.Z`, the app's own, which `jeansh-agent version` must report.
  final String version;

  /// Ends in `/`: `https://github.com/…/releases/download/vX.Y.Z/`.
  final String baseUrl;

  Uri asset(String name) => Uri.parse('$baseUrl$name');

  static const sumsName = 'jeansh-agent.SHA256SUMS';
}

const _agentBaseDefine = String.fromEnvironment('JEANSH_AGENT_BASE');

/// The release this build pins to, or null for a build with no release
/// version (debug, or built without JEANSH_VERSION). A non-release build may
/// point the download base at a local server with
/// `--dart-define JEANSH_AGENT_BASE=http://127.0.0.1:PORT/`; a release build
/// never reads it, and nothing from a host ever reaches it.
AgentRelease? currentAgentRelease() {
  final name = buildVersion.split('+').first;
  if (name.isEmpty) return null;
  final base = !kReleaseMode && _agentBaseDefine.isNotEmpty
      ? (_agentBaseDefine.endsWith('/')
            ? _agentBaseDefine
            : '$_agentBaseDefine/')
      : 'https://github.com/triasbrata/sshbox/releases/download/v$name/';
  return AgentRelease(version: name, baseUrl: base);
}

enum AgentAction { none, ask, install, update }

/// What to do about a host whose agent reads [installed] (null: none there)
/// for an app that pins [wanted]. An agent that is there and older is
/// updated without asking, as the user decided; one the same or newer is left
/// alone, never downgraded; a host with none asks unless [consented].
AgentAction decideAgentAction({
  required String? installed,
  required String wanted,
  required bool consented,
}) {
  if (installed == null) {
    return consented ? AgentAction.install : AgentAction.ask;
  }
  if (isNewer(wanted, installed)) return AgentAction.update;
  return AgentAction.none;
}

/// What a host is told apart by for this: its login, address, port and the
/// pinned host-key fingerprints, as Duplicate session's trust does, so a
/// host whose key changed is asked about again. Null where nothing pins it.
String? agentTrustKey({
  required String username,
  required String address,
  required int port,
  required Iterable<String> fingerprints,
}) {
  final prints = {...fingerprints}.toList()..sort();
  if (prints.isEmpty) return null;
  return '$username@$address:$port|${prints.join(',')}';
}

/// Which hosts said yes to an install, kept across runs; and which said Not
/// now, kept for this run alone. Both by [agentTrustKey].
class AgentConsent extends ChangeNotifier {
  static const _key = 'sshbox.agent.consent';
  static const _recordKey = 'sshbox.agent.records';

  final Set<String> _accepted = {};
  final Set<String> _declined = {};
  final Map<String, String> _records = {};

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _accepted
      ..clear()
      ..addAll(prefs.getStringList(_key) ?? const []);
    _records.clear();
    try {
      final json = jsonDecode(
        prefs.getString(_recordKey) ?? '{}',
      ) as Map<String, dynamic>;
      for (final e in json.entries) {
        _records[e.key] = '${e.value}';
      }
    } catch (_) {
      _records.clear();
    }
    notifyListeners();
  }

  bool accepted(String key) => _accepted.contains(key);
  bool declinedThisRun(String key) => _declined.contains(key);

  Future<void> accept(String key) async {
    _declined.remove(key);
    _accepted.add(key);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_key, _accepted.toList());
    notifyListeners();
  }

  /// Not now: nothing is written anywhere, the app only remembers until it
  /// is closed.
  void decline(String key) {
    _declined.add(key);
    notifyListeners();
  }

  /// The version last seen installed on host [hostId], for its settings.
  String? installedVersion(String hostId) => _records[hostId];

  Future<void> record(String hostId, String? version) async {
    if (version == null) {
      _records.remove(hostId);
    } else {
      _records[hostId] = version;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_recordKey, jsonEncode(_records));
    notifyListeners();
  }

  /// Forgets a yes, as removing the agent from a server does.
  Future<void> forget(String key) async {
    _accepted.remove(key);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_key, _accepted.toList());
    notifyListeners();
  }
}

final agentConsent = AgentConsent();

/// How the installer reaches the host: one command with its standard input,
/// and one file sent by SFTP.
abstract class AgentRemote {
  /// Runs [command] (one `sh -c` line) with [stdin] written to it, and
  /// returns what it wrote, until it ends or [timeout] passes.
  Future<String> exec(
    String command, {
    String stdin = '',
    Duration timeout = const Duration(seconds: 150),
  });

  /// The login's home folder, absolute.
  Future<String> home();

  /// Sends the local file at [localPath] to [remotePath], exclusively.
  Future<void> upload(String localPath, String remotePath);
}

/// Fetches [uri] into memory, refusing more than [maxBytes]; the app's own
/// HTTPS download, replaced by tests only.
typedef AgentFetch = Future<Uint8List> Function(
  Uri uri, {
  required int maxBytes,
});

/// The size [uri] says it is, or null when the server does not say.
typedef AgentSize = Future<int?> Function(Uri uri);

const maxAgentSums = 64 * 1024;
const maxAgentBinary = 64 * 1024 * 1024;

Future<Uint8List> defaultAgentFetch(Uri uri, {required int maxBytes}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent = 'jeansh';
  try {
    final request = await client.getUrl(uri);
    final response = await request.close().timeout(const Duration(seconds: 60));
    if (response.statusCode != 200) {
      await response.drain<void>();
      throw AgentInstallException('GitHub answered ${response.statusCode}.');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        throw const AgentInstallException(
          'The download was larger than expected.',
        );
      }
    }
    return builder.takeBytes();
  } on AgentInstallException {
    rethrow;
  } catch (error) {
    throw AgentInstallException('Could not download it: ${error.runtimeType}.');
  } finally {
    client.close(force: true);
  }
}

Future<int?> defaultAgentSize(Uri uri) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.openUrl('HEAD', uri);
    final response = await request.close().timeout(const Duration(seconds: 15));
    await response.drain<void>();
    final length = response.contentLength;
    return response.statusCode == 200 && length > 0 ? length : null;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

class AgentInstallException implements Exception {
  const AgentInstallException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum AgentStatus { installed, declined, failed }

/// What `ensureAgent` came to.
class AgentInstall {
  const AgentInstall.installed({
    required this.path,
    required this.version,
    this.updated = false,
  }) : status = AgentStatus.installed,
       message = null;
  const AgentInstall.declined()
    : status = AgentStatus.declined,
      path = null,
      version = null,
      updated = false,
      message = null;
  const AgentInstall.failed(this.message)
    : status = AgentStatus.failed,
      path = null,
      version = null,
      updated = false;

  final AgentStatus status;

  /// Where the binary is on the host, absolute.
  final String? path;
  final String? version;
  final bool updated;
  final String? message;
}

/// The words the install script ends on: a fixed set, and the only thing of
/// the host's the app logs.
const agentWords = {
  'installed',
  'checksum mismatch',
  'no downloader',
  'download failed',
  'no sha256 tool',
  'folder is a link',
  'target is a link',
  'ready',
};

/// The install script, run as `sh -c` on the host, reading four lines of its
/// standard input: the mode (`fetch`, `prep` or `finish`), the url (`-` when
/// not downloading), the expected SHA-256 and the temp name (`-` unless
/// `finish`). Nothing from the host or the user is on its command line.
///
/// `fetch` downloads to a temp file in the folder with curl or wget; `prep`
/// names a temp file for the app to send by SFTP; `finish` takes what was
/// sent. Both then verify the hash, and only a match is made 0700 and
/// renamed into place. Its last line is one of [agentWords].
String agentInstallScript() {
  const script = r'''
IFS= read -r mode
IFS= read -r url
IFS= read -r sum
IFS= read -r name
case $mode in fetch|prep|finish) ;; *) exit 1 ;; esac
case $sum in *[!0-9a-f]*|'') exit 1 ;; esac
[ ${#sum} -eq 64 ] || exit 1
case $name in
  -) ;;
  jeansh-agent.*) case ${name#jeansh-agent.} in ''|*[!A-Za-z0-9]*) exit 1 ;; esac ;;
  *) exit 1 ;;
esac
case $url in
  -) ;;
  https://*|http://127.0.0.1:*) case $url in *[!A-Za-z0-9._~:/%-]*) exit 1 ;; esac ;;
  *) exit 1 ;;
esac
umask 077
d="$HOME/.local/share/jeansh"
t="$d/jeansh-agent"
if [ -L "$d" ]; then echo "folder is a link"; exit 0; fi
mkdir -p "$d" && chmod 700 "$d" || exit 1
if [ -L "$t" ]; then echo "target is a link"; exit 0; fi
sum_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  else return 1; fi
}
case $mode in
  prep)
    n="jeansh-agent.$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
    [ ! -e "$d/$n" ] || exit 1
    echo "ready $n"; exit 0 ;;
  fetch)
    f=$(mktemp "$d/jeansh-agent.XXXXXX") || exit 1
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL --max-time 300 -o "$f" "$url" || { rm -f "$f"; echo "download failed"; exit 0; }
    elif command -v wget >/dev/null 2>&1; then
      wget -qO "$f" -T 300 "$url" || { rm -f "$f"; echo "download failed"; exit 0; }
    else
      rm -f "$f"; echo "no downloader"; exit 0
    fi ;;
  finish)
    f="$d/$name"
    if [ -L "$f" ] || [ ! -f "$f" ]; then rm -f "$f"; exit 1; fi ;;
esac
chmod 600 "$f"
got=$(sum_of "$f") || { rm -f "$f"; echo "no sha256 tool"; exit 0; }
if [ "$got" != "$sum" ]; then rm -f "$f"; echo "checksum mismatch"; exit 0; fi
chmod 700 "$f" && mv -f "$f" "$t" && echo installed || { rm -f "$f"; exit 1; }
''';
  return "sh -c '${script.replaceAll("'", r"'\''")}'";
}

/// `uname -sm`, for [agentTargetFor].
const agentUnameCommand = 'uname -sm';

/// Asks the installed agent for its version, printing `none` when there is
/// none or it will not run.
const agentVersionCommand =
    r'''sh -c '"$HOME/.local/share/jeansh/jeansh-agent" version 2>/dev/null || echo none' ''';

/// The version in `jeansh-agent version`'s answer, or null.
String? parseAgentVersion(String output) {
  for (final line in output.split('\n').reversed) {
    final t = line.trim();
    if (!t.startsWith('{')) continue;
    try {
      final v = (jsonDecode(t) as Map)['version'];
      if (v is String && RegExp(r'^\d+\.\d+\.\d+$').hasMatch(v)) return v;
    } catch (_) {}
  }
  return null;
}

/// The last non-empty line of [output], the script's answer.
String lastWord(String output) => output
    .split('\n')
    .map((l) => l.trim())
    .lastWhere((l) => l.isNotEmpty, orElse: () => '');

/// Installs and updates jeansh-agent on one host through [remote].
class AgentInstaller {
  AgentInstaller({
    required this.remote,
    required this.release,
    AgentFetch? fetch,
    AgentSize? size,
  }) : _fetch = fetch ?? defaultAgentFetch,
       _size = size ?? defaultAgentSize;

  final AgentRemote remote;
  final AgentRelease release;
  final AgentFetch _fetch;
  final AgentSize _size;

  /// The target and the installed version, before anything is decided.
  /// Throws [AgentInstallException] for a host the agent is not built for.
  Future<({AgentTarget target, String? installed})> inspect() async {
    final uname = await remote.exec(agentUnameCommand);
    final target = agentTargetFor(uname);
    if (target == null) {
      final seen = lastWord(uname);
      throw AgentInstallException(
        'jeansh-agent is not supported on '
        '${seen.isEmpty ? 'this host' : _plain(seen)}.',
      );
    }
    final installed = parseAgentVersion(await remote.exec(agentVersionCommand));
    return (target: target, installed: installed);
  }

  static String _plain(String text) =>
      text.replaceAll(RegExp(r'[^A-Za-z0-9_. /-]'), '?');

  /// The size the dialog names, in bytes, or null.
  Future<int?> sizeOf(AgentTarget target) => _size(release.asset(target.asset));

  /// Puts the release's agent for [target] on the host. Throws
  /// [AgentInstallException] saying why, with nothing installed.
  Future<void> install(AgentTarget target) async {
    final sums = parseSha256Sums(
      utf8.decode(
        await _fetch(
          release.asset(AgentRelease.sumsName),
          maxBytes: maxAgentSums,
        ),
        allowMalformed: true,
      ),
    );
    final hash = sums[target.asset];
    if (hash == null) {
      throw AgentInstallException(
        'The release lists no checksum for ${target.asset}.',
      );
    }
    final url = release.asset(target.asset).toString();
    final answer = lastWord(
      await remote.exec(agentInstallScript(), stdin: 'fetch\n$url\n$hash\n-\n'),
    );
    appLog.add('agent install: host download said ${_logged(answer)}');
    switch (answer) {
      case 'installed':
        return;
      case 'checksum mismatch':
        throw const AgentInstallException(
          'The downloaded file did not match its checksum, so it was not installed.',
        );
      case 'folder is a link' || 'target is a link':
        throw AgentInstallException(_linkMessage(answer));
      case 'no downloader' || 'download failed':
        await _viaSftp(target, hash);
      default:
        throw const AgentInstallException(
          'The host could not install it (no details to show).',
        );
    }
  }

  static String _logged(String answer) =>
      agentWords.contains(answer) || answer.startsWith('ready ')
      ? answer
      : 'something else';

  static String _linkMessage(String word) => word == 'folder is a link'
      ? '~/.local/share/jeansh is a link, so nothing was installed there.'
      : '~/.local/share/jeansh/jeansh-agent is a link, so nothing was installed.';

  /// The host cannot download: the app does, checks the hash, sends it, and
  /// the host checks it again.
  Future<void> _viaSftp(AgentTarget target, String hash) async {
    final bytes = await _fetch(
      release.asset(target.asset),
      maxBytes: maxAgentBinary,
    );
    if (sha256.convert(bytes).toString() != hash) {
      throw const AgentInstallException(
        'The downloaded file did not match its checksum, so it was not installed.',
      );
    }
    final prep = lastWord(
      await remote.exec(agentInstallScript(), stdin: 'prep\n-\n$hash\n-\n'),
    );
    if (prep == 'folder is a link' || prep == 'target is a link') {
      throw AgentInstallException(_linkMessage(prep));
    }
    if (!prep.startsWith('ready jeansh-agent.')) {
      throw const AgentInstallException('The host could not take the file.');
    }
    final name = prep.substring('ready '.length);
    final home = await remote.home();
    final dir = await Directory.systemTemp.createTemp('jeansh-agent');
    try {
      final local = File('${dir.path}/$name');
      await local.writeAsBytes(bytes, flush: true);
      await remote.upload(local.path, '$home/.local/share/jeansh/$name');
    } finally {
      await dir.delete(recursive: true);
    }
    final done = lastWord(
      await remote.exec(
        agentInstallScript(),
        stdin: 'finish\n-\n$hash\n$name\n',
      ),
    );
    appLog.add('agent install: sftp path said ${_logged(done)}');
    if (done == 'checksum mismatch') {
      throw const AgentInstallException(
        'The host found the sent file did not match its checksum, so it was not installed.',
      );
    }
    if (done != 'installed') {
      throw const AgentInstallException(
        'The host could not finish the install.',
      );
    }
  }

  /// The version the host's agent reports now, or null.
  Future<String?> installedVersion() async =>
      parseAgentVersion(await remote.exec(agentVersionCommand));

  /// Stops every agent running there, deletes the binary and its state, and
  /// with [deleteWorkspaces] the saved workspaces too.
  Future<void> remove({required bool deleteWorkspaces}) async {
    final list = await remote.exec(
      r'''sh -c '"$HOME/.local/share/jeansh/jeansh-agent" list 2>/dev/null || true' ''',
    );
    final id = RegExp(r'^[a-z0-9-]{1,64}$');
    for (final line in list.split('\n')) {
      final t = line.trim();
      if (!t.startsWith('{')) continue;
      try {
        final agents = (jsonDecode(t) as Map)['agents'];
        if (agents is! List) continue;
        for (final a in agents) {
          if (a is! Map || a['alive'] != true) continue;
          final ws = '${a['ws']}', tab = '${a['tab']}';
          if (!id.hasMatch(ws) || !id.hasMatch(tab)) continue;
          await remote.exec(
            '''sh -c '"\$HOME/.local/share/jeansh/jeansh-agent" stop --ws $ws --tab $tab >/dev/null 2>&1 || true' ''',
          );
        }
      } catch (_) {}
    }
    final answer = lastWord(
      await remote.exec(
        "sh -c '${_removeScript(deleteWorkspaces).replaceAll("'", r"'\''")}'",
      ),
    );
    if (answer != 'removed') {
      throw const AgentInstallException('The host could not remove it.');
    }
  }

  static String _removeScript(bool workspaces) =>
      '''
d="\$HOME/.local/share/jeansh"
rm -f "\$d/jeansh-agent" "\$d"/jeansh-agent.*
rm -rf "\$HOME/.local/state/jeansh/agents"
${workspaces ? 'rm -rf "\$d/workspaces"' : ''}
rmdir "\$d" 2>/dev/null
echo removed
''';
}
