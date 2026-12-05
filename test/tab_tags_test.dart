import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/ctrl_click.dart';
import 'package:sshbox/src/ui/pane_menu.dart';
import 'package:sshbox/src/ui/right_click.dart';
import 'package:sshbox/src/ui/settings_page.dart' show askBeforeClosing;
import 'package:sshbox/src/ui/tab_groups.dart';
import 'package:sshbox/src/ui/tab_order.dart';
import 'package:sshbox/src/ui/tab_tags.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
import 'package:sshbox/src/ui/termul/tui_menu.dart';
import 'package:sshbox/src/windows/windows.dart';
import 'package:xterm2/xterm.dart' show TerminalView;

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

String _id(LiveSession s) => 'terminal:${s.id}:';
String _key(LiveSession s) => 't:${s.tmuxName}';

/// A runner that opens windows, numbering them from 1.
class _Runner implements WindowBackend {
  int _next = 1;

  @override
  Future<bool> get supported async => true;

  @override
  Future<int> get firstView async => 0;

  @override
  Stream<WindowEvent> get events => const Stream.empty();

  @override
  Future<int?> open({WindowFrame? frame}) async => _next++;

  @override
  Future<void> close(int id) async {}

  @override
  Future<void> activate(int id) async {}

  @override
  Future<void> place(int id, WindowFrame frame) async {}

  @override
  Future<void> hide(int id) async {}
}

AppWindow _make(String key, WindowFrame? frame) => AppWindow(
  id: -1,
  key: key,
  sessions: SessionManager(savedKey: key),
  frame: frame,
);

/// A strip over an in-memory set of tags, as the shell keeps them in the
/// session manager, noting every call.
class _Harness extends StatefulWidget {
  const _Harness({
    required this.tabs,
    this.tags = const [],
    this.tagOf = const {},
    this.titles = const {},
    this.groups,
    this.side,
    this.databases = const [],
    this.showTransfers = false,
    this.sideWidth = 220,
    required this.log,
  });

  final List<DbTab> databases;
  final bool showTransfers;
  final double sideWidth;

  final List<TabRef> tabs;
  final List<TabTag> tags;
  final Map<String, String> tagOf;
  final Map<String, String> titles;
  final TabGroups? groups;
  final TabPosition? side;
  final List<String> log;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  late final tags = [...widget.tags];
  late final tagOf = {...widget.tagOf};
  late final titles = {...widget.titles};
  List<String>? order;

  void note(String line) => widget.log.add(line);

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      body: Flex(
        direction: widget.side == null ? Axis.vertical : Axis.horizontal,
        children: [
          SizedBox(
            width: widget.side == null ? null : widget.sideWidth,
            child: TabStrip(
              tabs: widget.tabs,
              databases: widget.databases,
              showTransfers: widget.showTransfers,
              activeIndex: 1,
              groups: widget.groups,
              order: order,
              side: widget.side,
              onSelect: (_, {kind = TabKind.terminal, path, web}) {},
              onClose: (_) {},
              onReconnect: (_) {},
              onDuplicate: (_) {},
              onReorder: (ids) {
                note('order ${ids.join(',')}');
                setState(() => order = ids);
              },
              tagging: TabTagging(
                tags: tags,
                tagOf: tagOf,
                titles: titles,
                onNewTag: (ids, name, color) {
                  note('new $name $color ${ids.join(',')}');
                  setState(() {
                    final tag = TabTag(
                      id: 'n${tags.length}',
                      name: name,
                      color: color,
                    );
                    tags.add(tag);
                    for (final id in ids) {
                      tagOf[id] = tag.id;
                    }
                  });
                },
                onSetTag: (ids, tag) {
                  note('set ${tag ?? '-'} ${ids.join(',')}');
                  setState(() {
                    for (final id in ids) {
                      if (tag == null) {
                        tagOf.remove(id);
                      } else {
                        tagOf[id] = tag;
                      }
                    }
                  });
                },
                onToggle: (tag) {
                  note('toggle $tag');
                  setState(() {
                    final t = tags.firstWhere((t) => t.id == tag);
                    t.collapsed = !t.collapsed;
                  });
                },
                onRenameTag: (tag, name) {
                  note('rename $tag $name');
                  setState(
                    () => tags.firstWhere((t) => t.id == tag).name = name,
                  );
                },
                onColorTag: (tag, color) {
                  note('colour $tag $color');
                  setState(
                    () => tags.firstWhere((t) => t.id == tag).color = color,
                  );
                },
                onUngroup: (tag) {
                  note('ungroup $tag');
                  setState(() => tagOf.removeWhere((_, t) => t == tag));
                },
                onCloseAll: (tag, ids) async =>
                    note('closeAll $tag ${ids.join(',')}'),
                onRenameTab: (id, title) {
                  note('title $id ${title ?? '-'}');
                  setState(() {
                    if (title == null || title.trim().isEmpty) {
                      titles.remove(id);
                    } else {
                      titles[id] = title.trim();
                    }
                  });
                },
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

List<String> _lefts(WidgetTester tester, List<String> labels) {
  final at = {for (final l in labels) l: tester.getTopLeft(find.text(l)).dx};
  return [...labels]..sort((a, b) => at[a]!.compareTo(at[b]!));
}

Future<void> _drag(WidgetTester tester, Finder from, Finder to) async {
  final start = tester.getCenter(from);
  final end = tester.getCenter(to) + const Offset(20, 0);
  final gesture = await tester.startGesture(
    start,
    kind: PointerDeviceKind.mouse,
  );
  await gesture.moveTo(start + Offset((end.dx - start.dx) / 2, 0));
  await gesture.moveTo(end);
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}

Future<void> _menu(WidgetTester tester, String label, String item) async {
  await tester.longPress(find.text(label).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(item));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('laying out the tags', () {
    String? tagOf(Object slot) => switch (slot) {
      'b' || 'c' || 'e' => 't1',
      'x' => 't2',
      _ => null,
    };

    test('a tag gathers its tabs behind its label, where its first was', () {
      expect(clusterByTag(['a', 'b', 'd', 'c', 'e'], tagOf), [
        'a',
        const TagLabel('t1'),
        'b',
        'c',
        'e',
        'd',
      ]);
      expect(clusterByTag(['a', 'd'], tagOf), ['a', 'd']);
    });

    test('a group takes the place of its tabs', () {
      final group = TabGroup(['b', 'z']);
      String? of(Object s) => s == group ? 't1' : null;
      expect(clusterByTag(['a', group], of), [
        'a',
        const TagLabel('t1'),
        group,
      ]);
    });

    test('a folded tag shows its label and the tab in front, no more', () {
      final full = clusterByTag(['a', 'b', 'c', 'd'], tagOf);
      List<Object> shown(Object? front) => visibleSlots(
        full,
        collapsed: (tag) => tag == 't1',
        tagOfSlot: tagOf,
        shown: front,
      );
      expect(shown('a'), ['a', const TagLabel('t1'), 'd']);
      expect(shown('c'), ['a', const TagLabel('t1'), 'c', 'd']);
    });

    List<Object> run(List<Object> slots) => clusterByTag(slots, tagOf);

    test('dropped between two tabs of a tag, a tab is in the tag', () {
      final full = run(['a', 'b', 'c', 'd']);
      // a goes before c, which is between b and c.
      final drop = moveWithTags(
        full,
        full.indexOf('a'),
        full.indexOf('c'),
        tagOf,
      );
      expect(drop.tag, 't1');
      expect(drop.changed, isTrue);
      expect(drop.full, [const TagLabel('t1'), 'b', 'a', 'c', 'd']);
    });

    test(
      'dropped straight after the label it joins; before it, it does not',
      () {
        final full = run(['a', 'b', 'c', 'd']);
        final after = moveWithTags(
          full,
          full.indexOf('d'),
          full.indexOf('b'),
          tagOf,
        );
        expect(after.tag, 't1');
        final before = moveWithTags(
          full,
          full.indexOf('d'),
          full.indexOf(const TagLabel('t1')),
          tagOf,
        );
        expect(before.tag, isNull);
        expect(before.changed, isFalse);
      },
    );

    test('a tab dragged out past the end of its tag leaves it', () {
      final full = run(['a', 'b', 'c', 'd']);
      final drop = moveWithTags(full, full.indexOf('b'), null, tagOf);
      expect(drop.tag, isNull);
      expect(drop.changed, isTrue);
      expect(drop.full.last, 'b');
    });

    test('a tab moved inside its own tag stays in it, even to the end', () {
      final full = run(['b', 'c', 'e', 'd']);
      final drop = moveWithTags(
        full,
        full.indexOf('b'),
        full.indexOf('d'),
        tagOf,
      );
      expect(drop.tag, 't1');
      expect(drop.changed, isFalse);
      expect(drop.full, [const TagLabel('t1'), 'c', 'e', 'b', 'd']);
    });

    test('a label takes its tabs along; dropped in its own run it does '
        'nothing', () {
      final full = run(['a', 'b', 'c', 'd']);
      final drop = moveWithTags(
        full,
        full.indexOf(const TagLabel('t1')),
        null,
        tagOf,
      );
      expect(drop.full, ['a', 'd', const TagLabel('t1'), 'b', 'c']);
      final same = moveWithTags(
        full,
        full.indexOf(const TagLabel('t1')),
        full.indexOf('c'),
        tagOf,
      );
      expect(same.full, full);
    });
  });

  group('the session manager keeps tags and titles', () {
    test('a tag is made with its tabs, and goes when its last tab leaves', () {
      final m = SessionManager();
      final tag = m.newTag(['t:a', 't:b'], ' work ', 'red');
      expect(tag.name, 'work');
      expect(tag.color, 'red');
      expect(m.tabTags, {'t:a': tag.id, 't:b': tag.id});
      m.setTag(['t:a'], null);
      expect(m.tags, hasLength(1));
      m.setTag(['t:b'], null);
      expect(m.tags, isEmpty);
      expect(m.tabTags, isEmpty);
    });

    test('a tab goes into another tag, an unknown tag is no tag, a bad '
        'colour is blue', () {
      final m = SessionManager();
      final one = m.newTag(['t:a'], 'one', 'nonsense');
      expect(one.color, 'blue');
      final two = m.newTag(['t:b'], 'two', 'green');
      m.setTag(['t:a'], two.id);
      expect(m.tabTags['t:a'], two.id);
      expect(m.tags.map((t) => t.name), ['two'], reason: 'one is empty');
      m.setTag(['t:a'], 'nope');
      expect(m.tabTags['t:a'], two.id);
    });

    test('rename, colour, fold and ungroup', () {
      final m = SessionManager();
      final tag = m.newTag(['t:a', 't:b'], 'one', 'blue');
      m.renameTag(tag.id, ' two ');
      expect(m.tags.single.name, 'two');
      m.renameTag(tag.id, '   ');
      expect(m.tags.single.name, 'two', reason: 'blank is not a name');
      m.colorTag(tag.id, 'magenta');
      m.colorTag(tag.id, 'plaid');
      expect(m.tags.single.color, 'magenta');
      m.toggleTag(tag.id);
      expect(m.tags.single.collapsed, isTrue);
      m.toggleTag(tag.id);
      expect(m.tags.single.collapsed, isFalse);
      m.ungroupTag(tag.id);
      expect(m.tags, isEmpty);
      expect(m.tabTags, isEmpty);
    });

    test('a title is kept, and blank gives the own name back', () {
      final m = SessionManager();
      m.setTabTitle('t:a', ' mine ');
      expect(m.tabTitles, {'t:a': 'mine'});
      m.setTabTitle('t:a', '');
      expect(m.tabTitles, isEmpty);
      m.setTabTitle('t:a', 'x');
      m.setTabTitle('t:a', null);
      expect(m.tabTitles, isEmpty);
    });

    test('tags, folds, colours and titles are saved with the tabs and come '
        'back', () async {
      final m = SessionManager();
      await m.restoreTabs(hosts: [_host('a'), _host('b')], databases: []);
      final a = m.open(_host('a'), transport: (_, _) => _Shell());
      final b = m.open(_host('b'), transport: (_, _) => _Shell());
      final tag = m.newTag([_key(a), _key(b)], 'work', 'cyan');
      m.toggleTag(tag.id);
      m.setTabTitle(_key(a), 'build box');
      await pumpEventQueue();
      final raw = (await SharedPreferences.getInstance()).getString(
        'sshbox.tabs.v1',
      )!;
      final saved = jsonDecode(raw) as Map<String, dynamic>;
      expect(saved['tags'], [
        {'id': tag.id, 'name': 'work', 'color': 'cyan', 'collapsed': true},
      ]);
      expect(saved['tagOf'], {_key(a): tag.id, _key(b): tag.id});
      expect(saved['titles'], {_key(a): 'build box'});

      final next = SessionManager();
      await next.restoreTabs(hosts: [_host('a'), _host('b')], databases: []);
      expect(next.tags.single.name, 'work');
      expect(next.tags.single.color, 'cyan');
      expect(next.tags.single.collapsed, isTrue);
      expect(next.tabTags, {_key(a): tag.id, _key(b): tag.id});
      expect(next.tabTitles, {_key(a): 'build box'});
      await m.retire();
      await next.retire();
    });

    test('a window with none saves none, and a corrupt entry costs only '
        'itself', () async {
      final m = SessionManager();
      await m.restoreTabs(hosts: [], databases: []);
      m.setTabTitle('t:a', 'x');
      m.setTabTitle('t:a', null);
      await pumpEventQueue();
      final raw = (await SharedPreferences.getInstance()).getString(
        'sshbox.tabs.v1',
      )!;
      expect(raw, isNot(contains('tags')));
      expect(raw, isNot(contains('titles')));

      SharedPreferences.setMockInitialValues({
        'sshbox.tabs.v1': jsonEncode({
          'tags': [
            {'id': 'g1', 'name': 'ok', 'color': 'weird'},
            'junk',
            {'id': 3},
          ],
          'tagOf': {'t:a': 'g1', 't:b': 'gone', 't:c': 5},
          'titles': {'t:a': 'mine', 't:b': '', 't:c': 7},
        }),
      });
      final next = SessionManager();
      await next.restoreTabs(hosts: [], databases: []);
      expect(next.tags.single.color, 'blue');
      expect(next.tabTags, {'t:a': 'g1'});
      expect(next.tabTitles, {'t:a': 'mine'});
    });

    test('forgetting tabs drops their tag and title, and adopting brings '
        'them in, a tag under a new id when the name is taken', () {
      final m = SessionManager();
      final tag = m.newTag(['t:a', 't:b'], 'one', 'red');
      m.setTabTitle('t:a', 'mine');
      m.forgetTabs(['t:a']);
      expect(m.tabTitles, isEmpty);
      expect(m.tabTags, {'t:b': tag.id});
      m.forgetTabs(['t:b']);
      expect(m.tags, isEmpty);

      final to = SessionManager();
      final mine = to.newTag(['t:z'], 'mine', 'blue');
      to.adoptTabState(
        titles: {'t:a': 'moved'},
        tags: [
          TabTag(id: mine.id, name: 'came', color: 'red', collapsed: true),
        ],
        tagged: {'t:a': mine.id},
      );
      expect(to.tabTitles, {'t:a': 'moved'});
      expect(to.tags.map((t) => t.name), ['mine', 'came']);
      expect(to.tabTags['t:z'], mine.id);
      final came = to.tags.last;
      expect(came.id, isNot(mine.id));
      expect(to.tabTags['t:a'], came.id);
      expect(came.collapsed, isTrue);
    });
  });

  group('the strip draws tags', () {
    testWidgets("a tag's label leads its tabs, which sit together", (
      tester,
    ) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      final d = await tester.runAsync(() => _open(m, 'dd'));
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!), _tab(d!)],
          tags: [TabTag(id: 'g', name: 'Work', color: 'red')],
          tagOf: {_id(a): 'g', _id(c): 'g'},
          log: [],
        ),
      );
      expect(_lefts(tester, ['aa', 'bb', 'cc', 'dd', 'Work']), [
        'Work',
        'aa',
        'cc',
        'bb',
        'dd',
      ]);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('the same down the side', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!)],
          tags: [TabTag(id: 'g', name: 'Work', color: 'green')],
          tagOf: {_id(b): 'g', _id(c): 'g'},
          side: TabPosition.left,
          log: [],
        ),
      );
      double top(String l) => tester.getTopLeft(find.text(l)).dy;
      expect(top('aa') < top('Work'), isTrue);
      expect(top('Work') < top('bb'), isTrue);
      expect(top('bb') < top('cc'), isTrue);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('tapping the label folds the tag and unfolds it, the tab in '
        'front staying', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!)],
          tags: [TabTag(id: 'g', name: 'Work')],
          tagOf: {_id(a): 'g', _id(b): 'g'},
          log: log,
        ),
      );
      await tester.tap(find.text('Work'));
      await tester.pumpAndSettle();
      expect(log, ['toggle g']);
      // aa is the tab in front, so it stays; bb is folded away.
      expect(find.text('aa'), findsOneWidget);
      expect(find.text('bb'), findsNothing);
      expect(find.text('cc'), findsOneWidget);
      await tester.tap(find.text('Work'));
      await tester.pumpAndSettle();
      expect(find.text('bb'), findsOneWidget);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('a folded tag is not forgotten when another tab is dragged', (
      tester,
    ) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      final d = await tester.runAsync(() => _open(m, 'dd'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!), _tab(d!)],
          tags: [TabTag(id: 'g', name: 'Work', collapsed: true)],
          tagOf: {_id(b): 'g', _id(c): 'g'},
          log: log,
        ),
      );
      expect(find.text('bb'), findsNothing);
      await _drag(tester, find.text('aa'), find.text('dd'));
      // The folded tabs are still in the order that was saved.
      final order = log.last.substring('order '.length).split(',');
      expect(order, unorderedEquals([_id(a), _id(b), _id(c), _id(d)]));
      expect(order.indexOf(_id(b)) + 1, order.indexOf(_id(c)));
      await tester.runAsync(m.closeAll);
    });

    testWidgets('a tab dragged between two tabs of a tag joins it; dragged '
        'out it leaves', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      final d = await tester.runAsync(() => _open(m, 'dd'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!), _tab(d!)],
          tags: [TabTag(id: 'g', name: 'Work')],
          tagOf: {_id(b): 'g', _id(c): 'g'},
          log: log,
        ),
      );
      // aa onto cc's left half: between bb and cc.
      final start = tester.getCenter(find.text('aa'));
      final end = tester.getTopLeft(find.text('cc')) + const Offset(-2, 10);
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(start + const Offset(30, 0));
      await gesture.moveTo(end);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(log.first, 'set g ${_id(a)}');
      expect(_lefts(tester, ['aa', 'bb', 'cc', 'dd', 'Work']), [
        'Work',
        'bb',
        'aa',
        'cc',
        'dd',
      ]);

      // dd is outside the tag; bb dragged to the end leaves it.
      log.clear();
      await _drag(tester, find.text('bb'), find.text('dd'));
      expect(log.first, 'set - ${_id(b)}');
      await tester.runAsync(m.closeAll);
    });

    testWidgets('dragging the label moves the whole tag', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      final d = await tester.runAsync(() => _open(m, 'dd'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!), _tab(d!)],
          tags: [TabTag(id: 'g', name: 'Work')],
          tagOf: {_id(b): 'g', _id(c): 'g'},
          log: log,
        ),
      );
      await _drag(tester, find.text('Work'), find.text('dd'));
      expect(log, ['order ${_id(a)},${_id(d)},${_id(b)},${_id(c)}']);
      expect(_lefts(tester, ['aa', 'bb', 'cc', 'dd', 'Work']), [
        'aa',
        'dd',
        'Work',
        'bb',
        'cc',
      ]);
      await tester.runAsync(m.closeAll);
    });
  });

  group('the menus', () {
    testWidgets('Add to tag… offers a new tag with a name and a colour', (
      tester,
    ) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final log = <String>[];
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: log));
      await tester.longPress(find.text('aa'));
      await tester.pumpAndSettle();
      expect(find.text('Remove from tag'), findsNothing);
      await tester.tap(find.text('Add to tag…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New tag…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'build');
      await tester.tap(find.bySemanticsLabel('Colour red'));
      await tester.pump();
      await tester.tap(find.text('CREATE'));
      await tester.pumpAndSettle();
      expect(log, ['new build red ${_id(a)}']);
      expect(find.text('build'), findsOneWidget, reason: 'the label');
      await tester.runAsync(m.closeAll);
    });

    testWidgets('a double-click on a chip asks for Rename tab…; a single '
        'click, or two far apart, does not', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final log = <String>[];
      await tester.pumpWidget(_Harness(tabs: [_tab(a!), _tab(b!)], log: log));
      await tester.tap(find.text('aa'));
      await tester.pumpAndSettle();
      expect(find.text('RENAME'), findsNothing);
      // Two clicks a long while apart are two single clicks.
      await tester.tap(find.text('aa'));
      await tester.pumpAndSettle();
      expect(find.text('RENAME'), findsNothing);
      // Two clicks on different chips are not a double-click.
      await tester.tap(find.text('aa'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.text('bb'));
      await tester.pumpAndSettle();
      expect(find.text('RENAME'), findsNothing);

      await tester.tap(find.text('aa'));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.text('aa'));
      await tester.pumpAndSettle();
      expect(find.text('RENAME'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'dbl');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(find.text('dbl'), findsOneWidget);
      await tester.runAsync(m.closeAll);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('on a phone a double tap does nothing special', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: []));
      await tester.tap(find.text('aa'));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.text('aa'));
      await tester.pumpAndSettle();
      expect(find.text('RENAME'), findsNothing);
      await tester.runAsync(m.closeAll);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('an empty name makes no tag', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final log = <String>[];
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: log));
      await _menu(tester, 'aa', 'Add to tag…');
      await tester.tap(find.text('New tag…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('CREATE'));
      await tester.pumpAndSettle();
      expect(log, isEmpty);
      expect(find.text('CREATE'), findsOneWidget, reason: 'still asking');
      await tester.runAsync(m.closeAll);
    });

    testWidgets('Add to tag… lists the tags but the one it is in, and '
        'Remove from tag takes it out', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!)],
          tags: [
            TabTag(id: 'g', name: 'Work'),
            TabTag(id: 'h', name: 'Home'),
          ],
          tagOf: {_id(a): 'g', _id(b): 'h'},
          log: log,
        ),
      );
      await _menu(tester, 'aa', 'Add to tag…');
      // Its own tag is not offered; Work is only the label on the strip.
      expect(find.text('Home'), findsNWidgets(2));
      expect(find.text('Work'), findsOneWidget);
      await tester.tap(find.text('Home').last);
      await tester.pumpAndSettle();
      expect(log, ['set h ${_id(a)}']);

      log.clear();
      await _menu(tester, 'bb', 'Remove from tag');
      expect(log, ['set - ${_id(b)}']);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('a tab in a group takes its group into the tag', (
      tester,
    ) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final groups = TabGroups()..join(_id(b!), _id(a!));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a), _tab(b)],
          tags: [TabTag(id: 'g', name: 'Work')],
          groups: groups,
          log: log,
        ),
      );
      await _menu(tester, 'aa', 'Add to tag…');
      await tester.tap(find.text('Work').last);
      await tester.pumpAndSettle();
      expect(log, ['set g ${_id(a)},${_id(b)}']);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('Rename tab… gives the tab a title everywhere its name shows, '
        'and empty gives the name back', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final log = <String>[];
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: log));
      await _menu(tester, 'aa', 'Rename tab…');
      await tester.enterText(find.byType(TextField), '  prod db ');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(log, ['title ${_id(a)}   prod db ']);
      expect(find.text('prod db'), findsOneWidget);
      expect(find.text('aa'), findsNothing);

      await _menu(tester, 'prod db', 'Rename tab…');
      await tester.enterText(find.byType(TextField), '');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(find.text('aa'), findsOneWidget);
      expect(find.text('prod db'), findsNothing);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('cancelling a rename changes nothing', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final log = <String>[];
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: log));
      await _menu(tester, 'aa', 'Rename tab…');
      await tester.enterText(find.byType(TextField), 'zzz');
      await tester.tap(find.text('CANCEL'));
      await tester.pumpAndSettle();
      expect(log, isEmpty);
      expect(find.text('aa'), findsOneWidget);
      await tester.runAsync(m.closeAll);
    });

    testWidgets("a tag label's menu renames, colours, ungroups and closes "
        'its tabs', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!), _tab(b!), _tab(c!)],
          tags: [TabTag(id: 'g', name: 'Work')],
          tagOf: {_id(a): 'g', _id(c): 'g'},
          log: log,
        ),
      );
      await _menu(tester, 'Work', 'Rename tag…');
      await tester.enterText(find.byType(TextField), 'Ops');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(log, ['rename g Ops']);
      expect(find.text('Ops'), findsOneWidget);

      log.clear();
      await _menu(tester, 'Ops', 'Colour…');
      await tester.tap(find.bySemanticsLabel('Colour magenta'));
      await tester.pump();
      await tester.tap(find.text('COLOUR'));
      await tester.pumpAndSettle();
      expect(log, ['colour g magenta']);

      log.clear();
      await _menu(tester, 'Ops', 'Close all tabs in tag');
      expect(log, ['closeAll g ${_id(a)},${_id(c)}']);

      log.clear();
      await _menu(tester, 'Ops', 'Ungroup');
      expect(log, ['ungroup g']);
      expect(find.text('Ops'), findsNothing);
      expect(find.text('bb'), findsOneWidget);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('the menu is a right-click away on a desktop', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: []));
      await tester.tapAt(
        tester.getCenter(find.text('aa')),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(find.text('Add to tag…'), findsOneWidget);
      expect(find.text('Rename tab…'), findsOneWidget);
      await tester.runAsync(m.closeAll);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('every kind of tab', () {
    testWidgets('a database, the Transfers tab and a file tab take a title '
        'and a tag as a shell does', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      m.openDb(
        const DbConnection(
          id: 'db1',
          kind: DbKind.redis,
          hostId: 'aa',
          port: 6379,
        ),
        'Redis on aa',
      );
      final db = m.dbTabs.single;
      final file = (
        session: a!,
        kind: TabKind.file,
        path: '/etc/hosts',
        web: null,
      );
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [file],
          databases: [db],
          showTransfers: true,
          titles: {
            'database:${db.id}': 'cache',
            'transfers': 'Files',
            'file:${a.id}:/etc/hosts': 'hosts file',
          },
          log: log,
        ),
      );
      expect(find.text('cache'), findsOneWidget);
      expect(find.text('Files'), findsOneWidget);
      expect(find.text('hosts file'), findsOneWidget);
      expect(find.text('Redis on aa'), findsNothing);
      expect(find.text('Transfers'), findsNothing);

      await _menu(tester, 'cache', 'Rename tab…');
      await tester.enterText(find.byType(TextField), '');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('Redis on aa'), findsOneWidget);

      await _menu(tester, 'Files', 'Add to tag…');
      await tester.tap(find.text('New tag…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'misc');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(log.last, 'new misc blue transfers');
      await tester.runAsync(m.closeAll);
    });

    testWidgets('cancelling the tag questions asks nothing of the tags', (
      tester,
    ) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final log = <String>[];
      await tester.pumpWidget(_Harness(tabs: [_tab(a!)], log: log));
      await _menu(tester, 'aa', 'Add to tag…');
      await tester.tap(find.text('CANCEL'));
      await tester.pumpAndSettle();
      await _menu(tester, 'aa', 'Add to tag…');
      await tester.tap(find.text('New tag…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('CANCEL'));
      await tester.pumpAndSettle();
      expect(log, isEmpty);
      await tester.runAsync(m.closeAll);
    });

    testWidgets("a narrow list draws a tag's label as a mark alone, still "
        'folding and named for a screen reader', (tester) async {
      final handle = tester.ensureSemantics();
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final log = <String>[];
      await tester.pumpWidget(
        _Harness(
          tabs: [_tab(a!)],
          tags: [TabTag(id: 'g', name: 'Work')],
          tagOf: {_id(a): 'g'},
          side: TabPosition.left,
          sideWidth: 80,
          log: log,
        ),
      );
      expect(find.text('Work'), findsNothing);
      await tester.tap(find.bySemanticsLabel('Tag Work, open'));
      await tester.pump();
      expect(log, ['toggle g']);
      tester.semantics.performAction(
        find.semantics.byLabel('Tag Work, folded'),
        SemanticsAction.longPress,
      );
      await tester.pumpAndSettle();
      expect(find.text('Rename tag…'), findsOneWidget);
      handle.dispose();
      await tester.runAsync(m.closeAll);
    });

    testWidgets("a terminal pane's menu offers the same three", (tester) async {
      late List<TuiMenuEntry<VoidCallback>> entries;
      final calls = <String>[];
      await tester.pumpWidget(
        Builder(
          builder: (context) {
            entries = paneMenuEntries(
              context,
              Offset.zero,
              PaneMenu(
                selected: null,
                link: null,
                tab: TabActions(
                  close: () {},
                  addToTag: () => calls.add('add'),
                  renameTab: () => calls.add('rename'),
                ),
                copy: null,
                paste: () {},
                copyLink: null,
                openUrl: (_) {},
                open: (LinkCandidate _) {},
                download: (_) {},
                selectAll: () {},
                clearBuffer: () {},
                reset: () {},
              ),
            );
            return const SizedBox();
          },
        ),
      );
      final items = {
        for (final e in entries)
          if (e is TuiMenuItem<VoidCallback>) e.label: e,
      };
      items['Add to tag…']!.value();
      items['Rename tab…']!.value();
      expect(calls, ['add', 'rename']);
      expect(items['Remove from tag']!.enabled, isFalse, reason: 'in no tag');
    });
  });

  group('the shell keeps them in the session manager', () {
    Widget shell(SessionManager m, {WindowSet? set, AppWindow? window}) =>
        MaterialApp(
          home: TabsShell(
            repository: HostRepository(_NoSecrets()),
            secrets: _NoSecrets(),
            sessions: m,
            groups: window?.groups,
            onOpenHost: (_) async {},
            moveTargets: set == null
                ? null
                : () => [
                    for (final other in set.windows)
                      if (!identical(other, window))
                        (window: other, name: activeTabName(other.sessions)),
                  ],
            onMove: set == null
                ? null
                : (move, to) async {
                    await set.moveTabs(window!, move, to: to?.window);
                  },
          ),
        );

    testWidgets('a tab is tagged and renamed through the real shell, and the '
        "window's name follows", (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      m.select(a!.id);
      await tester.pumpWidget(shell(m));
      await tester.pumpAndSettle();
      await _menu(tester, 'aa', 'Add to tag…');
      await tester.tap(find.text('New tag…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Work');
      await tester.tap(find.text('CREATE'));
      await tester.pumpAndSettle();
      expect(m.tabTags, {_key(a): m.tags.single.id});
      expect(find.text('Work'), findsOneWidget);

      await _menu(tester, 'aa', 'Rename tab…');
      await tester.enterText(find.byType(TextField), 'prod');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(m.tabTitles, {_key(a): 'prod'});
      expect(activeTabName(m), 'prod');
      m.select(b!.id);
      expect(activeTabName(m), 'bb');
      await tester.runAsync(m.closeAll);
    });

    testWidgets("Close all tabs in tag closes the tag's tabs and no other, "
        'and forgets the tag', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      m.select(c!.id);
      m.newTag([_key(a!), _key(b!)], 'Work', 'blue');
      await tester.pumpWidget(shell(m));
      await tester.pumpAndSettle();
      await _menu(tester, 'Work', 'Close all tabs in tag');
      await tester.pumpAndSettle();
      expect(m.sessions, [c]);
      expect(m.tags, isEmpty);
      expect(m.tabTags, isEmpty);
      await tester.runAsync(m.closeAll);
    });

    testWidgets('Add to tag… joins an existing tag and Remove from tag '
        'leaves it, through the real shell', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      m.select(a!.id);
      final tag = m.newTag([_key(b!)], 'Work', 'blue');
      await tester.pumpWidget(shell(m));
      await tester.pumpAndSettle();
      await _menu(tester, 'aa', 'Add to tag…');
      await tester.tap(find.text('Work').last);
      await tester.pumpAndSettle();
      expect(m.tabTags, {_key(a): tag.id, _key(b): tag.id});
      await _menu(tester, 'aa', 'Remove from tag');
      expect(m.tabTags, {_key(b): tag.id});
      await tester.runAsync(m.closeAll);
    });

    testWidgets('Close all tabs in tag asks once where Settings asks '
        'before closing, and Keep them keeps every tab', (tester) async {
      askBeforeClosing.value = true;
      addTearDown(() => askBeforeClosing.value = false);
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final b = await tester.runAsync(() => _open(m, 'bb'));
      final c = await tester.runAsync(() => _open(m, 'cc'));
      m.select(c!.id);
      m.newTag([_key(a!), _key(b!)], 'Work', 'blue');
      await tester.pumpWidget(shell(m));
      await tester.pumpAndSettle();
      await _menu(tester, 'Work', 'Close all tabs in tag');
      expect(find.text('Close 2 tabs?'), findsOneWidget);
      await tester.tap(find.text('KEEP THEM'));
      await tester.pumpAndSettle();
      expect(m.sessions, hasLength(3));
      expect(m.tags, hasLength(1));
      await _menu(tester, 'Work', 'Close all tabs in tag');
      await tester.tap(find.text('CLOSE TABS').last);
      await tester.pumpAndSettle();
      expect(m.sessions, [c]);
      expect(m.tags, isEmpty);
      await tester.runAsync(m.closeAll);
    });

    testWidgets("a right-click inside a terminal opens a pane menu with the "
        'tag entries, and Rename tab… names the tab', (tester) async {
      final m = SessionManager();
      final a = await tester.runAsync(() => _open(m, 'aa'));
      final tag = m.newTag([_key(a!)], 'Work', 'blue');
      await tester.pumpWidget(shell(m));
      await tester.pumpAndSettle();
      Future<void> rightClick() async {
        await tester.tapAt(
          tester.getCenter(find.byType(TerminalView)),
          buttons: kSecondaryButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
      }

      await rightClick();
      expect(find.text('Add to tag…'), findsOneWidget);
      await tester.tap(find.text('Remove from tag'));
      await tester.pumpAndSettle();
      expect(m.tabTags, isEmpty);
      expect(m.tags.any((t) => t.id == tag.id), isFalse);

      await rightClick();
      await tester.tap(find.text('Rename tab…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'from pane');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(m.tabTitles, {_key(a): 'from pane'});

      await rightClick();
      await tester.tap(find.text('Add to tag…'));
      await tester.pumpAndSettle();
      expect(find.text('New tag…'), findsOneWidget);
      await tester.tap(find.text('CANCEL'));
      await tester.pumpAndSettle();
      await tester.runAsync(m.closeAll);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('the Transfers tab is renamed and named in the window list, '
        'and a database too', (tester) async {
      final m = SessionManager();
      await tester.runAsync(() => _open(m, 'aa'));
      m.showTransfers(select: true);
      await tester.pumpWidget(shell(m));
      await tester.pumpAndSettle();
      expect(activeTabName(m), 'Transfers');
      await _menu(tester, 'Transfers', 'Rename tab…');
      await tester.enterText(find.byType(TextField), 'Downloads');
      await tester.tap(find.text('RENAME'));
      await tester.pumpAndSettle();
      expect(m.tabTitles, {'transfers': 'Downloads'});
      expect(activeTabName(m), 'Downloads');
      expect(find.text('Downloads'), findsWidgets);

      m.openDb(
        const DbConnection(
          id: 'db1',
          kind: DbKind.redis,
          hostId: 'aa',
          port: 6379,
        ),
        'Redis on aa',
      );
      expect(activeTabName(m), 'Redis on aa');
      m.setTabTitle('db:db1', 'cache');
      expect(activeTabName(m), 'cache');
      await tester.runAsync(m.closeAll);
    });

    testWidgets('a moved tab keeps its title; its tag goes along only when '
        'the whole tag does', (tester) async {
      late WindowSet set;
      late AppWindow first;
      late LiveSession a, b, c;
      await tester.runAsync(() async {
        set = WindowSet(
          backend: _Runner(),
          first: _make(SessionManager.defaultSavedKey, null),
          make: _make,
          restore: (window) =>
              window.sessions.restoreTabs(hosts: [], databases: []),
        );
        await set.start();
        first = set.windows.single;
        a = await _open(first.sessions, 'aa');
        b = await _open(first.sessions, 'bb');
        c = await _open(first.sessions, 'cc');
      });
      final m = first.sessions;
      m.newTag([_key(a), _key(b)], 'Pair', 'red');
      final solo = m.newTag([_key(c)], 'Solo', 'green');
      m.setTabTitle(_key(a), 'alpha');
      m.setTabTitle(_key(c), 'gamma');
      m.select(a.id);
      await tester.pumpWidget(shell(m, set: set, window: first));
      await tester.pumpAndSettle();

      // aa moves alone: its title goes, Pair stays with bb, aa leaves it.
      await _menu(tester, 'alpha', 'Move to new window');
      await tester.pumpAndSettle();
      final second = set.windows.last;
      expect(identical(second, first), isFalse);
      expect(second.sessions.tabTitles, {_key(a): 'alpha'});
      expect(second.sessions.tabTags, isEmpty);
      expect(second.sessions.tags, isEmpty);
      expect(m.tabTitles, {_key(c): 'gamma'});
      expect(m.tabTags[_key(b)], isNotNull);
      expect(m.tabTags.containsKey(_key(a)), isFalse);
      expect(m.tags.map((t) => t.name), unorderedEquals(['Pair', 'Solo']));

      // cc is the whole of Solo: the tag goes with it.
      m.select(c.id);
      await tester.pumpAndSettle();
      await _menu(tester, 'gamma', 'Move to window…');
      await tester.tap(find.text(activeTabName(second.sessions)));
      await tester.pumpAndSettle();
      expect(second.sessions.tags.map((t) => t.name), ['Solo']);
      expect(second.sessions.tabTags[_key(c)], second.sessions.tags.single.id);
      expect(second.sessions.tabTitles[_key(c)], 'gamma');
      expect(m.tags.map((t) => t.name), ['Pair']);
      expect(m.tags.any((t) => t.id == solo.id && t.name == 'Solo'), isFalse);
      await tester.runAsync(() async {
        for (final w in set.windows) {
          await w.sessions.closeAll();
        }
      });
    });
  });
}
