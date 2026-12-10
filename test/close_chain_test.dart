import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/db_browser_page.dart' show DbOpener;
import 'package:sshbox/src/ui/pane_ops.dart';
import 'package:sshbox/src/ui/settings_page.dart'
    show AskBeforeClosingSetting, SettingsPage, askBeforeClosing;
import 'package:sshbox/src/ui/tab_order.dart' show TabPosition, tabPosition;
import 'package:sshbox/src/ui/pane_chrome.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
import 'package:sshbox/src/ui/tui.dart' show TuiSwitch;
import 'package:xterm2/xterm.dart';

import 'fake_file_browser.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

class _Shell implements SessionTransport, TerminalSession, FileBrowseCapable {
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
  void send(String data) {}

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}

  @override
  FileBrowser openFileBrowser() => FakeFileBrowser();
}

final _linux = TargetPlatformVariant.only(TargetPlatform.linux);

bool _chord(
  LogicalKeyboardKey key, {
  bool control = false,
  bool shift = false,
  bool alt = false,
  bool meta = false,
  TargetPlatform platform = TargetPlatform.linux,
}) => closeChord(
  key,
  control: control,
  shift: shift,
  alt: alt,
  meta: meta,
  platform: platform,
);

void main() {
  setUp(() => PaneChrome.debugAlwaysExpanded = true);
  tearDown(() => PaneChrome.debugAlwaysExpanded = false);
  late SessionManager manager;
  var windowCloses = 0;

  setUp(() => askBeforeClosing.value = false);
  tearDown(() => askBeforeClosing.value = false);

  Future<void> pump(
    WidgetTester tester, {
    int shells = 1,
    DbOpener? openDatabase,
  }) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    windowCloses = 0;
    manager = SessionManager();
    addTearDown(manager.closeAll);
    final repository = HostRepository(_NoSecrets());
    const host = HostProfile(
      id: 'box',
      label: 'box',
      host: '10.0.2.2',
      username: 'me',
    );
    await repository.upsert(host);
    Future<void> open(String id) => manager
        .open(host, transport: (_, _) => _Shell())
        .connect(secrets: _NoSecrets());
    for (var i = 0; i < shells; i++) {
      await open('box');
    }
    await tester.pumpWidget(
      MaterialApp(
        home: TabsShell(
          repository: repository,
          secrets: _NoSecrets(),
          sessions: manager,
          onOpenHost: open,
          openDatabase: openDatabase,
          onCloseWindow: () async => windowCloses++,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// One step of the close chord.
  Future<void> step(WidgetTester tester) async {
    await manager.closeSmallest!();
    await tester.pumpAndSettle();
  }

  Finder button(String label) => find.bySemanticsLabel(label);

  group('with the tabs in a side list', () {
    setUp(() => tabPosition.value = TabPosition.left);
    tearDown(() => tabPosition.value = TabPosition.top);

    testWidgets('its ✕ asks with the setting on, Keep it keeps, Close closes', (
      tester,
    ) async {
      askBeforeClosing.value = true;
      await pump(tester, shells: 2);
      // The tabs are one under another: a side list, not the top strip.
      final tooltips = find.byTooltip('Close box');
      expect(tooltips, findsNWidgets(2));
      expect(
        tester.getTopLeft(tooltips.first).dx,
        tester.getTopLeft(tooltips.last).dx,
      );
      await tester.tap(tooltips.last);
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(2));
      await tester.tap(find.byTooltip('Close box').last);
      await tester.pumpAndSettle();
      await tester.tap(button('Close tab'));
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('off, the ✕ closes at once', (tester) async {
      await pump(tester, shells: 2);
      await tester.tap(find.byTooltip('Close box').last);
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsNothing);
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('the chord closes a tab, then the window, ', (tester) async {
      await pump(tester, shells: 2);
      await step(tester);
      expect(manager.sessions, hasLength(1));
      await step(tester);
      expect(manager.sessions, isEmpty);
      await step(tester);
      expect(windowCloses, 1);
    }, variant: _linux);

    testWidgets('the chord asks when it is on, and Keep it keeps', (
      tester,
    ) async {
      askBeforeClosing.value = true;
      await pump(tester, shells: 2);
      final pending = manager.closeSmallest!();
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      await pending;
      expect(manager.sessions, hasLength(2));
    }, variant: _linux);
  });

  group('closeChord', () {
    test('Ctrl+Shift+W on Linux and Windows, never Ctrl+W', () {
      for (final platform in [TargetPlatform.linux, TargetPlatform.windows]) {
        bool chord({
          bool control = false,
          bool shift = false,
          bool alt = false,
          bool meta = false,
        }) => _chord(
          LogicalKeyboardKey.keyW,
          control: control,
          shift: shift,
          alt: alt,
          meta: meta,
          platform: platform,
        );
        expect(chord(control: true, shift: true), isTrue);
        // Ctrl+W is the terminal's: delete-word, vim's window commands.
        expect(chord(control: true), isFalse);
        expect(chord(shift: true), isFalse);
        expect(chord(), isFalse);
        expect(chord(control: true, shift: true, alt: true), isFalse);
        expect(chord(control: true, shift: true, meta: true), isFalse);
        expect(chord(meta: true), isFalse);
        expect(chord(meta: true, shift: true), isFalse);
      }
      expect(
        _chord(LogicalKeyboardKey.keyQ, control: true, shift: true),
        isFalse,
      );
    });

    test('⌘W and ⌘⇧W on a Mac, never Ctrl+W', () {
      bool chord({
        bool control = false,
        bool shift = false,
        bool alt = false,
        bool meta = false,
      }) => _chord(
        LogicalKeyboardKey.keyW,
        control: control,
        shift: shift,
        alt: alt,
        meta: meta,
        platform: TargetPlatform.macOS,
      );
      expect(chord(meta: true), isTrue);
      expect(chord(meta: true, shift: true), isTrue);
      expect(chord(control: true), isFalse);
      expect(chord(control: true, shift: true), isFalse);
      expect(chord(meta: true, control: true), isFalse);
      expect(chord(meta: true, alt: true), isFalse);
      expect(chord(), isFalse);
      expect(
        _chord(
          LogicalKeyboardKey.keyQ,
          meta: true,
          platform: TargetPlatform.macOS,
        ),
        isFalse,
      );
    });
  });

  group('the chain', () {
    testWidgets('a lone terminal tab closes, and the window stays', (
      tester,
    ) async {
      await pump(tester, shells: 2);
      expect(manager.sessions, hasLength(2));
      await step(tester);
      expect(manager.sessions, hasLength(1));
      expect(windowCloses, 0);
      // The last tab goes the same way; only then is the host list showing.
      await step(tester);
      expect(manager.sessions, isEmpty);
      expect(windowCloses, 0);
      expect(manager.activeId, isNull);
    }, variant: _linux);

    testWidgets(
      'with the host list showing and tabs open, the chord brings back the '
      'tab shown last; the window goes only once none is left',
      (tester) async {
        await pump(tester, shells: 3);
        final [a, b, c] = manager.sessions;
        manager.select(a.id);
        manager.select(c.id);
        manager.select(null);
        await tester.pumpAndSettle();
        await step(tester);
        expect(manager.activeId, c.id);
        expect(windowCloses, 0);
        expect(manager.sessions, hasLength(3));
        // Next press closes that tab, landing on the one before it, a.
        await step(tester);
        expect(manager.sessions.map((s) => s.id), [a.id, b.id]);
        expect(windowCloses, 0);
        manager.select(null);
        await tester.pumpAndSettle();
        await step(tester);
        expect(manager.activeId, a.id);
        await step(tester);
        await step(tester);
        expect(manager.sessions, isEmpty);
        expect(windowCloses, 0);
        // Home alone: the window.
        await step(tester);
        expect(windowCloses, 1);
      },
      variant: _linux,
    );

    testWidgets(
      'Home with only a Transfers tab open shows it, not the window',
      (tester) async {
        await pump(tester);
        await manager.closeAll();
        manager.showTransfers();
        await tester.pumpAndSettle();
        await step(tester);
        expect(manager.transfersActive, isTrue);
        expect(windowCloses, 0);
      },
      variant: _linux,
    );

    testWidgets('a file tab closes alone, landing on its shell', (
      tester,
    ) async {
      await pump(tester);
      final session = manager.sessions.single;
      manager.openFile(session.id, '/home/me/notes.txt');
      await tester.pumpAndSettle();
      expect(manager.activeKind, TabKind.file);
      await step(tester);
      expect(session.openFiles, isEmpty);
      expect(manager.sessions, hasLength(1));
      expect(manager.activeKind, TabKind.terminal);
      expect(windowCloses, 0);
    }, variant: _linux);

    testWidgets('a chat tab closes alone', (tester) async {
      await pump(tester);
      final session = manager.sessions.single;
      manager.openChat(session.id);
      await tester.pumpAndSettle();
      expect(manager.activeKind, TabKind.chat);
      await step(tester);
      expect(session.chatOpen, isFalse);
      expect(manager.sessions, hasLength(1));
      expect(windowCloses, 0);
    }, variant: _linux);

    testWidgets('the Transfers tab closes alone', (tester) async {
      await pump(tester);
      manager.showTransfers(select: true);
      await tester.pumpAndSettle();
      await step(tester);
      expect(manager.transfersTab, isFalse);
      expect(manager.sessions, hasLength(1));
      expect(windowCloses, 0);
    }, variant: _linux);

    testWidgets('a database tab closes alone', (tester) async {
      await pump(
        tester,
        openDatabase: (db, {required confirmHostKey, required onSignIn}) =>
            Future.error(StateError('no database here')),
      );
      manager.openDb(
        const DbConnection(
          id: 'db',
          kind: DbKind.redis,
          hostId: 'box',
          port: 6379,
        ),
        'The DB',
      );
      await tester.pumpAndSettle();
      await step(tester);
      expect(manager.dbTabs, isEmpty);
      expect(manager.sessions, hasLength(1));
      expect(windowCloses, 0);
    }, variant: _linux);

    testWidgets('a tab closed lands on the tab shown before it', (
      tester,
    ) async {
      await pump(tester, shells: 3);
      final [a, b, c] = manager.sessions;
      manager.select(a.id);
      manager.select(c.id);
      manager.select(b.id);
      await tester.pumpAndSettle();
      await step(tester);
      expect(manager.activeId, c.id);
      await step(tester);
      expect(manager.activeId, a.id);
    }, variant: _linux);

    testWidgets('a page over the tabs goes first, and nothing else does', (
      tester,
    ) async {
      await pump(tester, shells: 2);
      final context = tester.element(find.byType(TabsShell));
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('a page on top')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('a page on top'), findsOneWidget);
      await step(tester);
      expect(find.text('a page on top'), findsNothing);
      expect(manager.sessions, hasLength(2));
      expect(windowCloses, 0);
    }, variant: _linux);
  });

  group('a group', () {
    /// [count] shells side by side, each made by Split pane vertically from
    /// the focused one, the last made the focused.
    Future<void> grouped(WidgetTester tester, int count) async {
      await pump(tester);
      for (var i = 1; i < count; i++) {
        await tester.tapAt(
          tester.getCenter(find.byType(TerminalView).last),
          buttons: kSecondaryButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(
            PopupMenuItem<VoidCallback>,
            'Open a new session beside',
          ),
        );
        await tester.pumpAndSettle();
      }
      expect(find.byType(TerminalView), findsNWidgets(count));
    }

    testWidgets('closes the focused pane, not the tab beside it', (
      tester,
    ) async {
      await grouped(tester, 2);
      final [first, second] = manager.sessions;
      expect(manager.activeId, second.id);
      await step(tester);
      expect(manager.sessions.map((s) => s.id), [first.id]);
      expect(find.byType(TerminalView), findsOneWidget);
      expect(windowCloses, 0);
    }, variant: _linux);

    testWidgets('the pane focused most recently takes the focus', (
      tester,
    ) async {
      await grouped(tester, 3);
      final [a, b, c] = manager.sessions;
      // Focused c, then a, then b: closing b hands over to a, whom order
      // alone (the pane after b is c) would not pick.
      for (final id in [c.id, a.id]) {
        manager.select(id);
        await tester.pumpAndSettle();
      }
      // A tab outside the group, shown after them all, and then b again: the
      // tab shown before b is that one, which a pane's close must not land on.
      final outside = manager.open(
        const HostProfile(
          id: 'box',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
        ),
        transport: (_, _) => _Shell(),
      );
      await outside.connect(secrets: _NoSecrets());
      await tester.pumpAndSettle();
      manager.select(b.id);
      await tester.pumpAndSettle();
      await step(tester);
      expect(manager.sessions.map((s) => s.id), [a.id, c.id, outside.id]);
      expect(manager.activeId, a.id);
      // Then the pane before that: c.
      await step(tester);
      expect(manager.sessions.map((s) => s.id), [c.id, outside.id]);
      expect(manager.activeId, c.id);
      expect(windowCloses, 0);
    }, variant: _linux);
  });

  group('Ask before closing', () {
    testWidgets('off asks nothing of a tab or a pane at its prompt', (
      tester,
    ) async {
      await pump(tester, shells: 2);
      await step(tester);
      expect(find.text('Close this tab?'), findsNothing);
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('on asks before a tab, and Keep it keeps it', (tester) async {
      askBeforeClosing.value = true;
      await pump(tester, shells: 2);
      final pending = manager.closeSmallest!();
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      await pending;
      expect(manager.sessions, hasLength(2));

      final again = manager.closeSmallest!();
      await tester.pumpAndSettle();
      await tester.tap(button('Close tab'));
      await tester.pumpAndSettle();
      await again;
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('on asks before a pane of a group, in words for a pane', (
      tester,
    ) async {
      await pump(tester);
      await tester.tapAt(
        tester.getCenter(find.byType(TerminalView)),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          PopupMenuItem<VoidCallback>,
          'Open a new session beside',
        ),
      );
      await tester.pumpAndSettle();
      askBeforeClosing.value = true;

      final pending = manager.closeSmallest!();
      await tester.pumpAndSettle();
      expect(find.text('Close this pane?'), findsOneWidget);
      expect(find.text('Close this tab?'), findsNothing);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      await pending;
      expect(manager.sessions, hasLength(2));

      final again = manager.closeSmallest!();
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(Dialog),
          matching: button('Close pane'),
        ),
      );
      await tester.pumpAndSettle();
      await again;
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('a split chip\'s ✕ asks once, then closes every pane', (
      tester,
    ) async {
      await pump(tester);
      await tester.tapAt(
        tester.getCenter(find.byType(TerminalView)),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          PopupMenuItem<VoidCallback>,
          'Open a new session beside',
        ),
      );
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(2));
      askBeforeClosing.value = true;

      await tester.tap(find.byKey(const ValueKey('split close')));
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(2));

      await tester.tap(find.byKey(const ValueKey('split close')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(Dialog),
          matching: button('Close tab'),
        ),
      );
      await tester.pumpAndSettle();
      expect(manager.sessions, isEmpty);
      expect(find.text('Close this tab?'), findsNothing);
    }, variant: _linux);

    testWidgets('the chord pressed again over the question keeps the tab', (
      tester,
    ) async {
      askBeforeClosing.value = true;
      await pump(tester, shells: 2);
      final pending = manager.closeSmallest!();
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      // A second press goes to what is in front: the question, dismissed.
      await manager.closeSmallest!();
      await tester.pumpAndSettle();
      await pending;
      expect(find.text('Close this tab?'), findsNothing);
      expect(manager.sessions, hasLength(2));
    }, variant: _linux);

    testWidgets('on asks on the ✕ of a tab and its menu, off does not', (
      tester,
    ) async {
      await pump(tester, shells: 2);
      await tester.tap(find.byTooltip('Close box').last);
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsNothing);
      expect(manager.sessions, hasLength(1));

      askBeforeClosing.value = true;
      await pump(tester, shells: 2);
      await tester.tap(find.byTooltip('Close box').last);
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(2));
      await tester.tap(find.byTooltip('Close box').last);
      await tester.pumpAndSettle();
      await tester.tap(button('Close tab'));
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('on asks on the ✕ of the Transfers tab and of a pane', (
      tester,
    ) async {
      askBeforeClosing.value = true;
      await pump(tester);
      manager.showTransfers(select: true);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Close Transfers').last);
      await tester.pumpAndSettle();
      expect(find.text('Close this tab?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      expect(manager.transfersTab, isTrue);

      // A group's pane ✕ says pane.
      manager.closeTransfers();
      await tester.pumpAndSettle();
      await tester.tapAt(
        tester.getCenter(find.byType(TerminalView)),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(
          PopupMenuItem<VoidCallback>,
          'Open a new session beside',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('pane close')).last);
      await tester.pumpAndSettle();
      expect(find.text('Close this pane?'), findsOneWidget);
      await tester.tap(button('Keep it'));
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(2));
      await tester.tap(find.byKey(const ValueKey('pane close')).last);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(Dialog),
          matching: button('Close pane'),
        ),
      );
      await tester.pumpAndSettle();
      expect(manager.sessions, hasLength(1));
    }, variant: _linux);

    testWidgets('the host list asks nothing: the window asks, in the app', (
      tester,
    ) async {
      askBeforeClosing.value = true;
      await pump(tester, shells: 0);
      await step(tester);
      expect(find.text('Close this tab?'), findsNothing);
      expect(windowCloses, 1);
    }, variant: _linux);
  });

  testWidgets(
    'Settings has the switch, off to begin with, saved and read back',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.binding.setSurfaceSize(const Size(800, 3000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const MaterialApp(home: SettingsPage(initialSection: 'keyboard')));
      expect(askBeforeClosing.value, isFalse);
      await tester.tap(
        find
            .descendant(
              of: find.widgetWithText(TuiSwitch, 'Ask before closing'),
              matching: find.byType(GestureDetector),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(askBeforeClosing.value, isTrue);

      final next = AskBeforeClosingSetting();
      expect(next.value, isFalse);
      await next.load();
      expect(next.value, isTrue, reason: 'saved for the next start');
      await next.choose(false);
      await next.load();
      expect(next.value, isFalse);
    },
  );
}
