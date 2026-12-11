import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/agent/agent_cli.dart';
import 'package:sshbox/src/agent/agent_layout.dart';
import 'package:sshbox/src/agent/agent_search.dart';
import 'package:sshbox/src/agent/agent_workspaces.dart';
import 'package:sshbox/src/agent/workspace.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/ui/agent/agent_dialogs.dart';
import 'package:sshbox/src/ui/agent/agent_shell.dart';
import 'package:sshbox/src/ui/agent/agent_tab_view.dart';
import 'package:sshbox/src/ui/tui.dart';

import 'fake_agent_host.dart';

const _host = HostProfile(
  id: 'box',
  label: 'dev box',
  host: 'box.example',
  username: 'me',
  agentMode: true,
);

Map<String, dynamic> _ws() => {
  'v': 2,
  'id': 'blur',
  'name': 'blurface',
  'projects': [
    {
      'id': 'svc-auth',
      'name': 'svc-auth',
      'path': '/srv/svc-auth',
      'tabs': [
        {'id': 'svc-auth-backend', 'name': 'backend', 'session': 'sa'},
      ],
    },
    {
      'id': 'media',
      'name': 'media',
      'path': '/home/me/dev/media',
      'tabs': [
        {'id': 'media-ui', 'name': 'ui', 'session': 'sb'},
        {'id': 'media-tests', 'name': 'tests', 'session': 'sc'},
        {'id': 'media-old', 'name': 'old', 'session': 'sd'},
      ],
    },
  ],
  'updated': 'u0',
  'by': 'x',
};

class _Harness {
  final host = FakeAgentHost();
  late final AgentWorkspaces ws;
  late final LiveSession session;
  final chats = <String, AgentChat>{};
  final closed = <int>[];

  _Harness() {
    host.files['blur'] = _ws();
    host.states['blur/media-ui'] = 'sleeping';
    host.states['blur/svc-auth-backend'] = 'running';
    ws = AgentWorkspaces(AgentCli(host.run));
    session = SessionManager().create(_host);
  }

  /// Counts the Reconnect presses when given.
  Future<bool> Function()? reconnect;

  /// What the search palette's runs are asked, when a test wants them.
  final searches = <String>[];
  final recent = AgentRecent('box-test');
  final reveals = <String?>[];

  Widget app({PickFolder? pick}) => MaterialApp(
    theme: jeanshTheme(TermulPalette.paper),
    home: AgentWorkspaceView(
      session: session,
      onClose: () => closed.add(1),
      onReconnect: reconnect,
      recent: recent,
      searchOpen: (command) async {
        searches.add(command);
        final out = StreamController<Uint8List>();
        scheduleMicrotask(() {
          out.add(
            utf8.encode(
              '${jsonEncode({
                'ws': 'blur',
                'ws_name': 'blurface',
                'project': 'media',
                'project_name': 'media',
                'tab': 'media-ui',
                'tab_name': 'ui',
                'uuid': 'u-77',
                'role': 'assistant',
                'snippet': 'the export plan',
                'match': [
                  [4, 10],
                ],
                'time': DateTime.now().toUtc().toIso8601String(),
              })}\n',
            ),
          );
          out.add(
            utf8.encode(
              '${jsonEncode({
                'ws': 'blur',
                'ws_name': 'blurface',
                'project': 'media',
                'project_name': 'media',
                'tab': 'media-old',
                'tab_name': 'old',
                'uuid': 'u-88',
                'role': 'user',
                'snippet': 'old export question',
                'match': [
                  [4, 10],
                ],
                'time': DateTime.now().toUtc().toIso8601String(),
              })}\n',
            ),
          );
          out.add(utf8.encode('{"done":true,"scanned":2,"truncated":false}\n'));
        });
        return (output: out.stream, write: (_) {}, close: () {});
      },
      workspaces: ws,
      pickFolder: pick ?? (start) async => '/picked/folder',
      pollEvery: const Duration(days: 1),
      chatFor: (wsId, tab, sid) => chats['$wsId/${tab.id}'] = AgentChat(
        open: (_) => Completer<Never>().future,
        ws: wsId,
        tab: tab.id,
        device: 'test',
        sessionId: sid,
        reconnectDelay: const Duration(days: 1),
      ),
      tabView: (context, t) {
        if (t.revealUuid != null) reveals.add(t.revealUuid);
        return Text(
          'VIEW ${t.project.name}/${t.tab.name}'
          '${t.dormant ? ' (not running)' : ''}',
        );
      },
    ),
  );
}

void _size(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

Future<void> _pump(WidgetTester tester, _Harness h) async {
  _size(tester, const Size(1280, 800));
  await tester.pumpWidget(h.app());
  await tester.pumpAndSettle();
}

Future<void> _end(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
}

Finder _tab(String id) => find.byKey(ValueKey('agent-tab-$id'));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    agentLayout.reset();
  });

  testWidgets('the rail lists the workspace, its projects with their agent '
      'and sleeping counts, and a project shows only its agents', (
    tester,
  ) async {
    final h = _Harness();
    await _pump(tester, h);
    expect(find.text('blurface'), findsOneWidget);
    expect(find.text('2 projects · 4 agents'), findsOneWidget);
    expect(find.text('/srv/svc-auth · 1 agents'), findsOneWidget);
    expect(
      find.text('/home/me/dev/media · 3 agents · 1 sleeping'),
      findsOneWidget,
    );

    // The workspace itself is picked at first: all its agents are on show.
    expect(_tab('svc-auth-backend'), findsOneWidget);
    expect(_tab('media-ui'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('project-blur-svc-auth')));
    await tester.pumpAndSettle();
    expect(find.text('VIEW svc-auth/backend'), findsOneWidget);
    expect(_tab('svc-auth-backend'), findsOneWidget);
    expect(_tab('media-ui'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('project-blur-media')));
    await tester.pumpAndSettle();
    expect(_tab('media-ui'), findsOneWidget);
    expect(_tab('media-tests'), findsOneWidget);
    expect(_tab('svc-auth-backend'), findsNothing);
    expect(find.text('VIEW media/ui'), findsOneWidget);
    await _end(tester);
  });

  testWidgets('the workspace name shows every agent, each labelled with its '
      'project, and + asks which project', (tester) async {
    final h = _Harness();
    await _pump(tester, h);
    await tester.tap(find.byKey(const ValueKey('workspace-blur')));
    await tester.pumpAndSettle();
    expect(find.text('svc-auth · backend'), findsOneWidget);
    expect(find.text('media · ui'), findsOneWidget);
    expect(find.text('media · tests'), findsOneWidget);

    await tester.tap(find.byTooltip('New agent'));
    await tester.pumpAndSettle();
    expect(find.text('Project'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'docs');
    await tester.tap(find.bySemanticsLabel('Add agent'));
    await tester.pumpAndSettle();
    // The first project of the list is the preselected one.
    final start = h.host.commands.lastWhere((c) => c.contains(' start '));
    expect(start, contains("--cwd '/srv/svc-auth'"));
    expect(start, contains("--tab 'svc-auth-docs'"));
    await _end(tester);
  });

  testWidgets('a tab\'s dot says running, sleeping and the rest, and the '
      'agent opens attached', (tester) async {
    final handle = tester.ensureSemantics();
    final h = _Harness();
    await _pump(tester, h);
    await tester.tap(find.byKey(const ValueKey('project-blur-media')));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp(r'ui, sleeping')), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp(r'tests, not started')),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel(RegExp(r'sleeping.*backend')), findsNothing);
    // Selected: started and attached once.
    expect(
      h.chats.keys,
      containsAll(['blur/svc-auth-backend', 'blur/media-ui']),
    );
    expect(
      h.host.commands.where(
        (c) => c.contains("--tab 'media-ui'") && c.contains(' start '),
      ),
      hasLength(1),
    );
    handle.dispose();
    await _end(tester);
  });

  testWidgets('New workspace makes a project of the picked folder and its '
      'first agent, main', (tester) async {
    final h = _Harness();
    await _pump(tester, h);
    await tester.tap(find.byKey(const ValueKey('new-workspace')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'ootd');
    await tester.tap(find.bySemanticsLabel('Choose folder…'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Create'));
    await tester.pumpAndSettle();
    final file = h.host.files['ootd']!;
    final project = (file['projects'] as List).single as Map;
    expect(project['path'], '/picked/folder');
    expect(project['name'], 'folder');
    expect(find.text('VIEW folder/main'), findsOneWidget);
    await _end(tester);
  });

  testWidgets('+ Project adds a project from any folder under its workspace', (
    tester,
  ) async {
    final h = _Harness();
    await _pump(tester, h);
    await tester.tap(find.byKey(const ValueKey('new-project-blur')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '/opt/elsewhere/api');
    await tester.tap(find.bySemanticsLabel('Add project'));
    await tester.pumpAndSettle();
    expect(find.text('/opt/elsewhere/api · 0 agents'), findsOneWidget);
    expect(h.ws.selectedProjectId, 'api');
    await _end(tester);
  });

  testWidgets('a rejected folder says so and keeps the dialog', (tester) async {
    final h = _Harness();
    await _pump(tester, h);
    await tester.tap(find.byKey(const ValueKey('new-project-blur')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'relative/dir');
    await tester.tap(find.bySemanticsLabel('Add project'));
    await tester.pumpAndSettle();
    expect(find.text('The folder is a path on the host.'), findsOneWidget);
    expect(h.host.files['blur']!['projects'], hasLength(2));
    await tester.tap(find.bySemanticsLabel('Cancel'));
    await tester.pumpAndSettle();
    await _end(tester);
  });

  testWidgets('both layouts show the same agents and selecting works in '
      'either; the choice and the split persist', (tester) async {
    final h = _Harness();
    await _pump(tester, h);
    await tester.tap(find.byKey(const ValueKey('workspace-blur')));
    await tester.pumpAndSettle();
    List<String> shown() => [
      for (final id in ['svc-auth-backend', 'media-ui', 'media-tests'])
        if (_tab(id).evaluate().isNotEmpty) id,
    ];
    expect(shown(), ['svc-auth-backend', 'media-ui', 'media-tests']);
    expect(find.text('AGENTS'), findsNothing);

    // The strip's own menu has no way to move the tabs: that is Settings'.
    await tester.longPress(_tab('media-ui'));
    await tester.pumpAndSettle();
    expect(find.text('Remove agent…'), findsOneWidget);
    expect(find.textContaining('Move tabs'), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    // Settings' "Agent tabs" choice is what moves them.
    unawaited(agentLayout.choose(AgentTabsPlace.side));
    await tester.pumpAndSettle();
    expect(agentLayout.place, AgentTabsPlace.side);
    expect(find.text('AGENTS'), findsOneWidget);
    expect(find.text('WORKSPACES · on the server'), findsOneWidget);
    expect(shown(), ['svc-auth-backend', 'media-ui', 'media-tests']);

    await tester.tap(_tab('media-tests'));
    await tester.pumpAndSettle();
    expect(find.text('VIEW media/tests'), findsOneWidget);

    // The divider drags and the split is remembered.
    final before = agentLayout.split;
    await tester.drag(
      find.byKey(const ValueKey('agent-split-handle')),
      const Offset(0, 100),
    );
    await tester.pumpAndSettle();
    expect(agentLayout.split, greaterThan(before));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('sshbox.agent.tabs.place'), 'side');
    expect(prefs.getDouble('sshbox.agent.tabs.split'), agentLayout.split);

    // A fresh start reads both back.
    final kept = agentLayout.split;
    agentLayout.reset();
    await agentLayout.load();
    expect(agentLayout.place, AgentTabsPlace.side);
    expect(agentLayout.split, kept);

    // The side list's menus have no way back either.
    await tester.longPress(_tab('media-ui'));
    await tester.pumpAndSettle();
    expect(find.text('Remove agent…'), findsOneWidget);
    expect(find.textContaining('Move tabs'), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('AGENTS'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Move tabs'), findsNothing);
    unawaited(agentLayout.choose(AgentTabsPlace.top));
    await tester.pumpAndSettle();
    expect(find.text('AGENTS'), findsNothing);
    expect(shown(), ['svc-auth-backend', 'media-ui', 'media-tests']);
    await _end(tester);
  });

  testWidgets('a phone keeps the drawer and the tabs row whatever the choice', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'sshbox.agent.tabs.place': 'side'});
    final h = _Harness();
    _size(tester, const Size(400, 800));
    await tester.pumpWidget(h.app());
    await tester.pumpAndSettle();
    expect(agentLayout.place, AgentTabsPlace.side);
    expect(find.text('AGENTS'), findsNothing);
    expect(find.text('WORKSPACES · on the server'), findsNothing);
    expect(_tab('svc-auth-backend'), findsOneWidget);
    await tester.tap(find.byTooltip('Workspaces'));
    await tester.pumpAndSettle();
    expect(find.text('WORKSPACES · on the server'), findsOneWidget);
    await _end(tester);
  });

  testWidgets('a write that lost the race reloads and says so', (tester) async {
    final h = _Harness();
    await _pump(tester, h);
    h.host.beforePut = () => h.host.otherDeviceWrites('blur', (d) {
      (d['projects'] as List).removeLast();
    });
    await tester.tap(find.byKey(const ValueKey('new-project-blur')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '/x/new');
    await tester.tap(find.bySemanticsLabel('Add project'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(find.textContaining('changed from another device'), findsOneWidget);
    // The other device's version is what is shown; ours was not written.
    expect(find.text('/home/me/dev/media · 3 agents'), findsNothing);
    expect(find.text('/x/new · 0 agents'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
    await _end(tester);
  });

  testWidgets('a dropped connection says so and Reconnect asks to connect '
      'again; with nothing to reconnect with there is no bar', (tester) async {
    final h = _Harness();
    await _pump(tester, h);
    expect(find.byKey(const ValueKey('agent-reconnect-bar')), findsNothing);
    await _end(tester);

    var presses = 0;
    h.reconnect = () async {
      presses++;
      return true;
    };
    await tester.pumpWidget(h.app());
    await tester.pumpAndSettle();
    // The harness's session is not connected: that is the dropped case.
    expect(find.byKey(const ValueKey('agent-reconnect-bar')), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Reconnect'));
    await tester.pumpAndSettle();
    expect(presses, 1);
    await _end(tester);
  });

  group('Ctrl+P', () {
    Future<void> palette(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    testWidgets('opens the palette on recent agents, newest first, and a row '
        'selects its workspace, project and tab', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.tap(find.byKey(const ValueKey('project-blur-media')));
      await tester.pumpAndSettle();
      await tester.tap(_tab('media-tests'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('project-blur-svc-auth')));
      await tester.pumpAndSettle();
      await palette(tester);
      expect(find.byKey(const ValueKey('palette-field')), findsOneWidget);
      expect(find.text('RECENT'), findsOneWidget);
      // Newest first: svc-auth's agent, then the tests agent.
      final first = tester.getTopLeft(
        find.text('blurface › svc-auth › backend'),
      );
      final second = tester.getTopLeft(find.text('blurface › media › tests'));
      expect(first.dy, lessThan(second.dy));
      expect(h.searches, isEmpty);
      await tester.tap(find.text('blurface › media › tests'));
      await tester.pumpAndSettle();
      expect(h.ws.selectedProjectId, 'media');
      expect(h.ws.selectedTabId, 'media-tests');
      expect(find.text('VIEW media/tests'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('a hit opens a sleeping agent without waking it, and tells '
        'the tab which message to go to', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await palette(tester);
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'export',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 50));
      expect(h.searches.single, contains("-- 'export'"));
      await tester.tap(find.byKey(const ValueKey('palette-row-0')));
      await tester.pumpAndSettle();
      expect(h.ws.selectedProjectId, 'media');
      expect(h.ws.selectedTabId, 'media-ui');
      expect(h.reveals, ['u-77']);
      // Still asleep on the host, and nothing was sent to it.
      expect(h.host.states['blur/media-ui'], 'sleeping');
      expect(h.chats['blur/media-ui']!.sleep, isNull);
      await _end(tester);
    });

    testWidgets('a hit in an agent that is not running does not start it; '
        'Start does', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      bool started() => h.host.commands.any(
        (c) => c.contains(' start ') && c.contains("--tab 'media-old'"),
      );
      await palette(tester);
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'export',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(const ValueKey('palette-row-1')));
      await tester.pumpAndSettle();
      expect(h.ws.selectedTabId, 'media-old');
      expect(find.text('VIEW media/old (not running)'), findsOneWidget);
      expect(started(), isFalse);
      expect(h.chats.containsKey('blur/media-old'), isFalse);
      // Reading it from the transcript is what is left; Start resumes it.
      h.ws.selectTab('media-old');
      await tester.pumpAndSettle();
      expect(started(), isFalse);
      final state = tester.state(find.byType(AgentWorkspaceView));
      (state as dynamic).startDormantForTest('blur', 'media-old');
      await tester.pumpAndSettle();
      expect(started(), isTrue);
      final start = h.host.commands.lastWhere(
        (c) => c.contains(' start ') && c.contains("--tab 'media-old'"),
      );
      expect(start, contains("--resume 'sd'"));
      await _end(tester);
    });

    testWidgets('works when nothing inside the window holds the focus, as when '
        'the agent in front stops and its composer goes', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      // The focused widget goes: the focus falls to the route's own scope.
      FocusManager.instance.primaryFocus?.unfocus(
        disposition: UnfocusDisposition.scope,
      );
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isA<FocusScopeNode>());
      await palette(tester);
      expect(find.byKey(const ValueKey('palette-field')), findsOneWidget);
      await _end(tester);
    });

    testWidgets('is one palette at a time, and none over a dialog', (
      tester,
    ) async {
      final h = _Harness();
      await _pump(tester, h);
      await palette(tester);
      await palette(tester);
      expect(find.byKey(const ValueKey('palette-field')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('palette-field')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('new-workspace')));
      await tester.pumpAndSettle();
      await palette(tester);
      expect(find.byKey(const ValueKey('palette-field')), findsNothing);
      expect(find.text('NEW WORKSPACE'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('Shift or Alt with it is not the chord', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('palette-field')), findsNothing);
      await _end(tester);
    });

    testWidgets('Escape closes it with nothing chosen and no search runs', (
      tester,
    ) async {
      final h = _Harness();
      await _pump(tester, h);
      final before = h.ws.selectedTabId;
      await palette(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('palette-field')), findsNothing);
      expect(h.searches, isEmpty);
      expect(h.ws.selectedTabId, before);
      await _end(tester);
    });

    testWidgets('the search button opens it too, which is how a phone does', (
      tester,
    ) async {
      final h = _Harness();
      _size(tester, const Size(400, 800));
      await tester.pumpWidget(h.app());
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('palette-field')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await _end(tester);
    });
  });

  group('a new agent', () {
    Future<void> add(WidgetTester tester, String name) async {
      await tester.tap(find.byTooltip('New agent'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, name);
      await tester.tap(find.bySemanticsLabel('Add agent'));
    }

    testWidgets('is started and attached once, though the add and the '
        'selection both ask for it', (tester) async {
      final h = _Harness();
      h.host.startDelay = const Duration(milliseconds: 30);
      await _pump(tester, h);
      await tester.tap(find.byKey(const ValueKey('project-blur-media')));
      await tester.pumpAndSettle();
      await add(tester, 'second');
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      final starts = h.host.commands.where(
        (c) => c.contains(' start ') && c.contains("--tab 'media-second'"),
      );
      expect(starts, hasLength(1));
      expect(
        h.chats.keys.where((k) => k.endsWith('media-second')),
        hasLength(1),
      );
      expect(find.text('VIEW media/second'), findsOneWidget);
      // The agent's session was saved once.
      expect(h.host.files['blur'].toString(), contains('sess-'));
      await _end(tester);
    });

    testWidgets('a start the host refuses is said in a toast, not thrown', (
      tester,
    ) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.tap(find.byKey(const ValueKey('project-blur-media')));
      await tester.pumpAndSettle();
      h.host.failNextStart = 'start: no such folder';
      await add(tester, 'broken');
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }
      expect(find.textContaining('no such folder'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      await _end(tester);
    });
  });
}
