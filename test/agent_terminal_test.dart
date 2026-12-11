import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/agent/agent_cli.dart';
import 'package:sshbox/src/agent/agent_layout.dart';
import 'package:sshbox/src/agent/agent_terminals.dart';
import 'package:sshbox/src/agent/agent_workspaces.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/agent/agent_shell.dart';
import 'package:sshbox/src/ui/agent/agent_terminal.dart';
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
      'id': 'svc',
      'name': 'svc',
      'path': '/srv/svc',
      'tabs': [
        {'id': 'svc-a', 'name': 'a', 'session': 's1'},
        {'id': 'svc-b', 'name': 'b', 'session': 's2'},
      ],
    },
    {
      'id': 'media',
      'name': 'media',
      'path': '/srv/media',
      'tabs': [
        {'id': 'media-c', 'name': 'c', 'session': 's3'},
      ],
    },
  ],
  'updated': 'u0',
  'by': 'x',
};

/// The host's tmux, as far as the terminals use it: sessions with a title and
/// what runs in them. Several devices share one.
class _Tmux {
  final sessions = <String, ({String title, String running})>{};
  final created = <String>[];
  final killed = <String>[];

  List<String> _args(String command) => [
    for (final m in RegExp(
      r"'((?:[^']|'\\'')*)'",
    ).allMatches(command.substring(command.lastIndexOf("' sh ") + 5)))
      m.group(1)!.replaceAll(r"'\''", "'"),
  ];

  Future<String> run(String command) async {
    if (command.contains('list-sessions')) {
      return [for (final e in sessions.entries) '${e.key} ${e.value.title}']
          .join('\n');
    }
    final a = _args(command);
    if (command.contains('new-session -d')) {
      sessions[a[0]] = (title: '', running: 'zsh');
      created.add(a[0]);
      return 'ok';
    }
    if (command.contains('set-option')) {
      final old = sessions[a[0]]!;
      sessions[a[0]] = (title: a[1], running: old.running);
      return 'ok';
    }
    if (command.contains('list-panes')) return '${sessions[a[0]]?.running}\n';
    if (command.contains('kill-session')) {
      sessions.remove(a[0]);
      killed.add(a[0]);
      return 'ok';
    }
    return '';
  }
}

class _Ptys {
  final opened = <String>[];
  final closed = <String>[];
  final controllers = <StreamController<Uint8List>>[];

  Future<CommandChannel> open(String command, int cols, int rows) async {
    final name =
        RegExp(r"sh '(ade_[^']+)'").firstMatch(command)?.group(1) ?? command;
    opened.add(name);
    final c = StreamController<Uint8List>();
    controllers.add(c);
    return (output: c.stream, write: (_) {}, close: () => closed.add(name));
  }
}

class _Files implements FileBrowser {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Wire {
  final out = StreamController<Uint8List>();
  CommandChannel get channel =>
      (output: out.stream, write: (_) {}, close: () {});
}

class _Harness {
  _Harness({_Tmux? tmux}) : tmux = tmux ?? _Tmux() {
    host.files['blur'] = _ws();
    ws = AgentWorkspaces(AgentCli(host.run));
    session = SessionManager().create(_host);
  }

  final host = FakeAgentHost();
  final _Tmux tmux;
  final ptys = _Ptys();
  late final AgentWorkspaces ws;
  late final LiveSession session;

  Widget app() => MaterialApp(
    theme: jeanshTheme(TermulPalette.paper),
    home: AgentWorkspaceView(
      session: session,
      onClose: () {},
      workspaces: ws,
      browser: _Files(),
      gitRun: (_) async => 'NOGIT\n',
      terminalRun: tmux.run,
      openPty: ptys.open,
      pollEvery: const Duration(days: 1),
      chatFor: (wsId, tab, sid) => AgentChat(
        open: (_) async => _Wire().channel,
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

Future<void> _pump(
  WidgetTester tester,
  _Harness h, {
  Size size = const Size(1400, 800),
}) async {
  _size(tester, size);
  await tester.pumpWidget(h.app());
  await _frames(tester, 12);
}

Future<void> _frames(WidgetTester tester, [int n = 6]) async {
  for (var i = 0; i < n; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _end(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
}

Finder _k(String key) => find.byKey(ValueKey(key));

Future<void> _select(WidgetTester tester, String key) async {
  await tester.tap(_k(key));
  await _frames(tester, 8);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    agentLayout.reset();
  });

  test('the attach command reaches tmux as new-session -A in the folder, '
      'with a name and a folder that no shell reads', () async {
    final dir = Directory.systemTemp.createTempSync('agent-term');
    addTearDown(() => dir.deleteSync(recursive: true));
    final bin = Directory('${dir.path}/bin')..createSync();
    final home = Directory('${dir.path}/home')..createSync();
    final weird = Directory("${dir.path}/it's \$(touch pwned) `x`")
      ..createSync();
    File('${bin.path}/tmux')
      ..writeAsStringSync('#!/bin/sh\nfor a in "\$@"; do echo "[\$a]"; done\n')
      ..createSync();
    await Process.run('chmod', ['+x', '${bin.path}/tmux']);

    Future<List<String>> run(String name, String folder) async {
      final r = await Process.run(
        'sh',
        ['-c', terminalAttachCommand(name, folder)],
        environment: {
          'PATH': '${bin.path}:/usr/bin:/bin',
          'HOME': home.path,
          'SHELL': '/bin/sh',
        },
      );
      return const LineSplitter().convert(r.stdout as String);
    }

    expect(await run('ade_blur_svc_1', weird.path), [
      '[-u]',
      '[new-session]',
      '[-A]',
      '[-s]',
      '[ade_blur_svc_1]',
      '[-c]',
      '[${weird.path}]',
    ]);
    expect(File('${dir.path}/pwned').existsSync(), isFalse);
    expect((await run('n', '~')).last, '[${home.path}]');
    expect((await run('n', '/no/such/folder')).last, '[${home.path}]');
  });

  testWidgets('a terminal view opens its pty once, at the size the view had, '
      'and closing it only hangs up', (tester) async {
    _size(tester, const Size(900, 700));
    final ptys = _Ptys();
    Widget app({bool show = true}) => MaterialApp(
      theme: jeanshTheme(TermulPalette.paper),
      home: Scaffold(
        body: show
            ? SizedBox(
                height: 300,
                child: AgentTerminalView(
                  name: 'ade_blur_svc_1',
                  folder: '/srv/svc',
                  open: ptys.open,
                ),
              )
            : const SizedBox(),
      ),
    );
    await tester.pumpWidget(app());
    await tester.pump(const Duration(milliseconds: 100));
    expect(ptys.opened, ['ade_blur_svc_1']);
    await tester.pump(const Duration(milliseconds: 100));
    expect(ptys.opened, hasLength(1));
    await tester.pumpWidget(app(show: false));
    expect(ptys.closed, ['ade_blur_svc_1']);
  });

  group('the project\'s terminal', () {
    testWidgets('is made when the project has none, in tmux, named after the '
        'workspace and project', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      expect(h.tmux.created, ['ade_blur_svc_1']);
      expect(h.ptys.opened, ['ade_blur_svc_1']);
      expect(find.text('Terminal 1'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('two agents of one project share it, switching between them '
        'keeps it, and another project has its own', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await _select(tester, 'project-blur-svc');
      expect(find.text('VIEW svc/a'), findsOneWidget);
      await _select(tester, 'agent-tab-svc-b');
      expect(find.text('VIEW svc/b'), findsOneWidget);
      await _select(tester, 'agent-tab-svc-a');
      // One terminal for the project, opened once.
      expect(h.tmux.created, ['ade_blur_svc_1']);
      expect(h.ptys.opened, ['ade_blur_svc_1']);

      await _select(tester, 'project-blur-media');
      expect(h.tmux.created, ['ade_blur_svc_1', 'ade_blur_media_1']);
      expect(h.ptys.opened, ['ade_blur_svc_1', 'ade_blur_media_1']);
      // Back: the first is still there, not opened again, and not ended.
      await _select(tester, 'project-blur-svc');
      expect(h.ptys.opened, hasLength(2));
      expect(h.ptys.closed, isEmpty);
      expect(
        find.descendant(
          of: _k('terminal-dock-blur-svc'),
          matching: find.text('Terminal 1'),
        ),
        findsOneWidget,
      );
      await _end(tester);
    });

    testWidgets('in the all-agents view it follows the selected agent\'s '
        'project', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await _select(tester, 'workspace-blur');
      await _select(tester, 'agent-tab-svc-a');
      expect(
        tester.getSize(_k('terminal-dock-blur-svc')).height,
        greaterThan(100),
      );
      expect(_k('terminal-dock-blur-media'), findsNothing);
      await _select(tester, 'agent-tab-media-c');
      expect(
        tester.getSize(_k('terminal-dock-blur-media')).height,
        greaterThan(100),
      );
      await _end(tester);
    });

    testWidgets('+ adds a tab in the project folder that a second client '
        'sees; rename and close show on both', (tester) async {
      final tmux = _Tmux();
      final h = _Harness(tmux: tmux);
      await _pump(tester, h);
      await tester.tap(_k('terminal-add'));
      await _frames(tester);
      expect(tmux.created, ['ade_blur_svc_1', 'ade_blur_svc_2']);
      expect(find.text('Terminal 2'), findsOneWidget);
      expect(h.ptys.opened, ['ade_blur_svc_1', 'ade_blur_svc_2']);

      // A second device, on the same host's tmux, reads the same two.
      final other = AgentTerminals(tmux.run, 'blur', 'svc', '/srv/svc');
      await other.refresh();
      expect([for (final t in other.tabs) t.n], [1, 2]);

      // Renamed on the second device; the first sees it when it looks.
      await other.rename(other.tabs.first, 'server');
      final dock = tester.state(find.byType(AgentTerminalDock));
      await _terminalsOf(dock).refresh();
      await _frames(tester);
      expect(find.text('server'), findsOneWidget);

      // Closing the idle one asks nothing; the session is killed.
      await tester.longPress(_k('terminal-tab-2'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close…'));
      await _frames(tester, 10);
      expect(tmux.killed, ['ade_blur_svc_2']);
      expect(find.text('Terminal 2'), findsNothing);
      expect(h.ptys.closed, ['ade_blur_svc_2']);
      await _end(tester);
    });

    testWidgets('closing a terminal with something running asks first', (
      tester,
    ) async {
      final tmux = _Tmux();
      final h = _Harness(tmux: tmux);
      await _pump(tester, h);
      tmux.sessions['ade_blur_svc_1'] = (title: '', running: 'vim');
      await tester.longPress(_k('terminal-tab-1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close…'));
      await _frames(tester, 6);
      expect(
        find.text('Something is running in it. Closing ends it.'),
        findsOneWidget,
      );
      expect(tmux.killed, isEmpty);
      await tester.tap(find.bySemanticsLabel('Keep it'));
      await tester.pumpAndSettle();
      expect(tmux.killed, isEmpty);

      await tester.longPress(_k('terminal-tab-1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close…'));
      await _frames(tester, 6);
      await tester.tap(find.bySemanticsLabel('Close'));
      await _frames(tester, 8);
      expect(tmux.killed, ['ade_blur_svc_1']);
      await _end(tester);
    });

    testWidgets('a tab is renamed from its menu', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.longPress(_k('terminal-tab-1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rename…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'logs');
      await tester.tap(find.bySemanticsLabel('Save'));
      await _frames(tester, 8);
      expect(find.text('logs'), findsOneWidget);
      expect(h.tmux.sessions['ade_blur_svc_1']!.title, 'logs');
      await _end(tester);
    });
  });

  group('its size', () {
    testWidgets('folded is one bar and makes nothing on the host until it '
        'is opened', (tester) async {
      SharedPreferences.setMockInitialValues({
        'sshbox.agent.terminal.size': 'folded',
      });
      final h = _Harness();
      await _pump(tester, h);
      expect(h.tmux.created, isEmpty);
      expect(h.ptys.opened, isEmpty);
      expect(tester.getSize(_k('terminal-dock-blur-svc')).height, 33);
      await tester.tap(_k('terminal-fold'));
      await _frames(tester, 10);
      expect(agentLayout.terminal, AgentTerminalSize.normal);
      expect(h.tmux.created, ['ade_blur_svc_1']);
      await _end(tester);
    });

    testWidgets('normal drags to a height that is kept; maximized covers '
        'nearly the whole area and the conversation is a thin bar, and '
        'restoring finds it as it was', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      final normal = tester.getSize(_k('terminal-dock-blur-svc')).height;
      expect(normal, 190);
      await tester.drag(_k('terminal-resize'), const Offset(0, -60));
      await _frames(tester);
      expect(tester.getSize(_k('terminal-dock-blur-svc')).height, 250);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getDouble('sshbox.agent.terminal.height'), 250);

      await tester.tap(_k('terminal-maximize'));
      await _frames(tester);
      expect(_k('conversation-bar'), findsOneWidget);
      expect(find.text('VIEW svc/a'), findsNothing);
      final big = tester.getSize(_k('terminal-dock-blur-svc')).height;
      expect(big, greaterThan(400));
      expect(prefs.getString('sshbox.agent.terminal.size'), 'maximized');
      // The terminal is the same one: not opened again.
      expect(h.ptys.opened, hasLength(1));

      await tester.tap(find.bySemanticsLabel('Show conversation'));
      await _frames(tester);
      expect(_k('conversation-bar'), findsNothing);
      expect(find.text('VIEW svc/a'), findsOneWidget);
      expect(tester.getSize(_k('terminal-dock-blur-svc')).height, 250);
      expect(h.ptys.opened, hasLength(1));
      await _end(tester);
    });

    testWidgets('the size and height come back after a restart', (
      tester,
    ) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.tap(_k('terminal-maximize'));
      await _frames(tester);
      agentLayout.dragTerminalHeight(333);
      await agentLayout.saveTerminalHeight();
      agentLayout.reset();
      expect(agentLayout.terminal, AgentTerminalSize.normal);
      await agentLayout.load();
      expect(agentLayout.terminal, AgentTerminalSize.maximized);
      expect(agentLayout.terminalHeight, 333);
      await _end(tester);
    });

    testWidgets('Ctrl+J folds and unfolds, Ctrl+Shift+J maximizes and '
        'restores, and no other pair does either', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      Future<void> chord({bool shift = false, bool alt = false}) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        if (alt) await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
        if (alt) await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _frames(tester);
      }

      await chord();
      expect(agentLayout.terminal, AgentTerminalSize.folded);
      await chord();
      expect(agentLayout.terminal, AgentTerminalSize.normal);
      await chord(shift: true);
      expect(agentLayout.terminal, AgentTerminalSize.maximized);
      await chord(shift: true);
      expect(agentLayout.terminal, AgentTerminalSize.normal);
      await chord(alt: true);
      expect(agentLayout.terminal, AgentTerminalSize.normal);
      await _end(tester);
    });

    testWidgets('a phone starts with it folded', (tester) async {
      final h = _Harness();
      await _pump(tester, h, size: const Size(400, 800));
      expect(tester.getSize(_k('terminal-dock-blur-svc')).height, 33);
      expect(h.tmux.created, isEmpty);
      await _end(tester);
    });
  });
}

AgentTerminals _terminalsOf(State dock) =>
    (dock as dynamic).testTerminals() as AgentTerminals;
