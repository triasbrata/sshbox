import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/agent/agent_cli.dart';
import 'package:sshbox/src/agent/agent_layout.dart';
import 'package:sshbox/src/agent/agent_workspaces.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/agent/agent_shell.dart';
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
        {'id': 'svc-main', 'name': 'main', 'session': 's1'},
      ],
    },
  ],
  'updated': 'u0',
  'by': 'x',
};

class _Files implements FileBrowser {
  final files = <String, String>{};
  final reads = <String>[];

  @override
  Future<RemoteText> readText(String path, {int maxBytes = 0}) async {
    reads.add(path);
    final text = files[path];
    if (text == null) throw const FileBrowserException('No such file.');
    return (text: text, stamp: (modified: null, size: text.length));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Wire {
  final out = StreamController<Uint8List>();
  final written = <String>[];
  int seq = 0;
  CommandChannel get channel => (
    output: out.stream,
    write: (d) => written.add(utf8.decode(d)),
    close: () {},
  );
  void ev(Map<String, dynamic> ev) =>
      out.add(utf8.encode('${jsonEncode({'seq': ++seq, 'ev': ev})}\n'));
  void relay(String kind) => out.add(
    utf8.encode(
      '${jsonEncode({
        'seq': 0,
        'ev': {'relay': kind},
      })}\n',
    ),
  );

  void edit(String id, String file, String before, String after) {
    ev({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': id,
            'name': 'Edit',
            'input': {
              'file_path': file,
              'old_string': before,
              'new_string': after,
            },
          },
        ],
      },
    });
    ev({
      'type': 'user',
      'message': {
        'content': [
          {'type': 'tool_result', 'tool_use_id': id, 'content': 'ok'},
        ],
      },
    });
  }

  void say(String text) => ev({
    'type': 'assistant',
    'message': {
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  });
}

const _numstat = 'GITNUMSTAT';

class _Harness {
  final host = FakeAgentHost();
  final files = _Files();
  final wire = _Wire();
  final gitCommands = <String>[];
  final editors = <String>[];
  String gitProbe = 'NOGIT\n';
  String diffText = '';
  final recent = <String>[];
  late final AgentWorkspaces ws;
  late final LiveSession session;

  _Harness() {
    host.files['blur'] = _ws();
    ws = AgentWorkspaces(AgentCli(host.run));
    session = SessionManager().create(_host);
  }

  void gitRepo({String status = ''}) {
    gitProbe =
        'GITSTATUS\n# branch.head main\n# branch.upstream origin/main\n'
        '# branch.ab +1 -0\n$status\n$_numstat\n'
        '2\t1\tsrc/a.go\nGITEND\n';
  }

  bool realView = false;

  Widget app() => MaterialApp(
    theme: jeanshTheme(TermulPalette.paper),
    home: AgentWorkspaceView(
      session: session,
      onClose: () {},
      workspaces: ws,
      browser: files,
      pollEvery: const Duration(days: 1),
      gitRun: (command) async {
        gitCommands.add(command);
        return command.contains('GITSTATUS') ? gitProbe : diffText;
      },
      editor: (context, path, line, close) {
        editors.add('$path:$line');
        return Column(
          children: [
            Text('EDITOR $path'),
            TextButton(onPressed: close, child: const Text('close editor')),
          ],
        );
      },
      chatFor: (wsId, tab, sid) => AgentChat(
        open: (_) async => wire.channel,
        ws: wsId,
        tab: tab.id,
        device: 'test',
        sessionId: sid,
        reconnectDelay: const Duration(days: 1),
      ),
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
  await tester.pumpAndSettle();
  h.wire
    ..relay('attached')
    ..relay('live');
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _frames(WidgetTester tester, [int n = 4]) async {
  for (var i = 0; i < n; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _end(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
}

Finder _k(String key) => find.byKey(ValueKey(key));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    agentLayout.reset();
  });

  group('the sections', () {
    testWidgets('a folder that is no git work tree shows File alone, filling '
        'the panel', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      expect(_k('section-file'), findsOneWidget);
      expect(_k('section-git'), findsNothing);
      expect(h.gitCommands, hasLength(1));
      expect(h.gitCommands.single, contains('rev-parse --is-inside-work-tree'));
      await _end(tester);
    });

    testWidgets('a git work tree shows both: the branch with ahead and behind, '
        'the changed files with their counts', (tester) async {
      final h = _Harness()
        ..gitRepo(
          status:
              '1 .M N... 1 1 1 a b src/a.go\n? notes.md\n'
              '2 R. N... 1 1 1 a b R100 new/b.go\told/b.go',
        );
      await _pump(tester, h);
      expect(_k('section-file'), findsOneWidget);
      expect(_k('section-git'), findsOneWidget);
      expect(find.text('main  ↑1'), findsOneWidget);
      expect(find.text('+2'), findsOneWidget);
      expect(find.text('−1'), findsOneWidget);
      expect(_k('git-src/a.go'), findsOneWidget);
      expect(
        find.descendant(of: _k('git-notes.md'), matching: find.text('new')),
        findsOneWidget,
      ); // untracked, marked
      expect(_k('git-new/b.go'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('a clean work tree says so', (tester) async {
      final h = _Harness()..gitRepo();
      h.gitProbe = h.gitProbe.replaceAll('2\t1\tsrc/a.go\n', '');
      await _pump(tester, h);
      expect(find.text('Working tree clean.'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('each section collapses on its own, and the choice is kept', (
      tester,
    ) async {
      final h = _Harness()..gitRepo(status: '1 .M N... 1 1 1 a b src/a.go');
      await _pump(tester, h);
      expect(_k('git-src/a.go'), findsOneWidget);
      await tester.tap(_k('section-git'));
      await tester.pumpAndSettle();
      expect(_k('git-src/a.go'), findsNothing);
      expect(find.text('Changed by the agent'), findsOneWidget);
      await tester.tap(_k('section-file'));
      await tester.pumpAndSettle();
      expect(find.text('Changed by the agent'), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('sshbox.agent.panel.gitCollapsed'), isTrue);
      expect(prefs.getBool('sshbox.agent.panel.fileCollapsed'), isTrue);
      await _end(tester);
    });

    testWidgets('the divider between them drags and is remembered', (
      tester,
    ) async {
      final h = _Harness()..gitRepo(status: '1 .M N... 1 1 1 a b src/a.go');
      await _pump(tester, h);
      final before = agentLayout.panelSplit;
      await tester.drag(_k('agent-panel-split'), const Offset(0, 80));
      await tester.pumpAndSettle();
      expect(agentLayout.panelSplit, greaterThan(before));
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getDouble('sshbox.agent.panel.split'),
        agentLayout.panelSplit,
      );
      await _end(tester);
    });
  });

  group('Git refreshes', () {
    testWidgets('when the agent\'s turn ends, and by the button, not when '
        'nothing happened', (tester) async {
      final h = _Harness()..gitRepo(status: '1 .M N... 1 1 1 a b src/a.go');
      await _pump(tester, h);
      int probes() =>
          h.gitCommands.where((c) => c.contains('GITSTATUS')).length;
      expect(probes(), 1);
      await _frames(tester);
      expect(probes(), 1);

      // A turn: the user speaks, the agent works, the result comes.
      h.wire.ev({
        'relay': 'user',
        'by': 'x',
        'message': {
          'type': 'user',
          'message': {'content': 'go'},
        },
      });
      await _frames(tester);
      expect(probes(), 1);
      h.wire.ev({'type': 'result', 'subtype': 'success'});
      await _frames(tester);
      expect(probes(), 2);

      await tester.tap(_k('git-refresh'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(probes(), 3);
      await _end(tester);
    });

    testWidgets('when the window comes back', (tester) async {
      final h = _Harness()..gitRepo();
      await _pump(tester, h);
      final before = h.gitCommands.length;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _frames(tester);
      expect(h.gitCommands.length, before + 1);
      await _end(tester);
    });
  });

  group('changed by the agent', () {
    testWidgets('lists the files the agent wrote or edited with their counts, '
        'and a peek shows before and after', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/src/auth.go'] = 'package auth\nfunc New() {}\n';
      await _pump(tester, h);
      expect(find.text('Nothing yet.'), findsOneWidget);
      h.wire.edit('t1', 'src/auth.go', 'old line', 'new line\nsecond');
      await _frames(tester);
      expect(_k('changed-/srv/svc/src/auth.go'), findsOneWidget);
      expect(find.text('+2'), findsOneWidget);
      expect(find.text('−1'), findsOneWidget);
      // A file only read is not listed.
      h.wire.ev({
        'type': 'assistant',
        'message': {
          'content': [
            {
              'type': 'tool_use',
              'id': 'r1',
              'name': 'Read',
              'input': {'file_path': '/srv/svc/readme.md'},
            },
          ],
        },
      });
      h.wire.ev({
        'type': 'user',
        'message': {
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'r1', 'content': 'text'},
          ],
        },
      });
      await _frames(tester);
      expect(_k('changed-/srv/svc/readme.md'), findsNothing);

      await tester.tap(_k('changed-/srv/svc/src/auth.go'));
      await tester.pumpAndSettle();
      // Agent changes first, red and green, the full file behind a toggle.
      expect(_k('peek-changes'), findsOneWidget);
      expect(find.text('old line'), findsOneWidget);
      expect(find.text('new line'), findsOneWidget);
      expect(h.files.reads, isEmpty);
      await tester.tap(find.bySemanticsLabel('Full file'));
      await tester.pumpAndSettle();
      expect(_k('peek-file'), findsOneWidget);
      expect(find.text('func New() {}'), findsOneWidget);
      expect(h.files.reads, ['/srv/svc/src/auth.go']);
      await _end(tester);
    });

    testWidgets('a file that is not changed opens as the full file, and a '
        'banner says when the agent changes a peeked file', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/main.go'] = 'package main\n';
      await _pump(tester, h);
      h.wire.edit('t1', 'main.go', 'a', 'b');
      await _frames(tester);
      await tester.tap(_k('changed-/srv/svc/main.go'));
      await tester.pumpAndSettle();
      expect(_k('peek-banner'), findsNothing);
      h.wire.edit('t2', 'main.go', 'b', 'c');
      await _frames(tester);
      expect(_k('peek-banner'), findsOneWidget);
      expect(find.text('Changed by the agent · reload'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Reload'));
      await tester.pumpAndSettle();
      expect(_k('peek-banner'), findsNothing);
      await _end(tester);
    });

    testWidgets('several peeks are small tabs, and closing them goes back to '
        'the list', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/a.go'] = 'a';
      h.files.files['/srv/svc/b.go'] = 'b';
      await _pump(tester, h);
      h.wire.edit('t1', 'a.go', 'x', 'y');
      h.wire.edit('t2', 'b.go', 'x', 'y');
      await _frames(tester);
      await tester.tap(_k('changed-/srv/svc/a.go'));
      await tester.pumpAndSettle();
      // Back to the list, then the other.
      await tester.tap(find.byTooltip('Back to the list'));
      await tester.pumpAndSettle();
      await tester.tap(_k('changed-/srv/svc/b.go'));
      await tester.pumpAndSettle();
      expect(_k('peek-tab-file:/srv/svc/a.go'), findsOneWidget);
      expect(_k('peek-tab-file:/srv/svc/b.go'), findsOneWidget);
      await tester.tap(find.byTooltip('Close b.go'));
      await tester.pumpAndSettle();
      expect(_k('peek-tab-file:/srv/svc/b.go'), findsNothing);
      await tester.tap(find.byTooltip('Close a.go'));
      await tester.pumpAndSettle();
      expect(find.text('Changed by the agent'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('Recently opened lists what was peeked, newest first, and '
        'keeps it for next time', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/a.go'] = 'a';
      h.files.files['/srv/svc/b.go'] = 'b';
      await _pump(tester, h);
      expect(find.text('Nothing opened yet.'), findsOneWidget);
      h.wire.edit('t1', 'a.go', 'x', 'y');
      h.wire.edit('t2', 'b.go', 'x', 'y');
      await _frames(tester);
      for (final f in ['a.go', 'b.go']) {
        await tester.tap(_k('changed-/srv/svc/$f'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Back to the list'));
        await tester.pumpAndSettle();
      }
      final b = tester.getTopLeft(_k('recent-/srv/svc/b.go'));
      final a = tester.getTopLeft(_k('recent-/srv/svc/a.go'));
      expect(b.dy, lessThan(a.dy));
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getStringList('sshbox.agent.files.recent.box.blur.svc-main'),
        ['/srv/svc/b.go', '/srv/svc/a.go'],
      );
      await _end(tester);
    });
  });

  group('sending with a peek open', () {
    testWidgets('a message typed while a file is peeked reaches the agent, '
        'asleep or not, from the very chat the view shows', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/a.go'] = 'a';
      await _pump(tester, h);
      h.wire.relay('sleeping');
      h.wire.edit('t1', 'a.go', 'x', 'y');
      await _frames(tester);
      await tester.tap(_k('changed-/srv/svc/a.go'));
      await tester.pumpAndSettle();
      expect(_k('peek-changes'), findsOneWidget);
      expect(find.text('Sleeping. A message wakes it.'), findsOneWidget);

      await tester.enterText(find.byType(EditableText).last, 'after the peek');
      await tester.tap(find.bySemanticsLabel('Send'));
      await _frames(tester);
      final sent = h.wire.written.where((l) => l.contains('after the peek'));
      expect(sent, hasLength(1), reason: '${h.wire.written}');
      await _end(tester);
    });
  });

  group('paths in the conversation', () {
    testWidgets('a path with a line is a link that peeks at that line; text '
        'in code is not', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/src/auth.go'] = [
        for (var i = 1; i <= 60; i++) 'line number $i',
      ].join('\n');
      await _pump(tester, h);
      h.wire.say('The bug is in src/auth.go:42, not in `src/other.go`.');
      await _frames(tester);
      final link = find.textContaining('src/auth.go:42', findRichText: true);
      expect(link, findsWidgets);
      // Tap the link: the paragraph's span whose recogniser is the link's.
      var tapped = 0;
      for (final e in find.byType(RichText).evaluate()) {
        void walk(InlineSpan s) {
          if (s is TextSpan) {
            final r = s.recognizer;
            if (r is TapGestureRecognizer &&
                s.toPlainText().contains('auth.go')) {
              r.onTap?.call();
              tapped++;
            }
            s.children?.forEach(walk);
          }
        }

        walk((e.widget as RichText).text);
      }
      expect(tapped, 1);
      // `src/other.go` in code is no link.
      await _frames(tester);
      await tester.pumpAndSettle();
      expect(_k('peek-file'), findsOneWidget);
      expect(h.files.reads, ['/srv/svc/src/auth.go']);
      // Scrolled to the line and marked.
      expect(find.text('line number 42'), findsOneWidget);
      await _end(tester);
    });
  });

  group('open in full', () {
    testWidgets('is a tab beside the agents in the editor, and a file already '
        'open is shown, not opened twice', (tester) async {
      final h = _Harness();
      h.files.files['/srv/svc/a.go'] = 'a';
      h.files.files['/srv/svc/b.go'] = 'b';
      await _pump(tester, h);
      h.wire.edit('t1', 'a.go', 'x', 'y');
      h.wire.edit('t2', 'b.go', 'x', 'y');
      await _frames(tester);

      Future<void> openFull(String f) async {
        await tester.tap(_k('changed-/srv/svc/$f'));
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('Open full'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Back to the list'));
        await tester.pumpAndSettle();
      }

      await openFull('a.go');
      expect(find.text('EDITOR /srv/svc/a.go'), findsOneWidget);
      expect(_k('file-tab-/srv/svc/a.go'), findsOneWidget);
      await openFull('b.go');
      expect(find.text('EDITOR /srv/svc/b.go'), findsOneWidget);
      // a.go again: the tab is shown, no second one.
      await openFull('a.go');
      expect(find.text('EDITOR /srv/svc/a.go'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('file-tab-/srv/svc/a.go')),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey &&
              '${(w.key as ValueKey).value}'.startsWith('file-tab-'),
        ),
        findsNWidgets(2),
      );

      // Back to the agent by its tab; closing a file leaves the others.
      await tester.tap(_k('agent-tab-svc-main'));
      await tester.pumpAndSettle();
      expect(find.text('EDITOR /srv/svc/a.go'), findsNothing);
      await tester.tap(find.byTooltip('Close a.go').first);
      await tester.pumpAndSettle();
      expect(_k('file-tab-/srv/svc/a.go'), findsNothing);
      expect(_k('file-tab-/srv/svc/b.go'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('on a phone the editor is a page of its own and back returns', (
      tester,
    ) async {
      final h = _Harness();
      h.files.files['/srv/svc/a.go'] = 'a';
      await _pump(tester, h, size: const Size(400, 800));
      h.wire.edit('t1', 'a.go', 'x', 'y');
      await _frames(tester);
      // No panel beside the conversation: the header's Files opens it.
      expect(_k('agent-panel'), findsNothing);
      await tester.tap(find.byTooltip('Files'));
      await tester.pumpAndSettle();
      await tester.tap(_k('changed-/srv/svc/a.go'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Open full'));
      await tester.pumpAndSettle();
      expect(find.text('EDITOR /srv/svc/a.go'), findsOneWidget);
      expect(_k('file-tab-/srv/svc/a.go'), findsNothing);
      await tester.tap(find.text('close editor'));
      await tester.pumpAndSettle();
      expect(find.text('EDITOR /srv/svc/a.go'), findsNothing);
      await _end(tester);
    });
  });

  group('the panel\'s size', () {
    testWidgets('minimized is a rail with a File icon and, in a git tree, a '
        'Git icon, each with a badge; an icon brings the panel back', (
      tester,
    ) async {
      final h = _Harness()
        ..gitRepo(status: '1 .M N... 1 1 1 a b src/a.go\n? one.md\n? two.md');
      await _pump(tester, h);
      h.wire.edit('t1', 'a.go', 'x', 'y');
      await _frames(tester);
      await tester.tap(_k('panel-minimize'));
      await tester.pumpAndSettle();
      expect(_k('agent-panel-rail'), findsOneWidget);
      expect(tester.getSize(_k('agent-panel-rail')).width, 36);
      // Only the section icons: no expand button of its own.
      expect(
        find.descendant(
          of: _k('agent-panel-rail'),
          matching: find.byType(IconButton),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: _k('agent-panel-rail'),
          matching: find.byType(InkWell),
        ),
        findsNWidgets(2),
      );
      expect(_k('agent-panel'), findsNothing);
      expect(
        find.descendant(of: _k('rail-file'), matching: find.text('1')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: _k('rail-git'), matching: find.text('3')),
        findsOneWidget,
      );
      await tester.tap(_k('rail-git'));
      await tester.pumpAndSettle();
      expect(_k('agent-panel'), findsOneWidget);
      expect(agentLayout.panel, AgentPanelState.normal);
      await _end(tester);
    });

    testWidgets('a project with no git has no Git icon on the rail', (
      tester,
    ) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.tap(_k('panel-minimize'));
      await tester.pumpAndSettle();
      expect(_k('rail-file'), findsOneWidget);
      expect(_k('rail-git'), findsNothing);
      expect(
        find.descendant(
          of: _k('agent-panel-rail'),
          matching: find.byType(InkWell),
        ),
        findsOneWidget,
      );
      await _end(tester);
    });

    testWidgets('expanded is about half the window and restores; a peek from '
        'the rail opens the panel at its normal width with the viewer', (
      tester,
    ) async {
      final h = _Harness();
      h.files.files['/srv/svc/a.go'] = 'a';
      await _pump(tester, h);
      expect(tester.getSize(_k('agent-panel')).width, 300);
      await tester.tap(_k('panel-expand'));
      await tester.pumpAndSettle();
      expect(tester.getSize(_k('agent-panel')).width, 700);
      await tester.tap(_k('panel-expand'));
      await tester.pumpAndSettle();
      expect(tester.getSize(_k('agent-panel')).width, 300);

      h.wire.edit('t1', 'a.go', 'x', 'y');
      await _frames(tester);
      await tester.tap(_k('panel-minimize'));
      await tester.pumpAndSettle();
      // The conversation links to a path while the panel is a rail.
      h.wire.say('See a.go:1 for it.');
      await _frames(tester);
      final state = tester.state(find.byType(AgentWorkspaceView)) as dynamic;
      state.peekForTest('a.go', 1);
      await tester.pumpAndSettle();
      expect(_k('agent-panel-rail'), findsNothing);
      expect(agentLayout.panel, AgentPanelState.normal);
      expect(_k('peek-file'), findsOneWidget);
      // Widened for the viewer.
      expect(
        tester.getSize(_k('agent-panel')).width,
        greaterThanOrEqualTo(520),
      );
      await _end(tester);
    });

    testWidgets('the width drags within its limits, and the state, the width '
        'and the sections come back after a restart', (tester) async {
      final h = _Harness();
      await _pump(tester, h);
      await tester.drag(_k('agent-panel-resize'), const Offset(-80, 0));
      await tester.pumpAndSettle();
      expect(tester.getSize(_k('agent-panel')).width, 380);
      await tester.drag(_k('agent-panel-resize'), const Offset(-900, 0));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(_k('agent-panel')).width,
        AgentLayoutSetting.maxWidth,
      );
      await tester.tap(_k('panel-expand'));
      await tester.pumpAndSettle();
      final width = agentLayout.panelWidth;
      agentLayout.reset();
      expect(agentLayout.panel, AgentPanelState.normal);
      await agentLayout.load();
      expect(agentLayout.panel, AgentPanelState.expanded);
      expect(agentLayout.panelWidth, width);
      await _end(tester);
    });

    testWidgets('Ctrl+Shift+B toggles minimized, and Ctrl+B alone is not it', (
      tester,
    ) async {
      final h = _Harness();
      await _pump(tester, h);
      Future<void> chord({required bool shift}) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }

      await chord(shift: false);
      expect(agentLayout.panel, AgentPanelState.normal);
      await chord(shift: true);
      expect(agentLayout.panel, AgentPanelState.minimized);
      await chord(shift: true);
      expect(agentLayout.panel, AgentPanelState.normal);
      await _end(tester);
    });
  });

  group('the git diff peek', () {
    testWidgets('a changed file opens its diff against HEAD, coloured; an '
        'untracked file opens as the file', (tester) async {
      final h = _Harness()
        ..gitRepo(status: '1 .M N... 1 1 1 a b src/a.go\n? notes.md')
        ..diffText =
            'diff --git a/src/a.go b/src/a.go\n@@ -1 +1 @@\n-old\n+new\n';
      h.files.files['/srv/svc/notes.md'] = 'untracked text';
      await _pump(tester, h);
      await tester.tap(_k('git-src/a.go'));
      await tester.pumpAndSettle();
      expect(_k('peek-diff'), findsOneWidget);
      expect(find.text('+new'), findsOneWidget);
      expect(find.text('-old'), findsOneWidget);
      final diffCmd = h.gitCommands.lastWhere((c) => c.contains('HEAD -- '));
      expect(diffCmd, contains("'src/a.go'"));
      expect(diffCmd, contains('HEAD'));
      await tester.tap(find.byTooltip('Back to the list'));
      await tester.pumpAndSettle();
      await tester.tap(_k('git-notes.md'));
      await tester.pumpAndSettle();
      expect(_k('peek-diff'), findsNothing);
      expect(find.text('untracked text'), findsOneWidget);
      await _end(tester);
    });
  });
}
