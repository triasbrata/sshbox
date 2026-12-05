import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/tab_order.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

class _Shell implements SessionTransport, TerminalSession {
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
}

HostProfile _host(String id) =>
    HostProfile(id: id, label: id, host: '10.0.2.2', username: 'me');

Future<List<LiveSession>> _open(SessionManager m, int n) async {
  final out = <LiveSession>[];
  for (var i = 0; i < n; i++) {
    final s = m.open(_host('tab$i'), transport: (_, _) => _Shell());
    await s.connect(secrets: _NoSecrets());
    out.add(s);
  }
  return out;
}

TabRef _tab(LiveSession s) =>
    (session: s, kind: TabKind.terminal, path: null, web: null);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Finder bugFinder() => find.bySemanticsLabel('Report a bug');

  Future<void> pump(
    WidgetTester tester,
    List<LiveSession> sessions, {
    TabPosition? side,
    double width = 220,
    double height = 600,
    List<int?>? selected,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: side == TabPosition.right
                ? Alignment.topRight
                : Alignment.topLeft,
            child: SizedBox(
              width: side == null ? 800 : width,
              height: side == null ? 60 : height,
              child: TabStrip(
                tabs: [for (final s in sessions) _tab(s)],
                activeIndex: 1,
                side: side,
                onSelect: (id, {kind = TabKind.terminal, path, web}) =>
                    selected?.add(id),
                onClose: (_) {},
                onReconnect: (_) {},
                onDuplicate: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
  }

  group('New tab in the side list', () {
    for (final side in [TabPosition.left, TabPosition.right]) {
      testWidgets('${side.name}: a row right after the last tab, and no + at '
          'the foot of the column', (tester) async {
        final m = SessionManager();
        final s = await tester.runAsync(() => _open(m, 2));
        final taps = <int?>[];
        final handle = tester.ensureSemantics();
        await pump(tester, s!, side: side, selected: taps);
        final add = tester.getRect(find.byTooltip('New tab'));
        final last = tester.getRect(find.text('tab1'));
        // Directly below the last tab, not at the bottom of a 600 dp column.
        expect(add.top - last.bottom, lessThan(20));
        expect(add.top, lessThan(200));
        expect(find.text('New tab'), findsOneWidget);
        // The old square + is gone.
        expect(find.text('+'), findsNothing);
        expect(find.byTooltip('New tab'), findsOneWidget);
        await tester.tap(find.byTooltip('New tab'));
        expect(taps, [null]);
        handle.dispose();
        await tester.runAsync(m.closeAll);
      });
    }

    testWidgets('with 40 tabs it stays visible under the list, the list '
        'scrolling above it', (tester) async {
      final m = SessionManager();
      final s = await tester.runAsync(() => _open(m, 40));
      await pump(tester, s!, side: TabPosition.left);
      final column = tester.getRect(find.byType(TabStrip));
      final add = tester.getRect(find.byTooltip('New tab'));
      expect(add.bottom, lessThanOrEqualTo(column.bottom));
      expect(add.top, greaterThan(column.height / 2));
      // The last tab is far past the column: scrolled away, not drawn over it.
      await tester.drag(find.text('tab3'), const Offset(0, -3000));
      await tester.pump();
      expect(
        tester.getRect(find.byTooltip('New tab')).bottom,
        lessThanOrEqualTo(column.bottom),
      );
      final lastTab = tester.getRect(find.text('tab39'));
      expect(lastTab.bottom, lessThanOrEqualTo(add.top + 1));
      await tester.runAsync(m.closeAll);
    });

    testWidgets('a narrow column keeps the row as a bare +', (tester) async {
      final m = SessionManager();
      final s = await tester.runAsync(() => _open(m, 1));
      await pump(tester, s!, side: TabPosition.left, width: 80);
      expect(find.text('New tab'), findsNothing);
      expect(find.byTooltip('New tab'), findsOneWidget);
      expect(find.byIcon(Icons.add), findsOneWidget);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('the top strip is unchanged: the square + stays, no row', (
      tester,
    ) async {
      final m = SessionManager();
      final s = await tester.runAsync(() => _open(m, 2));
      await pump(tester, s!);
      expect(find.text('+'), findsOneWidget);
      expect(find.text('New tab'), findsNothing);
      expect(find.byIcon(Icons.add), findsNothing);
      await tester.runAsync(m.closeAll);
    });
  });

  group('Report a bug beside a side list', () {
    for (final side in [TabPosition.left, TabPosition.right]) {
      testWidgets('${side.name}: it is in the column, below the list and '
          'covering no tab', (tester) async {
        final m = SessionManager();
        final s = await tester.runAsync(() => _open(m, 40));
        final handle = tester.ensureSemantics();
        await pump(tester, s!, side: side);
        expect(bugFinder(), findsOneWidget);
        final column = tester.getRect(find.byType(TabStrip));
        final b = tester.getRect(bugFinder());
        expect(column.contains(b.center), isTrue);
        expect(b.bottom, closeTo(column.bottom, 1));
        final add = tester.getRect(find.byTooltip('New tab'));
        expect(b.top, greaterThanOrEqualTo(add.bottom - 0.5));
        handle.dispose();
        await tester.runAsync(m.closeAll);
      });

      testWidgets('${side.name}: the first press shows the label, and the '
          'icon stays where it was', (tester) async {
        final m = SessionManager();
        final s = await tester.runAsync(() => _open(m, 1));
        final handle = tester.ensureSemantics();
        await pump(tester, s!, side: side, width: 80);
        final icon = tester.getCenter(find.byIcon(Icons.bug_report_outlined));
        expect(find.text('Report a bug'), findsNothing);
        await tester.tap(find.byIcon(Icons.bug_report_outlined));
        await tester.pumpAndSettle(const Duration(milliseconds: 50));
        expect(find.text('Report a bug'), findsOneWidget);
        expect(
          tester.getCenter(find.byIcon(Icons.bug_report_outlined)).dx,
          closeTo(icon.dx, 1),
        );
        // It folds back on a press elsewhere.
        await tester.tapAt(const Offset(500, 300));
        await tester.pumpAndSettle();
        expect(find.text('Report a bug'), findsNothing);
        handle.dispose();
        await tester.runAsync(m.closeAll);
      });
    }

    testWidgets('the top strip keeps it after +, and it is the only one', (
      tester,
    ) async {
      final m = SessionManager();
      final s = await tester.runAsync(() => _open(m, 1));
      final handle = tester.ensureSemantics();
      await pump(tester, s!);
      expect(bugFinder(), findsOneWidget);
      final add = tester.getRect(find.byTooltip('New tab'));
      expect(tester.getRect(bugFinder()).left, add.right);
      handle.dispose();
      await tester.runAsync(m.closeAll);
    });
  });

  group('the shell', () {
    Future<void> shell(
      WidgetTester tester,
      TabPosition position,
      Size size,
    ) async {
      tabPosition.value = position;
      addTearDown(() => tabPosition.value = TabPosition.top);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final m = SessionManager();
      await tester.runAsync(() => _open(m, 2));
      addTearDown(() => tester.runAsync(m.closeAll));
      await tester.pumpWidget(
        MaterialApp(
          home: TabsShell(
            repository: HostRepository(_NoSecrets()),
            secrets: _NoSecrets(),
            sessions: m,
            onOpenHost: (_) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    for (final side in [TabPosition.left, TabPosition.right]) {
      testWidgets('${side.name} on a desktop window: the row and the bug '
          'button both there', (tester) async {
        final handle = tester.ensureSemantics();
        await shell(tester, side, const Size(1000, 700));
        expect(find.text('New tab'), findsOneWidget);
        expect(find.text('+'), findsNothing);
        expect(bugFinder(), findsOneWidget);
        handle.dispose();
      });

      testWidgets('${side.name} on a phone-width window falls back to the '
          'top strip, with its + and bug button', (tester) async {
        final handle = tester.ensureSemantics();
        await shell(tester, side, const Size(400, 800));
        expect(find.text('New tab'), findsNothing);
        expect(find.text('+'), findsOneWidget);
        expect(bugFinder(), findsOneWidget);
        handle.dispose();
      });
    }
  });
}
