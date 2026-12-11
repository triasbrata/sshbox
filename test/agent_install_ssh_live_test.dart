import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_ensure.dart';
import 'package:sshbox/src/agent/agent_install.dart';
import 'package:sshbox/src/data/known_host_store.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/isolate_transport.dart';
import 'package:sshbox/src/session/session_manager.dart';

/// jeansh-agent's install (#483) over the REAL transport, as the app does it:
/// a private sshd, a LiveSession, exec channels and SFTP, and a local HTTP
/// server standing in for the release. The host-download path, the SFTP
/// fallback (a PATH with no curl or wget), a checksum mismatch, a symlinked
/// folder and Remove. Skipped where there is no sshd or ssh-keygen.
const _fakeAgent = r'''#!/bin/sh
case "$1" in
  version) echo '{"version":"1.2.3","protocol":1}' ;;
  list) echo '{"agents":[{"ws":"w1","tab":"t1","alive":true}]}' ;;
  stop) echo "$*" >> "$HOME/stops.log" ;;
esac
''';

void main() {
  final sshd = _which('sshd');
  final keygen = _which('ssh-keygen');
  final skip = sshd == null || keygen == null
      ? 'no sshd or ssh-keygen here'
      : false;

  late Directory dir;
  late Process server;
  late int port;
  late String userKey;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('jeansh-sshd');
    final holder = await ServerSocket.bind('127.0.0.1', 0);
    port = holder.port;
    await holder.close();
    for (final name in ['hostkey', 'userkey']) {
      final made = await Process.run(keygen!, [
        '-q',
        '-t',
        'ed25519',
        '-N',
        '',
        '-f',
        '${dir.path}/$name',
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
    }
    userKey = File('${dir.path}/userkey').readAsStringSync();
    File('${dir.path}/authorized_keys')
        .writeAsStringSync(File('${dir.path}/userkey.pub').readAsStringSync());
    Process.runSync('chmod', ['600', '${dir.path}/authorized_keys']);
    Directory('${dir.path}/home').createSync();
    File('${dir.path}/wrap.sh').writeAsStringSync('''#!/bin/sh
export HOME="${dir.path}/home"
if [ -f "${dir.path}/path" ]; then PATH=\$(cat "${dir.path}/path"); else PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin; fi
export PATH
cd "\$HOME"
if [ -n "\$SSH_ORIGINAL_COMMAND" ]; then exec sh -c "\$SSH_ORIGINAL_COMMAND"; fi
exec sh
''');
    Process.runSync('chmod', ['755', '${dir.path}/wrap.sh']);
    File('${dir.path}/conf').writeAsStringSync('''
Port $port
ListenAddress 127.0.0.1
HostKey ${dir.path}/hostkey
PidFile ${dir.path}/sshd.pid
AuthorizedKeysFile ${dir.path}/authorized_keys
PasswordAuthentication no
UsePAM no
StrictModes no
AcceptEnv LANG LC_*
ForceCommand ${dir.path}/wrap.sh
Subsystem sftp ${_sftpServer()}
''');
    server = await Process.start(sshd!, ['-D', '-e', '-f', '${dir.path}/conf']);
    unawaited(server.stdout.drain<void>());
    unawaited(server.stderr.drain<void>());
    // Listening when it takes a connection.
    for (var i = 0; i < 100; i++) {
      try {
        (await Socket.connect('127.0.0.1', port)).destroy();
        break;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  tearDown(() async {
    // The one this test started, by its own handle.
    server.kill();
    await server.exitCode;
    dir.deleteSync(recursive: true);
  });

  late HttpServer web;
  late AgentRelease release;
  late Map<String, Uint8List> files;
  late AgentTarget target;
  var hits = <String>[];

  Uint8List bytes(String t) => Uint8List.fromList(utf8.encode(t));

  setUp(() async {
    HttpOverrides.global = null;
    final probe = await Process.run('uname', ['-sm']);
    target = agentTargetFor('${probe.stdout}') ?? AgentTarget.linuxAmd64;
    files = {
      target.asset: bytes(_fakeAgent),
      AgentRelease.sumsName: bytes(
        '${sha256.convert(bytes(_fakeAgent))}  ${target.asset}\n',
      ),
    };
    hits = [];
    web = await HttpServer.bind('127.0.0.1', 0);
    web.listen((request) {
      hits.add(request.uri.path);
      final body = files[request.uri.pathSegments.last];
      if (body == null) {
        request.response.statusCode = 404;
      } else {
        request.response.add(body);
      }
      request.response.close();
    });
    release = AgentRelease(
      version: '1.2.3',
      baseUrl: 'http://127.0.0.1:${web.port}/v1.2.3/',
    );
  });

  tearDown(() => web.close(force: true));

  Future<AgentInstaller> installer() async {
    final session = SessionManager().create(
      HostProfile(
        id: 'live',
        label: 'live',
        host: '127.0.0.1',
        port: port,
        username: Platform.environment['USER'] ?? 'claude',
        authMethod: SshAuthMethod.privateKey,
        installOpenCommand: false,
      ),
      transport: (confirm, banner) =>
          IsolateTransport(knownHosts: _TrustAll(), onAuthBanner: banner),
    );
    addTearDown(session.dispose);
    await session.connect(
      secrets: InMemorySecretStore()
        ..write(SecretKeys.privateKey('live'), userKey),
    );
    return AgentInstaller(remote: LiveAgentRemote(session), release: release);
  }

  String binary() => '${dir.path}/home/.local/share/jeansh/jeansh-agent';

  void withoutDownloaders() {
    final bin = Directory('${dir.path}/bin')..createSync();
    for (final tool in [
      'sh',
      'uname',
      'od',
      'tr',
      'cut',
      'mktemp',
      'chmod',
      'mv',
      'rm',
      'mkdir',
      'cat',
      'rmdir',
      'sha256sum',
      'shasum',
      'dirname',
      'basename',
      'head',
    ]) {
      final r = Process.runSync('/bin/sh', ['-c', 'command -v $tool']);
      final path = '${r.stdout}'.trim();
      if (r.exitCode == 0 && path.startsWith('/')) {
        Link('${bin.path}/$tool').createSync(path);
      }
    }
    File('${dir.path}/path').writeAsStringSync(bin.path);
  }

  const long = Timeout(Duration(minutes: 2));

  test(
    'the host downloads and verifies it, and it runs',
    () async {
      final agent = await installer();
      final seen = await agent.inspect();
      expect(seen.target, target);
      expect(seen.installed, isNull);
      await agent.install(seen.target);
      expect(File(binary()).statSync().mode & 0x1ff, 0x1c0);
      expect(await agent.installedVersion(), '1.2.3');
      expect(hits.where((p) => p.endsWith(target.asset)), hasLength(1));
    },
    skip: skip,
    timeout: long,
  );

  test(
    'with no curl or wget the app sends it over SFTP and the host '
    'verifies again',
    () async {
      withoutDownloaders();
      final agent = await installer();
      await agent.install(target);
      expect(File(binary()).readAsStringSync(), _fakeAgent);
      expect(File(binary()).statSync().mode & 0x1ff, 0x1c0);
      expect(
        Directory('${dir.path}/home/.local/share/jeansh')
            .listSync()
            .map((e) => e.path.split('/').last),
        ['jeansh-agent'],
      );
      expect(await agent.installedVersion(), '1.2.3');
    },
    skip: skip,
    timeout: long,
  );

  test(
    'a checksum mismatch is refused on the host path',
    () async {
      files[target.asset] = bytes('#!/bin/sh\necho tampered\n');
      final agent = await installer();
      await expectLater(
        agent.install(target),
        throwsA(isA<AgentInstallException>()),
      );
      expect(File(binary()).existsSync(), isFalse);
    },
    skip: skip,
    timeout: long,
  );

  test(
    'a checksum mismatch is refused on the SFTP path too',
    () async {
      withoutDownloaders();
      files[target.asset] = bytes('#!/bin/sh\necho tampered\n');
      final agent = await installer();
      await expectLater(
        agent.install(target),
        throwsA(isA<AgentInstallException>()),
      );
      expect(File(binary()).existsSync(), isFalse);
    },
    skip: skip,
    timeout: long,
  );

  test(
    'a symlinked folder is refused',
    () async {
      final elsewhere = Directory('${dir.path}/elsewhere')..createSync();
      Directory('${dir.path}/home/.local/share').createSync(recursive: true);
      Link('${dir.path}/home/.local/share/jeansh').createSync(elsewhere.path);
      final agent = await installer();
      await expectLater(
        agent.install(target),
        throwsA(isA<AgentInstallException>()),
      );
      expect(elsewhere.listSync(), isEmpty);
    },
    skip: skip,
    timeout: long,
  );

  test(
    'Remove stops its agents and deletes it',
    () async {
      final agent = await installer();
      await agent.install(target);
      Directory('${dir.path}/home/.local/state/jeansh/agents/w1/t1')
          .createSync(recursive: true);
      await agent.remove(deleteWorkspaces: false);
      expect(
        File('${dir.path}/home/stops.log').readAsStringSync().trim(),
        'stop --ws w1 --tab t1',
      );
      expect(File(binary()).existsSync(), isFalse);
      expect(
        Directory('${dir.path}/home/.local/state/jeansh/agents').existsSync(),
        isFalse,
      );
    },
    skip: skip,
    timeout: long,
  );
}

String _sftpServer() {
  for (final path in [
    '/usr/libexec/sftp-server',
    '/usr/lib/openssh/sftp-server',
    '/usr/lib/ssh/sftp-server',
    '/usr/libexec/openssh/sftp-server',
  ]) {
    if (File(path).existsSync()) return path;
  }
  return 'internal-sftp';
}

String? _which(String name) {
  for (final dir in [
    '/usr/sbin',
    '/usr/bin',
    '/sbin',
    '/bin',
    '/usr/local/bin',
    '/usr/local/sbin',
  ]) {
    if (File('$dir/$name').existsSync()) return '$dir/$name';
  }
  return null;
}

class _TrustAll extends KnownHostStore {
  @override
  Future<bool> trust(
    HostProfile host,
    String address,
    String fingerprint,
    Future<bool> Function(HostKeyCheck check)? confirm, {
    String keyType = KnownHostStore.legacyType,
  }) async => true;

  @override
  Future<String?> pinnedKey(String host, int port, {String? keyType}) async =>
      null;
}
