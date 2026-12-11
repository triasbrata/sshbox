import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_terminals.dart';

void main() {
  group('the list', () {
    test('keeps this project\'s sessions by number, with their titles, and '
        'nothing that only looks like them', () {
      const out = '''
ade-blur-svc-2 build server
ade-blur-svc-1 
ade-blur-svc-10 
ade-blur-svc-x 
ade-blur-svc-01 
ade-blur-svc-api-1 
ade-blur-media-1 
ade-other-svc-1 
work
''';
      final tabs = parseTerminalList(out, 'blur', 'svc');
      expect([for (final t in tabs) t.n], [1, 2, 10]);
      expect(
        [for (final t in tabs) t.label],
        ['Terminal 1', 'build server', 'Terminal 10'],
      );
      expect(tabs.first.session, 'ade-blur-svc-1');
      expect(parseTerminalList(out, 'blur', 'media').single.n, 1);
      expect(parseTerminalList('', 'blur', 'svc'), isEmpty);
    });

    test('a shell at its prompt is not busy, anything else is', () {
      expect(terminalIsBusy('zsh\n'), isFalse);
      expect(terminalIsBusy('bash\nfish\n'), isFalse);
      expect(terminalIsBusy('zsh\nvim\n'), isTrue);
      expect(terminalIsBusy('node\n'), isTrue);
      expect(terminalIsBusy(''), isFalse);
    });
  });

  group('against a real tmux on a private server', () {
    final tmux = Process.runSync('which', ['tmux']).exitCode == 0;
    late Directory dir;
    late Map<String, String> env;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('agent-tmux');
      Directory('${dir.path}/home/proj').createSync(recursive: true);
      Directory('${dir.path}/sock').createSync();
      // Its own server: TMUX_TMPDIR names the folder the socket is in.
      env = {
        'TMUX_TMPDIR': '${dir.path}/sock',
        'HOME': '${dir.path}/home',
        'PATH': Platform.environment['PATH']!,
        'SHELL': '/bin/sh',
      };
    });
    tearDown(() {
      if (tmux) {
        Process.runSync('tmux', ['kill-server'], environment: env);
      }
      dir.deleteSync(recursive: true);
    });

    Future<String> run(String command) async {
      final r = await Process.run('sh', ['-c', command], environment: env);
      return '${r.stdout}${r.stderr}';
    }

    test(
      'make, list, rename, busy and kill, from folders with odd names',
      () async {
        final weird = Directory("${dir.path}/home/it's a \$(touch pwned) dir")
          ..createSync();
        final terminals = AgentTerminals(run, 'blur', 'svc', weird.path);
        await terminals.refresh();
        expect(terminals.tabs, isEmpty);
        await terminals.ensureOne();
        expect(terminals.tabs.single.n, 1);
        expect(terminals.selected, 1);
        final second = await terminals.add();
        expect(second!.n, 2);
        expect(terminals.tabs.map((t) => t.n), [1, 2]);
        expect(terminals.selected, 2);
        // A session of the user's own, and another project's, are not tabs.
        await run('tmux new-session -d -s work');
        await run('tmux new-session -d -s ade-blur-media-1');
        await terminals.refresh();
        expect(terminals.tabs.map((t) => t.n), [1, 2]);
        expect(File('${dir.path}/pwned').existsSync(), isFalse);
        expect(File('${weird.path}/pwned').existsSync(), isFalse);

        // Its folder: the session started there.
        final pwd = await run(
          'tmux list-panes -s -t =ade-blur-svc-1: -F "#{pane_current_path}"',
        );
        expect(pwd.trim(), contains("it's a"));

        await terminals.rename(terminals.tabs.first, "build 'it' \$HOME");
        expect(terminals.tabs.first.label, "build 'it' \$HOME");
        await terminals.rename(terminals.tabs.first, '');
        expect(terminals.tabs.first.label, 'Terminal 1');

        // A shell at its prompt is idle; a running program is not.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(await terminals.busy(terminals.tabs.first), isFalse);
        await run('tmux send-keys -t =ade-blur-svc-2: "sleep 30" Enter');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(await terminals.busy(terminals.tabs.last), isTrue);

        await terminals.close(terminals.tabs.last);
        expect(terminals.tabs.map((t) => t.n), [1]);
        expect(terminals.selected, 1);
        // Numbers go on after the highest, not into the gap.
        expect((await terminals.add())!.n, 2);
        // The other sessions were not touched.
        final left = await run('tmux list-sessions -F "#{session_name}"');
        expect(left, contains('work'));
        expect(left, contains('ade-blur-media-1'));
        terminals.dispose();
      },
      skip: tmux ? false : 'no tmux here',
    );
  });
}
