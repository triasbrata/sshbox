import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/session/duplicate_command.dart';
import 'package:sshbox/src/session/session_manager.dart';

void main() {
  group('the foreground script, read back', () {
    test('an exact command line is its arguments, spaces and all', () {
      final read = parseForegroundScript([
        'Last login: today',
        'sshbox\t42\t0\tpython3\t/tmp/a b\t'
            'python3\u0001-c\u0001import time; time.sleep(9)\u0001--flag\u0001\t1',
      ])!;
      expect(read.pid, 42);
      expect(read.shellInForeground, isFalse);
      expect(read.program, 'python3');
      expect(read.cwd, '/tmp/a b');
      expect(read.exact, isTrue);
      expect(read.argv, [
        'python3',
        '-c',
        'import time; time.sleep(9)',
        '--flag',
      ]);
    });

    test('a line from a host that sends five fields has no command', () {
      final read = parseForegroundScript(['sshbox\t42\t1\tbash\t/home/me'])!;
      expect(read.argv, isNull);
      expect(read.exact, isFalse);
      expect(read.shellInForeground, isTrue);
    });

    test('ps output is one string, not exact, with no control bytes', () {
      final read = parseForegroundScript([
        'sshbox\t7\t0\tvim\t/Users/me\tvim a\u0002b.txt\t0',
      ])!;
      expect(read.argv, ['vim a b.txt']);
      expect(read.exact, isFalse);
    });

    test('nothing, or a short line, says nothing', () {
      expect(parseForegroundScript(['chatter']), isNull);
      expect(parseForegroundScript(['sshbox\t42\t1']), isNull);
    });

    test('a newline or tab in an argument leaves a control in it', () {
      final read = parseForegroundScript([
        'sshbox\t42\t0\tx\t/tmp\tx\u0001a\u0002b\u0001\t1',
      ])!;
      expect(hasControl(commandLine(read.argv!)), isTrue);
    });
  });

  group('quoting', () {
    test('plain words stay bare, the rest is one word', () {
      expect(quoteArg('--flag=a,b'), '--flag=a,b');
      expect(quoteArg('a b'), "'a b'");
      expect(quoteArg("it's"), r"'it'\''s'");
      expect(quoteArg(''), "''");
      expect(
        commandLine(['python3', '-c', 'import time; time.sleep(9)']),
        "python3 -c 'import time; time.sleep(9)'",
      );
    });

    test('a real shell sees exactly the arguments and the folder', () async {
      final dir = Directory.systemTemp.createTempSync("it's a b \$(touch x) ");
      addTearDown(() => dir.deleteSync(recursive: true));
      final argv = [
        'printf',
        '%s|',
        'a b',
        "it's",
        r'$(touch pwned)',
        '`touch pwned2`',
        '; touch pwned3',
        '',
      ];
      final input = duplicateInput(
        cwd: dir.path,
        command: commandLine([
          'sh',
          '-c',
          r'pwd; printf "%s|" "$@"',
          'x',
          ...argv.skip(2),
        ]),
      )!;
      final result = await Process.run('sh', ['-c', input]);
      final lines = (result.stdout as String).split('\n');
      expect(
        Directory(lines.first).resolveSymbolicLinksSync(),
        dir.resolveSymbolicLinksSync(),
      );
      expect(
        lines[1],
        "a b|it's|\$(touch pwned)|`touch pwned2`|; touch pwned3||",
      );
      expect(File('${dir.path}/pwned').existsSync(), isFalse);
      expect(File('${dir.path}/pwned2').existsSync(), isFalse);
      expect(File('${dir.path}/pwned3').existsSync(), isFalse);
    });
  });

  group('duplicateInput', () {
    test('goes to the folder, and runs the command only if that worked', () {
      expect(duplicateInput(cwd: '/tmp/a b'), "cd '/tmp/a b'\n");
      expect(
        duplicateInput(cwd: '/srv', command: 'claude --model x'),
        'cd /srv && claude --model x\n',
      );
      expect(duplicateInput(cwd: '/srv', command: '  '), 'cd /srv\n');
    });

    test('types nothing for a control character in either', () {
      expect(duplicateInput(cwd: '/x\u0015touch pwned #'), isNull);
      expect(duplicateInput(cwd: '/x', command: 'a\nb'), isNull);
      expect(duplicateInput(cwd: '/x', command: 'a\u001bb'), isNull);
    });
  });

  group('Claude Code is never resumed into a second tab', () {
    test('--resume with its id, -r, --resume=, --continue and -c go', () {
      final r = stripResume([
        'claude',
        '--resume',
        'abc-123',
        '--model',
        'opus',
      ]);
      expect(r.argv, ['claude', '--model', 'opus']);
      expect(r.dropped, isTrue);
      expect(stripResume(['/home/me/.local/bin/claude', '-r', 'abc']).argv, [
        '/home/me/.local/bin/claude',
      ]);
      expect(stripResume(['claude', '--resume=abc', 'hi']).argv, [
        'claude',
        'hi',
      ]);
      expect(stripResume(['claude', '-c']).dropped, isTrue);
      expect(stripResume(['claude', '--continue', '--x']).argv, [
        'claude',
        '--x',
      ]);
    });

    test('--resume with no id keeps the next flag', () {
      expect(stripResume(['claude', '--resume', '--model', 'x']).argv, [
        'claude',
        '--model',
        'x',
      ]);
    });

    test('nothing else is touched', () {
      final argv = ['python3', '-c', 'x', '--resume', 'abc'];
      expect(stripResume(argv).argv, argv);
      expect(stripResume(argv).dropped, isFalse);
      final same = stripResume(['claude', '--model', 'x']);
      expect(same.argv, ['claude', '--model', 'x']);
      expect(same.dropped, isFalse);
      expect(stripResume([]).dropped, isFalse);
    });

    test('programName is argv[0] without its folder', () {
      expect(programName(['/usr/bin/python3', 'x']), 'python3');
      expect(programName([]), '');
    });
  });

  test('the host script is valid sh', () async {
    final dir = Directory.systemTemp.createTempSync('dup_script');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/probe.sh')
      ..writeAsStringSync(LiveSession.foregroundScriptForTest);
    final result = await Process.run('sh', ['-n', file.path]);
    expect(result.stderr, '');
    expect(result.exitCode, 0);
  });
}
