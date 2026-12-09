import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/pane_chrome.dart';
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

String _idOf(TabRef t) => 'terminal:${t.session.id}:';

TabRef _tab(LiveSession s) =>
    (session: s, kind: TabKind.terminal, path: null, web: null);

class _Harness extends StatefulWidget {
  const _Harness({
    required this.tabs,
    required this.groups,
    this.side,
    this.closed,
    this.closedGroup,
    this.selected,
  });

  final List<TabRef> tabs;
  final TabGroups groups;
  final TabPosition? side;
  final void Function(String label)? closed;
  final void Function(List<String> ids)? closedGroup;
  final void Function(String label)? selected;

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
            width: widget.side == null ? null : 240,
            child: TabStrip(
              tabs: widget.tabs,
              activeIndex: 1,
              groups: widget.groups,
              order: order,
              side: widget.side,
              onSelect: (id, {kind = TabKind.terminal, path, web}) =>
                  widget.selected?.call('$id'),
              onClose: (tab) => widget.closed?.call(tab.session.host.label),
              onCloseGroup: widget.closedGroup == null
                  ? null
                  : (ids) async => widget.closedGroup!(ids),
              onReconnect: (_) {},
              onDuplicate: (_) {},
              onReorder: (ids) => setState(() => order = ids),
            ),
          ),
        ],
      ),
    ),
  );
}

void main() {
  late SessionManager manager;
  late List<TabRef> tabs;
  late TabGroups groups;

  setUp(() {
    PaneChrome.debugAlwaysExpanded = false;
    manager = SessionManager();
    tabs = [
      for (final id in ['one', 'two', 'three', 'four'])
        _tab(
          manager.open(_host(id), transport: (_, _) => _Shell())
            ..connect(secrets: _NoSecrets()),
        ),
    ];
    groups = TabGroups()
      ..join(_idOf(tabs[1]), _idOf(tabs[0]))
      ..join(_idOf(tabs[2]), _idOf(tabs[0]));
  });
  tearDown(() async {
    groups.dispose();
    await manager.closeAll();
  });

  for (final side in [null, TabPosition.left]) {
    group('${side == null ? 'on top' : 'down the side'}:', () {
      testWidgets('a 3-pane split is one chip, not a chip a member', (
        tester,
      ) async {
        await tester.pumpWidget(
          _Harness(tabs: tabs, groups: groups, side: side),
        );
        await tester.pumpAndSettle();
        expect(find.byTooltip('Tab group'), findsOneWidget);
        expect(find.byKey(const ValueKey('split close')), findsOneWidget);
        for (final name in ['one', 'two', 'three']) {
          expect(find.text(name), findsOneWidget);
          // Negative: no member keeps a close button of its own.
          expect(find.byTooltip('Close $name'), findsNothing);
        }
        final rows = {
          for (final n in ['one', 'two', 'three'])
            tester.getCenter(find.text(n)).dy.round(),
        };
        expect(rows, hasLength(1), reason: 'the parts share one row');
        // The lone tab is a chip of its own, with its own ×.
        expect(find.byTooltip('Close four'), findsOneWidget);
      });

      testWidgets('the split chip closes every pane; a part closes one', (
        tester,
      ) async {
        final closed = <String>[];
        List<String>? all;
        await tester.pumpWidget(
          _Harness(
            tabs: tabs,
            groups: groups,
            side: side,
            closed: closed.add,
            closedGroup: (ids) => all = ids,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('split close')));
        await tester.pump();
        expect(all, [_idOf(tabs[0]), _idOf(tabs[1]), _idOf(tabs[2])]);
        expect(closed, isEmpty, reason: 'the split closed as one, not by part');

        // A part's own ×, only while the mouse is over it.
        expect(find.byKey(const ValueKey('split part close')), findsNothing);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(find.text('two')));
        await tester.pump();
        expect(find.byKey(const ValueKey('split part close')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('split part close')));
        await tester.pump();
        expect(closed, ['two']);
        await mouse.moveTo(const Offset(2, 2));
        await tester.pump();
        expect(find.byKey(const ValueKey('split part close')), findsNothing);
      });

      testWidgets('a tap on a part selects that pane', (tester) async {
        final selected = <String>[];
        await tester.pumpWidget(
          _Harness(
            tabs: tabs,
            groups: groups,
            side: side,
            selected: selected.add,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('three'));
        await tester.pump();
        expect(selected, ['${tabs[2].session.id}']);
      });

      testWidgets('a part moves out of the split from its menu', (
        tester,
      ) async {
        await tester.pumpWidget(
          _Harness(tabs: tabs, groups: groups, side: side),
        );
        await tester.pumpAndSettle();
        await tester.longPress(find.text('three'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Take out of group'));
        await tester.pumpAndSettle();
        expect(groups.of(_idOf(tabs[2])), isNull);
        // The shell rebuilds the strip as groups change; so does this.
        await tester.pumpWidget(
          _Harness(tabs: tabs, groups: groups, side: side),
        );
        await tester.pumpAndSettle();
        // Still a split of two, and 'three' a chip of its own.
        expect(find.byTooltip('Tab group'), findsOneWidget);
        expect(find.byTooltip('Close three'), findsOneWidget);
      });

      testWidgets('dragging a part moves the whole split', (tester) async {
        await tester.pumpWidget(
          _Harness(tabs: tabs, groups: groups, side: side),
        );
        await tester.pumpAndSettle();
        final from = tester.getCenter(find.text('one'));
        final to = tester.getCenter(find.text('four'));
        final g = await tester.startGesture(
          from,
          kind: PointerDeviceKind.mouse,
        );
        await g.moveTo(from + (to - from) / 2);
        await g.moveTo(to + const Offset(20, 0));
        await tester.pump();
        await g.up();
        await tester.pumpAndSettle();
        double at(String n) => side == null
            ? tester.getTopLeft(find.text(n)).dx
            : tester.getTopLeft(find.text(n)).dy;
        expect(at('four') < at('one'), isTrue, reason: 'four now first');
        expect(groups.of(_idOf(tabs[0]))!.ids, hasLength(3));
        final rows = {
          for (final n in ['one', 'two', 'three'])
            (side == null
                    ? tester.getCenter(find.text(n)).dy
                    : tester.getCenter(find.text(n)).dy)
                .round(),
        };
        expect(rows, hasLength(1), reason: 'the split stayed one entry');
      });
    });
  }

  group("a pane's corner buttons", () {
    Widget pane() => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 300,
          height: 200,
          child: PaneChrome(
            scope: 'scope',
            id: 'a',
            shown: true,
            onClose: () {},
            onDrop: (_, _) {},
            child: const ColoredBox(color: Colors.black),
          ),
        ),
      ),
    );
    final handle = find.byKey(const ValueKey('pane handle'));
    final close = find.byKey(const ValueKey('pane close'));
    final toggle = find.byKey(const ValueKey('pane chrome toggle'));

    testWidgets('rest as one faint icon, with no handle or ×', (tester) async {
      await tester.pumpWidget(pane());
      expect(toggle, findsOneWidget);
      expect(handle, findsNothing);
      expect(close, findsNothing);
    });

    testWidgets('a mouse over the corner opens both, and leaving closes', (
      tester,
    ) async {
      await tester.pumpWidget(pane());
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(150, 150));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(toggle));
      await tester.pump();
      expect(handle, findsOneWidget);
      expect(close, findsOneWidget);
      expect(toggle, findsNothing);
      // Over the second button is still over them: no flicker.
      await mouse.moveTo(tester.getCenter(close));
      await tester.pump(const Duration(milliseconds: 200));
      expect(close, findsOneWidget);
      await mouse.moveTo(const Offset(150, 150));
      await tester.pump(
        PaneChrome.hoverGrace + const Duration(milliseconds: 50),
      );
      expect(handle, findsNothing);
      expect(close, findsNothing);
      expect(toggle, findsOneWidget);
    });

    testWidgets('a tap opens them; a tap elsewhere or idle time closes', (
      tester,
    ) async {
      await tester.pumpWidget(pane());
      await tester.tap(toggle);
      await tester.pump();
      expect(handle, findsOneWidget);
      expect(close, findsOneWidget);
      await tester.tapAt(const Offset(150, 150));
      await tester.pump();
      expect(handle, findsNothing);

      await tester.tap(toggle);
      await tester.pump();
      expect(close, findsOneWidget);
      await tester.pump(
        PaneChrome.touchIdle + const Duration(milliseconds: 50),
      );
      expect(close, findsNothing);
      expect(toggle, findsOneWidget);
    });
  });
}
