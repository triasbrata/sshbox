import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/session/clipboard_terminal.dart';
import 'package:sshbox/src/session/session_manager.dart' show ResumeObserver;
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/pane_chrome.dart';
import 'package:sshbox/src/session/tmux.dart';
import 'package:sshbox/src/ui/terminal_paste.dart' show pasteShared;
import 'package:sshbox/src/ui/tmux_panes.dart';
import 'package:xterm2/xterm.dart';

List<int> _line(String line) => utf8.encode('$line\n');

/// tmux's end of control mode, as far as a session needs it on attach: every
/// command gets an empty reply, in order, except the question of where things
/// stand, which gets [layout] with pane %1 active.
///
/// Given [afterCapture], a pane's history is the line `before` with the
/// cursor under it, and tmux goes straight on from answering its capture to
/// [afterCapture] in the same read.
class _FakeTmux {
  _FakeTmux(this.layout, {this.afterCapture, this.refuse});

  /// A command it answers with an error, as tmux does a set-buffer it cannot
  /// read.
  final bool Function(String command)? refuse;

  final String layout;
  final String? afterCapture;
  final _output = StreamController<Uint8List>();
  final commands = <String>[];
  var _number = 0;

  late final CommandChannel channel = (
    output: _output.stream,
    write: _answer,
    close: () {},
  );

  void say(String line) => _output.add(Uint8List.fromList(_line(line)));

  void _answer(Uint8List data) {
    for (final command in utf8.decode(data).trim().split('\n')) {
      commands.add(command);
      final number = ++_number;
      final reply = ['%begin 1789000000 $number 1'];
      if (refuse?.call(command) ?? false) {
        reply
          ..add('bad buffer')
          ..add('%error 1789000000 $number 1');
        reply.forEach(say);
        continue;
      }
      if (command.startsWith('display -p "#{window_id}')) {
        reply.add('@1\t$layout\t%1');
      }
      final after = afterCapture;
      final capture = after != null && command.startsWith('capture-pane');
      if (after != null && command.startsWith('display -p -t')) {
        reply.add('0\t1\t0\t0\t1');
      }
      if (capture) reply.add('before');
      reply.add('%end 1789000000 $number 1');
      if (capture) {
        reply.add(after);
        _output.add(Uint8List.fromList(reply.expand(_line).toList()));
      } else {
        reply.forEach(say);
      }
    }
  }
}

void main() {
  setUp(() => PaneChrome.debugAlwaysExpanded = true);
  tearDown(() => PaneChrome.debugAlwaysExpanded = false);
  testWidgets('the resume observer calls back on resumed and on nothing else', (
    tester,
  ) async {
    var calls = 0;
    final observer = ResumeObserver(() => calls++);
    WidgetsBinding.instance.addObserver(observer);
    addTearDown(() => WidgetsBinding.instance.removeObserver(observer));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(calls, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(calls, 1);
  });
  test(
    "tmux copies the device's variables from the channel into its session",
    () {
      final command = TmuxSession.command('sshbox-abc');
      expect(
        command,
        contains(
          'update-environment " LC_SSHBOX_NOTIFY_URL '
          'FORCE_HYPERLINK"',
        ),
      );
      // The direct secret is a file on the host, never a variable tmux keeps.
      expect(command, isNot(contains('NOTIFY_SECRET')));
      // The secret for jeansh is never an environment variable.
      expect(command, isNot(contains('OPEN_SECRET')));
      // Nor the push key, which is a file on the host.
      expect(command, isNot(contains('LC_SSHBOX_KEY')));
      expect(command, isNot(contains('LC_SSHBOX_HOST_ID')));
      expect(command, contains('grep -q "FORCE_HYPERLINK" ||'));
      expect(command, contains('export FORCE_HYPERLINK=1; exec "\$t"'));
      expect(command, isNot(contains('LC_SSHBOX_TOKEN')));
      // The name is an argument to the script rather than part of it.
      expect(
        command,
        endsWith('new-session -A -s "\$n" 2>&1\' sh \'sshbox-abc\''),
      );
    },
  );

  test('tmux is looked for beyond PATH, and every tmux runs from there', () {
    final command = TmuxSession.command('sshbox-abc');
    // The script is one quoted argument: a quote inside would end it early.
    expect(command, startsWith("sh -c '"));
    expect(command, endsWith("' sh 'sshbox-abc'"));
    expect(
      command.substring(7, command.length - "' sh 'sshbox-abc'".length),
      isNot(contains("'")),
    );

    // PATH first, then where package managers put it, then the login shell.
    final at = [
      for (final place in [
        r't=$(command -v tmux)',
        '/opt/homebrew/bin/tmux',
        '/usr/local/bin/tmux',
        '/opt/local/bin/tmux',
        '/home/linuxbrew/.linuxbrew/bin/tmux',
        r'"$HOME/.nix-profile/bin/tmux"',
        '/run/current-system/sw/bin/tmux',
        r'"$HOME/.local/bin/tmux"',
        '/snap/bin/tmux',
        r'"$SHELL" -lc "command -v tmux" </dev/null 2>/dev/null | tail -n 1',
      ])
        command.indexOf(place),
    ];
    expect(at, everyElement(isNonNegative));
    expect(at, orderedEquals([...at]..sort()));

    expect(command, contains(r'"$t" show -gv update-environment'));
    expect(command, contains(r'exec "$t" -u -C "$@" new-session'));
    // None by name, which is what missed Homebrew's.
    expect(command.split(' '), isNot(contains('tmux')));
  });

  test('list-sessions reads into rows, a name keeping every space and '
      'quote, and what is not a row dropped', () {
    // As tmux 3.2a prints the listing, between what a shell might add.
    final sessions = TmuxSession.parseList([
      'Last login: today',
      '0 1 1789000000 1789000100 sshbox-abc',
      '2 3 1789000000 1789000300  my  "build" \$(x) `y`; z ',
      'tmux is not installed on this host (looked on PATH, in Homebrew and '
          'the other usual places)',
      '1 1 1789000000 1789000200 x',
      '1 1 notanumber 1789000200 y',
      '1 1 1789000000 1789000200 ',
    ]);
    // The session that wrote most recently first.
    expect(sessions.map((session) => session.name), [
      ' my  "build" \$(x) `y`; z ',
      'x',
      'sshbox-abc',
    ]);
    final [build, x, ours] = sessions;
    expect((build.attached, build.windows, build.inUse), (2, 3, true));
    expect((ours.attached, ours.inUse), (0, false));
    expect(x.windows, 1);
    expect(ours.created, DateTime.fromMillisecondsSinceEpoch(1789000000000));
    expect(ours.activity, DateTime.fromMillisecondsSinceEpoch(1789000100000));
  });

  test('%output unescapes to the bytes the pane wrote', () {
    final written = <int>[];
    final client = TmuxClient(
      write: (_) {},
      onOutput: (pane, data) {
        expect(pane, 3);
        written.addAll(data);
      },
      onNotification: (_) {},
    );

    // Octal for control bytes and the backslash itself; UTF-8 as it was,
    // here split across two reads of the channel.
    final e = utf8.encode('é');
    client.add([...utf8.encode(r'%output %3 \033[1mhi\134 caf'), e[0]]);
    client.add([e[1], ...utf8.encode(r'\015\012'), 0x0a]);

    expect(utf8.decode(written), '\x1b[1mhi\\ café\r\n');
  });

  test('layouts parse into a tree, both ways and nested', () {
    // Real layouts from tmux 3.2a: a left pane beside a stacked pair, then a
    // top pane over three side by side.
    final across = TmuxLayout.parse(
      'd67e,80x24,0,0{40x24,0,0,0,39x24,41,0[39x12,41,0,1,39x11,41,13,2]}',
    );
    expect(across.sideBySide, isTrue);
    expect(across.children, hasLength(2));
    final stacked = across.children[1];
    expect(stacked.sideBySide, isFalse);
    expect(stacked.children.map((c) => (c.pane, c.y, c.height)), [
      (1, 0, 12),
      (2, 13, 11),
    ]);
    expect(across.panes.map((leaf) => (leaf.pane, leaf.x, leaf.width)), [
      (0, 0, 40),
      (1, 41, 39),
      (2, 41, 39),
    ]);

    final down = TmuxLayout.parse(
      'b268,80x24,0,0[80x12,0,0,0,80x11,0,13{40x11,0,13,1,19x11,41,13,2,'
      '19x11,61,13,3}]',
    );
    expect(down.sideBySide, isFalse);
    expect(down.children[1].sideBySide, isTrue);
    expect(down.panes.map((leaf) => leaf.pane), [0, 1, 2, 3]);
    expect(down.panes.last.x, 61);

    expect(
      () => TmuxLayout.parse('ffff,80x24,0,0{80x24,0,0'),
      throwsFormatException,
    );
  });

  test(
    'a border dragged becomes the resize-pane of the split it belongs to',
    () {
      final across = TmuxLayout.parse(
        'b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}',
      );
      expect(across.resizeCommand(1, 50), 'resize-pane -t %1 -x 50');
      // Each side keeps a cell, whatever the drag says.
      expect(across.resizeCommand(1, 200), 'resize-pane -t %1 -x 78');
      expect(across.resizeCommand(1, -3), 'resize-pane -t %1 -x 1');

      // A left column split top and bottom, whose top is split again side by
      // side. tmux moves the nearest split of the kind asked for above the pane
      // it is given, so the outer border is moved through %3, not %1, whose
      // nearest side-by-side split is its own small one.
      final nested = TmuxLayout.parse(
        'aaaa,80x24,0,0{40x24,0,0[40x12,0,0{20x12,0,0,1,19x12,21,0,4},'
        '40x11,0,13,3],39x24,41,0,2}',
      );
      expect(nested.resizeCommand(1, 30), 'resize-pane -t %3 -x 30');
      final left = nested.children[0];
      expect(left.resizeCommand(1, 5), 'resize-pane -t %1 -y 5');
      expect(left.children[0].resizeCommand(1, 10), 'resize-pane -t %1 -x 10');
      // A split inside one of its own kind, only ever typed in: nothing to
      // tell tmux.
      final same = TmuxLayout.parse(
        'aaaa,80x24,0,0{40x24,0,0{20x24,0,0,1,19x24,21,0,4},39x24,41,0,2}',
      );
      expect(same.resizeCommand(1, 30), isNull);
    },
  );

  test(
    'a drag keeps one resize in flight and only the latest behind it',
    () async {
      final fake = _FakeTmux('b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}');
      final tmux = TmuxSession(
        name: 'sshbox-test',
        channel: fake.channel,
        newTerminal: Terminal.new,
        transform: (data) => data,
        onChanged: () {},
        onEnded: () {},
      );
      addTearDown(tmux.dispose);
      fake.say('%session-changed \$1 sshbox-test');
      await pumpEventQueue();

      final split = tmux.layout!;
      for (final border in [45, 45, 46, 47, 48]) {
        tmux.resizeSplit(split, 1, border);
      }
      Iterable<String> sent() =>
          fake.commands.where((c) => c.startsWith('resize-pane'));
      expect(sent(), ['resize-pane -t %1 -x 45']);
      await pumpEventQueue();
      expect(sent(), ['resize-pane -t %1 -x 45', 'resize-pane -t %1 -x 48']);
    },
  );

  test(
    'a reply goes to the command that asked, around notifications',
    () async {
      final notifications = <String>[];
      final client = TmuxClient(
        write: (_) {},
        onOutput: (_, _) {},
        onNotification: notifications.add,
      );

      final panes = client.command('list-panes -F "#{pane_id}"');
      final bogus = client.command('bogus');
      for (final line in [
        // The new-session tmux was started with: nobody here asked for it.
        '%begin 1 257 0',
        '%end 1 257 0',
        '%session-changed \$0 sshbox-test',
        '%begin 1 262 1',
        // Output that looks like a notification, inside a reply.
        '%0',
        '%end 1 262 1',
        '%layout-change @0 a87d,80x24,0,0,0 a87d,80x24,0,0,0 *',
        '%begin 1 263 1',
        'parse error: unknown command: bogus',
        '%error 1 263 1',
      ]) {
        client.add(_line(line));
      }

      expect(await panes, ['%0']);
      await expectLater(
        bogus,
        throwsA(
          isA<TmuxException>().having(
            (e) => e.message,
            'message',
            'parse error: unknown command: bogus',
          ),
        ),
      );
      expect(notifications, [
        '%session-changed \$0 sshbox-test',
        '%layout-change @0 a87d,80x24,0,0,0 a87d,80x24,0,0,0 *',
      ]);
    },
  );

  test("screen's title sequence is dropped, not printed", () async {
    final fake = _FakeTmux('b25d,80x24,0,0,1');
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () {},
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    fake.say('%session-changed \$1 sshbox-test');
    await pumpEventQueue();

    // What zsh sends at every prompt under TERM=screen, split where two
    // reads of the pane can split it.
    fake.say(r'%output %1 \033');
    fake.say(r'%output %1 k/tmp\033\134~ $ ');
    await pumpEventQueue();

    expect(
      tmux.panes.single.terminal.buffer.lines[0].getText().trimRight(),
      r'~ $',
    );
  });

  test(
    "Claude Code's copy in a pane reaches the clipboard once, whole",
    () async {
      final fake = _FakeTmux('b25d,80x24,0,0,1');
      final copied = <String>[];
      final tmux = TmuxSession(
        name: 'sshbox-test',
        channel: fake.channel,
        newTerminal: () =>
            ClipboardTerminal()..onClipboardStore = ((_, t) => copied.add(t)),
        transform: (data) => data,
        onChanged: () {},
        onEnded: () {},
      );
      addTearDown(tmux.dispose);
      fake.say('%session-changed \$1 sshbox-test');
      await pumpEventQueue();

      // What Claude Code 2.1.278 writes inside tmux: the OSC 52, then the same
      // again in tmux's passthrough. tmux 3.2a's control mode hands both on as
      // the pane wrote them, whatever set-clipboard says — measured — in
      // pieces, as it reads them, with its octal escapes.
      final reply = List.filled(1000, 'a long reply, past 8 KB\n').join();
      final plain = '\x1b]52;c;${base64.encode(utf8.encode(reply))}\x07';
      final written = utf8.encode(
        '$plain\x1bPtmux;${plain.replaceAll('\x1b', '\x1b\x1b')}\x1b\\done',
      );
      String escaped(List<int> bytes) => [
        for (final byte in bytes)
          byte < 0x20 || byte == 0x5c
              ? '\\${byte.toRadixString(8).padLeft(3, '0')}'
              : String.fromCharCode(byte),
      ].join();
      for (var i = 0; i < written.length; i += 1000) {
        final end = (i + 1000).clamp(0, written.length);
        fake.say('%output %1 ${escaped(written.sublist(i, end))}');
      }
      await pumpEventQueue();

      expect(copied, [reply]);
      expect(
        tmux.panes.single.terminal.buffer.lines[0].getText().trimRight(),
        'done',
      );
    },
  );

  test('keys sent before tmux has said which panes there are are held and '
      'go to the focused pane, in order', () async {
    final fake = _FakeTmux('b25d,80x24,0,0,1');
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () {},
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    tmux.send('l');
    tmux.send('s');
    expect(fake.commands.where((c) => c.startsWith('send-keys')), isEmpty);

    fake.say('%session-changed \$1 sshbox-test');
    await pumpEventQueue();
    expect(fake.commands.where((c) => c.startsWith('send-keys')).toList(), [
      'send-keys -t %1 -H 6c',
      'send-keys -t %1 -H 73',
    ]);
  });

  test('what a pane writes as its history is read is drawn after it', () async {
    final fake = _FakeTmux(
      'b25d,80x24,0,0,1',
      afterCapture: r'%output %1 after\015\012',
    );
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () {},
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    fake.say('%session-changed \$1 sshbox-test');
    await pumpEventQueue();

    final lines = tmux.panes.single.terminal.buffer.lines;
    expect(
      [lines[0].getText().trimRight(), lines[1].getText().trimRight()],
      ['before', 'after'],
    );
  });

  group('a paste into a pane', () {
    Future<(TmuxSession, _FakeTmux, List<String>)> attach({
      bool Function(String)? refuse,
    }) async {
      final fake = _FakeTmux('b25d,80x24,0,0,1', refuse: refuse);
      final said = <String>[];
      final tmux = TmuxSession(
        name: 'sshbox-test',
        channel: fake.channel,
        newTerminal: ClipboardTerminal.new,
        transform: (data) => data,
        onChanged: () {},
        onEnded: () {},
        onPasteFailed: said.add,
      );
      addTearDown(tmux.dispose);
      fake.say('%session-changed \$1 sshbox-test');
      await pumpEventQueue();
      return (tmux, fake, said);
    }

    test(
      'replaces a lone surrogate, which has no UTF-8, and arrives whole',
      () async {
        final (tmux, fake, said) = await attach();
        // \uD800 on its own is the character tmux refuses a chunk over.
        tmux.panes.single.terminal.paste('a\u{d800}b');
        await pumpEventQueue();
        final set = fake.commands.singleWhere(
          (c) => c.startsWith('set-buffer'),
        );
        expect(set, endsWith('-- "a\\ufffdb"'));
        expect(set, isNot(contains('d800')));
        expect(fake.commands.last, startsWith('paste-buffer -p'));
        expect(said, isEmpty);
      },
    );

    test(
      'a refused chunk stops the paste, drops the buffer and says so',
      () async {
        var sets = 0;
        final (tmux, fake, said) = await attach(
          refuse: (c) => c.startsWith('set-buffer') && ++sets == 2,
        );
        // Past one chunk, so a middle one is refused.
        tmux.panes.single.terminal.paste('x' * 20000);
        await pumpEventQueue();
        expect(
          fake.commands.where((c) => c.startsWith('paste-buffer')),
          isEmpty,
          reason: 'a cut paste is never pasted',
        );
        expect(fake.commands.any((c) => c.startsWith('delete-buffer')), isTrue);
        expect(said, hasLength(1));
        expect(said.single, contains('did not arrive whole'));
        expect(said.single, contains('bad buffer'));
      },
    );

    test('the focused pane\'s program is asked of tmux by name', () async {
      final (tmux, fake, _) = await attach();
      expect(await tmux.focusedCommand(), isNull, reason: 'an empty answer');
      expect(
        fake.commands.last,
        'display-message -p -t %1 "#{pane_current_command}"',
      );
    });

    test('a tmux that will not name the pane is a shell: multi-line is '
        'refused', () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final (tmux, fake, _) = await attach(
        refuse: (c) => c.startsWith('display-message'),
      );
      expect(await tmux.focusedCommand(), isNull);
      expect(fake.commands.last, startsWith('display-message'));

      final pane = tmux.panes.single.terminal;
      final refused = await pasteShared(
        pane,
        'first\nsecond',
        paneCommand: tmux.focusedCommand,
      );
      expect(refused, contains('would run each line'));
    });

    test(
      'each client has a buffer of its own, and nothing typed jumps a paste',
      () async {
        final (a, fakeA, _) = await attach();
        final (b, fakeB, _) = await attach();
        a.panes.single.terminal.paste('one');
        b.panes.single.terminal.paste('two');
        await pumpEventQueue();
        String bufferOf(_FakeTmux f) => RegExp(r'-b (\S+)')
            .firstMatch(
              f.commands.firstWhere((c) => c.startsWith('set-buffer')),
            )!
            .group(1)!;
        expect(bufferOf(fakeA), isNot('jeansh-paste'));
        expect(bufferOf(fakeA), isNot(bufferOf(fakeB)));

        // Typed straight after a paste lands after it.
        a.panes.single.terminal.paste('y' * 20000);
        a.send('Z');
        await pumpEventQueue();
        final order = fakeA.commands
            .where(
              (c) => c.startsWith('paste-buffer') || c.startsWith('send-keys'),
            )
            .toList();
        expect(order.last, startsWith('send-keys'));
        expect(order[order.length - 2], startsWith('paste-buffer'));
      },
    );
  });

  testWidgets('two panes sit side by side, and touching one focuses it', (
    tester,
  ) async {
    // Small enough that tmux's 80 columns fit the test's screen.
    var style = const TerminalStyle(fontSize: 8);
    final fake = _FakeTmux('b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}');
    late StateSetter rebuild;
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () => rebuild(() {}),
      onEnded: () {},
    );
    addTearDown(tmux.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return TmuxPaneLayout(
              tmux: tmux,
              textStyle: style,
              padding: EdgeInsets.zero,
              pane: (pane, focused) => TerminalView(
                pane.terminal,
                key: ValueKey('pane ${pane.id}'),
                autoResize: false,
                textStyle: style,
              ),
            );
          },
        ),
      ),
    );
    fake.say('%session-changed \$1 sshbox-test');
    await tester.pump();
    await tester.pump();

    final left = tester.getRect(find.byKey(const ValueKey('pane 1')));
    final right = tester.getRect(find.byKey(const ValueKey('pane 2')));
    expect(left.top, right.top);
    expect(left.height, right.height);
    // tmux's border cell between them, and each terminal at its own cells.
    expect(right.left, greaterThan(left.right));
    expect(
      tmux.panes.map((p) => (p.terminal.viewWidth, p.terminal.viewHeight)),
      [(40, 24), (39, 24)],
    );
    expect(tmux.focused?.id, 1);
    // Laid out in cells measured as xterm2 measures them, or the panes drift.
    expect(
      tester
          .state<TerminalViewState>(find.byKey(const ValueKey('pane 1')))
          .renderTerminal
          .cellSize,
      terminalCellSize(style, TextScaler.noScaling),
    );

    await tester.tap(find.byKey(const ValueKey('pane 2')));
    await tester.pump();
    expect(tmux.focused?.id, 2);
    expect(fake.commands, contains('select-pane -t %2'));
    // The tap also checks the pane's mouse modes against tmux's.
    expect(
      fake.commands.where(
        (c) => c.startsWith('display -p -t %2 "#{mouse_standard_flag}'),
      ),
      hasLength(1),
    );

    // A bigger font from Settings: every pane re-measured in the new cells,
    // and tmux told how many of them fit now.
    rebuild(() => style = const TerminalStyle(fontSize: 10));
    await tester.pump();
    final cell = terminalCellSize(style, TextScaler.noScaling);
    expect(
      tester
          .state<TerminalViewState>(find.byKey(const ValueKey('pane 1')))
          .renderTerminal
          .cellSize,
      cell,
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('pane 1'))),
      Size(40 * cell.width, 24 * cell.height),
    );
    final screen = tester.getSize(find.byType(TmuxPaneLayout));
    expect(
      fake.commands.last,
      'refresh-client -C ${screen.width ~/ cell.width}x'
      '${screen.height ~/ cell.height}',
    );
  });

  testWidgets('a pane has a × and a handle only beside another: × kills that '
      'pane, and a drop on its edge or middle is a join-pane or swap-pane', (
    tester,
  ) async {
    const style = TerminalStyle(fontSize: 8);
    final fake = _FakeTmux('b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}');
    late StateSetter rebuild;
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () => rebuild(() {}),
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return TmuxPaneLayout(
              tmux: tmux,
              textStyle: style,
              padding: EdgeInsets.zero,
              pane: (pane, focused) => TerminalView(
                pane.terminal,
                key: ValueKey('pane ${pane.id}'),
                autoResize: false,
                textStyle: style,
              ),
            );
          },
        ),
      ),
    );
    fake.say('%session-changed \$1 sshbox-test');
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('pane close')), findsNWidgets(2));
    final handles = find.byKey(const ValueKey('pane handle'));
    expect(handles, findsNWidgets(2));
    Iterable<String> sent(String verb) =>
        fake.commands.where((c) => c.startsWith(verb));

    Future<void> drag(int from, Offset to) async {
      final gesture = await tester.startGesture(
        tester.getCenter(handles.at(from)),
      );
      await gesture.moveTo(to);
      await tester.pump();
      await gesture.moveTo(to + const Offset(1, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('pane drop marker')), findsOneWidget);
      await gesture.up();
      await tester.pump();
    }

    final right = tester.getRect(find.byKey(const ValueKey('pane 2')));
    await drag(0, right.center);
    expect(sent('swap-pane'), ['swap-pane -d -s %1 -t %2']);
    await drag(0, right.centerRight - const Offset(5, 0));
    await drag(0, right.centerLeft + const Offset(5, 0));
    await drag(0, right.topCenter + const Offset(0, 5));
    await drag(0, right.bottomCenter - const Offset(0, 5));
    expect(sent('join-pane'), [
      'join-pane -d -h -s %1 -t %2',
      'join-pane -d -h -b -s %1 -t %2',
      'join-pane -d -v -b -s %1 -t %2',
      'join-pane -d -v -s %1 -t %2',
    ]);
    // A drop on itself is no command.
    final left = tester.getRect(find.byKey(const ValueKey('pane 1')));
    final before = fake.commands.length;
    final self = await tester.startGesture(tester.getCenter(handles.at(0)));
    await self.moveTo(left.center);
    await tester.pump();
    await self.moveTo(left.center + const Offset(1, 0));
    await tester.pump();
    await self.up();
    await tester.pump();
    expect(fake.commands.length, before);

    await tester.tap(find.byKey(const ValueKey('pane close')).last);
    await tester.pump();
    await tester.pump();
    expect(sent('kill-pane'), ['kill-pane -t %2']);
  });

  testWidgets(
    'closing the focused pane focuses the pane focused before it, by select-'
    'pane after the kill, and closing another pane selects nothing',
    (tester) async {
      const three = 'b25d,80x24,0,0{26x24,0,0,1,26x24,27,0,2,26x24,54,0,3}';
      final fake = _FakeTmux(three);
      final tmux = TmuxSession(
        name: 'sshbox-test',
        channel: fake.channel,
        newTerminal: Terminal.new,
        transform: (data) => data,
        onChanged: () {},
        onEnded: () {},
      );
      addTearDown(tmux.dispose);
      fake.say('%session-changed \$1 sshbox-test');
      await tester.pump();
      await tester.pump();
      expect(tmux.panes, hasLength(3));
      expect(tmux.focused?.id, 1);

      // Focused 1, then 3, then 2: the one before 2 is 3, and before it, 1.
      tmux.focus(tmux.panes[2]);
      tmux.focus(tmux.panes[1]);
      expect(tmux.recentPane(excluding: tmux.focused!)?.id, 3);

      fake.commands.clear();
      await tmux.closePane(tmux.focused);
      expect(fake.commands, ['kill-pane -t %2', 'select-pane -t %3']);
      expect(tmux.focused?.id, 3);

      // tmux says the layout now: %2 is gone. The one before 3 is 1, not 2.
      fake.say(
        '%layout-change @1 b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,3} '
        'b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,3} *',
      );
      await tester.pump();
      expect(tmux.panes.map((p) => p.id), [1, 3]);
      expect(tmux.recentPane(excluding: tmux.focused!)?.id, 1);

      // A pane that is not the focused one goes with nothing selected.
      fake.commands.clear();
      await tmux.closePane(tmux.panes.first);
      expect(fake.commands, ['kill-pane -t %1']);
    },
  );

  testWidgets('a lone tmux pane has no × and no handle', (tester) async {
    const style = TerminalStyle(fontSize: 8);
    final fake = _FakeTmux('b25d,80x24,0,0,1');
    late StateSetter rebuild;
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () => rebuild(() {}),
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return TmuxPaneLayout(
              tmux: tmux,
              textStyle: style,
              padding: EdgeInsets.zero,
              pane: (pane, focused) => TerminalView(
                pane.terminal,
                key: ValueKey('pane ${pane.id}'),
                autoResize: false,
                textStyle: style,
              ),
            );
          },
        ),
      ),
    );
    fake.say('%session-changed \$1 sshbox-test');
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('pane 1')), findsOneWidget);
    expect(find.byKey(const ValueKey('pane close')), findsNothing);
    expect(find.byKey(const ValueKey('pane handle')), findsNothing);
  });

  testWidgets('dragging a border sends tmux a resize-pane, and a tap or a '
      'scroll beside it does not', (tester) async {
    const style = TerminalStyle(fontSize: 8);
    final fake = _FakeTmux('b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}');
    late StateSetter rebuild;
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () => rebuild(() {}),
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return TmuxPaneLayout(
              tmux: tmux,
              textStyle: style,
              padding: EdgeInsets.zero,
              pane: (pane, focused) => TerminalView(
                pane.terminal,
                key: ValueKey('pane ${pane.id}'),
                autoResize: false,
                textStyle: style,
              ),
            );
          },
        ),
      ),
    );
    fake.say('%session-changed \$1 sshbox-test');
    await tester.pump();
    await tester.pump();

    Iterable<String> sent() =>
        fake.commands.where((c) => c.startsWith('resize-pane'));
    final cell = terminalCellSize(style, TextScaler.noScaling);
    final origin = tester.getTopLeft(find.byType(TmuxPaneLayout));
    // A finger 5 dp right of the line, inside pane %2.
    final grip = origin + Offset(40.5 * cell.width + 5, 100);

    await tester.tapAt(grip);
    await tester.pump();
    await tester.dragFrom(grip, const Offset(0, 80));
    await tester.pump();
    expect(sent(), isEmpty);
    // The tap still reached the pane it landed in.
    expect(tmux.focused?.id, 2);

    await tester.dragFrom(grip, Offset(10 * cell.width, 0));
    await tester.pump();
    expect(sent().last, 'resize-pane -t %1 -x 50');

    // Far from any border, a sideways drag is the pane's own.
    fake.commands.clear();
    await tester.dragFrom(
      origin + Offset(10 * cell.width, 100),
      Offset(10 * cell.width, 0),
    );
    await tester.pump();
    expect(sent(), isEmpty);
  });

  testWidgets('a trackpad scroll after a border drag scrolls the pane and '
      'leaves the border alone', (tester) async {
    const style = TerminalStyle(fontSize: 8);
    final fake = _FakeTmux('b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}');
    late StateSetter rebuild;
    final tmux = TmuxSession(
      name: 'sshbox-test',
      channel: fake.channel,
      newTerminal: Terminal.new,
      transform: (data) => data,
      onChanged: () => rebuild(() {}),
      onEnded: () {},
    );
    addTearDown(tmux.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return TmuxPaneLayout(
              tmux: tmux,
              textStyle: style,
              padding: EdgeInsets.zero,
              pane: (pane, focused) => TerminalView(
                pane.terminal,
                key: ValueKey('pane ${pane.id}'),
                autoResize: false,
                textStyle: style,
              ),
            );
          },
        ),
      ),
    );
    fake.say('%session-changed \$1 sshbox-test');
    await tester.pump();
    await tester.pump();
    for (var i = 0; i < 200; i++) {
      tmux.panes.first.terminal.write('line $i\r\n');
    }
    await tester.pump();
    final cell = terminalCellSize(style, TextScaler.noScaling);
    final origin = tester.getTopLeft(find.byType(TmuxPaneLayout));
    final scroll = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('pane 1')),
            matching: find.byType(Scrollable),
          )
          .first,
    );

    // The border dragged with the mouse, two cells right.
    final mouse = await tester.startGesture(
      origin + Offset(40.5 * cell.width, 100),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(Offset(2 * cell.width, 0));
    await mouse.up();
    await tester.pump();
    fake.commands.clear();

    // Then two fingers on the trackpad in the left pane, in the small steps
    // a Mac sends, under the pane's own scroll slop at first.
    final at = origin + Offset(10 * cell.width, 100);
    final bottom = scroll.position.pixels;
    final pan = await tester.startGesture(at, kind: PointerDeviceKind.trackpad);
    for (var i = 1; i <= 60; i++) {
      await pan.panZoomUpdate(at, pan: Offset(0, 2.0 * i));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await pan.panZoomEnd();
    await tester.pump(const Duration(milliseconds: 300));

    // The border used to take the pan, decided by the drag before it: it
    // jumped to the pointer and the pane never scrolled.
    expect(fake.commands.where((c) => c.startsWith('resize-pane')), isEmpty);
    expect(scroll.position.pixels, lessThan(bottom));
  });
}
