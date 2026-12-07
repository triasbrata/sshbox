import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../data/ssh_keygen.dart';
import 'terminal_session.dart';

/// What came of putting a public key on a host.
enum AuthorizeResult {
  /// The line was appended to `~/.ssh/authorized_keys`.
  added,

  /// The host already trusted this key, so nothing was written.
  present,
}

/// Why a key could not be put on a host, in words for the user.
class AuthorizeKeyException implements Exception {
  const AuthorizeKeyException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// How long the host has to answer.
const authorizeKeyTimeout = Duration(seconds: 15);

/// Appends a public key to the host's `~/.ssh/authorized_keys`, safely.
///
/// The key reaches the script on its standard input, never in its text or its
/// command line, and is read by `read -r` into a variable that only ever
/// appears quoted, so nothing in it is run. The Dart side has already held it
/// to one line of `type base64 comment` ([checkedPublicLine]), so a second key
/// cannot ride along behind a newline. Created if missing, `~/.ssh` is 0700
/// and the file 0600, which is what sshd's StrictModes asks, and both are put
/// right if they were looser. A key already there, whatever comment or options
/// it carries, is not added again; one whose last line has no newline gets one
/// first, so the new key is never glued onto the old.
///
/// Its last line says `added` or `present`.
const authorizeKeyScript = r'''
IFS= read -r line || exit 1
b=$(printf '%s' "$line" | cut -d' ' -f2)
case $b in ''|*[!A-Za-z0-9+/=]*) exit 1 ;; esac
umask 077
d="$HOME/.ssh"; f="$d/authorized_keys"
mkdir -p "$d" || exit 1
chmod 700 "$d" || exit 1
[ -e "$f" ] || : > "$f" || exit 1
chmod 600 "$f" || exit 1
if awk -v b="$b" '{ for (i = 1; i <= NF; i++) if ($i == b) found = 1 } END { exit !found }' "$f"; then
  echo present; exit 0
fi
if [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ]; then printf '\n' >> "$f" || exit 1; fi
printf '%s\n' "$line" >> "$f" || exit 1
echo added
''';

/// [authorizeKeyScript] as one command for the host's login shell, whatever
/// shell that is.
String authorizeKeyCommand() =>
    "sh -c '${authorizeKeyScript.replaceAll("'", r"'\''")}'";

/// Puts [publicLine] on the host [session] is connected to.
///
/// Throws [AuthorizeKeyException] when the line is not a key, the host does
/// not answer in time, or the script could not write the file.
Future<AuthorizeResult> authorizeKey(
  Object session,
  String publicLine, {
  Duration timeout = authorizeKeyTimeout,
}) async {
  final line = checkedPublicLine(publicLine);
  if (line == null) {
    throw const AuthorizeKeyException(
      'That is not a public key\nIt should be one line: ssh-ed25519 AAAA… '
      'comment.',
    );
  }
  if (session is! ChannelCapable) {
    throw const AuthorizeKeyException(
      'This connection cannot run a command\nCopy the public key and add it '
      'to ~/.ssh/authorized_keys yourself.',
    );
  }
  final output = StringBuffer();
  final done = Completer<void>();
  void finish([Object? _]) {
    if (!done.isCompleted) done.complete();
  }

  CommandChannel? channel;
  StreamSubscription<Uint8List>? subscription;
  final clock = Stopwatch()..start();
  try {
    final opening = session.open(authorizeKeyCommand());
    channel = await opening.timeout(
      timeout,
      onTimeout: () {
        unawaited(opening.then((late) => late.close(), onError: (_) {}));
        throw TimeoutException('open', timeout);
      },
    );
    subscription = channel.output.listen(
      (bytes) => output.write(utf8.decode(bytes, allowMalformed: true)),
      onDone: finish,
      onError: finish,
    );
    channel.write(Uint8List.fromList(utf8.encode('$line\n')));
    final left = timeout - clock.elapsed;
    await done.future.timeout(left.isNegative ? Duration.zero : left);
  } on TimeoutException {
    throw const AuthorizeKeyException(
      'The host did not answer in time\nThe key may or may not be there.',
    );
  } on Object {
    throw const AuthorizeKeyException(
      "Couldn't reach the host to add the key\nCheck the connection and try "
      'again.',
    );
  } finally {
    unawaited(subscription?.cancel());
    channel?.close();
  }
  final lines = output
      .toString()
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  final answer = lines.isEmpty ? '' : lines.last.trim();
  return switch (answer) {
    'added' => AuthorizeResult.added,
    'present' => AuthorizeResult.present,
    _ => throw const AuthorizeKeyException(
      "The host wouldn't take the key\nIts ~/.ssh could not be written to. "
      'Copy the public key and add it by hand.',
    ),
  };
}
