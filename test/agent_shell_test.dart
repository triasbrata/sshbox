import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/agent/agent_cli.dart';
import 'package:sshbox/src/agent/agent_layout.dart';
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

  Widget app({PickFolder? pick}) => MaterialApp(
    theme: jeanshTheme(TermulPalette.paper),
    home: AgentWorkspaceView(
      session: session,
      onClose: () => closed.add(1),
      onReconnect: reconnect,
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
      tabView: (context, t) => Text('VIEW ${t.project.name}/${t.tab.name}'),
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
    expect(find.text('2 projects · 3 agents'), findsOneWidget);
    expect(find.text('/srv/svc-auth · 1 agents'), findsOneWidget);
    expect(
      find.text('/home/me/dev/media · 2 agents · 1 sleeping'),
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

    // From the tab strip's own menu.
    await tester.longPress(_tab('media-ui'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move tabs to the side'));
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

    // Back to the top from the side list's menu.
    await tester.longPress(_tab('media-ui'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move tabs to the top'));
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
    expect(find.text('/home/me/dev/media · 2 agents'), findsNothing);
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
}
