import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/known_host_store.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/data/ssh_keygen.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/authorize_key.dart';
import 'package:sshbox/src/session/isolate_transport.dart';
import 'package:sshbox/src/session/session_manager.dart';

/// Generate a key, install it, and sign in with it, over the REAL transport:
/// SessionManager → IsolateTransport → a real isolate → dartssh2 → an sshd.
///
/// The sshd is the test's own: a private one on a free port, run as this user
/// with its own host key, StrictModes ON (so the 0700 and 0600 the install
/// sets are what lets the key in), and a ForceCommand that gives every
/// session a home of its own, whose `.ssh/authorized_keys` is the file sshd
/// reads. One bootstrap key stands in for the password a real host would
/// first be signed in to with: the server has no PAM here. Skipped where
/// there is no sshd or no ssh-keygen.
void main() {
  final sshd = _which('sshd');
  final keygen = _which('ssh-keygen');
  final skip = sshd == null || keygen == null
      ? 'no sshd or ssh-keygen here'
      : false;

  late Directory dir;
  late Directory home;
  late Process server;
  late int port;
  late String bootstrapKey;

  setUp(() async {
    // Under the user's own home where there is one: with StrictModes on, sshd
    // refuses an authorized_keys whose path runs through a directory anyone can
    // write, and Linux's /tmp is one (macOS's per-user temp folder is not).
    // The check stops at the user's home, so a folder inside it passes.
    final base = Platform.environment['HOME'];
    dir = base != null && Directory(base).existsSync()
        ? Directory(base).createTempSync('.jeansh-keygen')
        : Directory.systemTemp.createTempSync('jeansh-keygen');
    final holder = await ServerSocket.bind('127.0.0.1', 0);
    port = holder.port;
    await holder.close();
    for (final name in ['hostkey', 'bootstrap']) {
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
    bootstrapKey = File('${dir.path}/bootstrap').readAsStringSync();
    home = Directory('${dir.path}/home')..createSync();
    Process.runSync('chmod', ['700', home.path]);
    // The bootstrap key is the only one the host trusts to begin with, in
    // the folder and file the way a user's own are.
    Directory('${home.path}/.ssh').createSync();
    Process.runSync('chmod', ['700', '${home.path}/.ssh']);
    File(
      '${home.path}/.ssh/authorized_keys',
    ).writeAsStringSync(File('${dir.path}/bootstrap.pub').readAsStringSync());
    Process.runSync('chmod', ['600', '${home.path}/.ssh/authorized_keys']);
    File('${dir.path}/wrap.sh').writeAsStringSync('''#!/bin/sh
export HOME="${home.path}"
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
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
AuthorizedKeysFile ${home.path}/.ssh/authorized_keys
PasswordAuthentication no
UsePAM no
StrictModes yes
AcceptEnv LANG LC_*
ForceCommand ${dir.path}/wrap.sh
''');
    server = await Process.start(sshd!, ['-D', '-e', '-f', '${dir.path}/conf']);
    unawaited(server.stdout.drain<void>());
    unawaited(server.stderr.drain<void>());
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

  HostProfile profile(String id) => HostProfile(
    id: id,
    label: id,
    host: '127.0.0.1',
    port: port,
    username: Platform.environment['USER'] ?? 'claude',
    authMethod: SshAuthMethod.privateKey,
    installOpenCommand: false,
  );

  Future<LiveSession> connectWith(String pem, {String passphrase = ''}) async {
    final manager = SessionManager();
    final session = manager.create(
      profile('live'),
      transport: (confirm, banner) =>
          IsolateTransport(knownHosts: _TrustAll(), onAuthBanner: banner),
    );
    addTearDown(session.dispose);
    await session.connect(
      secrets: InMemorySecretStore()
        ..write(SecretKeys.privateKey('live'), pem)
        ..write(SecretKeys.passphrase('live'), passphrase),
    );
    return session;
  }

  final cases = <(KeyAlgorithm, String)>[
    (KeyAlgorithm.ed25519, ''),
    (KeyAlgorithm.ed25519, 'a passphrase'),
    (KeyAlgorithm.ecdsa256, ''),
    (KeyAlgorithm.ecdsa384, 'a passphrase'),
    (KeyAlgorithm.rsa3072, ''),
  ];
  for (final (algorithm, passphrase) in cases) {
    test(
      '${algorithm.label}${passphrase.isEmpty ? '' : ' with a passphrase'}: '
      'refused before the install, signs in after it',
      () async {
        final key = generateKeySync(
          algorithm,
          passphrase: passphrase,
          comment: 'live@test',
        );
        final session = await connectWith(bootstrapKey);
        expect(session.isConnected, isTrue, reason: '${session.error}');

        // Positive 2x2, negative cell: the host does not know the key yet.
        final before = await session.testKeySignIn(
          profile('trial'),
          key.privatePem,
          passphrase,
        );
        expect(before, isNotNull, reason: 'the host let an unknown key in');

        // Install, over the connection that is already up.
        expect(
          await session.authorizeKey(key.publicLine),
          AuthorizeResult.added,
        );
        final file = File('${home.path}/.ssh/authorized_keys');
        expect(file.readAsLinesSync(), hasLength(2));
        expect(file.readAsLinesSync().last, key.publicLine);

        // Positive cell: now it signs in, with sshd's StrictModes on.
        final after = await session.testKeySignIn(
          profile('trial'),
          key.privatePem,
          passphrase,
        );
        expect(after, isNull, reason: 'the installed key was refused');

        // And a fresh session of the app opens with only that key.
        final fresh = await connectWith(key.privatePem, passphrase: passphrase);
        expect(fresh.isConnected, isTrue, reason: '${fresh.error}');

        // Idempotent: the second install adds nothing.
        expect(
          await session.authorizeKey(key.publicLine),
          AuthorizeResult.present,
        );
        expect(file.readAsLinesSync(), hasLength(2));
      },
      skip: skip,
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }

  test(
    'the bootstrap key still works after installs, and a wrong passphrase is '
    'refused',
    () async {
      final key = generateKeySync(KeyAlgorithm.ed25519, passphrase: 'right');
      final session = await connectWith(bootstrapKey);
      await session.authorizeKey(key.publicLine);
      expect(
        await session.testKeySignIn(profile('t'), key.privatePem, 'wrong'),
        isNotNull,
      );
      expect(
        await session.testKeySignIn(profile('t'), bootstrapKey, ''),
        isNull,
      );
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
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
