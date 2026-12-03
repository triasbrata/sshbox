import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/session/clipboard_terminal.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/session/tmux.dart';
import 'package:sshbox/src/ui/ctrl_click.dart';
import 'package:xterm2/xterm.dart';

/// #395: a path a shell escapes, in a tmux pane, on a private tmux server —
/// both as live %output and as the pane's replay after a reattach.
const _path = '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin';
const _real = r'/Users/x/Downloads/message\ \(48\).txt';
const _name = '/Users/x/Downloads/message (48).txt';

Future<(Process, CommandChannel)> _start(String name, Directory dir) async {
  final process = await Process.start(
    '/bin/sh',
    ['-c', 'exec ${TmuxSession.command(name)}'],
    environment: {
      'HOME': dir.path,
      'PATH': _path,
      'SHELL': '/bin/sh',
      'TMUX_TMPDIR': dir.path,
    },
    includeParentEnvironment: false,
  );
  unawaited(process.stdin.done.catchError((Object _) {}));
  return (
    process,
    (
      output: process.stdout.map(Uint8List.fromList),
      write: process.stdin.add,
      close: process.kill,
    ),
  );
}

TmuxSession _session(String name, CommandChannel channel) => TmuxSession(
  name: name,
  channel: channel,
  newTerminal: ClipboardTerminal.new,
  transform: (data) => data,
  onChanged: () {},
  onEnded: () {},
  size: (100, 20),
  record: false,
);

/// The link on the first row of [terminal] that holds the path, tapped in
/// its middle.
LinkCandidate? _tapped(Terminal terminal) {
  final buffer = terminal.buffer;
  for (var y = 0; y < buffer.lines.length; y++) {
    final line = logicalLine(buffer, y);
    // The output row, not the command line that typed it.
    if (line.text.trimRight().endsWith('.txt') &&
        !line.text.contains('printf')) {
      final at = line.text.indexOf('/Users');
      if (at >= 0) return linkAt(buffer, line.cells[at + 20]);
    }
  }
  return null;
}

void main() {
  final hasTmux =
      Process.runSync('sh', ['-c', 'command -v tmux']).exitCode == 0;
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('sshbox-pl'));
  tearDown(() async {
    if (hasTmux) {
      await Process.run(
        'tmux',
        ['kill-server'],
        environment: {'PATH': _path, 'TMUX_TMPDIR': dir.path},
        includeParentEnvironment: false,
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // A shell saving its history; the temp folder is the OS's to sweep.
    }
  });

  test(
    'an escaped path in a tmux pane is one link, live and after a reattach',
    () async {
      const name = 'sshbox-pl';
      var (process, channel) = await _start(name, dir);
      var tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      while (tmux.panes.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      tmux.send("printf '%s\\n' '$_real'\r");
      var pane = tmux.panes.single;
      for (var i = 0; i < 250 && _tapped(pane.terminal) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(_tapped(pane.terminal)?.target, _name, reason: 'live %output');

      tmux.dispose();
      await process.exitCode;
      (process, channel) = await _start(name, dir);
      tmux = _session(name, channel);
      expect(await tmux.attached, isTrue);
      while (tmux.panes.isEmpty ||
          _tapped(tmux.panes.single.terminal) == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      pane = tmux.panes.single;
      expect(_tapped(pane.terminal)?.target, _name, reason: 'after reattach');
      await tmux.kill();
      tmux.dispose();
    },
    skip: hasTmux ? false : 'tmux is not installed here',
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
