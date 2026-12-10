import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/clipboard_terminal.dart';
import 'package:sshbox/src/session/duplicate_command.dart';
import 'package:sshbox/src/session/local_process.dart';
import 'package:sshbox/src/session/pane_record.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/session/tmux.dart';
import 'package:sshbox/src/telemetry/app_log.dart';
import 'package:sshbox/src/ui/terminal_paste.dart'
    show isShellCommand, pastePath;
import 'package:xterm2/xterm.dart';

/// Where tmux may live: Homebrew on Apple silicon puts it in /opt/homebrew/bin,
/// which a bare environment's PATH would otherwise miss.
const _path = '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin';

/// Runs what a tab runs on its host, here, the way an SSH exec channel runs
/// it: no tty, a bare environment, and a tmux server of its own under [dir]
/// so the machine's own sessions are never touched.
///
/// `exec`, so the process is tmux's client itself and closing the channel
/// ends it, as sshd closing a channel does. Killing a shell in front of it
/// instead left the client running, attached, and the server with it.
///
/// [environment] is whatever else the channel brought, as the device's
/// variables come with it.
///
/// HOME is [dir] too: the attach prunes pane records under HOME against the
/// panes of the server it asks, which here is the test's own, so under the
/// real HOME it would take the machine's own records for gone.
Future<(Process, CommandChannel)> _start(
  String name,
  Directory dir, {
  String path = _path,
  Map<String, String> environment = const {},
}) async {
  final process = await Process.start(
    '/bin/sh',
    ['-c', 'exec ${TmuxSession.command(name)}'],
    environment: {
      'HOME': dir.path,
      'PATH': path,
      'SHELL': '/bin/sh',
      'TMUX_TMPDIR': dir.path,
      ...environment,
    },
    includeParentEnvironment: false,
  );
  // Written to after tmux has gone only by a test that is already failing.
  unawaited(process.stdin.done.catchError((Object _) {}));
  final CommandChannel channel = (
    output: process.stdout.map(Uint8List.fromList),
    write: process.stdin.add,
    close: process.kill,
  );
  return (process, channel);
}

/// Runs tmux against the test's own server, and only that one. Never with
/// the parent's environment: inside tmux, `$TMUX` would point this at the
/// server the tests are running in.
Future<ProcessResult> _tmux(Directory dir, List<String> args) => Process.run(
  'tmux',
  args,
  environment: {'PATH': _path, 'TMUX_TMPDIR': dir.path},
  includeParentEnvironment: false,
);

/// Waits for [condition], and on giving up says what [state] was then.
Future<void> _until(
  bool Function() condition, [
  String Function()? state,
]) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(state == null ? 'timed out' : 'timed out: ${state()}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

TmuxSession _session(
  String name,
  CommandChannel channel, {
  bool record = false,
}) => TmuxSession(
  name: name,
  channel: channel,
  newTerminal: ClipboardTerminal.new,
  transform: (data) => data,
  onChanged: () {},
  onEnded: () {},
  size: (60, 20),
  record: record,
);

String _text(TmuxPane pane) => pane.terminal.buffer.getText();

void main() {
  final hasTmux =
      Process.runSync('sh', ['-c', 'command -v tmux']).exitCode == 0;
  // Where a host's tmux is looked for off PATH, in this machine's own tree.
  final tmuxInPlace = [
    '/opt/homebrew/bin/tmux',
    '/usr/local/bin/tmux',
    '/opt/local/bin/tmux',
    '/home/linuxbrew/.linuxbrew/bin/tmux',
    '/run/current-system/sw/bin/tmux',
    '/snap/bin/tmux',
  ].where((path) => File(path).existsSync()).firstOrNull;
  late Directory dir;

  setUp(() async => dir = await Directory.systemTemp.createTemp('sshbox-tmux'));
  tearDown(() async {
    if (hasTmux) await _tmux(dir, ['kill-server']);
    // A pane's shell may still be writing as it goes: bash, which is macOS's
    // sh, saves its history into HOME on the hangup, and kill-server has
    // returned by then.
    for (var tries = 0; ; tries++) {
      try {
        await dir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (tries == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  test(
    'Duplicate session reads a pane\'s foreground command: the pane\'s pid '
    'and the host script, from a real tmux pane',
    () async {
      const name = 'sshbox-dup';
      final (process, channel) = await _start(name, dir);
      final tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(() => tmux.panes.length == 1);
      final pid = await tmux.panePid();
      expect(pid, isNotNull);
      expect(pid, greaterThan(1));

      Future<ForegroundReading?> read() async {
        final result = await Process.run(
          'sh',
          ['-c', LiveSession.foregroundScriptForTest, 'sh', '$pid'],
          environment: {'PATH': _path},
          includeParentEnvironment: false,
        );
        return parseForegroundScript((result.stdout as String).split('\n'));
      }

      // At its prompt: the shell holds the terminal.
      ForegroundReading? seen;
      for (var i = 0; i < 100; i++) {
        seen = await read();
        if (seen != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(seen?.shellInForeground, isTrue);

      // The `;` keeps sh from replacing itself with sleep.
      tmux.send("sh -c 'sleep 987; :' dup --flag 'a b'\r");
      for (var i = 0; i < 100; i++) {
        seen = await read();
        if (seen != null && !seen.shellInForeground) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(seen?.shellInForeground, isFalse);
      expect(seen?.program, 'sh');
      if (seen!.exact) {
        // /proc: the exact words, spaces and all.
        expect(seen.argv, ['sh', '-c', 'sleep 987; :', 'dup', '--flag', 'a b']);
      } else {
        // ps, where there is no /proc: one string, never run unasked.
        expect(seen.argv!.single, contains('sleep 987'));
        expect(seen.argv!.single, contains('--flag'));
      }
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
    },
    skip: hasTmux ? false : 'tmux is not installed here',
  );

  test(
    'a local pane\'s foreground job is read from the kernel: exact argv and '
    'folder, where ps could only join the arguments',
    () async {
      const name = 'sshbox-native';
      final folder = Directory('${dir.path}/a b')..createSync();
      final (process, channel) = await _start(name, dir);
      final tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(() => tmux.panes.length == 1);
      final pid = (await tmux.panePid())!;

      ForegroundReading? seen;
      for (var i = 0; i < 100; i++) {
        seen = readLocalForeground(pid);
        if (seen != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(seen?.shellInForeground, isTrue);
      expect(seen?.argv, isNull);

      tmux.send(
        "cd '${folder.path}' && sh -c 'sleep 987; :' dup --flag 'a b' ''\r",
      );
      for (var i = 0; i < 100; i++) {
        seen = readLocalForeground(pid);
        if (seen != null && !seen.shellInForeground) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(seen?.shellInForeground, isFalse);
      expect(seen?.exact, isTrue);
      expect(seen?.argv, [
        'sh',
        '-c',
        'sleep 987; :',
        'dup',
        '--flag',
        'a b',
        '',
      ]);
      expect(
        Directory(seen!.cwd).resolveSymbolicLinksSync(),
        folder.resolveSymbolicLinksSync(),
      );
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
    },
    skip: !hasTmux
        ? 'tmux is not installed here'
        : (Platform.isMacOS || Platform.isLinux
              ? false
              : 'no native reader on this OS'),
  );

  test(
    'splits, types, reattaches to the same panes, and ends with the tab',
    () async {
      const name = 'sshbox-live';
      var (process, channel) = await _start(name, dir);
      var tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(
        () => tmux.panes.length == 1,
        () => '${tmux.panes.length} panes',
      );
      final first = tmux.panes.single;
      expect((first.terminal.viewWidth, first.terminal.viewHeight), (60, 20));

      tmux.send('echo sshbox-was-here\r');
      await _until(
        () => 'sshbox-was-here'.allMatches(_text(first)).length >= 2,
      );

      await tmux.split(sideBySide: true);
      await _until(() => tmux.panes.length == 2);
      expect(tmux.layout!.sideBySide, isTrue);
      final [left, right] = tmux.panes;
      expect(left.cells.width + 1 + right.cells.width, 60);
      // tmux focuses the pane it made.
      await _until(() => tmux.focused == right);

      // A border dragged: tmux itself resizes, and its %layout-change is
      // what the tab draws.
      tmux.resizeSplit(tmux.layout!, 1, 20);
      await _until(
        () => left.cells.width == 20,
        () => '${left.cells.width} columns',
      );
      final width = await _tmux(dir, [
        'display',
        '-p',
        '-t',
        '%${left.id}',
        '#{pane_width}',
      ]);
      expect((width.stdout as String).trim(), '20');
      expect(right.cells.width, 60 - 20 - 1);

      tmux.focus(left);
      // The pane's shell, sitting at its prompt, somewhere real.
      final foreground = await tmux.foreground();
      expect(foreground?.shellInForeground, isTrue);
      expect(foreground!.program, isNotEmpty);
      expect(Directory(foreground.cwd).existsSync(), isTrue);

      // A dropped connection: the channel goes, the session stays.
      tmux.dispose();
      await process.exitCode;
      (process, channel) = await _start(name, dir);
      tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(
        () =>
            tmux.panes.length == 2 &&
            _text(tmux.panes.first).contains('sshbox-was-here'),
      );

      // Closing the tab.
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
      final gone = await _tmux(dir, ['has-session', '-t', name]);
      expect(gone.exitCode, isNot(0));
    },
    skip: hasTmux ? false : 'tmux is not installed here',
  );

  test(
    'a split asked the moment tmux attaches waits for the pane and then '
    'happens (#476), and a split before any pane is known does nothing',
    () async {
      const name = 'sshbox-early';
      final (process, channel) = await _start(name, dir);
      final tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      expect(await tmux.waitForPane(), isTrue);
      await tmux.split(sideBySide: true);
      await _until(
        () => tmux.panes.length == 2,
        () => '${tmux.panes.length} panes',
      );
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
      // One that has gone and shows no pane is given up on, not waited for,
      // and a split asked of it says so instead of doing nothing.
      expect(tmux.focused, isNull);
      {
        expect(
          await tmux.waitForPane(timeout: const Duration(milliseconds: 100)),
          isFalse,
        );
        await expectLater(
          tmux.split(sideBySide: true),
          throwsA(isA<TmuxException>()),
        );
      }
    },
    skip: hasTmux ? false : 'tmux is not installed here',
  );

  test(
    'a pane moved left by tmux can be moved right again, from the layout '
    'tmux reports after the first move',
    () async {
      const name = 'sshbox-back';
      final (process, channel) = await _start(name, dir);
      final tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(() => tmux.panes.length == 1);
      await tmux.split(sideBySide: true);
      await _until(() => tmux.panes.length == 2);
      final [a, b] = tmux.panes;
      await _until(() => tmux.focused == b);
      await tmux.movePane(PaneDirection.left);
      await _until(
        () => b.cells.x < a.cells.x,
        () => '${b.cells.x} ${a.cells.x}',
      );
      expect(tmux.focused, b);
      await tmux.movePane(PaneDirection.right);
      await _until(
        () => a.cells.x < b.cells.x,
        () => 'after right: a ${a.cells.x} b ${b.cells.x}',
      );
      expect(tmux.focused, b);
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
    },
    skip: hasTmux ? false : 'tmux is not installed here',
  );

  test('a pane is closed alone, moved by tmux itself, and dropped beside '
      'another, tmux and the tab agreeing on the layout', () async {
    const name = 'sshbox-move';
    final (process, channel) = await _start(name, dir);
    final tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(() => tmux.panes.length == 1);
    await tmux.split(sideBySide: true);
    await _until(() => tmux.panes.length == 2);
    await tmux.split(sideBySide: false);
    await _until(() => tmux.panes.length == 3);
    // A on the left, B above C on the right.
    final [a, b, c] = tmux.panes;
    expect(a.cells.x, 0);
    expect(b.cells.x, greaterThan(0));
    expect(c.cells.y, greaterThan(b.cells.y));

    // Neighbours as the layout has them.
    expect(tmux.paneToward(a, PaneDirection.right), b);
    expect(tmux.paneToward(a, PaneDirection.left), isNull);
    expect(tmux.paneToward(a, PaneDirection.up), isNull);
    expect(tmux.paneToward(b, PaneDirection.down), c);
    expect(tmux.paneToward(c, PaneDirection.up), b);
    expect(tmux.paneToward(c, PaneDirection.left), a);
    expect(tmux.paneToward(c, PaneDirection.right), isNull);

    Future<List<String>> order() async {
      final reply = await _tmux(dir, [
        'list-panes',
        '-F',
        '#{pane_id} #{pane_left} #{pane_top}',
      ]);
      return (reply.stdout as String)
          .trim()
          .split('\n')
          .map((line) => line.trim())
          .toList();
    }

    // Moving the focused pane (tmux focused C, the newest) up swaps it with
    // B; C keeps the focus.
    await _until(() => tmux.focused == c);
    await tmux.movePane(PaneDirection.up);
    await _until(() => c.cells.y < b.cells.y, () => '${c.cells} ${b.cells}');
    expect(tmux.focused, c);
    final active = await _tmux(dir, ['display', '-p', '#{pane_id}']);
    expect((active.stdout as String).trim(), '%${c.id}');
    // Nowhere to go: nothing happens, and tmux is not asked.
    await tmux.movePane(PaneDirection.right);
    expect(c.cells.y, lessThan(b.cells.y));

    // Dropped on A's left edge, B goes before A, side by side, a column of
    // its own, and the layout tmux reports is the one drawn.
    await tmux.dropPane(b, a, PaneDirection.left);
    await _until(() => b.cells.x < a.cells.x, () => '${b.cells} ${a.cells}');
    expect(b.cells.height, a.cells.height);
    expect(tmux.focused, b);
    expect(tmux.panes.length, 3);

    // The middle swaps the two.
    final before = (b.cells.x, a.cells.x);
    await tmux.dropPane(b, a, null);
    await _until(() => b.cells.x == before.$2 && a.cells.x == before.$1);

    // Dropped on a top edge, it stacks above.
    await tmux.dropPane(a, c, PaneDirection.up);
    await _until(
      () => a.cells.x == c.cells.x && a.cells.y < c.cells.y,
      () => '${a.cells} ${c.cells}',
    );
    // Onto itself: nothing.
    await tmux.dropPane(a, a, null);
    expect((await order()).length, 3);

    // One pane closed by its own id, not the focused one, and what the
    // tab holds follows tmux.
    await tmux.closePane(c);
    await _until(() => tmux.panes.length == 2);
    expect(tmux.panes.contains(c), isFalse);
    expect(
      (await order()).any((line) => line.startsWith('%${c.id} ')),
      isFalse,
    );

    // A pane at its prompt is no program running.
    final now = await tmux.foreground(a);
    expect(now?.shellInForeground, isTrue);

    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  // A pane running a stand-in for a full-screen program that asked for the
  // mouse (or, with [mouse] false, did not) and logs what it is typed.
  Future<(Process, File)> standIn(
    String name, {
    required bool mouse,
    String encoding = r'\033[?1006h',
  }) async {
    final log = File('${dir.path}/input.log');
    final (process, channel) = await _start(name, dir);
    final tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(() => tmux.panes.length == 1);
    final script = await _script(
      '${dir.path}/tui.sh',
      "printf '${mouse ? '\\033[?1000h\\033[?1002h$encoding' : ''}"
          r"\033[?1049h\033[Hstand-in up'"
          '\nstty raw -echo\ncat >> ${log.path}',
    );
    tmux.send('$script\r');
    await _until(() => tmux.panes.single.terminal.isUsingAltBuffer);
    tmux.dispose();
    await process.exitCode;
    return (process, log);
  }

  for (final mouse in [true, false]) {
    test('a pane ${mouse ? 'with' : 'without'} mouse tracking keeps it across '
        'a reattach: the wheel ${mouse ? 'reaches' : 'does not reach'} the '
        'program', () async {
      const name = 'sshbox-modes';
      final (_, log) = await standIn(name, mouse: mouse);

      // The connection comes back: a new terminal, rebuilt from a capture.
      final (process, channel) = await _start(name, dir);
      final tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(
        () => tmux.panes.length == 1 && _text(tmux.panes.single).isNotEmpty,
      );
      final terminal = tmux.panes.single.terminal;
      await _until(() => terminal.isUsingAltBuffer);
      expect(
        terminal.mouseMode,
        mouse ? MouseMode.upDownScrollDrag : MouseMode.none,
      );
      expect(
        terminal.mouseReportMode,
        mouse ? MouseReportMode.sgr : MouseReportMode.normal,
      );

      final handled = terminal.mouseInput(
        TerminalMouseButton.wheelUp,
        TerminalMouseButtonState.down,
        CellOffset(3, 4),
      );
      expect(handled, mouse);
      if (mouse) {
        await _until(
          () => log.existsSync() && log.readAsStringSync().isNotEmpty,
          () => 'nothing logged',
        );
        // SGR wheel up, column 4, row 5.
        expect(log.readAsStringSync(), '\x1b[<64;4;5M');
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(log.existsSync() ? log.readAsStringSync() : '', isEmpty);
      }
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
    }, skip: hasTmux ? false : 'tmux is not installed here');
  }

  // The UTF-8 mouse encoding (1005), when the program never asked for SGR.
  test('a pane with mouse tracking and the UTF-8 encoding keeps both across a '
      'reattach', () async {
    const name = 'sshbox-utf8';
    await standIn(name, mouse: true, encoding: r'\033[?1005h');
    final (process, channel) = await _start(name, dir);
    final tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(
      () => tmux.panes.length == 1 && _text(tmux.panes.single).isNotEmpty,
    );
    final terminal = tmux.panes.single.terminal;
    await _until(() => terminal.isUsingAltBuffer);
    expect(terminal.mouseMode, MouseMode.upDownScrollDrag);
    expect(terminal.mouseReportMode, MouseReportMode.utf);
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  // A paste into a pane that asked for bracketed paste (2004) is bracketed
  // after a reattach too, and a paste into one that did not never is: the
  // terminal's own flag is rebuilt from a capture, which holds no modes, and
  // an unbracketed multi-line paste into Claude Code submits its first line.
  for (final asked in [true, false]) {
    test(
      'a paste into a pane that ${asked ? 'asked for' : 'never asked for'} '
      'bracketed paste is ${asked ? '' : 'not '}bracketed after a reattach',
      () async {
        const name = 'sshbox-paste';
        final log = File('${dir.path}/paste.log');
        var (process, channel) = await _start(name, dir);
        var tmux = _session(name, channel);
        expect(await tmux.attached, isTrue);
        await _until(() => tmux.panes.length == 1);
        final script = await _script(
          '${dir.path}/paste.sh',
          "printf '${asked ? r'\033[?2004h' : ''}\\033[?1049h'\n"
              'stty raw -echo\ndd bs=1 of=${log.path} 2>/dev/null',
        );
        tmux.send('$script\r');
        await _until(() => tmux.panes.single.terminal.isUsingAltBuffer);
        tmux.dispose();
        await process.exitCode;

        (process, channel) = await _start(name, dir);
        tmux = _session(name, channel);
        expect(await tmux.attached, isTrue);
        await _until(
          () => tmux.panes.length == 1 && _text(tmux.panes.single).isNotEmpty,
        );
        final terminal = tmux.panes.single.terminal;
        await _until(() => terminal.isUsingAltBuffer);
        // Syntax of tmux's own arguments, and non-ASCII, which must arrive as
        // they were.
        const text = 'first "line" \$HOME \\n it\'s;\nsecond café 🚀 #{x}';
        terminal.paste(text);
        await _until(
          () => log.existsSync() && log.readAsStringSync().contains('#{x}'),
          () => 'logged ${log.existsSync() ? log.readAsStringSync() : '-'}',
        );
        final got = log.readAsStringSync();
        expect(got.contains('\x1b[200~'), asked, reason: got);
        expect(got.contains('\x1b[201~'), asked, reason: got);
        // The terminal, rebuilt, does not know the pane asked, so its text
        // already has its line breaks as CR.
        expect(
          got.replaceAll(RegExp(r'\x1b\[20[01]~'), ''),
          text.replaceAll('\n', '\r'),
        );
        await tmux.kill();
        await process.exitCode.timeout(const Duration(seconds: 5));
        tmux.dispose();
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );
  }

  // A tap on a pane asks tmux again what mouse modes it holds, and puts the
  // local terminal right if it differs: the wheel that stopped reaching
  // Claude Code, or a mode that stuck after the program let go of it.
  Future<(Process, TmuxSession, TmuxPane, File)> reattached(
    String name, {
    required bool mouse,
  }) async {
    final (_, log) = await standIn(name, mouse: mouse);
    final (process, channel) = await _start(name, dir);
    final tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(
      () => tmux.panes.length == 1 && _text(tmux.panes.single).isNotEmpty,
    );
    await _until(() => tmux.panes.single.terminal.isUsingAltBuffer);
    return (process, tmux, tmux.panes.single, log);
  }

  String logSince(int mark) => appLog.current.split('\n').skip(mark).join('\n');

  test('a tap puts a lost mouse mode back, so the wheel reaches the '
      'program again, and says so in the log', () async {
    const name = 'sshbox-resync-lost';
    final (process, tmux, pane, log) = await reattached(name, mouse: true);
    final mark = appLog.length;

    // The local terminal lost it: output dropped around a reconnect.
    pane.terminal.write('\x1b[?1000l\x1b[?1002l\x1b[?1006l');
    expect(pane.terminal.mouseMode, MouseMode.none);

    await tmux.resyncModes(pane);

    expect(pane.terminal.mouseMode, MouseMode.upDownScrollDrag);
    expect(pane.terminal.mouseReportMode, MouseReportMode.sgr);
    expect(
      pane.terminal.mouseInput(
        TerminalMouseButton.wheelUp,
        TerminalMouseButtonState.down,
        CellOffset(3, 4),
      ),
      isTrue,
    );
    await _until(
      () => log.existsSync() && log.readAsStringSync().isNotEmpty,
      () => 'nothing logged',
    );
    expect(log.readAsStringSync(), '\x1b[<64;4;5M');
    // Said, by pane and mode names, with both sides.
    final said = logSince(mark);
    expect(said, contains('tmux: pane %${pane.id} modes differed (tap)'));
    expect(
      said,
      contains('tmux upDownScrollDrag/sgr alt, here none/normal alt'),
    );
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  test('a tap takes away a mouse mode tmux no longer holds, so the wheel '
      'scrolls again, and nothing is sent to the program', () async {
    const name = 'sshbox-resync-stuck';
    final (process, tmux, pane, log) = await reattached(name, mouse: false);
    final mark = appLog.length;

    // Stuck on here: the program let go of it while we did not hear.
    pane.terminal.write('\x1b[?1002h\x1b[?1006h');
    expect(pane.terminal.mouseMode, MouseMode.upDownScrollDrag);

    await tmux.resyncModes(pane);

    expect(pane.terminal.mouseMode, MouseMode.none);
    expect(pane.terminal.mouseReportMode, MouseReportMode.normal);
    expect(
      pane.terminal.mouseInput(
        TerminalMouseButton.wheelUp,
        TerminalMouseButtonState.down,
        CellOffset(3, 4),
      ),
      isFalse,
    );
    // The replay is into the local terminal alone: the program read nothing.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(log.existsSync() ? log.readAsStringSync() : '', isEmpty);
    expect(logSince(mark), contains('modes differed (tap), put right'));
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  // The app was inactive or the machine asleep while a pane's output was
  // dropped: nobody taps a pane that will not scroll, so the resume checks.
  for (final lost in [true, false]) {
    test(
      'a mode ${lost ? 'lost' : 'stuck'} while the app was away is put right '
      'on resume, without a tap',
      () async {
        final name = 'sshbox-resync-resume-${lost ? 'lost' : 'stuck'}';
        final (process, tmux, pane, log) = await reattached(name, mouse: lost);
        final mark = appLog.length;

        if (lost) {
          pane.terminal.write('\x1b[?1000l\x1b[?1002l\x1b[?1006l');
          expect(pane.terminal.mouseMode, MouseMode.none);
        } else {
          pane.terminal.write('\x1b[?1000h\x1b[?1006h');
          expect(pane.terminal.mouseMode, MouseMode.upDownScroll);
        }
        await tmux.resyncAllModes();

        expect(
          pane.terminal.mouseMode,
          lost ? MouseMode.upDownScrollDrag : MouseMode.none,
        );
        expect(
          pane.terminal.mouseReportMode,
          lost ? MouseReportMode.sgr : MouseReportMode.normal,
        );
        final said = logSince(mark);
        expect(
          said,
          contains('tmux: pane %${pane.id} modes differed (resume), put right'),
        );
        expect(said, isNot(contains('(tap)')));
        expect(said, isNot(contains('modes agree')));
        // Into the local terminal alone: the program read nothing.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(log.existsSync() ? log.readAsStringSync() : '', isEmpty);
        await tmux.kill();
        await process.exitCode.timeout(const Duration(seconds: 5));
        tmux.dispose();
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );
  }

  test('a tap that finds the modes right changes nothing and is logged once '
      'in a while, and taps in a run ask tmux once', () async {
    const name = 'sshbox-resync-agree';
    final (process, tmux, pane, _) = await reattached(name, mouse: true);
    final mark = appLog.length;

    await tmux.resyncModes(pane);
    // A run of taps: the second is not asked at all.
    await tmux.resyncModes(pane);
    await Future<void>.delayed(
      TmuxSession.resyncEvery + const Duration(milliseconds: 50),
    );
    // Asked again, found right again, but said already.
    await tmux.resyncModes(pane);

    expect(pane.terminal.mouseMode, MouseMode.upDownScrollDrag);
    final said = logSince(mark)
        .split('\n')
        .where((line) => line.contains('modes agree (tap)'))
        .toList();
    expect(said, hasLength(1));
    expect(said.single, contains('tmux upDownScrollDrag/sgr alt'));
    expect(logSince(mark), isNot(contains('differed')));
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  test('a mode the pane changes while tmux is being asked is newer than the '
      'answer and is left alone', () async {
    const name = 'sshbox-resync-race';
    final (process, tmux, pane, _) = await reattached(name, mouse: true);
    final mark = appLog.length;

    final check = tmux.resyncModes(pane);
    // The program turns the mouse off on its own, as the reply is on its way.
    pane.terminal.write('\x1b[?1000l\x1b[?1002l\x1b[?1006l');
    await check;

    expect(pane.terminal.mouseMode, MouseMode.none, reason: 'not overwritten');
    expect(logSince(mark), contains('modes changed while checked'));
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  test('the fill of a pane says what it gave the terminal', () async {
    const name = 'sshbox-resync-fill';
    final mark = appLog.length;
    final (process, tmux, pane, _) = await reattached(name, mouse: true);
    expect(
      logSince(mark),
      contains(
        'tmux: pane %${pane.id} filled: upDownScrollDrag/sgr alt, now here '
        'upDownScrollDrag/sgr',
      ),
    );
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  // The picture paste, drop and key-bar upload end in pastePath. After a
  // reattach the terminal's own flag is off, so it must hand the path to
  // tmux, which brackets it only for a pane that asked: [Image #N] for
  // Claude Code, a plain path for a shell.
  for (final asked in [true, false]) {
    test('a file path pasted through pastePath into a pane that '
        '${asked ? 'asked for' : 'never asked for'} bracketed paste is '
        '${asked ? '' : 'not '}bracketed after a reattach', () async {
      const name = 'sshbox-pastepath';
      final log = File('${dir.path}/pastepath.log');
      var (process, channel) = await _start(name, dir);
      var tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(() => tmux.panes.length == 1);
      final script = await _script(
        '${dir.path}/pastepath.sh',
        "printf '${asked ? r'\033[?2004h' : ''}\\033[?1049h'\n"
            'stty raw -echo\ndd bs=1 of=${log.path} 2>/dev/null',
      );
      tmux.send('$script\r');
      await _until(() => tmux.panes.single.terminal.isUsingAltBuffer);
      tmux.dispose();
      await process.exitCode;

      (process, channel) = await _start(name, dir);
      tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      await _until(
        () => tmux.panes.length == 1 && _text(tmux.panes.single).isNotEmpty,
      );
      final terminal = tmux.panes.single.terminal;
      await _until(() => terminal.isUsingAltBuffer);
      expect(terminal.bracketedPasteMode, isFalse, reason: 'rebuilt flag');
      final typed = <String>[];
      pastePath(terminal, '/tmp/shot.png', tmux: true, sendRaw: typed.add);
      await _until(
        () => log.existsSync() && log.readAsStringSync().contains('.png'),
        () => 'logged ${log.existsSync() ? log.readAsStringSync() : '-'}',
      );
      final got = log.readAsStringSync();
      expect(typed, isEmpty, reason: 'never typed in a tmux tab');
      expect(got.contains('\x1b[200~'), asked, reason: got);
      expect(got.contains('\x1b[201~'), asked, reason: got);
      expect(got.replaceAll(RegExp(r'\x1b\[20[01]~'), ''), '/tmp/shot.png ');
      await tmux.kill();
      await process.exitCode.timeout(const Duration(seconds: 5));
      tmux.dispose();
    }, skip: hasTmux ? false : 'tmux is not installed here');
  }

  test('the focused pane names its foreground program', () async {
    const name = 'sshbox-cmd';
    final (process, channel) = await _start(name, dir);
    final tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(() => tmux.panes.length == 1);
    final shell = await tmux.focusedCommand();
    expect(isShellCommand(shell), isTrue, reason: '$shell');
    final script = await _script('${dir.path}/cmd.sh', 'exec sleep 30');
    tmux.send('$script\r');
    String? running;
    await _until(() {
      tmux.focusedCommand().then((c) => running = c);
      return running == 'sleep';
    }, () => 'still $running');
    expect(isShellCommand(running), isFalse);
    await tmux.kill();
    await process.exitCode.timeout(const Duration(seconds: 5));
    tmux.dispose();
  }, skip: hasTmux ? false : 'tmux is not installed here');

  test("the device's variables reach new panes, whoever started the server", () async {
    // A tmux server already running, started without them.
    await _tmux(dir, [
      'set',
      '-g',
      'default-shell',
      '/bin/sh',
      ';',
      'new-session',
      '-d',
      '-s',
      'elsewhere',
    ]);
    const name = 'sshbox-env';
    Future<(Process, CommandChannel)> start(String key) => _start(
      name,
      dir,
      environment: {'LC_SSHBOX_NOTIFY_URL': key},
    );
    // What the focused pane's shell has, and not the line typed to ask.
    Future<void> printed(TmuxSession tmux, String values) async {
      tmux.send(
        r'echo "<$LC_SSHBOX_NOTIFY_URL $FORCE_HYPERLINK>"'
        '\r',
      );
      await _until(
        () => _text(tmux.focused!).contains('<$values>'),
        () =>
            'no <$values> on the focused pane, which shows:\n'
                    '${_text(tmux.focused!).trimRight()}\n'
                    'where tmux has:\n'
                    '${Process.runSync('tmux', ['capture-pane', '-p', '-t', '%${tmux.focused!.id}'], environment: {'PATH': _path, 'TMUX_TMPDIR': dir.path}, includeParentEnvironment: false).stdout}'
                .trimRight(),
      );
    }

    var (process, channel) = await start('key-1');
    var tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(
      () => tmux.panes.length == 1,
      () => '${tmux.panes.length} panes',
    );
    await printed(tmux, 'key-1 1');

    // Back after a reconnect, with a key a reset has replaced since.
    tmux.dispose();
    await process.exitCode;
    (process, channel) = await start('key-2');
    tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(
      () => tmux.panes.length == 1,
      () => '${tmux.panes.length} panes',
    );
    await tmux.split(sideBySide: true);
    await _until(
      () => tmux.panes.length == 2 && tmux.focused == tmux.panes.last,
    );
    await printed(tmux, 'key-2 1');

    // Listed once, however often a tab attaches.
    final listed = await _tmux(dir, ['show', '-gv', 'update-environment']);
    expect('LC_SSHBOX_NOTIFY_URL'.allMatches('${listed.stdout}'), hasLength(1));
    // The push key is a file on the host, never a variable tmux copies.
    expect('${listed.stdout}', isNot(contains('LC_SSHBOX_KEY')));
    expect('${listed.stdout}', isNot(contains('LC_SSHBOX_HOST_ID')));
    // Nor the direct secret, which is a file on the host.
    expect('${listed.stdout}', isNot(contains('LC_SSHBOX_NOTIFY_SECRET')));
    expect('FORCE_HYPERLINK'.allMatches('${listed.stdout}'), hasLength(1));

    tmux.dispose();
    await process.exitCode;
  }, skip: hasTmux ? false : 'tmux is not installed here');

  test('FORCE_HYPERLINK reaches a server an earlier version listed its names '
      "on, and never the user's own session", () async {
    // A server an earlier version attached to, holding its list, and a
    // session of the user's own, which Claude Code would have write links
    // for a terminal this app knows nothing about.
    await _tmux(dir, [
      'set',
      '-g',
      'default-shell',
      '/bin/sh',
      ';',
      'set',
      '-ga',
      'update-environment',
      ' LC_SSHBOX_KEY LC_SSHBOX_HOST_ID LC_SSHBOX_NOTIFY_URL '
          'LC_SSHBOX_NOTIFY_SECRET',
      ';',
      'new-session',
      '-d',
      '-s',
      'mine',
    ]);
    const name = 'sshbox-links';
    final (process, channel) = await _start(name, dir);
    final tmux = _session(name, channel);
    expect(await tmux.attached, isTrue);
    await _until(() => tmux.panes.length == 1);
    tmux.send(
      r'echo "<$FORCE_HYPERLINK>"'
      '\r',
    );
    await _until(
      () => _text(tmux.focused!).contains('<1>'),
      () => _text(tmux.focused!).trimRight(),
    );

    // A window the user opens in their own session afterwards.
    final out = File('${dir.path}/mine.env');
    await _tmux(dir, ['new-window', '-t', '=mine', 'env > ${out.path}']);
    await _until(out.existsSync);
    await _until(() => out.readAsStringSync().contains('PATH='));
    expect(out.readAsStringSync(), isNot(contains('FORCE_HYPERLINK')));

    final listed = await _tmux(dir, ['show', '-gv', 'update-environment']);
    expect('FORCE_HYPERLINK'.allMatches('${listed.stdout}'), hasLength(1));

    tmux.dispose();
    await process.exitCode;
  }, skip: hasTmux ? false : 'tmux is not installed here');

  group('pane records', () {
    const name = 'sshbox-rec';
    // The host's home is the test's own, where the records go.
    Future<(Process, CommandChannel)> start() =>
        _start(name, dir, environment: {'HOME': dir.path});
    Directory records() => Directory('${dir.path}/${PaneRecord.dir(name)}');
    // The record as the app shows it.
    String read(String record) {
      final file = File('${records().path}/$record');
      if (!file.existsSync()) return '';
      return renderRecord(
        file.readAsBytesSync(),
        columns: 60,
        rows: 20,
      ).join('\n');
    }

    Future<String> tmuxSays(List<String> args) async =>
        '${(await _tmux(dir, args)).stdout}'.trim();
    String tmuxNow(List<String> args) =>
        '${Process.runSync('tmux', args, environment: {'PATH': _path, 'TMUX_TMPDIR': dir.path}, includeParentEnvironment: false).stdout}'
            .trim();

    test(
      'keeps what clear wiped, what came with nothing attached, and a pane '
      'split off later, in private files, and only for the app\'s session',
      () async {
        var (process, channel) = await start();
        var tmux = _session(name, channel, record: true);
        expect(await tmux.attached, isTrue);
        // One of the user's own, on the same server.
        await _tmux(dir, ['new-session', '-d', '-s', 'elsewhere']);
        await _until(() => tmux.panes.length == 1);
        final first = (await tmux.recordName(tmux.panes.single))!;
        await _until(() => File('${records().path}/$first').existsSync());

        // 1. Wiped from the pane by clear, and still in the record.
        tmux.send(
          r'echo wiped-$((6*7)); clear'
          '\r',
        );
        await _until(() => read(first).contains('wiped-42'), () => read(first));
        await _until(
          () =>
              !tmuxNow(['capture-pane', '-p', '-t', '$name:'])
                  .contains('wiped-42'),
        );
        expect(read(first), contains('wiped-42'));

        // 2. Written while nothing is attached: the phone locked.
        tmux.dispose();
        await process.exitCode;
        expect(await tmuxSays(['list-clients']), isEmpty);
        await _tmux(dir, [
          'send-keys',
          '-t',
          '$name:',
          r'echo away-$((6*7))',
          'Enter',
        ]);
        await _until(() => read(first).contains('away-42'), () => read(first));

        // 3. A pane split off later, with nothing attached either.
        await _tmux(dir, ['split-window', '-t', '$name:']);
        final panes = (await tmuxSays([
          'list-panes',
          '-s',
          '-t',
          name,
          '-F',
          '#{pid}-#{pane_id}',
        ])).split('\n');
        expect(panes, hasLength(2));
        final split = panes.last;
        await _tmux(dir, [
          'send-keys',
          '-t',
          split.split('-').last,
          r'echo split-$((6*7))',
          'Enter',
        ]);
        await _until(() => read(split).contains('split-42'), () => read(split));

        // Private: the files 0600, the app's directories 0700.
        for (final record in [first, split]) {
          final mode = File('${records().path}/$record').statSync().mode;
          expect(mode & 0x1ff, 0x180, reason: record);
        }
        for (final path in [
          records().path,
          records().parent.path,
          records().parent.parent.path,
        ]) {
          expect(Directory(path).statSync().mode & 0x1ff, 0x1c0, reason: path);
        }

        // Nothing for the user's own session, nor for every session.
        await _tmux(dir, ['split-window', '-t', 'elsewhere:']);
        expect(
          await tmuxSays([
            'list-panes',
            '-s',
            '-t',
            'elsewhere',
            '-F',
            '#{pane_pipe}',
          ]),
          '0\n0',
        );
        for (final hook in PaneRecord.hooks) {
          expect(await tmuxSays(['show-hooks', '-g', hook]), hook);
        }
        expect(records().parent.listSync(), hasLength(1));
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );

    test(
      'turned off, stops; and an attach prunes what a gone pane left',
      () async {
        var (process, channel) = await start();
        var tmux = _session(name, channel, record: true);
        expect(await tmux.attached, isTrue);
        await _until(() => tmux.panes.length == 1);
        final live = (await tmux.recordName(tmux.panes.single))!;
        await _until(() => File('${records().path}/$live').existsSync());
        tmux.dispose();
        await process.exitCode;

        // A week and more untouched: a pane still there, and one gone, in a
        // session gone too.
        final gone = File('${records().parent.path}/sshbox-old/1-%9');
        await gone.create(recursive: true);
        // Not `touch -d '10 days ago'`: BSD touch takes no such date, fails,
        // and leaves the file new, so nothing is old enough to prune.
        final old = DateTime.now().subtract(const Duration(days: 10));
        for (final path in [gone.path, '${records().path}/$live']) {
          await File(path).setLastModified(old);
        }

        (process, channel) = await start();
        tmux = _session(name, channel);
        expect(await tmux.attached, isTrue);
        await _until(
          () => !gone.parent.existsSync(),
          () => '${gone.parent.listSync()}',
        );
        expect(File('${records().path}/$live').existsSync(), isTrue);

        // Off: the pipes close and the hooks go.
        await _until(
          () =>
              tmuxNow(['list-panes', '-s', '-t', name, '-F', '#{pane_pipe}']) ==
              '0',
        );
        expect(await tmuxSays(['show-hooks', '-t', '=$name:']), isEmpty);
        tmux.dispose();
        await process.exitCode;
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );
  });

  group(
    'on a host whose exec channel has no tmux on PATH',
    () {
      /// The channel as a Mac gives it: no tmux on PATH, only what the script
      /// needs besides, and a login shell whose profile greets first, then
      /// prints [loginFinds] for `command -v tmux`.
      Future<Map<String, String>> bareHost({String loginFinds = ''}) async {
        final bin = await Directory('${dir.path}/bin').create();
        for (final tool in ['/bin/sh', '/usr/bin/tail', '/usr/bin/grep']) {
          await Link('${bin.path}/${tool.split('/').last}').create(tool);
        }
        return {
          'HOME': dir.path,
          'PATH': bin.path,
          'SHELL': await _script(
            '${dir.path}/login-shell',
            'echo Last login: today\necho $loginFinds',
          ),
        };
      }

      /// A tmux that only notes how it was run, a line per run.
      Future<String> fakeTmux(String path) =>
          _script(path, 'echo "\$*" >> ${dir.path}/calls');

      /// How the fake tmux was run, once the tab has given up on it for not
      /// speaking control mode — and with nothing else on the channel.
      Future<List<String>> ran(Map<String, String> host) async {
        final (process, channel) = await _start(
          'sshbox-found',
          dir,
          environment: host,
        );
        final tmux = _session('sshbox-found', channel);
        expect(await tmux.attached, isFalse);
        expect(tmux.problem, 'tmux did not start on this host.');
        tmux.dispose();
        await process.exitCode;
        return File('${dir.path}/calls').readAsLines();
      }

      final everyRun = [
        'show -gv update-environment',
        allOf(
          startsWith('-u -C set -ga update-environment'),
          endsWith('new-session -A -s sshbox-found'),
        ),
      ];

      test(
        'finds it in ~/.local/bin, and runs every tmux from there',
        () async {
          final host = await bareHost();
          await fakeTmux('${dir.path}/.local/bin/tmux');
          expect(await ran(host), everyRun);
        },
      );

      test(
        "finds it on the login shell's PATH, past what the profile says",
        () async {
          final tmux = await fakeTmux('${dir.path}/brew/bin/tmux');
          expect(await ran(await bareHost(loginFinds: tmux)), everyRun);
        },
      );

      test('says tmux is nowhere rather than hanging', () async {
        // A name, not a path: not taken for tmux.
        final host = await bareHost(loginFinds: 'tmux');
        final (process, channel) = await _start(
          'sshbox-none',
          dir,
          environment: host,
        );
        final tmux = _session('sshbox-none', channel);
        expect(await tmux.attached, isFalse);
        expect(
          tmux.problem,
          'tmux is not installed on this host '
          '(looked on PATH, in Homebrew and the other usual places)',
        );
        tmux.dispose();
        await process.exitCode;
      });
    },
    // A real one there is found before anything these tests put down.
    skip: tmuxInPlace == null ? false : 'tmux is at $tmuxInPlace',
  );

  test('a session name from the host reaches tmux whole, as one argument, and '
      'nothing in it runs — through a real shell', () async {
    // Everything a name tmux accepts can hold that a shell would read:
    // spaces, both quotes, a command substitution, a backtick, a
    // semicolon, a backslash, and tmux's own `#` and `%`.
    const nasty =
        'it\'s "x" \$(touch pwned-sub) `touch pwned-tick`; '
        'touch pwned-semi \\ #h %p';
    final bin = await Directory('${dir.path}/bin').create();
    // touch too, so a name that ran would leave its mark.
    for (final tool in [
      '/bin/sh',
      '/usr/bin/tail',
      '/usr/bin/grep',
      '/usr/bin/tr',
      '/usr/bin/touch',
    ]) {
      await Link('${bin.path}/${tool.split('/').last}').create(tool);
    }
    // A tmux that writes down each argument it was given, one to a line,
    // then a line of its own after each run, and says yes to anything.
    await _script(
      '${bin.path}/tmux',
      'printf "%s\\n" "\$@" >> ${dir.path}/argv; '
          'echo "<end>" >> ${dir.path}/argv; echo yes',
    );
    Future<List<List<String>>> runs(String command) async {
      final argv = File('${dir.path}/argv');
      if (argv.existsSync()) await argv.delete();
      final result = await Process.run(
        '/bin/sh',
        ['-c', command],
        workingDirectory: dir.path,
        environment: {'HOME': dir.path, 'PATH': bin.path, 'SHELL': '/bin/sh'},
        includeParentEnvironment: false,
      );
      expect(
        dir.listSync().map((entry) => entry.path.split('/').last),
        isNot(anyElement(startsWith('pwned'))),
        reason: 'something in the name ran',
      );
      expect(result.stderr, isEmpty, reason: command);
      final calls = <List<String>>[[]];
      for (final line in await argv.readAsLines()) {
        line == '<end>' ? calls.add([]) : calls.last.add(line);
      }
      return calls..removeLast();
    }

    final attach = await runs(TmuxSession.attachExisting(nasty));
    expect(attach.last.sublist(attach.last.length - 3), [
      'attach-session',
      '-t',
      '=$nasty',
    ]);
    final start = await runs(TmuxSession.command(nasty));
    expect(start.last.sublist(start.last.length - 4), [
      'new-session',
      '-A',
      '-s',
      nasty,
    ]);
    // Nothing of the name before tmux's own arguments: a name left in
    // `$@` would be taken for a tmux command.
    expect(start.last.take(3), ['-u', '-C', 'set']);
    final exists = await runs(TmuxSession.exists(nasty));
    expect(exists.single, ['has-session', '-t', '=$nasty']);
  });

  test('a session gone since it was listed is not swapped for one whose name '
      'starts the same', () async {
    const name = 'build';
    await _tmux(dir, ['new-session', '-d', '-s', 'build-2']);
    // Without `=`, tmux takes a name that begins only one session's for
    // that session.
    expect(
      (await _tmux(dir, ['has-session', '-t', name])).exitCode,
      0,
      reason: "tmux's own prefix match, which the exact match is there for",
    );
    final process = await Process.start(
      '/bin/sh',
      ['-c', 'exec ${TmuxSession.attachExisting(name)}'],
      environment: {
        'HOME': dir.path,
        'PATH': _path,
        'SHELL': '/bin/sh',
        'TMUX_TMPDIR': dir.path,
      },
      includeParentEnvironment: false,
    );
    unawaited(process.stdin.done.catchError((Object _) {}));
    final tmux = _session(name, (
      output: process.stdout.map(Uint8List.fromList),
      write: process.stdin.add,
      close: process.kill,
    ));
    // tmux gives no reason: in control mode its refusal is an empty
    // `%error` for a command nobody here wrote.
    expect(await tmux.attached, isFalse);
    tmux.dispose();
    await process.exitCode;
    expect(
      (await _tmux(dir, ['has-session', '-t', '=$name'])).exitCode,
      isNot(0),
      reason: 'attaching never makes a session',
    );
  }, skip: hasTmux ? false : 'tmux is not installed here');

  group('attach and detach, through a tab', () {
    const host = HostProfile(
      id: 'here',
      label: 'here',
      host: 'here',
      username: 'me',
      useTmux: true,
      // Pane record is off by default since #432; this group checks a record
      // keeps going across a detach, so it asks for one.
      recordPanes: true,
    );

    bool alive(String name) =>
        Process.runSync(
          'tmux',
          ['has-session', '-t', '=$name'],
          environment: {'PATH': _path, 'TMUX_TMPDIR': dir.path},
          includeParentEnvironment: false,
        ).exitCode ==
        0;

    /// A tab on this machine, added to [manager] as the connect sheet adds
    /// one. With [pick], it is Attach's: once connected it is handed every
    /// session the host lists, into [listed], and joins the one [pick]
    /// names.
    Future<LiveSession> open(
      SessionManager manager,
      _Here here, {
      String? pick,
      List<TmuxSessionInfo>? listed,
    }) async {
      final session = manager.create(
        host,
        transport: (_, _) => here,
        pickTmux: pick != null,
      );
      manager.add(session);
      await session.connect(
        secrets: InMemorySecretStore(),
        pickTmux: (found) async {
          listed?.addAll(found);
          return pick;
        },
      );
      expect(session.error, isNull);
      await _until(() => session.tmux?.panes.isNotEmpty ?? false);
      return session;
    }

    test('the manager asks every attached tab on resume, and a tab with no '
        'tmux attached is skipped', () async {
      final here = _Here(dir);
      final manager = SessionManager();
      final tab = await open(manager, here);
      final plain = manager.create(
        const HostProfile(
          id: 'plain',
          label: 'plain',
          host: 'plain',
          username: 'me',
        ),
        transport: (_, _) => here,
      );
      manager.add(plain);
      final pane = tab.tmux!.panes.single;
      final mark = appLog.length;
      // tmux holds no mouse mode for this shell; the local terminal does.
      pane.terminal.write('\x1b[?1000h\x1b[?1006h');
      expect(pane.terminal.mouseMode, MouseMode.upDownScroll);

      manager.resyncTmuxModes();
      await _until(
        () => appLog.current
            .split('\n')
            .skip(mark)
            .any((l) => l.contains('modes differed (resume)')),
        () => 'no resume check logged',
      );
      expect(pane.terminal.mouseMode, MouseMode.none);

      await manager.closeAll();
    }, skip: hasTmux ? false : 'tmux is not installed here');

    test(
      'Detach leaves the program running and writing and its record going; '
      'Attach lists it, idle, and joins the same pane; the ✕ ends it',
      () async {
        final here = _Here(dir);
        final manager = SessionManager();
        final tab = await open(manager, here);
        final name = tab.tmuxName;
        final tmux = tab.tmux!;
        final record = (await tmux.recordName(tmux.panes.single))!;
        final ticks = File('${dir.path}/ticks');
        int counted() =>
            ticks.existsSync() ? ticks.readAsLinesSync().length : 0;
        // Something long-running: a count, to a file and to the pane.
        tmux.send(
          r'i=0; while :; do i=$((i+1)); echo $i >> "$HOME/ticks"; '
          r'echo tick-$i; sleep 0.1; done'
          '\r',
        );
        await _until(() => counted() >= 3, () => '${counted()} ticks');

        await manager.detach(tab.id);
        expect(manager.sessions, isEmpty);
        // The tab's client is gone from the host, as a detach says...
        await Future.wait([
          for (final process in here.started) process.exitCode,
        ]).timeout(const Duration(seconds: 5));
        expect(
          '${(await _tmux(dir, ['list-clients'])).stdout}'.trim(),
          isEmpty,
        );
        // ...and the session, what runs in it and its record are all still
        // going, with nobody attached, two seconds on: a Detach that killed,
        // hung up on the pane or took its pipe down fails here.
        expect(alive(name), isTrue);
        // Waited for rather than timed: a loaded machine forks slowly, and a
        // tick every 0.1s has come to twelve in two seconds, not twenty.
        final before = counted();
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(alive(name), isTrue);
        final then = counted();
        await _until(
          () => counted() > math.max(then, before + 10),
          () => '${counted()} ticks, ${before + 10} wanted',
        );
        final file = File('${dir.path}/${PaneRecord.dir(name)}/$record');
        await _until(
          () => file.readAsStringSync().contains('tick-${before + 10}'),
          () => file.readAsStringSync(),
        );

        // Another tab on the host, so the listing has one in use to show.
        final other = await open(manager, here);

        // Attach: the host lists it — nobody attached, one window — and the
        // tab joins the same pane, still counting.
        final listed = <TmuxSessionInfo>[];
        final back = await open(manager, here, pick: name, listed: listed);
        expect(back.tmuxName, name);
        expect(
          listed.map((session) => session.name),
          unorderedEquals([name, other.tmuxName]),
        );
        final away = listed.firstWhere((session) => session.name == name);
        expect((away.windows, away.attached, away.inUse), (1, 0, false));
        expect(
          listed.firstWhere((s) => s.name == other.tmuxName).inUse,
          isTrue,
        );
        final pane = back.tmux!.panes.single;
        expect('${pane.id}', record.split('%').last);
        final seen = counted();
        await _until(
          () => _text(pane).contains('tick-${seen + 3}'),
          () => _text(pane),
        );

        // The ✕ on a session the app made: it and what runs in it end.
        await manager.close(back.id);
        await _until(() => !alive(name));
        final last = counted();
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(counted(), lessThanOrEqualTo(last + 1));
        await manager.close(other.id);
        await _until(() => !alive(other.tmuxName));
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );

    test('a session the user made is listed and joined by its exact name, and '
        'left as it was: no record, no hook taken down, and the ✕ leaves it '
        'running', () async {
      // Not ASCII either: a listing without -u, on a channel with no
      // UTF-8 locale, writes each of those characters down to `_`.
      const nasty = 'it\'s "x" \$(touch pwned) `id`; y \\ ##h %p café 🚀';
      await _tmux(dir, ['new-session', '-d', '-s', nasty]);
      // tmux keeps the name as it was made — `#` read as its own format
      // there, so `##` is kept as one, and a backslash written out as two
      // — and what the listing gives is what attaching asks for, a `#` in
      // it taken as itself.
      final listing = await _tmux(dir, [
        '-u',
        'list-sessions',
        '-F',
        '#{session_name}',
      ]);
      final stored = '${listing.stdout}'.trim();
      expect(stored, 'it\'s "x" \$(touch pwned) `id`; y \\\\ #h %p café 🚀');
      await _tmux(dir, [
        'send-keys',
        '-t',
        '=$stored:',
        'echo nasty-was-here',
        'Enter',
      ]);
      // And one with an ordinary name, carrying a hook of the user's own:
      // a name a record's pipe and a tmux target would both take, were
      // anything of the app's to go near it.
      const plain = 'my build';
      await _tmux(dir, [
        'new-session',
        '-d',
        '-s',
        plain,
        ';',
        'set-hook',
        '-t',
        '=$plain:',
        'after-split-window',
        'display ok',
      ]);

      final manager = SessionManager();
      final here = _Here(dir);
      // The app's own listing, through the same shell, reads it whole.
      final listed = <TmuxSessionInfo>[];
      final back = await open(manager, here, pick: stored, listed: listed);
      expect(listed.map((session) => session.name), contains(stored));
      expect(back.ownTmux, isFalse);
      await _until(
        () => _text(back.tmux!.panes.single).contains('nasty-was-here'),
        () => _text(back.tmux!.panes.single),
      );
      expect(File('${dir.path}/pwned').existsSync(), isFalse);
      await manager.detach(back.id);
      expect(alive(stored), isTrue);

      final mine = await open(manager, here, pick: plain);
      expect(mine.tmux!.record, isNull);
      // Whatever an attach sets going has gone to tmux by the time a
      // question asked after it is answered.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await mine.tmux!.foreground();
      final pipes = await _tmux(dir, [
        'list-panes',
        '-s',
        '-t',
        '=$plain',
        '-F',
        '#{pane_pipe}',
      ]);
      expect('${pipes.stdout}'.trim(), '0');
      final hooks = await _tmux(dir, ['show-hooks', '-t', '=$plain:']);
      expect('${hooks.stdout}', contains('display-message ok'));
      expect(
        Directory('${dir.path}/.local/state/jeansh').existsSync(),
        isFalse,
      );
      // The ✕, not Detach: a session the app did not make is not its to
      // end.
      await manager.close(mine.id);
      await Future.wait([for (final process in here.started) process.exitCode])
          .timeout(const Duration(seconds: 5));
      expect(alive(plain), isTrue);
      expect(alive(stored), isTrue);
    }, skip: hasTmux ? false : 'tmux is not installed here');

    test(
      'Attach on a host with no tmux sessions says so, and joins nothing',
      () async {
        final session = SessionManager().create(
          host,
          transport: (_, _) => _Here(dir),
          pickTmux: true,
        );
        var asked = false;
        await session.connect(
          secrets: InMemorySecretStore(),
          pickTmux: (_) async {
            asked = true;
            return null;
          },
        );
        expect(asked, isFalse);
        expect(session.isConnected, isFalse);
        expect(session.error, 'No tmux sessions are running on here.');
        expect(
          (await _tmux(dir, ['list-sessions'])).exitCode,
          isNot(0),
          reason: 'asking made a session',
        );
        session.dispose();
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );
  });
}

/// This machine as a host whose exec channels run what the app sends them
/// through a real `sh`, against the test's own tmux server and under its own
/// HOME, as [_start] does: the SSH transport with the SSH taken out, so a
/// [SessionManager] tab runs the real script and the real tmux.
class _Here
    implements
        SessionTransport,
        TerminalSession,
        CommandCapable,
        ChannelCapable {
  _Here(this.dir);

  final Directory dir;

  /// Every channel opened, each a tmux client.
  final started = <Process>[];

  Map<String, String> get _environment => {
    'HOME': dir.path,
    'PATH': _path,
    'SHELL': '/bin/sh',
    'TMUX_TMPDIR': dir.path,
  };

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

  /// tmux's questions, run for real. The rest a connect asks — the hostname,
  /// the OS — has no bearing here, and goes unanswered.
  @override
  Stream<String> run(String command, {bool pty = false}) async* {
    if (!command.contains('command -v tmux')) return;
    final result = await Process.run(
      '/bin/sh',
      ['-c', command],
      environment: _environment,
      includeParentEnvironment: false,
    );
    yield* Stream.fromIterable(
      const LineSplitter().convert('${result.stdout}'),
    );
  }

  @override
  Future<CommandChannel> open(String command) async {
    final process = await Process.start(
      '/bin/sh',
      ['-c', 'exec $command'],
      environment: _environment,
      includeParentEnvironment: false,
    );
    started.add(process);
    unawaited(process.stdin.done.catchError((Object _) {}));
    return (
      output: process.stdout.map(Uint8List.fromList),
      write: process.stdin.add,
      close: process.kill,
    );
  }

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

/// A shell script at [path], ready to run.
Future<String> _script(String path, String body) async {
  await File(path).create(recursive: true);
  await File(path).writeAsString('#!/bin/sh\n$body\n');
  await Process.run('chmod', ['+x', path]);
  return path;
}
