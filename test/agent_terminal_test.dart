import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/workspace.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/agent/agent_terminal.dart';
import 'package:sshbox/src/ui/tui.dart';

void main() {
  test('the command reaches tmux as new-session -A in the folder, with a name '
      'and a folder that no shell reads', () async {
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
        ['-c', agentTerminalCommand(name, folder)],
        environment: {
          'PATH': '${bin.path}:/usr/bin:/bin',
          'HOME': home.path,
          'SHELL': '/bin/sh',
        },
      );
      return const LineSplitter().convert(r.stdout as String);
    }

    expect(await run('ade-blur-svc-main', weird.path), [
      '[-u]',
      '[new-session]',
      '[-A]',
      '[-s]',
      '[ade-blur-svc-main]',
      '[-c]',
      '[${weird.path}]',
    ]);
    expect(File('${dir.path}/pwned').existsSync(), isFalse);
    // A name from the host's file cannot become another command either.
    expect((await run("a'; touch x; '", '~')).sublist(4, 5), [
      "[a'; touch x; ']",
    ]);
    // ~ is the home folder; a folder that is not there falls back to it.
    expect((await run('n', '~')).last, '[${home.path}]');
    expect((await run('n', '/no/such/folder')).last, '[${home.path}]');
    Directory('${home.path}/dev').createSync();
    expect((await run('n', '~/dev')).last, '[${home.path}/dev]');
  });

  testWidgets('the bar folds and unfolds the terminal; the pty is opened once, '
      'at the size the view had, and closing the view hangs up', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 700);
    addTearDown(tester.view.reset);
    final out = StreamController<Uint8List>();
    final opened = <(String, int, int)>[];
    var closed = 0;
    final written = <String>[];
    Widget app({bool show = true}) => MaterialApp(
      theme: jeanshTheme(TermulPalette.paper),
      home: Scaffold(
        body: show
            ? AgentTerminal(
                workspace: const Workspace(id: 'blur', name: 'blur'),
                project: const AgentProject(
                  id: 'svc',
                  name: 'svc',
                  path: '/srv/svc',
                ),
                tab: const AgentTab(id: 'svc-main', name: 'main'),
                open: (command, cols, rows) async {
                  opened.add((command, cols, rows));
                  return (
                    output: out.stream,
                    write: (Uint8List d) => written.add(utf8.decode(d)),
                    close: () => closed++,
                  );
                },
              )
            : const SizedBox(),
      ),
    );
    await tester.pumpWidget(app());
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('tmux ade-blur-svc-main'), findsOneWidget);
    expect(opened, hasLength(1));
    expect(opened.single.$1, contains("'ade-blur-svc-main'"));
    expect(opened.single.$1, contains("'/srv/svc'"));
    expect(opened.single.$2, greaterThan(20));

    out.add(utf8.encode('hello from tmux\r\n'));
    await tester.pump(const Duration(milliseconds: 50));

    // Folded: nothing is closed, the view just goes; unfolded: no second open.
    await tester.tap(find.byKey(const ValueKey('agent-terminal-bar')));
    await tester.pump(const Duration(milliseconds: 50));
    expect(closed, 0);
    await tester.tap(find.byKey(const ValueKey('agent-terminal-bar')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(opened, hasLength(1));

    await tester.pumpWidget(app(show: false));
    expect(closed, 1);
    unawaited(out.close());
  });

  testWidgets('folded at the start, nothing is opened on the host', (
    tester,
  ) async {
    var opens = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: jeanshTheme(TermulPalette.paper),
        home: Scaffold(
          body: AgentTerminal(
            workspace: const Workspace(id: 'w', name: 'w'),
            project: const AgentProject(id: 'p', name: 'p', path: '/p'),
            tab: const AgentTab(id: 'p-a', name: 'a'),
            startOpen: false,
            open: (c, cols, rows) async {
              opens++;
              throw StateError('not wanted');
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(opens, 0);
    expect(find.textContaining('tmux ade-w-p-a'), findsOneWidget);
  });
}
