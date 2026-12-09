import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/pane_chrome.dart';
import 'package:sshbox/src/ui/tab_groups.dart';
import 'package:sshbox/src/ui/tab_order.dart';
import 'package:sshbox/src/ui/tab_tags.dart';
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

String _id(LiveSession s) => 'terminal:${s.id}:';

TabRef _tab(LiveSession s) =>
    (session: s, kind: TabKind.terminal, path: null, web: null);

class _Harness extends StatefulWidget {
  const _Harness({
    required this.tabs,
    required this.tags,
    required this.tagOf,
    required this.groups,
    this.side,
  });

  final List<TabRef> tabs;
  final List<TabTag> tags;
  final Map<String, String> tagOf;
  final TabGroups groups;
  final TabPosition? side;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      body: Flex(
        direction: widget.side == null ? Axis.vertical : Axis.horizontal,
        children: [
          SizedBox(
            width: widget.side == null ? null : 260,
            child: TabStrip(
              tabs: widget.tabs,
              activeIndex: 1,
              groups: widget.groups,
              side: widget.side,
              onSelect: (_, {kind = TabKind.terminal, path, web}) {},
              onClose: (_) {},
              onReconnect: (_) {},
              onDuplicate: (_) {},
              onReorder: (_) {},
              tagging: TabTagging(
                tags: widget.tags,
                tagOf: widget.tagOf,
                titles: const {},
                onNewTag: (_, _, _) {},
                onSetTag: (_, _) {},
                onToggle: (tag) => setState(() {
                  final t = widget.tags.firstWhere((t) => t.id == tag);
                  t.collapsed = !t.collapsed;
                }),
                onRenameTag: (_, _) {},
                onColorTag: (_, _) {},
                onUngroup: (_) {},
                onCloseAll: (_, _) async {},
                onRenameTab: (_, _) {},
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

void main() {
  setUp(() => PaneChrome.debugAlwaysExpanded = false);

  for (final side in [null, TabPosition.left]) {
    testWidgets(
      'a split inside a tag is one chip under the tag line '
      '(${side == null ? 'top' : 'side'})',
      (tester) async {
        final m = SessionManager();
        addTearDown(() => tester.runAsync(m.closeAll));
        final live = <LiveSession>[];
        for (final id in ['xx', 'aa', 'bb', 'cc']) {
          final s = m.open(_host(id), transport: (_, _) => _Shell());
          await tester.runAsync(() => s.connect(secrets: _NoSecrets()));
          live.add(s);
        }
        final groups = TabGroups()
          ..join(_id(live[2]), _id(live[1]))
          ..join(_id(live[3]), _id(live[1]));
        addTearDown(groups.dispose);
        final tag = TabTag(id: 'g', name: 'Work');
        await tester.pumpWidget(
          _Harness(
            tabs: [for (final s in live) _tab(s)],
            tags: [tag],
            tagOf: {for (final s in live.skip(1)) _id(s): 'g'},
            groups: groups,
            side: side,
          ),
        );
        await tester.pumpAndSettle();

        // One tag line, one split chip, no chip a member.
        expect(find.text('Work'), findsOneWidget);
        expect(find.byTooltip('Tab group'), findsOneWidget);
        for (final n in ['aa', 'bb', 'cc']) {
          expect(find.text(n), findsOneWidget);
          expect(find.byTooltip('Close $n'), findsNothing);
        }
        expect(
          {
            for (final n in ['aa', 'bb', 'cc'])
              tester.getCenter(find.text(n)).dy.round(),
          },
          hasLength(1),
          reason: 'the split is one row',
        );
        // The tag line leads the split.
        final work = tester.getTopLeft(find.text('Work'));
        final aa = tester.getTopLeft(find.text('aa'));
        expect(side == null ? work.dx < aa.dx : work.dy < aa.dy, isTrue);

        // Folding the tag hides the split, and opening brings it back.
        await tester.tap(find.text('Work'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Tab group'), findsNothing);
        for (final n in ['aa', 'bb', 'cc']) {
          expect(find.text(n), findsNothing);
        }
        expect(find.text('xx'), findsOneWidget);
        await tester.tap(find.text('Work'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Tab group'), findsOneWidget);
        expect(find.text('bb'), findsOneWidget);

        if (side != null) {
          // The split's row sits above the "+ New tab" row.
          expect(
            tester.getTopLeft(find.text('aa')).dy <
                tester.getTopLeft(find.text('New tab')).dy,
            isTrue,
          );
        }
      },
    );
  }
}
