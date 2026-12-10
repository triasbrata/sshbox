import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/known_host_store.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/duplicate_tab.dart';
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/termul/tui_button.dart';
import 'package:sshbox/src/ui/termul/tui_dialog.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

/// A host whose shell answers the foreground probe with [probe] and keeps
/// what was typed into it.
class _Shell implements SessionTransport, TerminalSession, CommandCapable {
  _Shell([this.probe = 'sshbox\t42\t1\tbash\t/home/me']);

  String? probe;

  final sent = <String>[];

  @override
  Future<TerminalSession> connect({
    required HostProfile host,
    required SecretStore secrets,
    required int columns,
    required int rows,
    bool shell = true,
    Map<String, String> environment = const {},
    Future<Map<String, String>> Function(ForwardCapable host)? beforeShell,
  }) async => this;

  @override
  final status = ValueNotifier(SessionStatus.connected);

  @override
  Stream<String> get output => const Stream.empty();

  @override
  String? get failure => null;

  @override
  void send(String data) => sent.add(data);

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}

  @override
  Stream<String> run(String command, {bool pty = false}) =>
      probe == null ? Stream.error('no') : Stream.value(probe!);
}

const _host = HostProfile(
  id: 'host-1',
  label: 'box',
  host: '10.0.2.2',
  username: 'me',
);

/// A python3 command with flags, in a folder with a
/// space, as the proc cmdline hands it over.
const _python =
    'sshbox\t42\t0\tpython3\t/tmp/a b\t'
    'python3\u0001-c\u0001import time; time.sleep(999)\u0001--flag\u0001\t1';

Finder _button(String label) => find.byWidgetPredicate(
  (widget) => widget is TuiButton && widget.label == label,
);

void main() {
  late _Shell sourceShell;
  late LiveSession source;
  late List<_Shell> copies;
  late DuplicateTrust trust;
  late DuplicateTabSetting mode;
  late String? key;
  var opened = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    trust = DuplicateTrust();
    mode = DuplicateTabSetting();
    copies = [];
    opened = 0;
    key = 'me@10.0.2.2:22|SHA256:one';
    sourceShell = _Shell(_python);
    source = LiveSession(host: _host, transport: (_, _) => sourceShell);
    addTearDown(source.dispose);
    await source.connect(secrets: _NoSecrets());
  });

  /// Duplicate session on [source] from a button, [copies] being the shells
  /// it opens.
  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => unawaited(
              duplicateWithProgram(
                context: context,
                source: source,
                mode: mode,
                trust: trust,
                trustKeyOf: (_) async => key,
                open: () async {
                  opened++;
                  final shell = _Shell();
                  copies.add(shell);
                  final session = LiveSession(
                    host: _host,
                    transport: (_, _) => shell,
                  );
                  addTearDown(session.dispose);
                  await session.connect(secrets: _NoSecrets());
                  return session;
                },
              ),
            ),
            child: const Text('Duplicate'),
          ),
        ),
      ),
    );
  }

  Future<void> duplicate(WidgetTester tester) async {
    await tester.tap(find.text('Duplicate'));
    await tester.pumpAndSettle();
  }

  /// As [duplicate], but short of a toast's second, which settling would see
  /// out.
  Future<void> duplicateQuick(WidgetTester tester) async {
    await tester.tap(find.text('Duplicate'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  const typed =
      "cd '/tmp/a b' && python3 -c 'import time; time.sleep(999)' "
      '--flag\n';

  testWidgets('untrusted, the prompt shows the folder and the whole command', (
    tester,
  ) async {
    await pump(tester);
    await duplicate(tester);
    expect(find.text('box is running this in /tmp/a b.'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(
      field.controller!.text,
      "python3 -c 'import time; time.sleep(999)' --flag",
    );
    expect(opened, 0);
    expect(copies, isEmpty);
  });

  testWidgets('Trust runs it, and the next duplicate does not ask', (
    tester,
  ) async {
    await pump(tester);
    await duplicate(tester);
    await tester.tap(_button('Trust'));
    await tester.pumpAndSettle();
    expect(copies.single.sent, [typed]);
    expect(trust.trustedPrograms.single.program, 'python3');
    expect(trust.trustedPrograms.single.path, '/tmp/a b');

    await duplicate(tester);
    expect(find.byType(TuiDialog), findsNothing);
    expect(copies, hasLength(2));
    expect(copies.last.sent, [typed]);
  });

  testWidgets('the trust is remembered across a restart', (tester) async {
    await pump(tester);
    await duplicate(tester);
    await tester.tap(_button('Trust'));
    await tester.pumpAndSettle();
    final again = DuplicateTrust();
    await again.load();
    expect(again.allows(key!, '/tmp/a b', 'python3'), isTrue);
    expect(again.allows(key!, '/tmp/other', 'python3'), isFalse);
  });

  testWidgets('a trusted program in another folder, or another program, asks', (
    tester,
  ) async {
    await trust.trustProgram(key!, 'box', '/tmp/a b', 'python3');
    await pump(tester);
    sourceShell.probe = _python.replaceFirst('/tmp/a b', '/srv');
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsOneWidget);
    await tester.tap(_button('Cancel'));
    await tester.pumpAndSettle();
    sourceShell.probe = _python
        .replaceAll('python3', 'node')
        .replaceFirst('\tnode\t', '\tnode\t');
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsOneWidget);
    expect(opened, 0);
  });

  testWidgets('Trust all runs any folder and program on that host unasked', (
    tester,
  ) async {
    await pump(tester);
    await duplicate(tester);
    await tester.tap(_button('Trust all on this host'));
    await tester.pumpAndSettle();
    expect(copies.single.sent, [typed]);
    expect(trust.trustedHosts, {key: 'box'});

    sourceShell.probe = 'sshbox\t42\t0\tvim\t/etc\tvim\u0001hosts\u0001\t1';
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsNothing);
    expect(copies.last.sent, ['cd /etc && vim hosts\n']);
  });

  testWidgets('trust is per host: another login or key asks again', (
    tester,
  ) async {
    await trust.trustHost(key!, 'box');
    await pump(tester);
    key = 'me@10.0.2.2:22|SHA256:two';
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsOneWidget);
    await tester.tap(_button('Cancel'));
    await tester.pumpAndSettle();
    key = 'root@10.0.2.2:22|SHA256:one';
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsOneWidget);
    expect(opened, 0);
  });

  testWidgets('Just open the folder goes there and runs nothing', (
    tester,
  ) async {
    await pump(tester);
    await duplicate(tester);
    await tester.tap(_button('Just open the folder'));
    await tester.pumpAndSettle();
    expect(copies.single.sent, ["cd '/tmp/a b'\n"]);
    expect(trust.trustedPrograms, isEmpty);
  });

  testWidgets('Cancel opens nothing', (tester) async {
    await pump(tester);
    await duplicate(tester);
    await tester.tap(_button('Cancel'));
    await tester.pumpAndSettle();
    expect(opened, 0);
  });

  testWidgets('Run once runs the edited command and remembers nothing', (
    tester,
  ) async {
    await pump(tester);
    await duplicate(tester);
    await tester.enterText(find.byType(TextField), 'python3 -V');
    await tester.tap(_button('Run once'));
    await tester.pumpAndSettle();
    expect(copies.single.sent, ["cd '/tmp/a b' && python3 -V\n"]);
    expect(trust.trustedPrograms, isEmpty);
    expect(trust.trustedHosts, isEmpty);
  });

  testWidgets('an edit with a control character is never typed', (
    tester,
  ) async {
    await pump(tester);
    await duplicateQuick(tester);
    await tester.enterText(find.byType(TextField), 'a\u001bb');
    await tester.tap(_button('Run once'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(copies.single.sent, isEmpty);
    expect(
      find.text(
        'Not typed: a folder or command name holds a control character',
      ),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('the Empty setting is a plain duplicate, with no question', (
    tester,
  ) async {
    await mode.choose(DuplicateTabMode.empty);
    await pump(tester);
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsNothing);
    expect(copies.single.sent, isEmpty);
  });

  test('the default is the same folder and run', () async {
    expect(DuplicateTabSetting().value, DuplicateTabMode.run);
    final saved = DuplicateTabSetting();
    await saved.choose(DuplicateTabMode.empty);
    final loaded = DuplicateTabSetting();
    await loaded.load();
    expect(loaded.value, DuplicateTabMode.empty);
  });

  testWidgets('nothing running but the shell: the folder, and no question', (
    tester,
  ) async {
    sourceShell.probe = 'sshbox\t42\t1\tbash\t/home/me/dev';
    await pump(tester);
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsNothing);
    expect(copies.single.sent, ['cd /home/me/dev\n']);
  });

  testWidgets('a host that cannot say gets a plain copy and says so', (
    tester,
  ) async {
    sourceShell.probe = null;
    await pump(tester);
    await duplicateQuick(tester);
    expect(copies.single.sent, isEmpty);
    expect(
      find.text('Opened a plain shell: the host cannot say what runs here'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('no folder from the host: a plain copy', (tester) async {
    sourceShell.probe = 'sshbox\t42\t0\tvim\t\tvim\u0001\t1';
    await pump(tester);
    await duplicateQuick(tester);
    expect(copies.single.sent, isEmpty);
    expect(
      find.text('Opened a plain shell: the host did not say which folder'),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a folder holding a control character types nothing', (
    tester,
  ) async {
    sourceShell.probe = 'sshbox\t42\t1\tbash\t/x\u0015touch pwned #';
    await pump(tester);
    await duplicateQuick(tester);
    expect(copies.single.sent, isEmpty);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('Claude Code starts anew: --resume and its id are left off', (
    tester,
  ) async {
    sourceShell.probe =
        'sshbox\t42\t0\tclaude\t/srv/app\t'
        'claude\u0001--resume\u0001abc-123\u0001--model\u0001opus\u0001\t1';
    await trust.trustProgram(key!, 'box', '/srv/app', 'claude');
    await pump(tester);
    await duplicateQuick(tester);
    expect(copies.single.sent, ['cd /srv/app && claude --model opus\n']);
    expect(find.textContaining('without --resume'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a command the host only printed, joined by spaces, always asks '
      'and offers no trust', (tester) async {
    await trust.trustHost(key!, 'box');
    sourceShell.probe = 'sshbox\t42\t0\tvim\t/etc\tvim a b.txt\t0';
    await pump(tester);
    await duplicate(tester);
    expect(find.byType(TuiDialog), findsOneWidget);
    expect(_button('Trust'), findsNothing);
    expect(_button('Trust all on this host'), findsNothing);
    expect(find.textContaining('joined by spaces'), findsOneWidget);
  });

  testWidgets('a host with no pinned key asks every time, remembers nothing', (
    tester,
  ) async {
    key = null;
    await pump(tester);
    await duplicate(tester);
    expect(_button('Trust'), findsNothing);
    await tester.tap(_button('Run once'));
    await tester.pumpAndSettle();
    expect(copies.single.sent, [typed]);
    expect(trust.trustedPrograms, isEmpty);
  });

  testWidgets('Settings › Tabs picks the mode and lists what is trusted, each '
      'to be taken back', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({});
    duplicateTab.value = DuplicateTabMode.run;
    await duplicateTrust.load();
    addTearDown(() async {
      await duplicateTrust.removeHost('h1');
      for (final p in duplicateTrust.trustedPrograms) {
        await duplicateTrust.removeProgram(p);
      }
    });
    await tester.pumpWidget(
      const MaterialApp(home: SettingsPage(initialSection: 'tabs')),
    );
    await tester.pumpAndSettle();
    Future<void> scrollTo(Finder finder) async {
      for (var i = 0; i < 12 && finder.evaluate().isEmpty; i++) {
        await tester.drag(find.byType(ListView).first, const Offset(0, -800));
        await tester.pumpAndSettle();
      }
    }

    await scrollTo(find.bySemanticsLabel('Empty'));
    expect(find.textContaining('Nothing yet'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Empty'));
    await tester.pump();
    expect(duplicateTab.value, DuplicateTabMode.empty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('sshbox.tabs.duplicate'), 'empty');

    await duplicateTrust.trustProgram('h1', 'box', '/srv/app', 'claude');
    await duplicateTrust.trustHost('h1', 'other');
    await tester.pumpAndSettle();
    await scrollTo(find.text('box: claude in /srv/app'));
    expect(find.text('box: claude in /srv/app'), findsOneWidget);
    expect(find.text('other: every folder and program'), findsOneWidget);
    await tester.tap(_button('Remove').first);
    await tester.pumpAndSettle();
    await tester.tap(_button('Remove').first);
    await tester.pumpAndSettle();
    expect(duplicateTrust.trustedHosts, isEmpty);
    expect(duplicateTrust.trustedPrograms, isEmpty);
    expect(find.textContaining('Nothing yet'), findsOneWidget);
  });

  group('trust store', () {
    test('a pair, a whole host, and taking each back', () async {
      final t = DuplicateTrust();
      await t.trustProgram('h1', 'one', '/a', 'vim');
      await t.trustProgram('h1', 'one', '/a', 'vim');
      expect(t.trustedPrograms, hasLength(1));
      expect(t.allows('h1', '/a', 'vim'), isTrue);
      expect(t.allows('h1', '/b', 'vim'), isFalse);
      expect(t.allows('h1', '/a', 'nano'), isFalse);
      // Another host has none of it.
      expect(t.allows('h2', '/a', 'vim'), isFalse);

      await t.trustHost('h2', 'two');
      expect(t.allows('h2', '/anything', 'anything'), isTrue);
      expect(t.allows('h1', '/b', 'nano'), isFalse);

      await t.removeProgram(t.trustedPrograms.single);
      await t.removeHost('h2');
      expect(t.allows('h1', '/a', 'vim'), isFalse);
      expect(t.allows('h2', '/a', 'vim'), isFalse);
      final saved = DuplicateTrust();
      await saved.load();
      expect(saved.trustedPrograms, isEmpty);
      expect(saved.trustedHosts, isEmpty);
    });

    test('a damaged record trusts nothing', () async {
      SharedPreferences.setMockInitialValues({
        'sshbox.tabs.duplicateTrust': '{nope',
      });
      final t = DuplicateTrust();
      await t.load();
      expect(t.allows('h1', '/a', 'vim'), isFalse);
    });

    test(
      'what stands for a host is its login, address, port and pinned keys',
      () async {
        KnownHost pin(String fp) => (
          host: '10.0.2.2',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: fp,
        );
        Future<String?> keyFor(HostProfile h, List<KnownHost> pins) =>
            duplicateTrustKey(h, pinsFor: (_) async => pins);
        final a = await keyFor(_host, [pin('SHA256:b'), pin('SHA256:a')]);
        expect(a, 'me@10.0.2.2:22|SHA256:a,SHA256:b');
        expect(await keyFor(_host, [pin('SHA256:a')]), isNot(a));
        expect(
          await keyFor(_host.copyWith(username: 'root'), [
            pin('SHA256:b'),
            pin('SHA256:a'),
          ]),
          isNot(a),
        );
        expect(await keyFor(_host, const []), isNull);
        expect(
          await keyFor(
            const HostProfile(
              id: 'local',
              label: 'Local',
              host: '',
              username: '',
            ),
            const [],
          ),
          'local',
        );
      },
    );
  });
}
