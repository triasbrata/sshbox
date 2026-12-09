import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// The `jeansh` command: `jeansh <file>...` opens each file in a file tab of
/// the terminal it is typed in, as `code <file>` does in VS Code's. A POSIX
/// sh script that needs only `base64` and `tr`, which Linux and macOS have.
///
/// It writes an OSC to the terminal itself, so one way works over SSH, in a
/// tmux pane, in a desktop Local shell and in WSL: see `OpenRequests`. The
/// second line is the marker the app looks for before it replaces its own
/// copy: a file without it is somebody else's and is left alone.
const openCommandMarker = '# jeansh-open: installed by Jeansh';

/// Where, under the home folder, the secret the command signs with is kept:
/// a file of its own that Jeansh rewrites on every connect. Never the
/// environment, which a shell hands on to an `ssh` started from it.
const openSecretDir = '.config/jeansh';
const openSecretFile = 'open-secret';

/// Where `~` is for what Jeansh writes into this computer's home — the
/// local shell's secret and the `jeansh` command — when nothing names one:
/// HOME, unless this is set. Every test sets it to a folder of its own, see
/// test/flutter_test_config.dart, so none writes into the real home.
@visibleForTesting
String? homeOverride;

/// [homeOverride], or HOME.
String? localHome() => homeOverride ?? Platform.environment['HOME'];

/// The most files one `jeansh` sends, and the longest path, in bytes. What
/// the app takes: see `OpenRequests.burst` and `OpenRequests.maxPath`.
const openMostFiles = 5;
const openLongestPath = 4096;

const openCommandScript = r'''#!/bin/sh
# jeansh-open: installed by Jeansh
# Usage: jeansh <file>...   Opens each file in Jeansh's file tab.
#        jeansh notify [title] <body>   Sends a notification to the phone.
if [ $# -eq 0 ]; then
  echo "usage: jeansh <file>... | jeansh notify [title] <body>" >&2
  exit 2
fi
if [ "$1" = notify ] && [ $# -ge 2 ] && [ $# -le 3 ]; then
  shift
  if [ $# -eq 1 ]; then title=; body=$1; else title=$1; body=$2; fi
  # The direct way first, down this connection, while it is open. The
  # secret is in a file Jeansh writes on every connect, a line a port, the
  # port being the one in this shell's LC_SSHBOX_NOTIFY_URL; an older
  # connection's environment still serves. A link, or a file that is not
  # ours, is not read. It reaches curl as a config on its standard input,
  # never among its arguments, and only when it is base64url, as the app
  # makes it.
  ns=
  np=${LC_SSHBOX_NOTIFY_URL#http://127.0.0.1:}
  np=${np%%/*}
  nf="$HOME/.config/jeansh/notify-secret"
  if [ -f "$nf" ] && [ ! -L "$nf" ] && [ -O "$nf" ]; then
    while IFS=' ' read -r p v; do
      if [ "$p" = "$np" ]; then ns=$v; fi
    done <"$nf"
  fi
  if [ -z "$ns" ]; then ns=$LC_SSHBOX_NOTIFY_SECRET; fi
  case $ns in *[!A-Za-z0-9_-]*) ns= ;; esac
  if [ -n "$LC_SSHBOX_NOTIFY_URL" ] && [ -n "$ns" ] &&
    printf 'header = "Authorization: Bearer %s"\n' "$ns" |
    curl -K - -fsS --connect-timeout 2 -m 5 "$LC_SSHBOX_NOTIFY_URL" \
      --data-urlencode "title=$title" --data-urlencode "body=$body" \
      >/dev/null 2>&1; then
    exit 0
  fi
  # Then the relay, signed with this host's key, which is in a file Jeansh
  # writes on every connect, not in the environment. A link, or a file that
  # is not ours, is not read.
  kf="$HOME/.config/jeansh/notify-key"
  key=
  if [ -f "$kf" ] && [ ! -L "$kf" ] && [ -O "$kf" ]; then
    IFS= read -r key <"$kf"
  fi
  if [ -z "$key" ]; then
    echo "jeansh: no push key on this host: connect to it from Jeansh, which writes ~/.config/jeansh/notify-key" >&2
    exit 1
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    echo "jeansh: notify needs openssl" >&2
    exit 1
  fi
  # The backslash is made by printf rather than written twice, so the
  # script reads the same to a login shell, such as fish, that takes a
  # doubled backslash in single quotes as one.
  bs=$(printf '\134')
  esc() { printf %s "$1" | tr '\n' ' ' | sed "s/[$bs\"]/$bs$bs&/g"; }
  if [ -n "$title" ]; then
    data=$(printf '{"title":"%s","body":"%s"}' "$(esc "$title")" "$(esc "$body")")
  else
    data=$(printf '{"body":"%s"}' "$(esc "$body")")
  fi
  ts=$(date -u +%Y-%m-%dT%H:%M:%S+00:00)
  id=$(openssl rand -hex 16)
  hash=$(printf %s "$data" | openssl dgst -sha256 -r | cut -d' ' -f1)
  # The key reaches openssl on a file descriptor: never in ps.
  sig=$(printf 'POST:/v1/send:%s:%s:%s' "$hash" "$ts" "$id" |
    openssl dgst -sha256 -sign /dev/fd/3 3<<EOF | openssl base64 -A
-----BEGIN PRIVATE KEY-----
$(printf %s "${key#*:}" | fold -w 64)
-----END PRIVATE KEY-----
EOF
  ) || exit 1
  # JEANSH_RELAY_URL is only for tests, which have no relay to reach.
  exec curl -fsS "${JEANSH_RELAY_URL:-https://jeansh-notify.brata.cloud}/v1/send" \
    -H 'Content-Type: application/json' \
    -H "X-PARTNER-ID: ${key%%:*}" -H "X-TIMESTAMP: $ts" \
    -H "X-EXTERNAL-ID: $id" -H "X-SIGNATURE: $sig" \
    --data-binary "$data"
fi
# The secret is in a file Jeansh rewrites on every connect, not in the
# environment. A link, or a file that is not ours, is not read.
f="$HOME/.config/jeansh/open-secret"
s=
if [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ]; then
  IFS= read -r s <"$f"
fi
if [ -z "$s" ]; then
  echo "jeansh: not running in a Jeansh terminal" >&2
  exit 1
fi
# JEANSH_TTY is only for tests, which have no terminal to write to.
tty=${JEANSH_TTY:-/dev/tty}
rc=0
sent=0
bad=0
for a in "$@"; do
  # At most 5 at a time: the app refuses more, so say so here.
  if [ "$sent" -ge 5 ]; then
    echo "jeansh: $a: not opened, at most 5 files at a time" >&2
    rc=1
    bad=$((bad + 1))
    continue
  fi
  case $a in /*) p=$a ;; *) p=$PWD/$a ;; esac
  if [ ! -e "$p" ]; then
    echo "jeansh: $a: no such file" >&2
    rc=1
    bad=$((bad + 1))
    continue
  fi
  if [ -d "$p" ]; then
    echo "jeansh: $a: is a folder, only files open" >&2
    rc=1
    bad=$((bad + 1))
    continue
  fi
  if [ ! -f "$p" ]; then
    echo "jeansh: $a: is not a regular file" >&2
    rc=1
    bad=$((bad + 1))
    continue
  fi
  d=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) || {
    echo "jeansh: $a: cannot resolve" >&2
    rc=1
    bad=$((bad + 1))
    continue
  }
  p=$d/$(basename "$p")
  # The app takes at most 4096 bytes, and a link can resolve to more.
  if [ "$(printf %s "$p" | wc -c | tr -d ' ')" -gt 4096 ]; then
    echo "jeansh: $a: not opened, the path is longer than 4096 bytes" >&2
    rc=1
    bad=$((bad + 1))
    continue
  fi
  case $p in
    *[[:cntrl:]]*)
      echo "jeansh: $a: name holds a control character" >&2
      rc=1
      bad=$((bad + 1))
      continue
      ;;
  esac
  if command -v iconv >/dev/null 2>&1 &&
    ! printf %s "$p" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
    echo "jeansh: $a: not opened, the name is not valid UTF-8" >&2
    rc=1
    bad=$((bad + 1))
    continue
  fi
  b=$(printf %s "$p" | base64 | tr -d '\n')
  # The time and a nonce, so that this exact output, replayed from a record
  # or a log, is refused.
  t=$(date +%s)
  n=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  if printf '\033]7733;open;%s;%s;%s;%s\007' "$s" "$t" "$n" "$b" >>"$tty"; then
    sent=$((sent + 1))
  else
    rc=1
    bad=$((bad + 1))
  fi
done
if [ "$bad" -gt 0 ]; then
  echo "jeansh: $bad of $# not opened" >&2
fi
exit $rc
''';

/// Runs `chmod` with [arguments]; replaced by a test that needs it to fail.
@visibleForTesting
ProcessResult Function(List<String> arguments) runChmod = (arguments) =>
    Process.runSync('chmod', arguments);

/// Said when a file could not be put where `jeansh` needs it. [message] says
/// what, plainly, for the user; a [FileSystemException] so a caller that
/// only asks "did it fail" keeps working.
class OpenInstallException extends FileSystemException {
  const OpenInstallException(super.message, [super.path]);
}

class _ForeignFile extends OpenInstallException {
  const _ForeignFile(String path)
    : super("$path is not the app's own, so it was left alone.", path);
}

String _why(FileSystemException error) {
  final os = error.osError?.message ?? '';
  return os.isEmpty ? error.message : os;
}

/// Writes [openCommandScript] as `jeansh` in [dir] on this machine, 0755:
/// made new beside it and renamed into place, so a link planted at the name
/// is replaced rather than followed. A file there that is not Jeansh's own,
/// by [openCommandMarker], is left alone and throws. Any other failure throws
/// [OpenInstallException] saying what failed, and leaves no half-written
/// file behind.
void installOpenCommand(String dir) {
  final target = '$dir/jeansh';
  try {
    Directory(dir).createSync(recursive: true);
    final type = FileSystemEntity.typeSync(target, followLinks: false);
    if (type == FileSystemEntityType.file &&
        File(target).readAsStringSync().contains(openCommandMarker)) {
      if (File(target).readAsStringSync() == openCommandScript) return;
    } else if (type != FileSystemEntityType.notFound) {
      throw _ForeignFile(target);
    }
  } on OpenInstallException {
    rethrow;
  } on FileSystemException catch (error) {
    throw OpenInstallException(
      'Could not write $target: ${_why(error)}.',
      target,
    );
  }
  _writeNew(target, openCommandScript, '755');
}

/// Writes [content] to a file made new beside [target], mode [mode], and
/// renames it over [target]. Exclusive, so a name planted there is an error
/// and never written through; removed again if anything fails.
void _writeNew(String target, String content, String mode) {
  final suffix = Random.secure().nextInt(1 << 32).toRadixString(36);
  final temp = File('$target.$suffix.new');
  try {
    temp.createSync(exclusive: true);
    // Before the content goes in, so a secret is never readable by others.
    final chmod = runChmod([mode, temp.path]);
    if (chmod.exitCode != 0) {
      throw OpenInstallException(
        'Could not make $target executable: chmod failed'
        '${chmod.stderr.toString().trim().isEmpty ? '' : ' (${chmod.stderr.toString().trim()})'}.',
        target,
      );
    }
    temp.writeAsStringSync(content, flush: true);
    temp.renameSync(target);
  } on OpenInstallException {
    _remove(temp);
    rethrow;
  } on FileSystemException catch (error) {
    _remove(temp);
    throw OpenInstallException(
      'Could not write $target: ${_why(error)}.',
      target,
    );
  } on ProcessException catch (error) {
    _remove(temp);
    throw OpenInstallException(
      'Could not make $target executable: ${error.message}.',
      target,
    );
  }
}

void _remove(File file) {
  try {
    file.deleteSync();
  } on FileSystemException {
    // Nothing more can be done for a file that will not go.
  }
}

/// Puts [secret] in `~/.config/jeansh/open-secret` under [home], 0600 in a
/// 0700 folder, replacing what is there. Refuses, with [OpenInstallException],
/// if `.config/jeansh` is a link: the secret is not written through one.
void writeOpenSecret(String home, String secret) {
  final dir = '$home/$openSecretDir';
  try {
    if (FileSystemEntity.typeSync(dir, followLinks: false) ==
        FileSystemEntityType.link) {
      throw OpenInstallException(
        '~/$openSecretDir is a link, so the key for the jeansh command was '
        'not written there.',
        dir,
      );
    }
    Directory(dir).createSync(recursive: true);
    final chmod = runChmod(['700', dir]);
    if (chmod.exitCode != 0) {
      throw OpenInstallException(
        'Could not make ~/$openSecretDir private: chmod failed.',
        dir,
      );
    }
  } on OpenInstallException {
    rethrow;
  } on FileSystemException catch (error) {
    throw OpenInstallException(
      'Could not write the key for the jeansh command to ~/$openSecretDir: '
      '${_why(error)}.',
      dir,
    );
  } on ProcessException catch (error) {
    throw OpenInstallException(
      'Could not make ~/$openSecretDir private: ${error.message}.',
      dir,
    );
  }
  _writeNew('$dir/$openSecretFile', '$secret\n', '600');
}

/// Puts `jeansh` in this computer's `~/.local/bin`, the folder a Debian or
/// Ubuntu login adds to PATH once it exists: what the Settings switch does.
/// Null when it is there, else what to tell the user: a file or link that is
/// not Jeansh's own, a missing HOME or a folder that cannot be written.
String? installOpenCommandInHome([String? home]) {
  home ??= localHome();
  if (home == null || home.isEmpty) {
    return 'There is no home folder to put the jeansh command in.';
  }
  try {
    installOpenCommand('$home/.local/bin');
    return null;
  } on OpenInstallException catch (error) {
    return error.message;
  }
}

/// What a host answers to [openCommandInstallScript], its last line.
const openInstalled = 'installed';
const openCurrent = 'current';
const openLeftAlone = 'left alone';
const openSecretLink = 'secret folder is a link';

/// With no open secret sent, only the push key was put in place.
const openKeyed = 'keyed';

/// What a host runs to put [openCommandScript] at `~/.local/bin/jeansh`, a
/// secret in `~/.config/jeansh/open-secret` and this host's push key in
/// `~/.config/jeansh/notify-key`, as one `sh -c` line. The two are the first
/// three lines of its standard input (the third is this connection's direct
/// notification line, `<port> <secret>`, kept in `notify-secret`), `-` for one
/// that is not sent, never part
/// of the line, which any local user could read in the process list. Each is
/// written beside its place under a name of its own and renamed into it, so
/// a link planted at the name is replaced and never written through; a link
/// at `~/.config/jeansh` is refused. With no open secret nothing else is
/// done ([openKeyed]). A link at `jeansh`, or a file without
/// [openCommandMarker], is left alone. Its last line says [openInstalled],
/// [openCurrent], [openLeftAlone], [openSecretLink] or [openKeyed]; anything
/// else, or an exit code, is a failure.
String openCommandInstallScript() {
  final script =
      r'''
d="$HOME/.local/bin"; t="$d/jeansh"; c="$HOME/.config/jeansh"
IFS= read -r s
IFS= read -r k
IFS= read -r n
case $s in ''|*[!A-Za-z0-9_-]*) exit 1 ;; esac
case $k in ''|*[!A-Za-z0-9_:+/=-]*) exit 1 ;; esac
case $n in
  -) ;;
  [0-9]*\ *)
    case ${n%% *} in *[!0-9]*) exit 1 ;; esac
    case ${n#* } in ''|*[!A-Za-z0-9_-]*) exit 1 ;; esac ;;
  *) exit 1 ;;
esac
umask 077
if [ -L "$c" ]; then echo "secret folder is a link"; exit 0; fi
mkdir -p "$c" && chmod 700 "$c" || exit 1
put() {
  w=$(mktemp "$c/$1.XXXXXX") || return 1
  printf '%s\n' "$2" > "$w" && chmod 600 "$w" && mv -f "$w" "$c/$1" || { rm -f "$w"; return 1; }
}
if [ "$k" != - ]; then put notify-key "$k" || exit 1; fi
if [ "$n" != - ]; then
  # One line a connection's port, the newest seven kept, so two tabs to one
  # host each find their own secret.
  f="$c/notify-secret"
  w=$(mktemp "$c/notify-secret.XXXXXX") || exit 1
  { if [ -f "$f" ] && [ ! -L "$f" ]; then grep -v "^${n%% *} " "$f" | tail -n 6; fi; printf '%s\n' "$n"; } > "$w" &&
    chmod 600 "$w" && mv -f "$w" "$f" || { rm -f "$w"; exit 1; }
fi
if [ "$s" = - ]; then echo keyed; exit 0; fi
put open-secret "$s" || exit 1
mkdir -p "$d" || exit 1
if [ -L "$t" ] || { [ -e "$t" ] && { [ ! -f "$t" ] || ! grep -q '^# jeansh-open: installed by Jeansh' "$t"; }; }; then
  echo "left alone"; exit 0
fi
n=$(mktemp "$t.XXXXXX") || exit 1
cat > "$n" <<'JEANSH_OPEN_EOF' || { rm -f "$n"; exit 1; }
''' +
      openCommandScript +
      r'''JEANSH_OPEN_EOF
if [ -e "$t" ] && cmp -s "$n" "$t"; then rm -f "$n"; echo current; exit 0; fi
chmod 755 "$n" && mv -f "$n" "$t" && echo installed || { rm -f "$n"; exit 1; }
''';
  return "sh -c '${script.replaceAll("'", r"'\''")}'";
}
