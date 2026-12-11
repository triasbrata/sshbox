import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_cli.dart';
import 'package:sshbox/src/agent/agent_workspaces.dart';
import 'package:sshbox/src/agent/workspace.dart';

import 'fake_agent_host.dart';

void main() {
  late FakeAgentHost host;
  late AgentWorkspaces ws;
  setUp(() {
    host = FakeAgentHost();
    ws = AgentWorkspaces(AgentCli(host.run, device: 'mac'));
  });

  test('a v1 file, one folder and its tabs, reads as one project named after '
      'the folder', () {
    final w = Workspace.fromJson({
      'v': 1,
      'id': 'old',
      'name': 'Old',
      'folder': '~/dev/blurface-app',
      'tabs': [
        {'id': 'main', 'name': 'main', 'session': 's1'},
      ],
      'updated': 'u',
      'by': 'x',
    })!;
    expect(w.projects.single.name, 'blurface-app');
    expect(w.projects.single.path, '~/dev/blurface-app');
    expect(w.projects.single.tabs.single.session, 's1');
    expect(w.toJson()['v'], 2);
  });

  test(
    'a new workspace is stored as v2 with its first project and tab main',
    () async {
      final made = await ws.create(
        name: 'Blur Face',
        path: '/srv/blurface-app',
      );
      expect(made!.id, 'blur-face');
      final file = host.files['blur-face']!;
      expect(file['v'], 2);
      expect(file['by'], 'mac');
      final project = (file['projects'] as List).single as Map;
      expect(project['name'], 'blurface-app');
      expect(project['path'], '/srv/blurface-app');
      expect(
        ((project['tabs'] as List).single as Map)['id'],
        'blurface-app-main',
      );
      expect(ws.selectedProjectId, 'blurface-app');
      expect(ws.selectedTabId, 'blurface-app-main');
    },
  );

  test('projects can be any folder; the workspace name shows all agents, a '
      'project only its own', () async {
    await ws.create(name: 'w', path: '/a/svc-auth');
    await ws.addProject('w', name: 'media', path: '/b/c/media');
    await ws.addTab('w', 'media', name: 'ui');
    ws.selectWorkspace('w');
    expect(
      [for (final v in ws.visibleTabs) '${v.project.name}/${v.tab.name}'],
      ['svc-auth/main', 'media/ui'],
    );
    ws.selectProject('w', 'svc-auth');
    expect([for (final v in ws.visibleTabs) v.tab.id], ['svc-auth-main']);
    ws.selectProject('w', 'media');
    expect([for (final v in ws.visibleTabs) v.tab.id], ['media-ui']);
  });

  test('a new agent starts in its project\'s folder and keeps its session id; '
      'reopening resumes that session', () async {
    await ws.create(name: 'w', path: '/a/svc');
    await ws.addTab('w', 'svc', name: 'backend', model: 'opus');
    final start = host.commands.firstWhere((c) => c.contains(' start '));
    expect(start, contains("--cwd '/a/svc'"));
    expect(start, contains("--tab 'svc-backend'"));
    expect(start, contains("--model 'opus'"));
    expect(start, isNot(contains('--resume')));
    final saved = ws.selected!.project('svc')!.tabs.last;
    expect(saved.session, 'sess-1');
    expect(host.files['w'].toString(), contains('sess-1'));

    host.commands.clear();
    await ws.ensureStarted('w', 'svc-backend');
    final again = host.commands.firstWhere((c) => c.contains(' start '));
    expect(again, contains("--resume 'sess-1'"));
    // The session id is not written again.
    expect(host.commands.where((c) => c.contains('ws put')), isEmpty);
  });

  test(
    'a write that lost the race reloads, says so, and changes nothing',
    () async {
      await ws.create(name: 'w', path: '/a/svc');
      host.beforePut = () =>
          host.otherDeviceWrites('w', (d) => d['name'] = 'Renamed');
      final ok = await ws.rename('w', 'Mine');
      expect(ok, isFalse);
      expect(ws.notice, contains('another device'));
      expect(ws.selected!.name, 'Renamed');
      expect(host.files['w']!['name'], 'Renamed');
    },
  );

  test(
    'removing a project and deleting a workspace stop their agents first',
    () async {
      await ws.create(name: 'w', path: '/a/svc');
      await ws.addProject('w', name: 'media', path: '/b/media');
      await ws.addTab('w', 'media', name: 'ui');
      await ws.ensureStarted('w', 'svc-main');
      expect(host.states.keys, containsAll(['w/svc-main', 'w/media-ui']));
      expect(await ws.removeProject('w', 'media'), isTrue);
      expect(host.states.containsKey('w/media-ui'), isFalse);
      expect(host.states.containsKey('w/svc-main'), isTrue);
      expect(ws.selected!.projects.map((p) => p.id), ['svc']);
      expect(await ws.delete('w'), isTrue);
      expect(host.states, isEmpty);
      expect(host.files, isEmpty);
      expect(ws.workspaces, isEmpty);
    },
  );

  test('load keeps the selection and reads states', () async {
    await ws.create(name: 'w', path: '/a/svc');
    await ws.ensureStarted('w', 'svc-main');
    final other = AgentWorkspaces(AgentCli(host.run));
    await other.load();
    expect(other.selectedId, 'w');
    expect(other.selectedTabId, 'svc-main');
    expect(other.stateOf('w', 'svc-main'), 'running');
    expect(other.stateOf('w', 'nope'), isNull);
  });

  test('the permission an agent was made with is stored and passed again on '
      'resume; the default is neither stored nor passed', () async {
    await ws.create(name: 'w', path: '/a/svc');
    await ws.addTab('w', 'svc', name: 'edit', permissionMode: 'acceptEdits');
    await ws.addTab('w', 'svc', name: 'ask', permissionMode: 'default');
    String startOf(String tab) => host.commands.lastWhere(
      (c) => c.contains(' start ') && c.contains("--tab '$tab'"),
    );
    expect(startOf('svc-edit'), contains("--permission-mode 'acceptEdits'"));
    expect(startOf('svc-ask'), isNot(contains('--permission-mode')));
    final tabs = (host.files['w']!['projects'] as List).single['tabs'] as List;
    final edit = tabs.firstWhere((t) => t['id'] == 'svc-edit') as Map;
    final ask = tabs.firstWhere((t) => t['id'] == 'svc-ask') as Map;
    expect(edit['permission'], 'acceptEdits');
    expect(ask.containsKey('permission'), isFalse);

    // Another device, later: resuming keeps the mode.
    host.states.clear();
    final other = AgentWorkspaces(AgentCli(host.run));
    await other.load();
    await other.ensureStarted('w', 'svc-edit');
    expect(
      startOf('svc-edit'),
      allOf(
        contains("--resume 'sess-"),
        contains("--permission-mode 'acceptEdits'"),
      ),
    );
    await other.ensureStarted('w', 'svc-ask');
    expect(startOf('svc-ask'), isNot(contains('--permission-mode')));
  });

  test(
    'two starts of one agent at the same moment are one start on the host',
    () async {
      host.startDelay = const Duration(milliseconds: 20);
      await ws.create(name: 'w', path: '/a/svc');
      final both = await Future.wait([
        ws.ensureStarted('w', 'svc-main'),
        ws.ensureStarted('w', 'svc-main'),
      ]);
      expect(both[0], both[1]);
      expect(
        host.commands.where(
          (c) => c.contains(' start ') && c.contains("--tab 'svc-main'"),
        ),
        hasLength(1),
      );
      // And the next one, later, is a start of its own (resume, a no-op there).
      await ws.ensureStarted('w', 'svc-main');
      expect(host.commands.where((c) => c.contains(' start ')), hasLength(2));
    },
  );

  test(
    'adding an agent while its start is slow does not start it twice',
    () async {
      host.startDelay = const Duration(milliseconds: 20);
      await ws.create(name: 'w', path: '/a/svc');
      // What the window does: the selection the add makes starts the agent too.
      ws.addListener(() {
        final sel = ws.selectedTab;
        if (sel != null && sel.tab.name == 'second') {
          unawaited(ws.ensureStarted('w', sel.tab.id));
        }
      });
      final tab = await ws.addTab('w', 'svc', name: 'second');
      expect(tab, isNotNull);
      expect(
        host.commands.where(
          (c) => c.contains(' start ') && c.contains("--tab 'svc-second'"),
        ),
        hasLength(1),
      );
    },
  );
}
