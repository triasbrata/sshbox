import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/tab_groups.dart';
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

/// A shell that is up the moment it is asked for.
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

Future<LiveSession> _open(SessionManager manager, String id) async {
  final session = manager.open(_host(id), transport: (_, _) => _Shell());
  await session.connect(secrets: _NoSecrets());
  return session;
}

TabRef _tab(LiveSession s) =>
    (session: s, kind: TabKind.terminal, path: null, web: null);

/// A strip that keeps the order it is dragged to, as the shell does.
class _Harness extends StatefulWidget {
  const _Harness({required this.tabs, this.groups, this.side, this.reordered});

  final List<TabRef> tabs;
  final TabGroups? groups;
  final TabPosition? side;
  final void Function(List<String> ids)? reordered;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  List<String>? order;

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      body: Flex(
        direction: widget.side == null ? Axis.vertical : Axis.horizontal,
        children: [
          SizedBox(
            width: widget.side == null ? null : 200,
            child: TabStrip(
              tabs: widget.tabs,
              activeIndex: 1,
              groups: widget.groups,
              order: order,
              side: widget.side,
              onSelect: (_, {kind = TabKind.terminal, path, web}) {},
              onClose: (_) {},
              onReconnect: (_) {},
              onDuplicate: (_) {},
              onReorder: (ids) {
                widget.reordered?.call(ids);
                setState(() => order = ids);
              },
            ),
          ),
        ],
      ),
    ),
  );
}

/// The labels, left to right.
List<String> _lefts(WidgetTester tester, List<String> labels) {
  final at = {for (final l in labels) l: tester.getTopLeft(find.text(l)).dx};
  return [...labels]..sort((a, b) => at[a]!.compareTo(at[b]!));
}

Future<void> _drag(
  WidgetTester tester,
  String from,
  String to, {
  PointerDeviceKind kind = PointerDeviceKind.mouse,
  bool hold = false,
  double past = 20,
}) async {
  final start = tester.getCenter(find.text(from));
  final end = tester.getCenter(find.text(to)) + Offset(past, 0);
  final gesture = await tester.startGesture(start, kind: kind);
  if (hold) {
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
  }
  await gesture.moveTo(start + Offset((end.dx - start.dx) / 2, 0));
  await gesture.moveTo(end);
  await tester.pump();
  await gesture.up();
  await tester.pump();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('the order', () {
    String key(String id) => id.toUpperCase();

    test('with nothing dragged the natural order stays', () {
      expect(applyTabOrder(['a', 'b', 'c'], key, []), ['a', 'b', 'c']);
    });

    test('a saved order wins, and a tab it does not know sits after its '
        'neighbour', () {
      expect(applyTabOrder(['a', 'b', 'c'], key, ['C', 'A', 'B']), [
        'c',
        'a',
        'b',
      ]);
      // "b2" is new: it stays after "b", wherever b was dragged to.
      expect(applyTabOrder(['a', 'b', 'b2', 'c'], key, ['C', 'B', 'A']), [
        'c',
        'b',
        'b2',
        'a',
      ]);
      // New and first: it leads.
      expect(applyTabOrder(['n', 'a'], key, ['A']), ['n', 'a']);
      // A tab that went leaves no gap.
      expect(applyTabOrder(['a', 'c'], key, ['C', 'B', 'A']), ['c', 'a']);
    });

    test('two tabs named alike keep a place apiece', () {
      expect(uniqueKeys({'1': 'w:x', '2': 'w:x', '3': 'w:y'}), {
        '1': 'w:x',
        '2': 'w:x#2',
        '3': 'w:y',
      });
    });

    test('a group moves as one, its tabs together in pane order', () {
      final group = TabGroup(['b', 'c']);
      final slots = <Object>['a', group, 'd'];
      expect(moveSlot(slots, 1, 3), ['a', 'd', 'b', 'c']);
      expect(moveSlot(slots, 2, 0), ['d', 'a', 'b', 'c']);
      expect(moveSlot(slots, 0, 2), ['b', 'c', 'a', 'd']);
    });

    test('the position is saved and read back, Top when nothing is', () async {
      final setting = TabPositionSetting();
      await setting.load();
      expect(setting.value, TabPosition.top);
      await setting.choose(TabPosition.right);
      final again = TabPositionSetting();
      await again.load();
      expect(again.value, TabPosition.right);
    });

    test('the order and the side width are saved with the tabs, and come '
        'back', () async {
      final manager = SessionManager();
      await manager.restoreTabs(hosts: [_host('a'), _host('b')], databases: []);
      final a = manager.open(_host('a'), transport: (_, _) => _Shell());
      final b = manager.open(_host('b'), transport: (_, _) => _Shell());
      manager
        ..setTabOrder(['t:${b.tmuxName}', 't:${a.tmuxName}'])
        ..setSideWidth(260);
      await pumpEventQueue();
      final raw = (await SharedPreferences.getInstance()).getString(
        'sshbox.tabs.v1',
      )!;
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      expect(saved['order'], ['t:${b.tmuxName}', 't:${a.tmuxName}']);
      expect(saved['sideWidth'], 260);

      final next = SessionManager();
      await next.restoreTabs(hosts: [_host('a'), _host('b')], databases: []);
      expect(next.tabOrder, ['t:${b.tmuxName}', 't:${a.tmuxName}']);
      expect(next.sideWidth, 260);
      await manager.retire();
      await next.retire();
    });

    test('a window that was never dragged saves neither', () async {
      final manager = SessionManager();
      await manager.restoreTabs(hosts: [_host('a')], databases: []);
      manager.open(_host('a'), transport: (_, _) => _Shell());
      await pumpEventQueue();
      final raw = (await SharedPreferences.getInstance()).getString(
        'sshbox.tabs.v1',
      )!;
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      expect(saved.containsKey('order'), isFalse);
      expect(saved.containsKey('sideWidth'), isFalse);
      await manager.retire();
    });
  });

  group('dragging in the strip', () {
    late SessionManager manager;
    late List<TabRef> tabs;

    setUp(() async {
      manager = SessionManager();
      tabs = [
        for (final id in ['one', 'two', 'three'])
          _tab(await _open(manager, id)),
      ];
    });
    tearDown(() => manager.retire());

    testWidgets('a mouse drag puts a tab where it is dropped', (tester) async {
      List<String>? seen;
      await tester.pumpWidget(
        _Harness(tabs: tabs, reordered: (ids) => seen = ids),
      );
      expect(_lefts(tester, ['one', 'two', 'three']), ['one', 'two', 'three']);

      await _drag(tester, 'one', 'three');
      expect(_lefts(tester, ['one', 'two', 'three']), ['two', 'three', 'one']);
      expect(seen, hasLength(3));
    });

    testWidgets('mid-drag the tab is dimmed and a marker shows where it '
        'would land', (tester) async {
      await tester.pumpWidget(_Harness(tabs: tabs));
      final start = tester.getCenter(find.text('one'));
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(start + const Offset(40, 0));
      await gesture.moveTo(
        tester.getCenter(find.text('two')) + const Offset(30, 0),
      );
      await tester.pump();
      expect(
        find.byWidgetPredicate((w) => w is Opacity && w.opacity == 0.4),
        findsOneWidget,
      );
      final marked = find.byWidgetPredicate(
        (w) =>
            w is DecoratedBox &&
            w.position == DecorationPosition.foreground &&
            w.decoration is BoxDecoration &&
            ((w.decoration as BoxDecoration).border as Border).left.width == 2,
      );
      expect(marked, findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(
        find.byWidgetPredicate((w) => w is Opacity && w.opacity == 0.4),
        findsNothing,
      );
    });

    testWidgets('a tap, a small wobble and a drop where it started change '
        'nothing', (tester) async {
      var calls = 0;
      await tester.pumpWidget(_Harness(tabs: tabs, reordered: (_) => calls++));
      await tester.tap(find.text('two'));
      final start = tester.getCenter(find.text('two'));
      final wobble = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await wobble.moveTo(start + const Offset(4, 0));
      await wobble.up();
      // Dragged and dropped back on itself.
      await _drag(tester, 'two', 'two', past: -2);
      expect(calls, 0);
      expect(_lefts(tester, ['one', 'two', 'three']), ['one', 'two', 'three']);
    });

    testWidgets('a finger that drags at once scrolls, never reorders', (
      tester,
    ) async {
      var calls = 0;
      await tester.pumpWidget(_Harness(tabs: tabs, reordered: (_) => calls++));
      await _drag(tester, 'one', 'three', kind: PointerDeviceKind.touch);
      expect(calls, 0);
      expect(_lefts(tester, ['one', 'two', 'three']), ['one', 'two', 'three']);
    });

    testWidgets('a finger that long-presses and then drags reorders', (
      tester,
    ) async {
      await tester.pumpWidget(_Harness(tabs: tabs));
      await _drag(
        tester,
        'one',
        'three',
        kind: PointerDeviceKind.touch,
        hold: true,
      );
      await tester.pumpAndSettle();
      expect(_lefts(tester, ['one', 'two', 'three']), ['two', 'three', 'one']);
      // And the drag did not also open the menu.
      expect(find.text('Duplicate session'), findsNothing);
    });

    testWidgets('a long press that does not move opens the menu when the '
        'finger lifts', (tester) async {
      var calls = 0;
      await tester.pumpWidget(_Harness(tabs: tabs, reordered: (_) => calls++));
      final gesture = await tester.startGesture(
        tester.getCenter(find.text('two')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Duplicate session'), findsOneWidget);
      expect(calls, 0);
    });

    testWidgets('a group is dragged as one tab', (tester) async {
      final groups = TabGroups();
      addTearDown(groups.dispose);
      String idOf(TabRef t) => 'terminal:${t.session.id}:';
      groups.join(idOf(tabs[1]), idOf(tabs[0]));
      List<String>? seen;
      await tester.pumpWidget(
        _Harness(tabs: tabs, groups: groups, reordered: (ids) => seen = ids),
      );
      // The group is first, holding one and two; three follows.
      expect(_lefts(tester, ['one', 'two', 'three']), ['one', 'two', 'three']);
      await _drag(tester, 'one', 'three');
      expect(seen, [idOf(tabs[2]), idOf(tabs[0]), idOf(tabs[1])]);
      expect(_lefts(tester, ['one', 'two', 'three']), ['three', 'one', 'two']);
    });

    testWidgets('a lone tab has nothing to be dragged past', (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        _Harness(tabs: [tabs.first], reordered: (_) => calls++),
      );
      await _drag(tester, 'one', 'one', past: 60);
      expect(calls, 0);
    });
  });

  group('tabs on the side', () {
    late SessionManager manager;
    late List<TabRef> tabs;

    setUp(() async {
      manager = SessionManager();
      tabs = [
        for (final id in ['one', 'two']) _tab(await _open(manager, id)),
      ];
    });
    tearDown(() => manager.retire());

    testWidgets('left and right list the tabs one under another, each with '
        'its close button', (tester) async {
      for (final side in [TabPosition.left, TabPosition.right]) {
        await tester.pumpWidget(_Harness(tabs: tabs, side: side));
        final one = tester.getTopLeft(find.text('one'));
        final two = tester.getTopLeft(find.text('two'));
        expect(two.dy, greaterThan(one.dy));
        expect(two.dx, one.dx);
        expect(find.byTooltip('Close one'), findsOneWidget);
        expect(find.byTooltip('New tab'), findsOneWidget);
        expect(find.text('Home'), findsOneWidget);
      }
    });

    testWidgets('a mouse drag reorders down the list', (tester) async {
      await tester.pumpWidget(_Harness(tabs: tabs, side: TabPosition.left));
      final start = tester.getCenter(find.text('one'));
      final end = tester.getCenter(find.text('two')) + const Offset(0, 14);
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(start + const Offset(0, 10));
      await gesture.moveTo(end);
      await gesture.up();
      await tester.pump();
      expect(
        tester.getTopLeft(find.text('two')).dy,
        lessThan(tester.getTopLeft(find.text('one')).dy),
      );
    });

    testWidgets('narrow, a tab is its icon alone, named by its tooltip, and '
        'closes from its menu', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 70,
                  child: TabStrip(
                    tabs: tabs,
                    activeIndex: 1,
                    side: TabPosition.left,
                    onSelect: (_, {kind = TabKind.terminal, path, web}) {},
                    onClose: (_) {},
                    onReconnect: (_) {},
                    onDuplicate: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.text('one'), findsNothing);
      expect(find.text('Home'), findsNothing);
      expect(find.byTooltip('one'), findsOneWidget);
      expect(find.byTooltip('Close one'), findsNothing);
      await tester.longPress(find.byTooltip('one'));
      await tester.pumpAndSettle();
      expect(find.text('Close tab'), findsOneWidget);
    });
  });

  testWidgets('Settings offers Top, Left and Right, and saves the pick', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tabPosition.value = TabPosition.top;
    await tester.pumpWidget(const MaterialApp(home: SettingsPage(initialSection: 'tabs')));
    await tester.pumpAndSettle();
    for (
      var i = 0;
      i < 12 && find.bySemanticsLabel('Left').evaluate().isEmpty;
      i++
    ) {
      await tester.drag(find.byType(ListView).first, const Offset(0, -800));
      await tester.pumpAndSettle();
    }
    expect(find.bySemanticsLabel('Left'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Right'));
    await tester.pump();
    expect(tabPosition.value, TabPosition.right);
    await tester.tap(find.bySemanticsLabel('Top').first);
    await tester.pump();
    expect(tabPosition.value, TabPosition.top);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('sshbox.tabs.position'), 'top');
  });

  group('the shell', () {
    late SessionManager manager;

    setUp(() async {
      manager = SessionManager();
      await _open(manager, 'one');
      await _open(manager, 'two');
      tabPosition.value = TabPosition.top;
    });
    tearDown(() async {
      tabPosition.value = TabPosition.top;
      await manager.retire();
    });

    Future<void> pumpShell(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: TabsShell(
            repository: HostRepository(_NoSecrets()),
            secrets: _NoSecrets(),
            sessions: manager,
            onOpenHost: (_) async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('Top lays the strip along the top; Left and Right down '
        'the side, at the saved width', (tester) async {
      await pumpShell(tester, const Size(1200, 800));
      var strip = tester.getRect(find.byType(TabStrip));
      expect(strip.top, 0);
      expect(strip.width, 1200);

      tabPosition.value = TabPosition.left;
      await tester.pumpAndSettle();
      strip = tester.getRect(find.byType(TabStrip));
      expect(strip.left, 0);
      expect(strip.width, 200);
      expect(strip.height, greaterThan(500));

      tabPosition.value = TabPosition.right;
      await tester.pumpAndSettle();
      strip = tester.getRect(find.byType(TabStrip));
      expect(strip.right, 1200);
      expect(strip.width, 200);
    });

    testWidgets('a phone-width window keeps the tabs on top whatever is '
        'chosen', (tester) async {
      tabPosition.value = TabPosition.left;
      await pumpShell(tester, const Size(420, 800));
      final strip = tester.getRect(find.byType(TabStrip));
      expect(strip.width, 420);
      expect(strip.height, lessThan(60));
    });

    testWidgets('a drag on the handle sets the width, kept with the window, '
        'and keeps to its limits', (tester) async {
      tabPosition.value = TabPosition.left;
      await pumpShell(tester, const Size(1200, 800));
      final handle = find.byKey(const ValueKey('tab-strip-handle'));
      await tester.drag(handle, const Offset(80, 0));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TabStrip)).width, 280);
      expect(manager.sideWidth, 280);

      await tester.drag(handle, const Offset(-900, 0));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TabStrip)).width, 56);
      // Narrow: icons alone.
      expect(find.text('one'), findsNothing);

      // On the right the same drag, the other way.
      tabPosition.value = TabPosition.right;
      manager.setSideWidth(200);
      await tester.pumpAndSettle();
      await tester.drag(handle, const Offset(-60, 0));
      await tester.pumpAndSettle();
      expect(manager.sideWidth, 260);
    });

    testWidgets('a real mouse that jumps in one step, or grabs the divider off '
        'its centre, still sets the width', (tester) async {
      tabPosition.value = TabPosition.left;
      await pumpShell(tester, const Size(1200, 800));
      final handle = tester.getRect(
        find.byKey(const ValueKey('tab-strip-handle')),
      );
      expect(handle.width, greaterThanOrEqualTo(10));
      // Grabbed at its inner edge, moved once, as xdotool does.
      final gesture = await tester.startGesture(
        Offset(handle.left + 1, 300),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(Offset(handle.left + 1 + 120, 300));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TabStrip)).width, 320);
      expect(manager.sideWidth, 320);
    });

    testWidgets('a press and a small wobble on a tab leaves nothing held: '
        'the next tap selects the tab it lands on', (tester) async {
      await pumpShell(tester, const Size(1200, 800));
      final one = tester.getCenter(find.text('one'));
      final g = await tester.startGesture(one, kind: PointerDeviceKind.mouse);
      await g.moveTo(one + const Offset(5, 0));
      await g.up();
      await tester.pumpAndSettle();
      await tester.tap(find.text('two'));
      await tester.pumpAndSettle();
      expect(manager.activeId, isNotNull);
      await _drag(tester, 'two', 'one', past: -30);
      expect(manager.tabOrder, hasLength(2));
    });

    testWidgets('after a sub-threshold drag on the last tab, a tap on the '
        'first tab selects the first, and the next the second', (tester) async {
      await _open(manager, 'three');
      await pumpShell(tester, const Size(1200, 800));
      final ids = manager.sessions.map((s) => s.id).toList();
      final two = tester.getCenter(find.text('two'));
      await tester.tapAt(two, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      final three = tester.getCenter(find.text('three'));
      final g = await tester.startGesture(three, kind: PointerDeviceKind.mouse);
      for (final dx in [2.0, 4.0, 5.0]) {
        await g.moveTo(three + Offset(dx, 0));
      }
      await g.up();
      await tester.pumpAndSettle();
      expect(manager.activeId, ids[2]);
      for (final (label, i) in [
        ('one', 0),
        ('two', 1),
        ('three', 2),
        ('one', 0),
      ]) {
        await tester.tapAt(
          tester.getCenter(find.text(label)),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        expect(manager.activeId, ids[i], reason: 'tapped $label');
      }
    });

    testWidgets('dragging a tab in the shell saves the order, and moving the '
        'strip to a side keeps it', (tester) async {
      await pumpShell(tester, const Size(1200, 800));
      expect(manager.tabOrder, isEmpty);
      await _drag(tester, 'one', 'two', past: 40);
      expect(manager.tabOrder, hasLength(2));
      expect(manager.tabOrder.first, startsWith('t:'));
      expect(
        tester.getTopLeft(find.text('two')).dx,
        lessThan(tester.getTopLeft(find.text('one')).dx),
      );

      tabPosition.value = TabPosition.left;
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('two')).dy,
        lessThan(tester.getTopLeft(find.text('one')).dy),
      );
    });
  });
}
