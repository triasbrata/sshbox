import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/data/ssh_keygen.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/authorize_key.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/key_tools.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
import 'package:xterm2/xterm.dart';

import 'tui_finders.dart';

const _profile = HostProfile(
  id: 'box',
  label: 'box',
  host: '10.0.2.2',
  username: 'me',
);

/// A host whose commands run in a real `sh` with HOME in [home], and that
/// records what the app signs in to it with.
class _Host implements SessionTransport, TerminalSession, ChannelCapable {
  _Host(this.home);
  final Directory home;
  final commands = <String>[];
  final signIns = <(HostProfile, String?, String?, bool)>[];

  /// What a connect throws, once set.
  Object? refuse;

  /// Never answers a connect that is not the first.
  bool hang = false;
  var _connects = 0;

  @override
  Future<TerminalSession> connect({
    required HostProfile host,
    required SecretStore secrets,
    required int columns,
    required int rows,
    bool shell = true,
    Map<String, String> environment = const {},
    Future<Map<String, String>> Function(ForwardCapable host)? beforeShell,
  }) async {
    if (++_connects > 1) {
      signIns.add((
        host,
        await secrets.read(SecretKeys.privateKey(host.id)),
        await secrets.read(SecretKeys.passphrase(host.id)),
        shell,
      ));
      if (hang) await Completer<void>().future;
      if (refuse != null) throw refuse!;
    }
    status.value = SessionStatus.connected;
    return this;
  }

  @override
  Future<CommandChannel> open(String command) async {
    commands.add(command);
    final process = await Process.start(
      'sh',
      ['-c', command],
      environment: {'HOME': home.path},
    );
    return (
      output: process.stdout.cast<Uint8List>().map(Uint8List.fromList),
      write: (data) => process.stdin.add(data),
      close: () => process.kill(),
    );
  }

  @override
  final ValueNotifier<SessionStatus> status = ValueNotifier(
    SessionStatus.connecting,
  );

  @override
  Stream<String> get output => const Stream.empty();

  @override
  String? get failure => null;

  @override
  void send(String data) {}

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}
}

class _Secrets extends InMemorySecretStore {}

void main() {
  late Directory home;
  late _Host host;

  setUp(() {
    home = Directory.systemTemp.createTempSync('keyinstall');
    host = _Host(home);
  });
  tearDown(() => home.deleteSync(recursive: true));

  Future<LiveSession> connected() async {
    SharedPreferences.setMockInitialValues({});
    final manager = SessionManager();
    addTearDown(manager.closeAll);
    final session = manager.open(_profile, transport: (_, _) => host);
    await session.connect(secrets: _Secrets());
    return session;
  }

  group('LiveSession.authorizeKey', () {
    final line = generateKeySync(KeyAlgorithm.ed25519, comment: 'me@x');

    test('puts the key on the host it is connected to', () async {
      final session = await connected();
      expect(
        await session.authorizeKey(line.publicLine),
        AuthorizeResult.added,
      );
      expect(
        File('${home.path}/.ssh/authorized_keys').readAsStringSync(),
        '${line.publicLine}\n',
      );
      expect(
        await session.authorizeKey(line.publicLine),
        AuthorizeResult.present,
      );
    });

    test('says so when the tab is not connected, and runs nothing', () async {
      SharedPreferences.setMockInitialValues({});
      final manager = SessionManager();
      addTearDown(manager.closeAll);
      final session = manager.open(_profile, transport: (_, _) => host);
      await expectLater(
        session.authorizeKey(line.publicLine),
        throwsA(
          isA<AuthorizeKeyException>().having(
            (e) => e.message,
            'message',
            startsWith('Not connected'),
          ),
        ),
      );
      expect(host.commands, isEmpty);
    });
  });

  group('LiveSession.testKeySignIn', () {
    final key = generateKeySync(KeyAlgorithm.ed25519, passphrase: 'pw');

    test(
      'connects once more with only the key and no shell, then is done',
      () async {
        final session = await connected();
        expect(
          await session.testKeySignIn(_profile, key.privatePem, 'pw'),
          isNull,
        );
        final (draft, pem, passphrase, shell) = host.signIns.single;
        expect(draft.authMethod, SshAuthMethod.privateKey);
        expect(pem, key.privatePem);
        expect(passphrase, 'pw');
        expect(shell, isFalse);
      },
    );

    test('says why a refused key is refused', () async {
      final session = await connected();
      host.refuse = const SshSessionException('Authentication failed.');
      expect(
        await session.testKeySignIn(_profile, key.privatePem, 'pw'),
        'Authentication failed.',
      );
      host.refuse = StateError('boom');
      expect(
        await session.testKeySignIn(_profile, key.privatePem, 'pw'),
        'The host refused it.',
      );
    });
  });

  testWidgets('a host that never answers the test is given up on', (
    tester,
  ) async {
    final session = await connected();
    host.hang = true;
    final key = generateKeySync(KeyAlgorithm.ed25519);
    final result = session.testKeySignIn(_profile, key.privatePem, '');
    await tester.pump(const Duration(seconds: 30));
    expect(await result, 'The host did not answer in time.');
  });

  testWidgets('Edit session… on a connected tab offers to set up a key, and '
      'Install puts the public key on the host', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    keyMaker = (a, {passphrase, comment = ''}) async =>
        generateKeySync(a, passphrase: passphrase, comment: comment);
    addTearDown(() => keyMaker = generateKey);
    SharedPreferences.setMockInitialValues({});
    final secrets = _Secrets();
    final repository = HostRepository(secrets);
    await repository.upsert(_profile);
    final manager = SessionManager();
    addTearDown(manager.closeAll);
    await manager
        .open(_profile, transport: (_, _) => host)
        .connect(secrets: secrets);
    await tester.pumpWidget(
      MaterialApp(
        home: TabsShell(
          repository: repository,
          secrets: secrets,
          sessions: manager,
          onOpenHost: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tapAt(
      tester.getCenter(find.byType(TerminalView)),
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit session…'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(findTuiButton('Set up a key instead'));
    await tester.tap(findTuiButton('Set up a key instead'));
    await tester.pumpAndSettle();
    await tester.enterText(findTuiField('Comment'), 'phone');
    await tester.tap(findTuiButton('Generate'));
    await tester.pumpAndSettle();
    final line = tester
        .widget<SelectableText>(find.byKey(const ValueKey('public-key-line')))
        .data!;

    await tester.ensureVisible(findTuiButton('Install on this host'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Install on this host'));
    // The real sh runs the script: let real time pass, and the app's
    // continuations run between.
    for (var i = 0; i < 40; i++) {
      if (File('${home.path}/.ssh/authorized_keys').existsSync() &&
          find.text('Sign in with this key now?').evaluate().isNotEmpty) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(host.commands, hasLength(1));
    expect(
      File('${home.path}/.ssh/authorized_keys').readAsStringSync(),
      '$line\n',
    );
    // Then it offers to prove it, which the user can decline.
    expect(find.text('Sign in with this key now?'), findsOneWidget);
    await tester.tap(findTuiButton('cancel'));
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(host.signIns, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a tab whose connection has closed offers no key setup', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final secrets = _Secrets();
    final repository = HostRepository(secrets);
    await repository.upsert(_profile);
    final manager = SessionManager();
    addTearDown(manager.closeAll);
    await manager
        .open(_profile, transport: (_, _) => host)
        .connect(secrets: secrets);
    await tester.pumpWidget(
      MaterialApp(
        home: TabsShell(
          repository: repository,
          secrets: secrets,
          sessions: manager,
          onOpenHost: (_) async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    host.status.value = SessionStatus.closed;
    await tester.pumpAndSettle();

    await tester.tapAt(
      tester.getCenter(find.byType(TerminalView)),
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit session…'));
    await tester.pumpAndSettle();
    expect(find.text('Edit\nhost'), findsOneWidget);
    expect(findTuiButton('Set up a key instead'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
