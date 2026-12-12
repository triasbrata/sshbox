import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/chat/claude_chat.dart';
import 'package:sshbox/src/chat/outbox.dart';
import 'package:sshbox/src/telemetry/app_log.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:xterm2/xterm.dart' show Terminal;

/// Claude Code's end of `claude -p --output-format stream-json`: whatever the
/// test says it wrote, and whatever the app sent it.
typedef OpenFor = Future<CommandChannel> Function(String command);

class _FakeClaude {
  final _output = StreamController<Uint8List>();
  final written = <String>[];
  var closed = false;

  late final CommandChannel channel = (
    output: _output.stream,
    write: (Uint8List data) => written.add(utf8.decode(data)),
    close: () {
      closed = true;
      unawaited(_output.close());
    },
  );

  /// One event, as the process writes it: one JSON object, one line.
  void event(Map<String, dynamic> event) =>
      _output.add(Uint8List.fromList(utf8.encode('${jsonEncode(event)}\n')));

  void line(String text) =>
      _output.add(Uint8List.fromList(utf8.encode('$text\n')));

  Future<void> end() => _output.close();

  /// The messages the app sent, decoded: not the probe it makes of the
  /// session's own settings once it is up.
  List<Map<String, dynamic>> get sent => [
    for (final line in written)
      if (!line.contains('"sshbox-settings-'))
        jsonDecode(line.trim()) as Map<String, dynamic>,
  ];
}

/// A transcript as the host keeps it: one JSON object a line, in the shapes
/// measured off real ones — most lines are not the conversation at all.
String _transcript(String sessionId) => [
  {'type': 'mode', 'sessionId': sessionId},
  {'type': 'permission-mode', 'sessionId': sessionId},
  {'type': 'attachment', 'sessionId': sessionId, 'isSidechain': false},
  // What the user typed, as the terminal records it: a plain string.
  {
    'type': 'user',
    'sessionId': sessionId,
    'isSidechain': false,
    'message': {'role': 'user', 'content': 'why is nginx slow?'},
  },
  // Put there by Claude Code, not typed: an image's caption, a notification.
  {
    'type': 'user',
    'sessionId': sessionId,
    'isMeta': true,
    'message': {'role': 'user', 'content': '[Image: original 1080x2400]'},
  },
  {
    'type': 'user',
    'sessionId': sessionId,
    'message': {
      'role': 'user',
      'content': '<task-notification>\n<task-id>b52</task-id>',
    },
  },
  {
    'type': 'assistant',
    'sessionId': sessionId,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'thinking', 'thinking': '', 'signature': 'CAQS'},
      ],
    },
  },
  {
    'type': 'assistant',
    'sessionId': sessionId,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'Let me read the error log.'},
        {
          'type': 'tool_use',
          'id': 'toolu_old',
          'name': 'Bash',
          'input': {'command': 'tail -n 50 /var/log/nginx/error.log'},
        },
      ],
    },
  },
  {
    'type': 'user',
    'sessionId': sessionId,
    'message': {
      'role': 'user',
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': 'toolu_old',
          'content': '3 upstream timeouts',
        },
      ],
    },
  },
  // A subagent's own chatter, which the session's own view leaves out.
  {
    'type': 'assistant',
    'sessionId': sessionId,
    'isSidechain': true,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'subagent working'},
      ],
    },
  },
  {
    'type': 'assistant',
    'sessionId': sessionId,
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'Three upstream timeouts.'},
      ],
    },
  },
  // What this chat sends is text blocks, and it is the user's words too.
  {
    'type': 'user',
    'sessionId': sessionId,
    'message': {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': 'and the fix?'},
      ],
    },
  },
  {
    'type': 'user',
    'sessionId': sessionId,
    'message': {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': '[Request interrupted by user]'},
      ],
    },
  },
  {'type': 'system', 'subtype': 'turn_duration', 'sessionId': sessionId},
].map(jsonEncode).join('\n');

/// A host with a transcript on it: the history command gets [history], the
/// chat itself a channel of its own.
({List<String> commands, Future<CommandChannel> Function(String) open})
_hostWithHistory(String? history) {
  final commands = <String>[];
  return (
    commands: commands,
    open: (String command) async {
      commands.add(command);
      if (command.contains(' -f ')) {
        // Following a session that, for this test, adds nothing more.
        return (
          output: StreamController<Uint8List>().stream,
          write: (Uint8List data) {},
          close: () {},
        );
      }
      if (command.contains('.jsonl')) {
        return (
          output: Stream.value(
            Uint8List.fromList(utf8.encode(history ?? '')),
          ),
          write: (Uint8List data) {},
          close: () {},
        );
      }
      if (command.contains('/usage')) return _says(usageOnHost);
      if (command.contains('/tasks')) return _says(tasksOnHost);
      return _FakeClaude().channel;
    },
  );
}

/// What `claude -p /usage` prints, for the next ask; empty reports no limit.
String usageOnHost = '';

/// A channel that says one thing and is then done.
CommandChannel _says(String text) => (
  output: Stream.value(Uint8List.fromList(utf8.encode(text))),
  write: (Uint8List data) {},
  close: () {},
);

/// What the session's task store holds on the host, for the next read of it.
String tasksOnHost = '';

/// [claude] for everything but a read of the plan's usage or of the task
/// store, which are answered from [usageOnHost] and [tasksOnHost] as the host
/// would.
Future<CommandChannel> Function(String) _routed(_FakeClaude claude) =>
    (command) async => command.contains('/usage')
        ? _says(usageOnHost)
        : command.contains('/tasks')
        ? _says(tasksOnHost)
        : claude.channel;

const _live = ClaudeAgent(
  sessionId: '3cae97ea-5874-4a0b-b8bd-6ad88edf0e2f',
  name: 'nginx look',
  cwd: '/srv/app',
  kind: 'background',
  id: '3cae97ea',
  status: 'idle',
  pid: 1241689,
);

/// [_live], had somebody typed `claude` into a terminal instead: no short id
/// to attach to, and no state.
final _interactive = ClaudeAgent(
  sessionId: _live.sessionId,
  name: _live.name,
  cwd: _live.cwd,
  kind: 'interactive',
  status: 'idle',
  pid: _live.pid,
);

/// [_live], once its process has gone: continued in place, not watched.
final _finished = ClaudeAgent(
  sessionId: _live.sessionId,
  name: _live.name,
  cwd: _live.cwd,
  kind: 'background',
  id: _live.id,
);

/// The history command's answer for a session that has said nothing yet.
CommandChannel _noHistory() => (
  output: Stream.value(Uint8List.fromList(utf8.encode('0\n'))),
  write: (Uint8List data) {},
  close: () {},
);

/// A host with a live session on it: the history command gets [history],
/// the follow command a channel this test writes into as the session goes
/// on, and Claude itself — if anything starts it — a channel of its own.
class _LiveHost {
  _LiveHost(
    this.history, {
    this.state = 'done',
    this.status,
    this.waitingFor,
    this.interactive = false,
  });

  String history;

  /// Whether the watched session is one somebody started at a terminal:
  /// listed with no short id and no state, as the CLI lists one.
  final bool interactive;

  /// Makes listing sessions, or opening the pane to type into, fail.
  bool agentsFail = false;
  bool paneOpenFails = false;

  /// What finding its tmux pane answers, and what typing into it answers.
  String pane = 'sshbox:pane %3\n';
  String typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';

  /// Every command that typed into a pane, and what went to it on stdin.
  final paneTyping = <({String command, List<String> stdin})>[];

  /// What `claude agents` says the watched session is doing right now.
  String? state;

  /// Its `status` and `waitingFor`, where a test says. Otherwise `busy`
  /// mid-turn and `idle` between turns, as the CLI gives them.
  String? status;
  String? waitingFor;
  final commands = <String>[];
  StreamController<Uint8List>? follow;
  var followClosed = false;

  /// Every terminal opened on the host: the command, what was typed into it,
  /// and whether it has been closed — in the order they were opened.
  final terminals = <({String command, List<String> typed, List<bool> closed})>[];

  /// Whether a terminal draws a prompt to type at. A TUI that never comes up
  /// is a test's to ask for.
  var terminalsDraw = true;

  /// What `claude agents` lists instead of the watched session, where a test
  /// says: one it has just started.
  Map<String, Object?>? listed;

  /// What `claude agents` lists first, a row a listing, before [listed]: a
  /// session just started, listed with no pid before it has one.
  final listings = <Map<String, Object?>>[];

  /// What Claude itself prints before it exits, where a test says: the CLI
  /// refusing to resume a session that is running.
  String? claudeSays;

  /// When set, `claude agents` answers only once it completes, as a slow
  /// host answers: what the session does meanwhile goes on.
  Future<void>? agentsGate;

  /// Whether `claude agents` still shows the session's process.
  var alive = true;

  /// Whether the connection is down: every command fails as one on a
  /// session being reconnected does.
  var down = false;

  Future<CommandChannel> openTerminal(String command) async {
    if (down) throw StateError('Not connected.');
    commands.add(command);
    final typed = <String>[];
    final closed = [false];
    terminals.add((command: command, typed: typed, closed: closed));
    final screen = StreamController<Uint8List>();
    if (terminalsDraw) {
      // What `claude attach` draws: its input line, which is the prompt, or
      // what a test says it shows instead.
      final draws = attachDraws ?? '\x1b[2J ❯ ';
      scheduleMicrotask(
        () => screen.add(Uint8List.fromList(utf8.encode(draws))),
      );
    }
    var drawn = 0;
    // The input line as Claude Code draws it: what is typed as it comes, and
    // each path pasted as its chip a moment later, once it has read the file.
    var line = '';
    void redraw() =>
        screen.add(Uint8List.fromList(utf8.encode('\r\n❯ $line')));
    return (
      output: screen.stream,
      write: (Uint8List data) {
        final keys = utf8.decode(data);
        typed.add(keys);
        chipsWhenTyped.add(drawn);
        final after = drawsAfterFirstKey;
        if (after != null && typed.length == 1) {
          screen.add(Uint8List.fromList(utf8.encode(after)));
          return;
        }
        if (keys.startsWith('\x1b[200~/')) {
          if (!drawChips) return;
          Timer(chipDelay, () {
            drawn++;
            line += '[Image #9] ';
            redraw();
          });
        } else if (keys != '\r') {
          line += keys;
          // Somebody at another terminal attached to the same session,
          // typing into the one input line they share.
          line += typedAtTerminal;
          typedAtTerminal = '';
          redraw();
        }
      },
      close: () {
        closed[0] = true;
        unawaited(screen.close());
      },
    );
  }

  /// What an attach draws when it comes up, in place of the input line.
  String? attachDraws;

  /// What an attach draws once the first key has been written to it, in
  /// place of the screen it had.
  String? drawsAfterFirstKey;

  /// Whether a terminal draws a chip for each path pasted into it.
  var drawChips = false;

  /// What is typed at the session's terminal as the chat's own text goes
  /// in, once, after it.
  var typedAtTerminal = '';

  /// How long a pasted path takes to become its chip.
  var chipDelay = const Duration(milliseconds: 50);

  /// How many chips each terminal had drawn when each of its writes came.
  final chipsWhenTyped = <int>[];

  /// What listing the session's sub-agents prints, one line each; and the
  /// lines of the sub-agent being read, whole, from which a read from a byte
  /// is cut.
  String subAgentsOut = '';
  List<String> subAgentLines = [];

  Future<CommandChannel> open(String command) async {
    if (down) throw StateError('Not connected.');
    commands.add(command);
    if (command.contains('ls "\$dir"')) return _says(subAgentsOut);
    if (command.contains('/subagents/') && command.contains('wc -c')) {
      final all = subAgentLines.isEmpty ? '' : '${subAgentLines.join('\n')}\n';
      final bytes = utf8.encode(all);
      final from = int.tryParse(
        RegExp(r'tail -c \+(\d+)').firstMatch(command)?.group(1) ?? '',
      );
      if (command.contains('head -c "\$s"') || from == null) {
        // The history: its size, then its end.
        return _says('${bytes.length}\n$all');
      }
      return _says('${bytes.length}\n${utf8.decode(bytes.sublist(from - 1))}');
    }
    if (paneOpenFails && command.contains('load-buffer')) {
      throw StateError('the pane would not open');
    }
    if (command.contains('list-panes')) {
      final stdin = <String>[];
      if (command.contains('load-buffer')) {
        paneTyping.add((command: command, stdin: stdin));
      }
      return (
        output: Stream.value(
          Uint8List.fromList(
            utf8.encode(command.contains('load-buffer') ? typedAnswer : pane),
          ),
        ),
        write: (Uint8List data) => stdin.add(utf8.decode(data)),
        close: () {},
      );
    }
    if (command.contains('agents --json') && listings.isNotEmpty) {
      return _says(jsonEncode([listings.removeAt(0)]));
    }
    final says = claudeSays;
    if (says != null && command.contains('stream-json')) return _says(says);
    final started = listed;
    if (command.contains('agents --json') && started != null) {
      return (
        output: Stream.value(
          Uint8List.fromList(utf8.encode(jsonEncode([started]))),
        ),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains('agents --json') && agentsFail) {
      throw StateError('the host would not list sessions');
    }
    if (command.contains('agents --json')) {
      final gate = agentsGate;
      if (gate != null) await gate;
      final listed = jsonEncode([
        {
          if (alive) 'pid': _live.pid,
          if (!interactive) 'id': _live.id,
          'cwd': _live.cwd,
          'kind': interactive ? 'interactive' : 'background',
          'sessionId': _live.sessionId,
          'name': _live.name,
          'status': status ?? (state == 'working' ? 'busy' : 'idle'),
          if (!interactive) 'state': ?state,
          'waitingFor': ?waitingFor,
        },
      ]);
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(listed))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains(' -f ')) {
      final controller = StreamController<Uint8List>();
      follow = controller;
      followClosed = false;
      return (
        output: controller.stream,
        write: (Uint8List data) {},
        close: () => followClosed = true,
      );
    }
    if (command.contains('.jsonl')) {
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(history))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains('/usage')) return _says(usageOnHost);
    if (command.contains('/tasks')) return _says(tasksOnHost);
    return _FakeClaude().channel;
  }

  /// The session writing one more line to its transcript.
  void adds(Object line) => follow!.add(
    Uint8List.fromList(
      utf8.encode(line is String ? line : '${jsonEncode(line)}\n'),
    ),
  );

  /// Whether Claude itself was started — a copy, or the session resumed.
  bool get startedClaude =>
      commands.any((command) => command.contains('stream-json'));
}

Map<String, Object?> _said(String text) => {
  'type': 'assistant',
  'message': {
    'role': 'assistant',
    'content': [
      {'type': 'text', 'text': text},
    ],
  },
};

/// Lets the events queued above reach the chat.
Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  // A chat closed while a host call is in flight must not go on to open
  // channels nobody will close: a tail -f or a claude -p held on the SSH
  // session for a tab that no longer exists.
  group('a chat closed mid-call opens nothing more', () {
    test('after `claude --bg` answers: no listing, no history, no tail', () async {
      final gate = Completer<void>();
      final opened = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          opened.add(command);
          if (command.contains(' --bg ')) {
            await gate.future;
            return (
              output: Stream.value(
                Uint8List.fromList(utf8.encode('backgrounded · e2e0c0de · x\n')),
              ),
              write: (Uint8List _) {},
              close: () {},
            );
          }
          // Anything later: a live session listed, a history, a tail.
          return _noHistory();
        },
      );
      final sent = chat.send('hello');
      await _settle();
      expect(opened.single, contains(' --bg '));
      chat.dispose();
      gate.complete();
      await sent;
      expect(opened, hasLength(1), reason: 'opened after dispose: $opened');
    });

    test('the model is not picked while a new chat\'s first message is '
        'starting it', () async {
      final gate = Completer<CommandChannel>();
      final chat = ClaudeChat(open: (_) => gate.future);
      addTearDown(chat.dispose);
      final sent = chat.send('first words');
      await _settle();
      expect(chat.modelStarting, isTrue);
      await chat.setModel('haiku');
      expect(chat.modelAlias, isNull, reason: 'the pick would be lost');
      gate.completeError(StateError('stopped'));
      await sent;
      expect(chat.modelStarting, isFalse);
    });

    test('the model is not picked while Claude is starting', () async {
      final gate = Completer<CommandChannel>();
      final chat = ClaudeChat(open: (_) => gate.future);
      final started = chat.start();
      expect(chat.modelStarting, isTrue);
      await chat.setModel('haiku');
      expect(chat.modelAlias, isNull);
      expect(chat.modelName, isNull);
      gate.complete(_FakeClaude().channel);
      await started;
      expect(chat.modelStarting, isFalse);
      chat.dispose();
    });

    test('no effort is picked while Claude is starting, and one picked '
        'before passes --effort', () async {
      final opened = <String>[];
      final gate = Completer<CommandChannel>();
      final chat = ClaudeChat(
        open: (command) {
          opened.add(command);
          return gate.future;
        },
      );
      await chat.setEffort('max');
      expect(chat.effort, 'max');
      final started = chat.start();
      expect(chat.modelStarting, isTrue);
      await chat.setEffort('low');
      expect(chat.effort, 'max', reason: 'the pick would be lost');
      expect(opened.single, contains('--effort max'));
      gate.complete(_FakeClaude().channel);
      await started;
      chat.dispose();
    });

    test('a claude -p whose open lands after dispose is closed', () async {
      final gate = Completer<CommandChannel>();
      final chat = ClaudeChat(open: (_) => gate.future);
      final started = chat.start();
      await _settle();
      chat.dispose();
      final claude = _FakeClaude();
      gate.complete(claude.channel);
      await started;
      expect(claude.closed, isTrue);
    });

    test('a tail whose open lands after dispose is closed', () async {
      final gate = Completer<CommandChannel>();
      final chat = ClaudeChat(
        open: (command) =>
            command.contains(' -f ') ? gate.future : Future.value(_noHistory()),
      );
      final picked = chat.continueFrom(
        const ClaudeAgent(
          sessionId: 'f44e6c8b-7c64-4ef9-8f88-aeb262622b73',
          name: 'x',
          cwd: '/srv',
          kind: 'background',
          id: 'e2e0c0de',
          state: 'done',
          pid: 4242,
        ),
      );
      await _settle();
      await _settle();
      chat.dispose();
      final tail = _FakeClaude();
      gate.complete(tail.channel);
      await picked;
      expect(tail.closed, isTrue);
    });
  });

  // What a Mac's e2e hit closing a chat tab: a "used after being disposed"
  // thrown after the test, failing the tests that came next.
  test('a chat closed while a new session starts and Claude still writes '
      'tells no one', () async {
    final started = StreamController<Uint8List>();
    final chat = ClaudeChat(
      open: (_) async =>
          (output: started.stream, write: (Uint8List _) {}, close: () {}),
    );
    final sent = chat.send('hello');
    await _settle();
    chat.dispose();
    // `claude --bg` answers after the tab has gone.
    started.add(Uint8List.fromList(utf8.encode('no session\n')));
    await started.close();
    await sent;

    final claude = _FakeClaude();
    final running = ClaudeChat(open: _routed(claude));
    await running.start();
    running.dispose();
    // A line Claude was writing as the tab closed.
    claude.event({
      'type': 'system',
      'subtype': 'init',
      'session_id': 'f44e6c8b-7c64-4ef9-8f88-aeb262622b73',
    });
    await _settle();
  });

  test('a turn becomes bubbles, and its tools fold their results in', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    await chat.start();
    expect(chat.ready, isTrue);

    claude.event({
      'type': 'system',
      'subtype': 'init',
      'session_id': 'f44e6c8b-7c64-4ef9-8f88-aeb262622b73',
      'cwd': '/srv/app',
    });
    await _settle();
    expect(chat.sessionId, 'f44e6c8b-7c64-4ef9-8f88-aeb262622b73');

    chat.send('  check the nginx log  ');
    expect(chat.busy, isTrue);
    expect(claude.sent.single, {
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'check the nginx log'},
        ],
      },
    });

    claude.event({
      'type': 'assistant',
      'message': {
        'content': [
          {'type': 'thinking', 'thinking': '', 'signature': 'CAQShwcK'},
          {'type': 'text', 'text': 'Let me look.'},
          {
            'type': 'tool_use',
            'id': 'toolu_01',
            'name': 'Bash',
            'input': {'command': 'tail -n 50 error.log', 'description': 'Read'},
          },
        ],
      },
    });
    await _settle();

    // The tool is still running: no result, and the call is already shown.
    final run = chat.entries.whereType<ChatToolRun>().single;
    expect(run.name, 'Bash');
    expect(run.summary, 'tail -n 50 error.log');
    expect(run.done, isFalse);
    // Claude's working is not part of the transcript.
    expect(
      chat.entries.whereType<ChatSaid>().map((said) => said.text),
      ['check the nginx log', 'Let me look.'],
    );

    claude.event({
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_01',
            'content': '3 upstream timeouts',
            'is_error': false,
          },
        ],
      },
    });
    await _settle();
    expect(run.done, isTrue);
    expect(run.result, '3 upstream timeouts');
    expect(run.failed, isFalse);
    // A result is not a user's turn, however it arrives.
    expect(chat.entries.whereType<ChatSaid>().length, 2);

    claude.event({'type': 'result', 'subtype': 'success'});
    await _settle();
    expect(chat.busy, isFalse);
  });

  test('a tool call\'s big strings are held cut, small ones whole', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    await chat.start();
    final big = 'x' * (ClaudeChat.inputStringLimit + 500);
    claude.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_big',
            'name': 'Write',
            'input': {'file_path': '/srv/a.txt', 'content': big},
          },
          {
            'type': 'tool_use',
            'id': 'toolu_small',
            'name': 'Write',
            'input': {'file_path': '/srv/b.txt', 'content': 'tiny'},
          },
        ],
      },
    });
    await _settle();
    final runs = chat.entries.whereType<ChatToolRun>().toList();
    final held = runs[0].input['content'] as String;
    expect(held.length, lessThan(ClaudeChat.inputStringLimit + 100));
    expect(held, endsWith('… 500 more characters'));
    expect(runs[0].input['file_path'], '/srv/a.txt');
    expect(runs[1].input['content'], 'tiny');
    // Nothing long: the very map, not a copy.
    final small = {'a': 'b'};
    expect(identical(ClaudeChat.trimToolInput(small), small), isTrue);
  });

  test('a refused tool shows as one, and the turn still ends', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    await chat.start();
    chat.send('fetch example.com');

    claude.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_02',
            'name': 'WebFetch',
            'input': {'url': 'https://example.com'},
          },
        ],
      },
    });
    claude.event({
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_02',
            'content':
                "Claude requested permissions to use WebFetch, but you "
                "haven't granted it yet.",
            'is_error': true,
          },
        ],
      },
    });
    await _settle();

    final run = chat.entries.whereType<ChatToolRun>().single;
    expect(run.failed, isTrue);
    expect(run.result, contains('permissions'));
  });

  test('a host with no Claude on it says so', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    await chat.start();

    // Not an event: what the shell wrote to stderr, folded into stdout.
    claude.line('Claude Code is not installed on this host (looked on PATH)');
    await claude.end();
    await _settle();

    final notices = chat.entries.whereType<ChatNotice>().toList();
    expect(notices.first.text, contains('not installed'));
    expect(notices.first.failed, isTrue);
    expect(chat.ended, isTrue);
    expect(chat.ready, isFalse);
  });

  test('a tool left running when Claude goes is not left spinning', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    await chat.start();
    chat.send('build it');
    claude.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_03',
            'name': 'Bash',
            'input': {'command': 'make'},
          },
        ],
      },
    });
    await _settle();
    expect(chat.entries.whereType<ChatToolRun>().single.done, isFalse);

    await claude.end();
    await _settle();
    expect(chat.entries.whereType<ChatToolRun>().single.done, isTrue);
    expect(chat.entries.whereType<ChatToolRun>().single.failed, isTrue);
    expect(chat.busy, isFalse);
  });

  test('a big result is cut rather than kept whole', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    await chat.start();
    claude.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_04',
            'name': 'Read',
            'input': {'file_path': '/var/log/syslog'},
          },
        ],
      },
    });
    claude.event({
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_04',
            'content': 'x' * 10000,
          },
        ],
      },
    });
    await _settle();
    final run = chat.entries.whereType<ChatToolRun>().single;
    expect(run.result!.length, lessThan(4200));
    expect(run.result, contains('6000 more characters'));
  });

  group('a message typed for one session does not reach another', () {
    ClaudeChat watching(_LiveHost host, {OpenFor? open}) {
      final chat = ClaudeChat(
        open: open ?? host.open,
        openTerminal: host.openTerminal,
        deliveryTimeout: const Duration(seconds: 30),
      );
      addTearDown(chat.dispose);
      return chat;
    }

    /// The notice that says where the message went instead, with what was
    /// written, since the view it was sent from is gone.
    void expectToldWhere(ClaudeChat chat, String starts) {
      final told = chat.entries
          .whereType<ChatNotice>()
          .where((n) => n.failed && n.text.startsWith(starts))
          .toList();
      // Once: said, and not twice over.
      expect(told, hasLength(1), reason: 'a notice starting "$starts"');
      expect(told.single.text, contains('hello'));
    }

    test('moved off before the host has said what it is doing: no terminal '
        'is opened at all', () async {
      final host = _LiveHost('0\n');
      final chat = watching(host);
      await chat.continueFrom(_live);

      final gate = Completer<void>();
      host.agentsGate = gate.future;
      chat.send('hello');
      await _settle();
      await chat.newChat();
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(host.terminals, isEmpty);
      expect(host.paneTyping, isEmpty);
      expectToldWhere(chat, 'Not sent to “');
    });

    test('moved off while the attach comes up: it types nothing and is let go',
        () async {
      final host = _LiveHost('0\n');
      final chat = watching(host);
      await chat.continueFrom(_live);

      chat.send('hello');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await chat.newChat();
      await Future<void>.delayed(const Duration(milliseconds: 1500));

      expect(host.terminals.single.typed, isEmpty);
      expect(host.terminals.single.closed.single, isTrue);
      expectToldWhere(chat, 'Not sent to “');
    });

    test('moved off while an attach that never draws is waited on: it is let '
        'go at once, not after the delivery timeout', () async {
      final host = _LiveHost('0\n')..terminalsDraw = false;
      final chat = watching(host);
      await chat.continueFrom(_live);

      chat.send('hello');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(host.terminals.single.closed.single, isFalse);
      await chat.newChat();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // 30 s is the timeout: this is well inside it.
      expect(host.terminals.single.closed.single, isTrue);
      expect(host.terminals.single.typed, isEmpty);
      expectToldWhere(chat, 'Not sent to “');
    });

    test('moved off after it was typed but before Enter: the Enter that '
        'would send it is held back, and the text is said to be at the '
        'terminal', () async {
      final host = _LiveHost('0\n');
      final chat = watching(host);
      await chat.continueFrom(_live);

      chat.send('hello');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(host.terminals.single.typed, ['hello']);
      await chat.newChat();
      await Future<void>.delayed(const Duration(milliseconds: 1500));

      expect(host.terminals.single.typed, ['hello']);
      expect(host.terminals.single.closed.single, isTrue);
      expectToldWhere(chat, 'Typed into “');
      expect(chat.entries.whereType<ChatNotice>().last.text,
          contains('not sent'));
    });

    test('another session picked meanwhile', () async {
      final host = _LiveHost('0\n');
      final chat = watching(host);
      await chat.continueFrom(_live);

      final gate = Completer<void>();
      host.agentsGate = gate.future;
      chat.send('hello');
      await _settle();
      // Picked from the list while the message was on its way.
      final other = chat.continueFrom(
        const ClaudeAgent(
          sessionId: 'cf58d27a-da65-4e9b-a896-078306134024',
          name: 'Zsh config fix',
          cwd: '/home/me',
          kind: 'background',
          id: 'cf58d27a',
          state: 'done',
        ),
      );
      gate.complete();
      await other;
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(host.terminals, isEmpty);
      expectToldWhere(chat, 'Not sent to “');
    });

    test('a tmux pane: moved off while the host script opens, no key is '
        'written to it', () async {
      final host = _LiveHost('0\n', interactive: true);
      late final ClaudeChat chat;
      chat = watching(
        host,
        open: (command) async {
          // Replaced at the very moment the pane's channel is being opened.
          if (command.contains('load-buffer')) await chat.newChat();
          return host.open(command);
        },
      );
      await chat.continueFrom(_interactive);

      chat.send('hello');
      await Future<void>.delayed(const Duration(milliseconds: 300));

      // The script was started, and given nothing on its stdin: no keys.
      expect(host.paneTyping.single.stdin, isEmpty);
      expect(host.terminals, isEmpty);
      expectToldWhere(chat, 'Not sent to “');
    });

    test('the session ending before the message is typed, while the Claude '
        'that takes over is still starting: it is not typed into the '
        'finished session', () async {
      final host = _LiveHost('0\n');
      final starting = Completer<void>();
      final chat = watching(
        host,
        open: (command) async {
          // The resumed Claude that takes the session over, held back.
          if (command.contains('stream-json')) await starting.future;
          return host.open(command);
        },
      );
      await chat.continueFrom(_live);

      final gate = Completer<void>();
      host.agentsGate = gate.future;
      chat.send('hello');
      await _settle();
      host.adds('\nsshbox:ended\n');
      await host.follow!.close();
      await _settle();
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      // The chat went on in place, as a Claude of its own; the old attach
      // was never opened and the message says so.
      expect(host.terminals, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().firstWhere(
        (said) => said.text == 'hello',
      );
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('moved off'));
      starting.complete();
      await _settle();
    });
  });

  group('a question Claude asks', () {
    // As 2.1.287 sent them, measured against a real claude -p on stdio.
    const callId = 'toolu_014VYdGV2EsfHT7aXFQdgyu9';
    const questions = [
      {
        'question': 'Which colours?',
        'header': 'Colours',
        'multiSelect': true,
        'options': [
          {'label': 'Red', 'description': 'A warm colour.'},
          {'label': 'Blue', 'description': 'A cool colour.'},
        ],
      },
      {
        'question': 'Which size?',
        'header': 'Size',
        'multiSelect': false,
        'options': [
          {'label': 'Small', 'description': 'Small.'},
          {'label': 'Large', 'description': 'Large.', 'preview': 'XL\n  L'},
        ],
      },
    ];
    const input = {'questions': questions};

    Map<String, dynamic> toolUse([String id = callId]) => {
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': id,
            'name': 'AskUserQuestion',
            'input': input,
          },
        ],
      },
    };

    Map<String, dynamic> request([String id = callId, String requestId = 'r1']) =>
        {
          'type': 'control_request',
          'request_id': requestId,
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': 'AskUserQuestion',
            'display_name': 'AskUserQuestion',
            'input': input,
            'tool_use_id': id,
            'requires_user_interaction': true,
          },
        };

    Future<(ClaudeChat, _FakeClaude)> started() async {
      final claude = _FakeClaude();
      final chat = ClaudeChat(open: (_) async => claude.channel);
      addTearDown(chat.dispose);
      await chat.start();
      return (chat, claude);
    }

    test('shows as a question, which the CLI then asks this chat to answer, '
        'and the answer goes back as allow with the answers added', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();

      // One entry, a question and not a tool row, now waiting on the user.
      expect(chat.entries.whereType<ChatToolRun>(), isEmpty);
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;
      expect(ask.questions.map((q) => q.header), ['Colours', 'Size']);
      expect(ask.questions[0].multiSelect, isTrue);
      expect(ask.questions[1].options[1].preview, 'XL\n  L');
      expect(ask.answerable, isTrue);

      final sent = chat.answer(ask, {
        'Which colours?': 'Red, Blue',
        'Which size?': 'Gigantic',
      });
      expect(sent, isTrue);
      expect(claude.sent.single, {
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': 'r1',
          'response': {
            'behavior': 'allow',
            'updatedInput': {
              ...input,
              'answers': {
                'Which colours?': 'Red, Blue',
                'Which size?': 'Gigantic',
              },
            },
          },
        },
      });
      // Shown answered at once, and not answerable twice.
      expect(ask.answers!['Which size?'], 'Gigantic');
      expect(ask.answerable, isFalse);
      expect(chat.answer(ask, {'Which colours?': 'x', 'Which size?': 'y'}),
          isFalse);
      expect(claude.sent, hasLength(1));
    });

    test('an answer missing a question is not sent', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;

      expect(chat.answer(ask, {'Which colours?': 'Red'}), isFalse);
      expect(claude.sent, isEmpty);
      expect(ask.answerable, isTrue);
    });

    test('dismissing it denies the call with a message', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;

      expect(chat.decline(ask), isTrue);
      final response = (claude.sent.single['response'] as Map)['response'] as Map;
      expect(response['behavior'], 'deny');
      expect(response['message'], contains('dismissed the question'));
      expect(ask.declined, isTrue);
      expect(ask.answerable, isFalse);
    });

    test('the request may come before the call, and still makes one entry',
        () async {
      final (chat, claude) = await started();
      claude.event(request());
      claude.event(toolUse());
      await _settle();

      expect(chat.entries.whereType<ChatQuestion>(), hasLength(1));
      expect(
        chat.entries.whereType<ChatQuestion>().single.ask.answerable,
        isTrue,
      );
    });

    test('the CLI taking its request back ends the chance to answer', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;

      claude.event({'type': 'control_cancel_request', 'request_id': 'r1'});
      await _settle();
      expect(ask.answerable, isFalse);
      expect(chat.answer(ask, {
        'Which colours?': 'Red',
        'Which size?': 'Small',
      }), isFalse);
      expect(claude.sent, isEmpty);
    });

    test('the process going away ends it too', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;

      await claude.end();
      await _settle();
      expect(ask.answerable, isFalse);
      expect(ask.open, isTrue);
    });

    test('the tool result settles it: the answers, or a dismissal', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      claude.event({
        'type': 'user',
        'message': {
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': callId,
              'content': 'The user answered: "Which colours?"="Red".',
            },
          ],
        },
        'tool_use_result': {
          'questions': questions,
          'answers': {'Which colours?': 'Red', 'Which size?': 'Large'},
        },
      });
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;
      expect(ask.answers, {'Which colours?': 'Red', 'Which size?': 'Large'});
      expect(ask.answerable, isFalse);

      // A second question, dismissed elsewhere.
      claude.event(toolUse('toolu_2'));
      claude.event({
        'type': 'user',
        'message': {
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 'toolu_2',
              'content': 'The user dismissed the question without answering.',
              'is_error': true,
            },
          ],
        },
        'tool_use_result': 'Error: The user dismissed the question.',
      });
      await _settle();
      final second = chat.entries.whereType<ChatQuestion>().last.ask;
      expect(second.declined, isTrue);
      expect(second.answers, isNull);
    });

    test('any other tool the CLI asks about is refused at once, so it never '
        'waits', () async {
      final (_, claude) = await started();
      claude.event({
        'type': 'control_request',
        'request_id': 'r9',
        'request': {
          'subtype': 'can_use_tool',
          'tool_name': 'Bash',
          'input': {'command': 'rm -rf /srv'},
          'tool_use_id': 'toolu_9',
        },
      });
      await _settle();

      final response = (claude.sent.single['response'] as Map)['response'] as Map;
      expect(claude.sent.single['response']['request_id'], 'r9');
      expect(response['behavior'], 'deny');
      expect(response['message'], contains('Bash was refused'));
    });

    test('a refused tool is also said in the chat, once a turn, pointing at '
        'the permission menu', () async {
      final (chat, claude) = await started();
      for (final id in ['r1', 'r2']) {
        claude.event({
          'type': 'control_request',
          'request_id': id,
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': 'Bash',
            'input': {'command': 'ls'},
            'tool_use_id': 'toolu_$id',
          },
        });
      }
      await _settle();
      final said = chat.entries
          .whereType<ChatNotice>()
          .where((n) => n.text.contains('Bash was refused'))
          .toList();
      expect(said, hasLength(1));
      expect(said.single.failed, isTrue);
      expect(said.single.text, contains('⋮ menu'));
    });

    // THE INVARIANT: nothing chat writes reaches a process or session that
    // has been replaced, and no write is dropped without saying so. One test
    // for each event that replaces what chat writes to.
    group('nothing is written to a process that has been replaced', () {
      const answers = {'Which colours?': 'Red', 'Which size?': 'Small'};

      /// A chat of its own, whose every Claude is a fake kept in [fakes], with
      /// a question open in the first.
      Future<(ClaudeChat, List<_FakeClaude>, ChatAsk)> asking({
        Future<void>? hold,
      }) async {
        final fakes = <_FakeClaude>[];
        final chat = ClaudeChat(
          open: (command) async {
            // Reads the chat makes beside its Claude — the transcript, its
            // tasks, the plan's usage — are not one.
            if (!command.contains('stream-json')) return _noHistory();
            if (fakes.isNotEmpty && hold != null) await hold;
            final fake = _FakeClaude();
            fakes.add(fake);
            return fake.channel;
          },
        );
        await chat.start();
        fakes.single.event(toolUse());
        fakes.single.event(request());
        await _settle();
        return (chat, fakes, chat.entries.whereType<ChatQuestion>().single.ask);
      }

      /// The answer cannot be sent, whichever way it is tried, and not even
      /// when the question still believes the old process is waiting.
      void expectNothingReaches(
        ClaudeChat chat,
        List<_FakeClaude> fakes,
        ChatAsk ask,
      ) {
        expect(ask.answerable, isFalse);
        expect(chat.answer(ask, answers), isFalse);
        expect(chat.decline(ask), isFalse);
        // The clearing is the first line; the gate is the second: put the
        // request id back, as if nothing had cleared it.
        ask.requestId = 'r1';
        expect(chat.answer(ask, answers), isFalse);
        expect(chat.decline(ask), isFalse);
        ask.requestId = null;
        for (final fake in fakes) {
          expect(fake.written, isEmpty);
        }
        expect(ask.answers, isNull);
        expect(ask.declined, isFalse);
      }

      test('a question the CLI never asked about, whatever its request id '
          'says, is not written for', () async {
        final (chat, fakes, _) = await asking();
        addTearDown(chat.dispose);
        // Made here, not from a request: no process is its own.
        final invented = ChatAsk.parse(callId, input)!..requestId = 'r-made-up';
        expect(chat.answer(invented, answers), isFalse);
        expect(chat.decline(invented), isFalse);
        expect(fakes.single.written, isEmpty);
      });

      test('a ⋮ mode change and the restart it makes', () async {
        final (chat, fakes, ask) = await asking();
        addTearDown(chat.dispose);
        await chat.restart(permission: ChatPermission.plan);
        expect(fakes, hasLength(2));
        expectNothingReaches(chat, fakes, ask);
      });

      test('a reconnect, which starts Claude again once the old one is gone',
          () async {
        final (chat, fakes, ask) = await asking();
        addTearDown(chat.dispose);
        await fakes.single.end();
        await _settle();
        await chat.resume();
        expect(fakes, hasLength(2));
        expectNothingReaches(chat, fakes, ask);
      });

      test('New chat', () async {
        final (chat, fakes, ask) = await asking();
        addTearDown(chat.dispose);
        await chat.newChat();
        expectNothingReaches(chat, fakes, ask);
      });

      test('another session picked in the sidebar', () async {
        final (chat, fakes, ask) = await asking();
        addTearDown(chat.dispose);
        await chat.continueFrom(
          const ClaudeAgent(
            sessionId: 'cf58d27a-da65-4e9b-a896-078306134024',
            name: 'Zsh config fix',
            cwd: '/home/me',
            kind: 'background',
            id: 'cf58d27a',
            state: 'done',
          ),
        );
        expect(fakes, hasLength(2));
        expectNothingReaches(chat, fakes, ask);
      });

      test('the process ending, after which a message is refused out loud',
          () async {
        final (chat, fakes, ask) = await asking();
        addTearDown(chat.dispose);
        await fakes.single.end();
        await _settle();
        expectNothingReaches(chat, fakes, ask);

        await chat.send('are you there?');
        expect(fakes.single.written, isEmpty);
        final notice = chat.entries.whereType<ChatNotice>().last;
        expect(notice.failed, isTrue);
        expect(notice.text, contains('Not sent: Claude is not running'));
        expect(notice.text, contains('are you there?'));
      });

      test('the tab closing', () async {
        final (chat, fakes, ask) = await asking();
        chat.dispose();
        expect(chat.answer(ask, answers), isFalse);
        expect(chat.decline(ask), isFalse);
        ask.requestId = 'r1';
        expect(chat.answer(ask, answers), isFalse);
        expect(fakes.single.written, isEmpty);
        expect(chat.unsendable, 'This chat is closed.');
      });

      test('a restart still under way: the box is not for sending, the old '
          'process gets nothing, and a message is refused out loud', () async {
        final release = Completer<void>();
        final (chat, fakes, ask) = await asking(hold: release.future);
        addTearDown(chat.dispose);
        final restarting = chat.restart(permission: ChatPermission.bypass);
        await _settle();

        // Between the old process and the new one.
        expect(chat.ready, isFalse);
        expect(chat.unsendable, isNotNull);
        await chat.send('hello');
        expect(fakes.single.written, isEmpty);
        expect(chat.entries.whereType<ChatNotice>().last.text,
            contains('Not sent'));
        expectNothingReaches(chat, fakes, ask);

        release.complete();
        await restarting;
        expect(chat.unsendable, isNull);
        // And the new process is written to as before.
        await chat.send('now it is up');
        expect(fakes.last.sent.single['type'], 'user');
      });

      test('a message while Claude is still answering is refused out loud, '
          'not dropped', () async {
        final (chat, fakes, _) = await asking();
        addTearDown(chat.dispose);
        await chat.send('first');
        await chat.send('second');
        expect(fakes.single.sent.where((m) => m['type'] == 'user'), hasLength(1));
        expect(chat.entries.whereType<ChatNotice>().last.text,
            allOf(contains('Not sent: Claude is still answering.'),
                contains('second')));
      });
    });

    test('only the tool spelt AskUserQuestion is ever allowed: a lookalike '
        'name, even on a real question\'s id, is denied and opens nothing',
        () async {
      for (final name in <Object?>[
        'askuserquestion',
        'ASKUSERQUESTION',
        'AskUserQuestion ',
        ' AskUserQuestion',
        'AskUserQuestion\u200b',
        'AskUserQuestionX',
        'Ask UserQuestion',
        'mcp__srv__AskUserQuestion',
        'Bash',
        '',
        null,
        5,
      ]) {
        final (chat, claude) = await started();
        // A genuine question, called but not yet asked about.
        claude.event(toolUse());
        // Then a request that carries its id and its input but another name.
        claude.event({
          'type': 'control_request',
          'request_id': 'r-lookalike',
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': name,
            'input': input,
            'tool_use_id': callId,
            'requires_user_interaction': true,
          },
        });
        await _settle();

        final ask = chat.entries.whereType<ChatQuestion>().single.ask;
        expect(ask.answerable, isFalse, reason: 'a request named "$name"');
        expect(chat.answer(ask, {
          'Which colours?': 'Red',
          'Which size?': 'Small',
        }), isFalse, reason: '"$name"');
        final reply = (claude.sent.single['response'] as Map)['response'] as Map;
        expect(reply['behavior'], 'deny', reason: '"$name"');
        expect(claude.sent.single['response']['request_id'], 'r-lookalike');
        // Nothing but that one refusal was ever written.
        expect(claude.sent, hasLength(1), reason: '"$name"');
      }
    });

    test('no response but the answer\'s is an allow, and that adds `answers` '
        'to the call\'s own input and nothing else', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      claude.event({
        'type': 'control_request',
        'request_id': 'r-bash',
        'request': {
          'subtype': 'can_use_tool',
          'tool_name': 'Bash',
          'input': {'command': 'id'},
          'tool_use_id': 'toolu_bash',
        },
      });
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;
      chat.answer(ask, {'Which colours?': 'Red', 'Which size?': 'Small'});

      final allows = [
        for (final m in claude.sent)
          if (((m['response'] as Map)['response'] as Map?)?['behavior'] ==
              'allow')
            m,
      ];
      expect(allows, hasLength(1));
      final updated =
          (((allows.single['response'] as Map)['response'] as Map)['updatedInput']
              as Map);
      expect(updated.keys.toSet(), {...input.keys, 'answers'});
      expect(updated['questions'], input['questions']);
      expect((allows.single['response'] as Map)['request_id'], 'r1');
    });

    test('an answer for a question that is not there, or short of one, is '
        'not sent', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;

      expect(chat.answer(ask, {
        'Which colours?': 'Red',
        'Which size?': 'Small',
        'Anything else?': 'rm -rf',
      }), isFalse);
      expect(claude.sent, isEmpty);
      expect(ask.answerable, isTrue);
    });

    test('a question already answered is not asked about again', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request());
      await _settle();
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;
      chat.answer(ask, {'Which colours?': 'Red', 'Which size?': 'Small'});
      claude.written.clear();

      claude.event(request(callId, 'r-again'));
      await _settle();
      expect(ask.answerable, isFalse);
      final reply = (claude.sent.single['response'] as Map)['response'] as Map;
      expect(reply['behavior'], 'deny');
    });

    test('a refusal names the tool only as bounded text', () async {
      final (_, claude) = await started();
      claude.event({
        'type': 'control_request',
        'request_id': 'r-long',
        'request': {
          'subtype': 'can_use_tool',
          'tool_name': 'X\x1b[31m\x07${'y' * 200}',
          'input': const {},
          'tool_use_id': 'toolu_x',
        },
      });
      await _settle();
      final message =
          ((claude.sent.single['response'] as Map)['response'] as Map)['message']
              as String;
      expect(message, isNot(contains('\x1b')));
      expect(message, isNot(contains('\x07')));
      expect(message.length, lessThan(300));
    });

    test('a request that is not even an object gets an error, never silence',
        () async {
      final (chat, claude) = await started();
      claude.event({
        'type': 'control_request',
        'request_id': 'r-bad',
        'request': 'can_use_tool',
      });
      claude.event({'type': 'control_request', 'request_id': 'r-none'});
      await _settle();

      expect(claude.sent, hasLength(2));
      for (final reply in claude.sent) {
        expect((reply['response'] as Map)['subtype'], 'error');
      }
      expect(claude.sent.map((r) => (r['response'] as Map)['request_id']),
          ['r-bad', 'r-none']);
      expect(chat.entries.whereType<ChatQuestion>(), isEmpty);
    });

    test('asked again while still open: the older request gets an error and '
        'the newer is the one answered', () async {
      final (chat, claude) = await started();
      claude.event(toolUse());
      claude.event(request(callId, 'r-old'));
      claude.event(request(callId, 'r-new'));
      await _settle();

      final older = claude.sent.single['response'] as Map;
      expect(older['subtype'], 'error');
      expect(older['request_id'], 'r-old');
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;
      expect(ask.requestId, 'r-new');
      claude.written.clear();
      expect(
        chat.answer(ask, {'Which colours?': 'Red', 'Which size?': 'Small'}),
        isTrue,
      );
      expect((claude.sent.single['response'] as Map)['request_id'], 'r-new');
    });

    test('a request of a kind this chat does not know gets an error, and a '
        'malformed question is refused', () async {
      final (chat, claude) = await started();
      claude.event({
        'type': 'control_request',
        'request_id': 'r5',
        'request': {'subtype': 'something_new'},
      });
      claude.event({
        'type': 'control_request',
        'request_id': 'r6',
        'request': {
          'subtype': 'can_use_tool',
          'tool_name': 'AskUserQuestion',
          'input': {'questions': 'not a list'},
          'tool_use_id': 'toolu_6',
        },
      });
      await _settle();

      expect(chat.entries.whereType<ChatQuestion>(), isEmpty);
      expect(claude.sent, hasLength(2));
      expect((claude.sent[0]['response'] as Map)['subtype'], 'error');
      final refused = (claude.sent[1]['response'] as Map)['response'] as Map;
      expect(refused['behavior'], 'deny');
    });

    test('read back from a transcript it shows the answer that was given, '
        'and a question never answered stays open with nobody to ask',
        () async {
      // As the transcript file holds them: the call, then the user line with
      // toolUseResult. The second call has no result yet.
      final text = [
        jsonEncode(toolUse()),
        jsonEncode({
          'type': 'user',
          'message': {
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': callId,
                'content': 'The user answered: …',
              },
            ],
          },
          'toolUseResult': {
            'questions': questions,
            'answers': {'Which colours?': 'Red, Blue', 'Which size?': 'XL'},
          },
        }),
        jsonEncode(toolUse('toolu_open')),
      ].join('\n');
      final size = utf8.encode('$text\n').length;
      final host = _LiveHost('$size\n$text\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      final asks = [for (final q in chat.entries.whereType<ChatQuestion>()) q.ask];
      expect(asks, hasLength(2));
      expect(asks[0].answers, {'Which colours?': 'Red, Blue', 'Which size?': 'XL'});
      expect(asks[1].open, isTrue);
      expect(asks[1].answerable, isFalse);
      // Nothing was sent: a watched session is answered at its terminal.
      expect(host.startedClaude, isFalse);
    });

    test('a session held at a question says so, in its row and when typed '
        'into', () {
      final asking = ClaudeAgent.fromJson({
        'sessionId': 'aaaa1111-0000-0000-0000-000000000000',
        'id': 'aaaa1111',
        'status': 'idle',
        'state': 'blocked',
        'waitingFor': 'input needed',
      })!;
      final approving = ClaudeAgent.fromJson({
        'sessionId': 'bbbb2222-0000-0000-0000-000000000000',
        'status': 'idle',
        'waitingFor': 'permission prompt',
      })!;
      expect(asking.asking, isTrue);
      expect(asking.waitingText, 'an answer');
      expect(approving.asking, isFalse);
      expect(approving.waitingText, 'permission prompt');
    });
  });

  test('the command finds Claude, starts where the files are, and '
      'resumes', () {
    final command = ClaudeChat.command(
      cwd: "/srv/it's here",
      permission: ChatPermission.bypass,
      resume: 'f44e6c8b',
    );
    // JSON both ways, and permission prompts sent to this chat over stdio —
    // which is what gets it the AskUserQuestion tool; --permission-prompts
    // none withholds it.
    expect(command, contains('--input-format stream-json'));
    expect(command, contains('--output-format stream-json'));
    expect(command, contains('--permission-mode bypassPermissions'));
    expect(command, contains('--permission-prompt-tool stdio'));
    expect(command, isNot(contains('--permission-prompts none')));
    // An exec channel's shell is not a login shell: PATH first, then the
    // installer's own places, then the login shell's PATH.
    expect(command, contains(r'command -v claude'));
    expect(command, contains(r'"$HOME/.local/bin/claude"'));
    expect(command, contains(r'"$SHELL" -lc "command -v claude"'));
    // Only stdout crosses the channel, so stderr has to join it.
    expect(command, contains('2>&1'));
  });

  test('the directory and the session reach Claude exactly as given, '
      'whatever they hold', () async {
    // Run the command the way an SSH exec does — handed to a shell, which
    // runs its sh -c — with a stand-in claude that says where it started and
    // what it was given. Asserting on the command's text is what let a
    // quote that closed the outer one through: it read right and ran wrong.
    final root = await Directory.systemTemp.createTemp('chat-command');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/bin').create();
    final claude = File('${bin.path}/claude')
      ..writeAsStringSync('#!/bin/sh\npwd\nprintf "%s\\n" "\$@"\n');
    await Process.run('chmod', ['+x', claude.path]);
    const session = r"s'1 $(echo RAN)";

    for (final name in ['my dir', "it's here", r'$(echo RAN)', 'a;b']) {
      final dir = await Directory('${root.path}/$name').create();
      final result = await Process.run(
        'sh',
        ['-c', ClaudeChat.command(cwd: dir.path, resume: session)],
        environment: {'PATH': '${bin.path}:/usr/bin:/bin'},
      );
      final lines = (result.stdout as String).split('\n');
      expect(lines.first, dir.path, reason: 'started in "$name"');
      final at = lines.indexOf('--resume');
      expect(at, isNot(-1), reason: 'resumed in "$name"');
      expect(lines[at + 1], session, reason: 'the session, in "$name"');
      expect(result.stdout, isNot(contains('RAN\n')), reason: name);
    }
  });

  test('with no directory of its own it starts where the login does', () {
    expect(ClaudeChat.command(), isNot(contains('cd ')));
    expect(
      ClaudeChat.command(),
      contains('--permission-mode acceptEdits'),
    );
    expect(ClaudeChat.command(), isNot(contains('--resume')));
  });

  test('changing what Claude may do restarts it on the same '
      'conversation', () async {
    final channels = <_FakeClaude>[];
    final commands = <String>[];
    final chat = ClaudeChat(
      open: (command) async {
        commands.add(command);
        final claude = _FakeClaude();
        channels.add(claude);
        return claude.channel;
      },
    );
    addTearDown(chat.dispose);
    await chat.start();
    channels.single.event({
      'type': 'system',
      'subtype': 'init',
      'session_id': 'abc-123',
    });
    await _settle();

    await chat.restart(permission: ChatPermission.plan);
    expect(chat.permission, ChatPermission.plan);
    expect(channels.first.closed, isTrue);
    expect(commands.length, 2);
    expect(commands.first, isNot(contains('--resume')));
    // The second process picks the conversation up where the first left it.
    // How the id is quoted is the test above's; this one is that it is there.
    expect(commands.last, contains('--resume'));
    expect(commands.last, contains('abc-123'));
    expect(commands.last, contains('--permission-mode plan'));
    expect(chat.ready, isTrue);
    // Stopping on purpose is not Claude going away.
    expect(chat.ended, isFalse);
  });

  test('the sessions on the host come back however each row is shaped',
      () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    // Exactly the shapes the CLI prints: a background session at work, one
    // sitting idle, an interactive one — which carries no id and no state —
    // and one whose process has gone, which carries no pid and no status.
    claude.line(jsonEncode([
      {
        'pid': 4079548,
        'id': '81badf4a',
        'cwd': '/srv/app',
        'kind': 'background',
        'startedAt': 1789740731285,
        'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
        'name': 'chat mode feature',
        'status': 'busy',
        'state': 'working',
      },
      {
        'pid': 340952,
        'id': '1e2f8fcd',
        'cwd': '/srv/app',
        'kind': 'background',
        'sessionId': '399b2842-52ea-4019-8f0c-3f44192ab977',
        'name': 'database client ui development',
        'status': 'idle',
        'state': 'done',
      },
      {
        'pid': 1259765,
        'cwd': '/home/me',
        'kind': 'interactive',
        'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
        'name': 'dev-e0',
        'status': 'idle',
      },
      {
        'id': 'cf58d27a',
        'cwd': '/home/me',
        'kind': 'background',
        'sessionId': 'cf58d27a-da65-4e9b-a896-078306134024',
        'name': 'Zsh config fix',
        'state': 'done',
      },
      // Nothing to resume, and nothing that is a row at all: both left out
      // rather than drawn half empty.
      {'kind': 'background', 'name': 'no session here'},
      'not a row',
    ]));
    // The fake's close waits for a listener, so the listing is under way
    // before the stream ends.
    final listing = chat.agents();
    await claude.end();
    final agents = await listing;
    expect(agents.map((agent) => agent.name), [
      'chat mode feature',
      'database client ui development',
      'dev-e0',
      'Zsh config fix',
    ]);
    final [busy, idle, interactive, finished] = agents;
    expect(busy.live, isTrue);
    expect(busy.busy, isTrue);
    expect(idle.live, isTrue);
    expect(idle.busy, isFalse);
    // An interactive session has no short id, which is why none can be
    // attached, and somebody is typing into it.
    expect(interactive.interactive, isTrue);
    expect(interactive.id, isNull);
    expect(interactive.live, isTrue);
    // No pid: the process has gone, whatever else the row says.
    expect(finished.live, isFalse);
    expect(finished.busy, isFalse);
    expect(busy.startedAt, DateTime.fromMillisecondsSinceEpoch(1789740731285));
  });

  test('a word from the host beside the list does not cost the list',
      () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    // stderr is folded into stdout, so a warning can sit in front of it.
    claude.line('warning: something the host wanted to say');
    claude.line(jsonEncode([
      {
        'pid': 1,
        'id': 'aaaa1111',
        'cwd': '/srv',
        'kind': 'background',
        'sessionId': 'aaaa1111-0000-0000-0000-000000000000',
        'name': 'still found',
        'status': 'idle',
      },
    ]));
    final listing = chat.agents();
    await claude.end();
    expect((await listing).single.name, 'still found');
  });

  test('a host whose Claude has no agents command says what it said',
      () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    claude.line("error: unknown command 'agents'");
    // The expectation is attached before the stream ends, so the throw has
    // somewhere to land.
    final listing = expectLater(
      chat.agents(),
      throwsA(
        isA<SshSessionException>().having(
          (error) => '$error',
          'what the host said',
          contains("unknown command 'agents'"),
        ),
      ),
    );
    await claude.end();
    await listing;
  });

  test('picking up a session that has finished continues it where it was',
      () async {
    final commands = <String>[];
    final chat = ClaudeChat(
      open: (command) async {
        commands.add(command);
        if (command.contains('.jsonl')) return _noHistory();
        if (command.contains('/usage')) return _says(usageOnHost);
        if (command.contains('/tasks')) return _says(tasksOnHost);
        return _FakeClaude().channel;
      },
    );
    addTearDown(chat.dispose);

    await chat.continueFrom(
      const ClaudeAgent(
        sessionId: 'cf58d27a-da65-4e9b-a896-078306134024',
        name: 'Zsh config fix',
        cwd: '/home/me',
        kind: 'background',
        id: 'cf58d27a',
      ),
    );

    expect(commands.last, contains('--resume'));
    expect(commands.last, contains('cf58d27a-da65-4e9b-a896-078306134024'));
    expect(commands.last, isNot(contains('--fork-session')));
    expect(
      chat.entries.whereType<ChatNotice>().single.text,
      allOf(contains('Zsh config fix'), isNot(contains('copy'))),
    );
  });

  test('listing the sessions, and the id of one continued, reach Claude '
      'exactly as given', () async {
    // The same real shell the command test uses: what a session id holds —
    // and a name holds anything the user typed — must not be read by any
    // shell it passes through.
    final root = await Directory.systemTemp.createTemp('chat-agents');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/bin').create();
    final claude = File('${bin.path}/claude')
      ..writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$@"\n');
    await Process.run('chmod', ['+x', claude.path]);
    final path = {'PATH': '${bin.path}:/usr/bin:/bin'};

    final listed = await Process.run(
      'sh',
      ['-c', ClaudeChat.agentsCommand()],
      environment: path,
    );
    expect((listed.stdout as String).split('\n'), containsAllInOrder([
      'agents',
      '--json',
    ]));

    for (final session in [
      r"s'1 $(echo RAN)",
      'a;b',
      'has a space',
      r'$(touch ' '${root.path}/RAN)',
    ]) {
      final result = await Process.run(
        'sh',
        ['-c', ClaudeChat.command(resume: session)],
        environment: path,
      );
      final lines = (result.stdout as String).split('\n');
      final at = lines.indexOf('--resume');
      expect(at, isNot(-1), reason: session);
      expect(lines[at + 1], session, reason: session);
      expect(result.stdout, isNot(contains('RAN\n')), reason: session);
    }
    // Nothing a session id held was ever run.
    expect(File('${root.path}/RAN').existsSync(), isFalse);
  });

  test('picking a session up shows what was already said in it, drawn as a '
      'live turn is', () async {
    final text = _transcript(_live.sessionId);
    final host = _hostWithHistory('${utf8.encode(text).length}\n$text\n');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);

    await chat.continueFrom(_live);

    // What the user typed — a plain string, or the text blocks this chat
    // sends — and what Claude answered, in order; nothing Claude Code put
    // there by itself, no thinking, no subagent.
    expect(
      [
        for (final entry in chat.entries)
          if (entry is ChatSaid) '${entry.mine ? 'me' : 'claude'}: ${entry.text}',
      ],
      [
        'me: why is nginx slow?',
        'claude: Let me read the error log.',
        'claude: Three upstream timeouts.',
        'me: and the fix?',
      ],
    );
    // The tool folds its result in, as it does live, and does not spin.
    final run = chat.entries.whereType<ChatToolRun>().single;
    expect(run.summary, 'tail -n 50 /var/log/nginx/error.log');
    expect(run.result, '3 upstream timeouts');
    // The interruption is said, quietly; the continuation is said after the
    // history, where it happens.
    final notices = chat.entries.whereType<ChatNotice>().toList();
    expect(notices.first.text, contains('interrupted'));
    expect(notices.last.text, contains('Watching'));
    expect(chat.entries.last, isA<ChatNotice>());
    // Its history comes first, then it is followed from there.
    expect(host.commands.first, contains('3cae97ea-5874-4a0b-b8bd-6ad88edf0e2f'));
    expect(host.commands.first, contains('.jsonl'));
    expect(host.commands.last, contains(' -f '));
  });

  test('a long transcript is read from its tail, and says so', () async {
    final text = _transcript(_live.sessionId);
    // Bigger than what is read: the first line of what came is a line cut in
    // half, and is dropped rather than misread.
    final host = _hostWithHistory(
      '${ClaudeChat.historyLimit * 40}\n'
      'e","content":"half of a line"}\n$text\n',
    );
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);

    await chat.continueFrom(_live);

    // How much the host reads is the shell test's to prove, below; this one
    // is what the chat does with a read that cut a line: drops it, and says
    // there is more for the page to offer.
    expect(host.commands.first, contains('.jsonl'));
    expect(chat.hasEarlier, isTrue);
    expect(chat.canLoadEarlier, isTrue);
    expect(chat.entries.first, isA<ChatSaid>());
    expect(chat.entries.whereType<ChatSaid>().first.text, 'why is nginx slow?');
  });

  test('a running session whose transcript cannot be read says why, and '
      'starts nothing in its place', () async {
    final host = _hostWithHistory('No transcript for this session on the host.');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);

    await chat.continueFrom(_live);

    expect(
      chat.entries.whereType<ChatNotice>().single.text,
      contains('No transcript'),
    );
    expect(chat.watching, isNull);
    // Nothing but the history read and a read of the task store.
    expect(
      host.commands.where((c) => !c.contains('/tasks')).single,
      contains('.jsonl'),
    );
  });

  test('an id that is not a session id is never looked for on the host',
      () async {
    final host = _hostWithHistory('');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);

    await chat.continueFrom(
      const ClaudeAgent(
        sessionId: r'x; touch /tmp/RAN',
        name: 'odd',
        cwd: '/',
        kind: 'background',
      ),
    );

    expect(host.commands.where((command) => command.contains('.jsonl')), isEmpty);
  });

  test('the transcript is found by its id, wherever the host keeps it, and '
      'the id reaches find exactly as given', () async {
    // A real shell and a real directory tree: the id and the path built from
    // it pass through two shells, and what they hold must not be read by
    // either. CLAUDE_CONFIG_DIR is honoured, since a host can move it.
    final root = await Directory.systemTemp.createTemp('chat-history');
    addTearDown(() => root.delete(recursive: true));
    final projects = await Directory(
      '${root.path}/config/projects/-srv-some-project',
    ).create(recursive: true);

    for (final id in [
      '3cae97ea-5874-4a0b-b8bd-6ad88edf0e2f',
      "it's",
      'has a space',
      // No slash: a file name cannot hold one. If this ran, RAN would appear
      // in the directory the shell was started in.
      r'$(touch RAN)',
      'a;b',
    ]) {
      File('${projects.path}/$id.jsonl').writeAsStringSync('{"line":"$id"}\n');
      final result = await Process.run(
        'sh',
        ['-c', ClaudeChat.historyCommand(id)],
        workingDirectory: root.path,
        environment: {
          'HOME': '${root.path}/nowhere',
          'CLAUDE_CONFIG_DIR': '${root.path}/config',
          'PATH': '/usr/bin:/bin',
        },
      );
      final lines = (result.stdout as String).trim().split('\n');
      expect(int.tryParse(lines.first.trim()), isNotNull, reason: id);
      expect(lines.last, contains(id.replaceAll('"', r'\"')), reason: id);
    }
    expect(File('${root.path}/RAN').existsSync(), isFalse);
  });

  test('watching a running session draws what it adds, as it adds it',
      () async {
    final text = _transcript(_live.sessionId);
    final size = utf8.encode('$text\n').length;
    final host = _LiveHost('$size\n$text\n');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);

    await chat.continueFrom(_live);

    // Followed from exactly where the history stopped, for as long as that
    // process lives — and nothing started: watching is not talking.
    expect(chat.watching?.sessionId, _live.sessionId);
    expect(host.commands.last, contains('-c +${size + 1} -f'));
    expect(host.commands.last, contains('kill -0 ${_live.pid}'));
    expect(host.startedClaude, isFalse);
    final before = chat.entries.length;

    host.adds({
      'type': 'assistant',
      'message': {
        'role': 'assistant',
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_live',
            'name': 'Bash',
            'input': {'command': 'systemctl reload nginx'},
          },
        ],
      },
    });
    await _settle();
    final run = chat.entries.whereType<ChatToolRun>().last;
    expect(run.summary, 'systemctl reload nginx');
    expect(run.done, isFalse);

    host.adds({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'tool_result', 'tool_use_id': 'toolu_live', 'content': 'ok'},
        ],
      },
    });
    host.adds(_said('Reloaded.'));
    await _settle();
    expect(run.result, 'ok');
    expect(chat.entries.length, before + 2);
    expect((chat.entries.last as ChatSaid).text, 'Reloaded.');
  });

  test('a line the history cut in half is finished by the follow, and '
      'drawn once', () async {
    final whole = jsonEncode(_said('said across the cut'));
    final half = whole.length ~/ 2;
    final history = '${jsonEncode(_said('before'))}\n${whole.substring(0, half)}';
    final host = _LiveHost('${utf8.encode(history).length}\n$history');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);

    await chat.continueFrom(_live);
    host.adds('${whole.substring(half)}\n');
    await _settle();

    expect(
      chat.entries.whereType<ChatSaid>().map((said) => said.text),
      ['before', 'said across the cut'],
    );
  });

  test('when the session ends the tab says so, stops watching and '
      'continues it in place', () async {
    final host = _LiveHost('0\n');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);
    await chat.continueFrom(_live);

    host.adds('\nsshbox:ended\n');
    await host.follow!.close();
    await _settle();

    expect(chat.watching, isNull);
    expect(
      chat.entries.whereType<ChatNotice>().last.text,
      contains('no longer running'),
    );
    // No longer live, so resumable in place: the same conversation, no copy.
    expect(host.startedClaude, isTrue);
    expect(host.commands.last, isNot(contains('--fork-session')));
  });

  test('a follow that drops without the session ending does not say it '
      'ended, and a reconnect picks it up again', () async {
    final host = _LiveHost('0\n');
    final chat = ClaudeChat(open: host.open);
    addTearDown(chat.dispose);
    await chat.continueFrom(_live);

    await host.follow!.close();
    await _settle();

    expect(chat.watching?.sessionId, _live.sessionId);
    expect(
      chat.entries.whereType<ChatNotice>().any(
        (notice) => notice.text.contains('no longer running'),
      ),
      isFalse,
    );

    final followsBefore =
        host.commands.where((command) => command.contains(' -f ')).length;
    await chat.resume();
    expect(
      host.commands.where((command) => command.contains(' -f ')).length,
      followsBefore + 1,
    );
    expect(host.startedClaude, isFalse);
  });

  test('closing the tab stops following', () async {
    final host = _LiveHost('0\n');
    final chat = ClaudeChat(open: host.open);
    await chat.continueFrom(_live);
    expect(host.followClosed, isFalse);

    chat.dispose();
    await _settle();
    expect(host.followClosed, isTrue);
  });

  test('pinned sessions come first, in the order they were pinned, and are '
      'marked', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    Map<String, Object?> bg(String id, String name) => {
      'pid': 1,
      'id': id,
      'cwd': '/srv',
      'kind': 'background',
      'sessionId': '$id-0000-0000-0000-000000000000',
      'name': name,
      'status': 'idle',
    };
    claude.line(jsonEncode([
      bg('aaaa1111', 'first listed'),
      bg('bbbb2222', 'pinned second'),
      bg('cccc3333', 'pinned first'),
    ]));
    claude.line('--- pins');
    claude.line('["cccc3333","bbbb2222","gone0000"]');
    final listing = chat.agents();
    await claude.end();
    final agents = await listing;

    expect(agents.map((agent) => agent.name), [
      'pinned first',
      'pinned second',
      'first listed',
    ]);
    expect(agents.map((agent) => agent.pinned), [true, true, false]);
  });

  test('a host with no pins file has nothing pinned', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    claude.line(jsonEncode([
      {
        'pid': 1,
        'id': 'aaaa1111',
        'cwd': '/srv',
        'kind': 'background',
        'sessionId': 'aaaa1111-0000-0000-0000-000000000000',
        'name': 'lone',
        'status': 'idle',
      },
    ]));
    claude.line('--- pins');
    final listing = chat.agents();
    await claude.end();

    expect((await listing).single.pinned, isFalse);
  });

  test('the listing command reads the pins beside the sessions, through a '
      'real shell', () async {
    final root = await Directory.systemTemp.createTemp('chat-pins');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/bin').create();
    File('${bin.path}/claude').writeAsStringSync(
      '#!/bin/sh\necho \'[{"id":"aaaa1111"}]\'\n',
    );
    await Process.run('chmod', ['+x', '${bin.path}/claude']);
    final jobs = await Directory('${root.path}/config/jobs').create(
      recursive: true,
    );
    File('${jobs.path}/pins.json').writeAsStringSync('["aaaa1111"]');

    final result = await Process.run(
      'sh',
      ['-c', ClaudeChat.agentsCommand()],
      environment: {
        'PATH': '${bin.path}:/usr/bin:/bin',
        'HOME': '${root.path}/nowhere',
        'CLAUDE_CONFIG_DIR': '${root.path}/config',
      },
    );
    final [listed, pins] = (result.stdout as String).split('\n--- pins\n');
    expect(jsonDecode(listed), [
      {'id': 'aaaa1111'},
    ]);
    expect(jsonDecode(pins), ['aaaa1111']);
  });

  group('following, through a real shell', () {
    late Directory root;
    late File transcript;
    Map<String, String> env() => {
      'HOME': '${root.path}/nowhere',
      'CLAUDE_CONFIG_DIR': '${root.path}/config',
      'PATH': '/usr/bin:/bin',
    };

    setUp(() async {
      root = await Directory.systemTemp.createTemp('chat-follow');
      final projects = await Directory(
        '${root.path}/config/projects/-srv',
      ).create(recursive: true);
      transcript = File('${projects.path}/${_live.sessionId}.jsonl')
        ..writeAsStringSync('{"n":1}\n{"n":2}\n');
    });
    tearDown(() => root.delete(recursive: true));

    /// A process standing in for the session, whose pid the follow watches.
    Future<Process> session() => Process.start('sleep', ['60']);

    /// Every `tail` still reading this test's transcript.
    Future<int> tails() async {
      final ps = await Process.run('ps', ['-eo', 'args']);
      return (ps.stdout as String)
          .split('\n')
          .where((line) => line.startsWith('tail') && line.contains(root.path))
          .length;
    }

    test('it hands over what is added after where it starts, and nothing '
        'before', () async {
      final alive = await session();
      addTearDown(alive.kill);
      final follow = await Process.start(
        'sh',
        [
          '-c',
          ClaudeChat.followCommand(
            _live.sessionId,
            from: '{"n":1}\n'.length,
            pid: alive.pid,
          ),
        ],
        environment: env(),
      );
      final seen = <String>[];
      final lines = follow.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(seen.add);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      transcript.writeAsStringSync('{"n":3}\n', mode: FileMode.append);
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(seen.where((line) => line.isNotEmpty), ['{"n":2}', '{"n":3}']);
      await follow.stdin.close();
      await follow.exitCode.timeout(const Duration(seconds: 10));
      await lines.cancel();
    });

    test('it says the session ended, and ends, when its process goes',
        () async {
      final alive = await session();
      final follow = await Process.start(
        'sh',
        [
          '-c',
          ClaudeChat.followCommand(_live.sessionId, from: 0, pid: alive.pid),
        ],
        environment: env(),
      );
      final out = follow.stdout.transform(utf8.decoder).join();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      alive.kill();
      await follow.exitCode.timeout(const Duration(seconds: 15));
      expect(await out, contains('\nsshbox:ended\n'));
      expect(await tails(), 0);
    });

    test('closing the channel leaves nothing following on the host',
        () async {
      final alive = await session();
      addTearDown(alive.kill);
      final follow = await Process.start(
        'sh',
        [
          '-c',
          ClaudeChat.followCommand(_live.sessionId, from: 0, pid: alive.pid),
        ],
        environment: env(),
      );
      final drained = follow.stdout.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await tails(), 1);
      // What the channel closing looks like to the host: stdin at its end.
      await follow.stdin.close();
      await follow.exitCode.timeout(const Duration(seconds: 10));
      await drained;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(await tails(), 0);
    });

    test('the history read is the last of the file up to the size it '
        'reports, and never more than the limit', () async {
      // Bigger than the limit, so only its end is read — by bytes, whole
      // lines or not.
      final big = List.filled(ClaudeChat.historyLimit + 1000, 'x').join();
      transcript.writeAsStringSync(big);
      final result = await Process.run(
        'sh',
        ['-c', ClaudeChat.historyCommand(_live.sessionId)],
        environment: env(),
        stdoutEncoding: null,
      );
      final bytes = result.stdout as List<int>;
      final nl = bytes.indexOf(10);
      expect(int.parse(String.fromCharCodes(bytes.sublist(0, nl))), big.length);
      final body = bytes.sublist(nl + 1);
      expect(body.length, ClaudeChat.historyLimit);
      expect(String.fromCharCodes(body), big.substring(1000));
    });

    test('the id reaches find exactly as given, and nothing in it runs',
        () async {
      final alive = await session();
      addTearDown(alive.kill);
      for (final id in ["it's", 'has a space', r'$(touch RAN)', 'a;b']) {
        File('${transcript.parent.path}/$id.jsonl')
            .writeAsStringSync('{"id":"$id"}\n');
        final follow = await Process.start(
          'sh',
          ['-c', ClaudeChat.followCommand(id, from: 0, pid: alive.pid)],
          environment: env(),
          workingDirectory: root.path,
        );
        final first = follow.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        expect(
          await first.timeout(const Duration(seconds: 5)),
          contains(id.replaceAll('"', r'\"')),
          reason: id,
        );
        await follow.stdin.close();
        await follow.exitCode.timeout(const Duration(seconds: 10));
      }
      expect(File('${root.path}/RAN').existsSync(), isFalse);
    });
  });

  group('typing into the session being watched', () {
    ClaudeChat watcher(
      _LiveHost host, {
      Duration? deliveryTimeout,
      Duration? dropGrace,
    }) {
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        deliveryTimeout: deliveryTimeout ?? const Duration(seconds: 30),
        dropGrace: dropGrace ?? const Duration(seconds: 10),
      );
      addTearDown(chat.dispose);
      return chat;
    }

    /// The user line the session records once what was typed reaches it.
    Map<String, Object?> recorded(String text) => {
      'type': 'user',
      'message': {'role': 'user', 'content': text},
    };

    test('it goes into the running session itself, and shows as sent only '
        'once the session has recorded it', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('is the build green?');
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.sending);
      await Future<void>.delayed(const Duration(milliseconds: 1500));

      // Into `claude attach` for that very session, typed, then Enter.
      final terminal = host.terminals.single;
      expect(terminal.command, contains('attach'));
      expect(terminal.command, contains(_live.id));
      expect(terminal.typed, ['is the build green?', '\r']);
      // Not yet sent: the session has not recorded it.
      expect(said.delivery, Delivery.sending);

      host.adds(recorded('is the build green?'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Once, where the session put it, and sent.
      final mine = chat.entries.whereType<ChatSaid>().where((e) => e.mine);
      expect(mine.single.text, 'is the build green?');
      expect(mine.single.delivery, isNull);
      // The attach is let go, and nothing was started, copied or stopped.
      expect(terminal.closed.single, isTrue);
      expect(host.startedClaude, isFalse);
      expect(host.commands.any((command) => command.contains(' stop ')),
          isFalse);
      expect(chat.watching?.sessionId, _live.sessionId);
    });

    test('a model picked for the session being watched is typed into it as '
        '/model <alias>, and taken once the session says it set it', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);
      expect(chat.canPickModel, isTrue);
      expect(chat.modelAlias, isNull);

      // Only an alias this app offers ever reaches the session.
      await chat.setModel('opus; rm -rf ~');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals, isEmpty);

      unawaited(chat.setModel('haiku'));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals.single.typed, ['/model haiku', '\r']);
      expect(chat.modelAlias, isNull);

      // As 2.1.287 records it.
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<command-name>/model</command-name>\n'
            '            <command-message>model</command-message>\n'
            '            <command-args>haiku</command-args>',
      });
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Set model to Haiku 4.5 for this session '
            'only</local-command-stdout>',
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(chat.modelAlias, 'haiku');
      expect(chat.modelName, 'Haiku');
      final command = chat.entries.whereType<ChatCommand>().single;
      expect(command.name, 'model');
      expect(command.args, 'haiku');
      expect(
        chat.entries.whereType<ChatSaid>().where((said) => said.mine),
        isEmpty,
      );
    });

    test('a /model whose output says it did not set one changes nothing',
        () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<command-name>/model</command-name>\n'
            '            <command-args>haiku</command-args>',
      });
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Kept model as Opus 5.5'
            '</local-command-stdout>',
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(chat.modelAlias, isNull);
      // Another command's output that happens to say it, neither.
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<command-name>/color</command-name>\n'
            '            <command-args>haiku</command-args>',
      });
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Set model to Haiku</local-command-stdout>',
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(chat.modelAlias, isNull);
    });

    test('an effort picked for the session being watched is typed into it '
        'as /effort <level>, Default as /effort auto, and the level is taken '
        'once the session says it set it', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);
      expect(chat.canPickEffort, isTrue);
      expect(chat.effort, isNull);

      // Only a level this app offers ever reaches the session.
      await chat.setEffort('high; rm -rf ~');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals, isEmpty);

      unawaited(chat.setEffort('xhigh'));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals.single.typed, ['/effort xhigh', '\r']);
      expect(chat.effort, isNull);

      Future<void> said(String args, String output) async {
        host.adds({
          'type': 'system',
          'subtype': 'local_command',
          'content':
              '<command-name>/effort</command-name>\n'
              '            <command-message>effort</command-message>\n'
              '            <command-args>$args</command-args>',
        });
        host.adds({
          'type': 'system',
          'subtype': 'local_command',
          'content': '<local-command-stdout>$output</local-command-stdout>',
        });
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      // As 2.1.287 says it.
      await said(
        'xhigh',
        'Set effort level to xhigh (this session only): Deeper reasoning',
      );
      expect(chat.effort, 'xhigh');
      Iterable<ChatNotice> defaults() => chat.entries.whereType<ChatNotice>()
          .where((n) => n.text == ClaudeChat.effortDefaultNotice);
      // Said once, after the record of the /effort typed from here.
      expect(defaults(), hasLength(1));
      expect(
        ClaudeChat.effortDefaultNotice,
        'Claude Code also keeps this as the default for new sessions on this '
        'host, as /effort typed at its terminal does.',
      );
      expect(chat.effortHint, contains(ClaudeChat.effortDefaultNotice));
      // A /effort typed at the terminal, not from here, says nothing more.
      await said('high', 'Set effort level to high (saved as your default)');
      expect(chat.effort, 'high');
      expect(defaults(), hasLength(1));
      await said(
        'xhigh',
        'Set effort level to xhigh (this session only): Deeper reasoning',
      );
      // A refusal changes nothing.
      await said('max', 'Usage: /effort <low|medium|high|xhigh|max|auto>');
      expect(chat.effort, 'xhigh');
      // Another command saying the same words, neither.
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<command-name>/color</command-name>\n'
            '            <command-args>low</command-args>',
      });
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Set effort level to low'
            '</local-command-stdout>',
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(chat.effort, 'xhigh');

      unawaited(chat.setEffort(null));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals.last.typed, ['/effort auto', '\r']);
      await said('auto', 'Effort level set to auto (this session only)');
      expect(chat.effort, isNull);
      expect(defaults(), hasLength(2));
    });

    test(
      'a session only watched, read-only from here, takes no effort',
      () async {
        final host = _LiveHost('0\n', interactive: true)
          ..pane = 'sshbox:no pane\n';
        final chat = watcher(host);
        await chat.continueFrom(_interactive);
        expect(chat.canPickEffort, isFalse);
        expect(chat.effortHint, isNull);
        await chat.setEffort('high');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(host.terminals, isEmpty);
        expect(host.paneTyping, isEmpty);
        expect(chat.effort, isNull);
      },
    );

    test("a /effort command's output reads as the level it set", () {
      expect(ChatEffort.levels, ['low', 'medium', 'high', 'xhigh', 'max']);
      expect(ChatEffort.known('max'), 'max');
      expect(ChatEffort.known('Default'), isNull);
      expect(ChatEffort.known(null), isNull);
      expect(
        ChatEffort.fromOutput('Set effort level to low (this session only)'),
        'low',
      );
      expect(
        ChatEffort.fromOutput('Effort level set to auto (this session only)'),
        ChatEffort.defaultLabel,
      );
      expect(ChatEffort.fromOutput('Set effort level to ultra'), isNull);
      expect(ChatEffort.fromOutput('Failed to set effort level: x'), isNull);
    });

    test('a session only watched, read-only from here, takes no model', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..pane = 'sshbox:no pane\n';
      final chat = watcher(host);
      await chat.continueFrom(_interactive);
      expect(chat.readOnly, isNotNull);
      expect(chat.canPickModel, isFalse);
      await chat.setModel('haiku');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals, isEmpty);
      expect(host.paneTyping, isEmpty);
    });

    test('a command typed from the chat is taken as sent once the session '
        'records it as a command', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('/color cyan');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals.single.typed, ['/color cyan', '\r']);

      // How 2.1.286 records it: tags, in a system line, then its output.
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<command-name>/color</command-name>\n'
            '            <command-message>color</command-message>\n'
            '            <command-args>cyan</command-args>',
      });
      host.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Session color set to: cyan'
            '</local-command-stdout>',
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // No message left sending, and the command drawn once, as a command.
      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
      final command = chat.entries.whereType<ChatCommand>().single;
      expect(command.name, 'color');
      expect(command.args, 'cyan');
      expect(command.output, 'Session color set to: cyan');
    });

    test('a command typed from the chat that the session records in a user '
        'line is taken as sent too', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('/context');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // 2.1.286 wrote /context, /config and /agents this way.
      host.adds(
        recorded(
          '<command-name>/context</command-name>\n'
          '            <command-message>context</command-message>\n'
          '            <command-args></command-args>',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
      expect(chat.entries.whereType<ChatCommand>().single.name, 'context');
    });

    test('commands in a transcript read back as commands and what they '
        'printed, never as their tags', () async {
      // Lines as Claude Code 2.1.286 wrote them in a throwaway session, cut
      // to what matters.
      String user(String content, {bool meta = false}) => jsonEncode({
        'type': 'user',
        'isMeta': meta,
        'message': {'role': 'user', 'content': content},
      });
      String system(String content) => jsonEncode({
        'type': 'system',
        'subtype': 'local_command',
        'isMeta': false,
        'content': content,
      });
      final text = [
        system(
          '<command-name>/model</command-name>\n'
          '            <command-message>model</command-message>\n'
          '            <command-args></command-args>',
        ),
        system(
          '<local-command-stdout>Kept model as `Opus 5.5`'
          '</local-command-stdout>',
        ),
        user(
          '<local-command-caveat>The command below was run directly in '
          'Claude Code…</local-command-caveat>',
          meta: true,
        ),
        user(
          '<command-name>/context</command-name>\n'
          '            <command-message>context</command-message>\n'
          '            <command-args></command-args>',
        ),
        user(
          '<local-command-stdout> \x1b[1mContext Usage\x1b[22m\n'
          '\x1b[38;5;244m⛀ \x1b[39m  Opus 5.5</local-command-stdout>',
        ),
        user('## Context Usage\n\n**Model:** claude-opus-5-5', meta: true),
        user(
          '<command-message>simplify is running…</command-message>\n'
          '<command-name>/simplify</command-name>\n'
          '<command-args>lib/</command-args>',
        ),
        user('Review the changed code for reuse…', meta: true),
      ].join('\n');
      final size = utf8.encode('$text\n').length;
      final host = _LiveHost('$size\n$text\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      final commands = chat.entries.whereType<ChatCommand>().toList();
      expect(
        [for (final c in commands) c.name],
        ['model', 'context', 'simplify'],
      );
      expect(commands[0].output, 'Kept model as `Opus 5.5`');
      // The terminal's colours are taken out.
      expect(commands[1].output, ' Context Usage\n⛀   Opus 5.5');
      expect(commands[2].args, 'lib/');
      expect(commands[2].output, isNull);
      // Nothing else: no tag, no caveat, no skill's own prompt.
      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
      for (final notice in chat.entries.whereType<ChatNotice>()) {
        expect(notice.text, isNot(contains('<')));
        expect(notice.text, isNot(contains('Context Usage')));
        expect(notice.text, isNot(contains('Review the changed')));
      }
    });

    group('a message to a session mid-turn is held here', () {
      const wait = Duration(milliseconds: 2400);

      ClaudeChat holder(_LiveHost host, {bool Function()? cut}) {
        final chat = ClaudeChat(
          open: (command) {
            if (cut != null && cut() && command.contains('agents --json')) {
              throw StateError('connection lost');
            }
            return host.open(command);
          },
          openTerminal: host.openTerminal,
        )..holdEvery = const Duration(milliseconds: 100);
        addTearDown(chat.dispose);
        return chat;
      }

      test('held as Queued, and nothing is typed while it is busy', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('then run the tests');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.queued);
        expect(chat.isHeld(said), isTrue);
        expect(host.terminals, isEmpty);
      });

      test('typed one at a time, in order, once it is idle', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('first');
        chat.send('second');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(host.terminals, isEmpty);

        host.state = 'done';
        await Future<void>.delayed(wait);
        // Only the first, and the second waits for the turn it starts.
        expect(host.terminals.map((t) => t.typed.first), ['first']);
        host.adds({
          'type': 'user',
          'message': {'role': 'user', 'content': 'first'},
        });
        await Future<void>.delayed(wait);
        expect(host.terminals.map((t) => t.typed.first), ['first', 'second']);
      });

      test('↑ takes the newest one back, and it is never typed', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('first');
        chat.send('second');
        await Future<void>.delayed(const Duration(milliseconds: 500));

        expect(await chat.reviseLast(), 'second');
        expect(chat.entries.whereType<ChatSaid>().map((s) => s.text), [
          'first',
        ]);
        host.state = 'done';
        await Future<void>.delayed(wait);
        expect(host.terminals.map((t) => t.typed.first), ['first']);
        expect(
          host.terminals.expand((t) => t.typed).where((k) => k == 'second'),
          isEmpty,
        );
      });

      test('a lost connection fails what is held, with Retry, and never '
          'types it', () async {
        var lost = false;
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host, cut: () => lost);
        await chat.continueFrom(_live);
        chat.send('then run the tests');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        lost = true;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.failed);
        expect(said.why, contains('connection lost'));
        expect(chat.isHeld(said), isFalse);
        host.state = 'done';
        lost = false;
        await Future<void>.delayed(wait);
        expect(host.terminals, isEmpty);
      });

      test('↑ on the only held message empties the hold, and nothing is '
          'typed later', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('only one');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(await chat.reviseLast(), 'only one');
        host.state = 'done';
        await Future<void>.delayed(wait);
        expect(host.terminals, isEmpty);
        expect(chat.entries.whereType<ChatSaid>(), isEmpty);
      });

      test('a chat that started its own Claude meanwhile does not type what '
          'was held, and says so', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('then run the tests');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        await chat.start();
        host.state = 'done';
        await Future<void>.delayed(wait);
        expect(host.terminals, isEmpty);
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.failed);
        expect(said.why, contains('moved off'));
      });

      test('a held message fails when its session is no longer running', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('then run the tests');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        host.alive = false;
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.failed);
        expect(said.why, ClaudeChat.sessionEndedWhy);
        expect(host.terminals, isEmpty);
      });

      test('a failed typing of a held message says it was not delivered', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = ClaudeChat(
          open: host.open,
          openTerminal: (_) => throw StateError('no terminal'),
        )..holdEvery = const Duration(milliseconds: 100);
        addTearDown(chat.dispose);
        await chat.continueFrom(_live);
        chat.send('then run the tests');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        host.state = 'done';
        await Future<void>.delayed(wait);
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.failed);
      });

      test('moving to another session sends it nowhere, and says so', () async {
        final host = _LiveHost('0\n', state: 'working');
        final chat = holder(host);
        await chat.continueFrom(_live);
        chat.send('then run the tests');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        await chat.newChat();
        host.state = 'done';
        await Future<void>.delayed(wait);
        expect(host.terminals, isEmpty);
        expect(
          chat.entries.whereType<ChatNotice>().map((n) => n.text),
          contains(contains('then run the tests')),
        );
      });
    });

    // Measured on 2.1.287: a turn over while a shell it started with
    // run_in_background runs is listed busy and done, and takes a message
    // typed then as a new turn.
    group('a session whose turn is over while a shell of its runs', () {
      ClaudeChat watching(_LiveHost host) {
        final chat = ClaudeChat(
          open: host.open,
          openTerminal: host.openTerminal,
        )..holdEvery = const Duration(milliseconds: 100);
        addTearDown(chat.dispose);
        return chat;
      }

      Future<void> enterTyped(_LiveHost host) async {
        final watch = Stopwatch()..start();
        while (host.terminals.isEmpty ||
            !host.terminals.single.typed.contains('\r')) {
          if (watch.elapsed > const Duration(seconds: 5)) fail('never sent');
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      test('busy and done: typed at once, not held as Queued', () async {
        final host = _LiveHost('0\n', state: 'done', status: 'busy');
        final chat = watching(host);
        await chat.continueFrom(_live);
        chat.send('what did the poll find');
        await _settle();
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, isNot(Delivery.queued));
        expect(chat.isHeld(said), isFalse);
        await enterTyped(host);
        expect(host.terminals.single.typed, ['what did the poll find', '\r']);
      });

      test('busy and working, mid-turn: held, and nothing typed', () async {
        final host = _LiveHost('0\n', state: 'working', status: 'busy');
        final chat = watching(host);
        await chat.continueFrom(_live);
        chat.send('what did the poll find');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.queued);
        expect(host.terminals, isEmpty);
      });

      test('busy and blocked, with nothing asked: still held', () async {
        final host = _LiveHost('0\n', state: 'blocked', status: 'busy');
        final chat = watching(host);
        await chat.continueFrom(_live);
        chat.send('what did the poll find');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        expect(
          chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.queued,
        );
        expect(host.terminals, isEmpty);
      });

      test('a held message goes in once the turn ends with the shell still '
          'running', () async {
        final host = _LiveHost('0\n', state: 'working', status: 'busy');
        final chat = watching(host);
        await chat.continueFrom(_live);
        chat.send('what did the poll find');
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(host.terminals, isEmpty);
        host.state = 'done';
        await enterTyped(host);
        expect(host.terminals.single.typed.first, 'what did the poll find');
      });
    });

    // The input line is one for every attach to a session (measured on
    // 2.1.287): what the chat types goes on the end of a draft there.
    group('a draft at a terminal attached to the session', () {
      ClaudeChat watching(_LiveHost host) {
        final chat = ClaudeChat(
          open: host.open,
          openTerminal: host.openTerminal,
        );
        addTearDown(chat.dispose);
        return chat;
      }

      Future<ChatSaid> settled(ClaudeChat chat) async {
        final watch = Stopwatch()..start();
        while (true) {
          final said = chat.entries.whereType<ChatSaid>().single;
          if (said.delivery == Delivery.failed ||
              said.delivery == null ||
              watch.elapsed > const Duration(seconds: 5)) {
            return said;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      test('one there already: nothing typed, no Enter, and it says why', () async {
        final host = _LiveHost('0\n')
          ..attachDraws = '\x1b[2J❯ half a thought';
        final chat = watching(host);
        await chat.continueFrom(_live);
        await chat.send('run the tests');
        final said = await settled(chat);
        expect(said.delivery, Delivery.failed);
        expect(
          said.why,
          'Not typed: Something is typed into “nginx look” at its terminal '
          'and not sent yet. Send or clear it there first, so the two do not '
          'go as one.',
        );
        expect(host.terminals.single.typed, isEmpty);
        expect(host.terminals.single.closed.single, isTrue);
      });

      test('an empty line with a suggestion after the cursor is no draft',
          () async {
        // The cursor kept just after the ❯, the grey text drawn past it.
        final host = _LiveHost('0\n')
          ..attachDraws = '\x1b[2J❯ \x1b7try running the tests\x1b8';
        final chat = watching(host);
        await chat.continueFrom(_live);
        await chat.send('run the tests');
        final watch = Stopwatch()..start();
        while (host.terminals.isEmpty ||
            !host.terminals.single.typed.contains('\r')) {
          if (watch.elapsed > const Duration(seconds: 5)) fail('never sent');
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(host.terminals.single.typed, ['run the tests', '\r']);
      });

      test('one typed there while the chat types: no Enter, and it says so',
          () async {
        final host = _LiveHost('0\n')..typedAtTerminal = ' and also';
        final chat = watching(host);
        await chat.continueFrom(_live);
        await chat.send('run the tests');
        final said = await settled(chat);
        expect(said.delivery, Delivery.failed);
        expect(said.why, startsWith('Typed into “nginx look” but not sent — '
            'something was typed into “nginx look” at its terminal while '
            'this went in.'));
        expect(host.terminals.single.typed, ['run the tests']);
        expect(host.terminals.single.typed, isNot(contains('\r')));
      });
    });

    group('the input line on an attach\'s screen', () {
      Terminal screen(String drawn) =>
          Terminal(maxLines: 200)
            ..resize(40, 10)
            ..write(drawn);

      test('empty, with the cursor just after the ❯', () {
        expect(ClaudeChat.inputLine(screen('done\r\n❯ ')), '');
      });

      test('a draft, wrapped, read down to the rule and no further', () {
        final line = ClaudeChat.inputLine(
          screen('❯ old turn\r\n❯ ${'a' * 50}\r\n${'─' * 40}\r\n  ⏸ mode'),
        );
        expect(line, 'a' * 50);
      });

      test('chips read as one kind, whatever their number', () {
        expect(
          ClaudeChat.inputLine(screen('❯ see [Image #4] now')),
          'see[Image]now',
        );
      });

      test('none when no ❯ shows', () {
        expect(ClaudeChat.inputLine(screen('loading')), isNull);
      });

      test('what typing leaves there: text without chips, none for a paste',
          () {
        expect(
          ClaudeChat.typedLine(
            ClaudeChat.segments('a [Image #1] b\nc', {1: '/tmp/a.png'}),
          ),
          'abc',
        );
        expect(
          ClaudeChat.typedLine(ClaudeChat.segments('x' * 700)),
          isNull,
        );
      });
    });

    test('a message behind a running turn says it is queued', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('then run the tests');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      host.adds({
        'type': 'queue-operation',
        'operation': 'enqueue',
        'content': 'then run the tests',
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(
        chat.entries.whereType<ChatSaid>().single.delivery,
        Delivery.queued,
      );
    });

    // How Claude Code records a message that was sent mid-turn, once it is
    // delivered into the turn: an `attachment` of type `queued_command`.
    Map<String, Object?> delivered(String prompt, {bool human = true}) => {
      'type': 'attachment',
      'attachment': {
        'type': 'queued_command',
        'prompt': prompt,
        'delivery_id': 'd-1',
        'humanTurn': human,
        'origin': {'kind': 'human'},
        'commandMode': 'prompt',
      },
    };

    Map<String, Object?> enqueued(String text) => {
      'type': 'queue-operation',
      'operation': 'enqueue',
      'content': text,
    };

    test('a queued message resolves when the session records it as delivered '
        'into its turn, and is not drawn twice', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('then run the tests');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      host.adds(enqueued('then run the tests'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final queuedSaid = chat.entries.whereType<ChatSaid>().single;
      expect(queuedSaid.delivery, Delivery.queued);

      host.adds({'type': 'queue-operation', 'operation': 'remove'});
      host.adds(delivered('then run the tests'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // The same bubble, where it was sent from, delivered, and no second
      // one for the record.
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said, same(queuedSaid));
      expect(said.text, 'then run the tests');
      expect(said.delivery, isNull);
      expect(said.why, isNull);
    });

    test('a message delivered into the turn that nobody typed here is a turn '
        'of the user\'s, live and read back from the history', () async {
      final text = [
        jsonEncode({
          'type': 'user',
          'message': {'role': 'user', 'content': 'start'},
        }),
        jsonEncode(delivered('typed at the terminal mid-turn')),
        jsonEncode(delivered('a system one', human: false)),
        jsonEncode(delivered('<task-notification>x</task-notification>')),
      ].join('\n');
      final size = utf8.encode('$text\n').length;
      final host = _LiveHost('$size\n$text\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      expect(
        chat.entries.whereType<ChatSaid>().map((said) => said.text).toList(),
        ['start', 'typed at the terminal mid-turn'],
      );
      host.adds(delivered('and one more, live'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(chat.entries.whereType<ChatSaid>().last.text, 'and one more, live');
    });

    test('a queued message the queue gives up without running it is said not '
        'to have arrived, with Retry, which sends it once through the gate',
        () async {
      final host = _LiveHost('0\n');
      final chat = watcher(
        host,
        dropGrace: const Duration(milliseconds: 200),
      );
      await chat.continueFrom(_live);

      chat.send('then run the tests');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      host.adds(enqueued('then run the tests'));
      host.adds({'type': 'queue-operation', 'operation': 'remove'});
      // Within the grace it may still be delivered; none comes.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        chat.entries.whereType<ChatSaid>().single.delivery,
        Delivery.queued,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final failed = chat.entries.whereType<ChatSaid>().single;
      expect(failed.delivery, Delivery.failed);
      expect(failed.why, contains('took it off its queue'));

      // Retry: the same text, once, to the session as it is now.
      host.state = 'done';
      expect(chat.retry(failed), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(chat.entries, isNot(contains(failed)));
      expect(host.terminals, hasLength(2));
      // Typed once, and sent with Enter once.
      expect(host.terminals.last.typed, ['then run the tests', '\r']);
      // The failed one is gone: a second Retry has nothing to send.
      expect(chat.retry(failed), contains('no longer here'));
      expect(host.terminals, hasLength(2));
    });

    test('a delivery that comes after the grace, with the message given up '
        'for dropped, resolves the same bubble: one bubble, delivered, no '
        'Retry', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(
        host,
        dropGrace: const Duration(milliseconds: 100),
      );
      await chat.continueFrom(_live);

      chat.send('then run the tests');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      host.adds(enqueued('then run the tests'));
      host.adds({'type': 'queue-operation', 'operation': 'remove'});
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);

      // The delivery was only slow.
      host.adds(delivered('then run the tests'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(chat.entries.whereType<ChatSaid>().single, same(said));
      expect(said.delivery, isNull);
      expect(said.why, isNull);
      // Nothing to retry now: it would send the message twice.
      expect(chat.retry(said), contains('no longer here'));
      expect(host.terminals, hasLength(1));
    });

    test('a message the user removed after the grace is not matched by a '
        'late delivery', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(
        host,
        dropGrace: const Duration(milliseconds: 100),
      );
      await chat.continueFrom(_live);

      chat.send('then run the tests');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      host.adds(enqueued('then run the tests'));
      host.adds({'type': 'queue-operation', 'operation': 'remove'});
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final said = chat.entries.whereType<ChatSaid>().single;
      chat.remove(said);

      host.adds(delivered('then run the tests'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Removed means gone; the record is then drawn as the turn it is.
      expect(chat.entries.whereType<ChatSaid>().single, isNot(same(said)));
      expect(said.delivery, Delivery.failed);
    });

    test('a removal followed by its delivery is not a drop', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(
        host,
        dropGrace: const Duration(milliseconds: 200),
      );
      await chat.continueFrom(_live);

      chat.send('then run the tests');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      host.adds(enqueued('then run the tests'));
      host.adds({'type': 'queue-operation', 'operation': 'remove'});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      host.adds(delivered('then run the tests'));
      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(chat.entries.whereType<ChatSaid>().single.delivery, isNull);
    });

    test('Retry goes to what the chat writes to now, not to the session it '
        'failed in: once that has ended and Claude has taken over, to Claude',
        () async {
      final host = _LiveHost('0\n')..terminalsDraw = false;
      final claudes = <_FakeClaude>[];
      final chat = ClaudeChat(
        open: (command) async {
          if (command.contains('stream-json')) {
            final claude = _FakeClaude();
            claudes.add(claude);
            return claude.channel;
          }
          return host.open(command);
        },
        openTerminal: host.openTerminal,
        deliveryTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      // It never comes up to type into: not delivered.
      chat.send('hello');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final failed = chat.entries.whereType<ChatSaid>().single;
      expect(failed.delivery, Delivery.failed);
      expect(host.terminals, hasLength(1));

      // The session ends, and what is sent from here continues it.
      host.adds('\nsshbox:ended\n');
      await host.follow!.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(chat.watching, isNull);
      expect(claudes, hasLength(1));

      expect(chat.retry(failed), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // To the new target, and not to the old session's terminal.
      expect(host.terminals, hasLength(1));
      final message = claudes.single.sent.single;
      expect(message['type'], 'user');
      expect(
        (((message['message'] as Map)['content'] as List).single as Map)['text'],
        'hello',
      );
    });

    test('Retry is refused, with why, while there is nothing to send to, and '
        'the failed message stays', () async {
      final host = _LiveHost(
        '0\n',
        state: 'blocked',
        status: 'waiting',
        waitingFor: 'permission prompt',
      );
      final chat = watcher(host);
      await chat.continueFrom(_live);
      chat.send('anything');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final failed = chat.entries.whereType<ChatSaid>().single;
      expect(failed.delivery, Delivery.failed);

      // Replaced, and the old bubble is gone with its view.
      await chat.newChat();
      expect(chat.retry(failed), contains('no longer here'));
      expect(host.terminals, isEmpty);
    });

    test('Remove drops a failed message, and only a failed one', () async {
      final host = _LiveHost(
        '0\n',
        state: 'blocked',
        status: 'waiting',
        waitingFor: 'permission prompt',
      );
      final chat = watcher(host);
      await chat.continueFrom(_live);
      chat.send('anything');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final failed = chat.entries.whereType<ChatSaid>().single;

      chat.remove(failed);
      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
    });

    // At a dialog as measured — blocked, waiting on a permission prompt —
    // or in a state this app does not know.
    for (final (state, waitingFor) in [
      ('blocked', 'permission prompt'),
      ('waiting-on-you', null),
      (null, null),
    ]) {
      test('a session whose state is ${state ?? 'not given'} is never typed '
          'into', () async {
        final host = _LiveHost(
          '0\n',
          state: state,
          status: waitingFor == null ? null : 'waiting',
          waitingFor: waitingFor,
        );
        final chat = watcher(host);
        await chat.continueFrom(_live);

        chat.send('anything');
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(host.terminals, isEmpty);
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.failed);
        expect(said.why, contains('terminal'));
      });
    }

    test('two messages sent at once take turns, one terminal at a time',
        () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('first');
      chat.send('second');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // The second waits for the first to be in.
      expect(host.terminals, hasLength(1));

      host.adds(recorded('first'));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(host.terminals, hasLength(2));
      expect(host.terminals.first.closed.single, isTrue);
      expect(host.terminals.last.typed.first, contains('second'));
    });

    test('what is typed cannot send a control key, and a long message '
        'cannot end its paste early', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('a\x1b[201~\x1b[2Jb\x03c\x9bd\ne\tf');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // Typed: no escape at all, a newline stays one, and a tab — which
      // would take a suggestion — is spaces.
      expect(host.terminals.single.typed.first, 'a[201~[2Jbcd\ne  f');

      host.adds({
        'type': 'user',
        'message': {'role': 'user', 'content': 'a[201~[2Jbcd\ne  f'},
      });
      final long = 'x' * 700;
      chat.send('$long\x1b[201~y');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // Past what is taken for typing, a paste: only its own two escapes.
      final paste = host.terminals.last.typed.first;
      expect(paste, '\x1b[200~$long[201~y\x1b[201~');
      expect('\x1b'.allMatches(paste), hasLength(2));
    });

    test('a message that opens with ! is typed as a message, not a shell '
        'command', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('!important: fix the lint');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // A space first, or the input line would take it for bash mode.
      expect(host.terminals.single.typed.first, ' !important: fix the lint');
    });

    test('a session whose turn ended on a question is typed into — blocked, '
        'but idle and waiting on nothing', () async {
      final host = _LiveHost('0\n', state: 'blocked');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      chat.send('yes, go ahead');
      await Future<void>.delayed(const Duration(milliseconds: 1500));

      expect(host.terminals.single.typed.first, 'yes, go ahead');
    });

    test('a message the session recorded as a paste is still recognised as '
        'sent, and drawn as what was pasted', () async {
      final host = _LiveHost('0\n');
      final chat = watcher(host);
      await chat.continueFrom(_live);

      final long = 'y' * 700;
      chat.send(long);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // As 2.1.277 records a paste.
      host.adds({
        'type': 'user',
        'message': {
          'role': 'user',
          'content':
              '\n\n<pasted_content id="1bb6">\n$long\n</pasted_content '
              'id="1bb6">\n',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final mine = chat.entries.whereType<ChatSaid>().single;
      expect(mine.text, long);
      expect(mine.delivery, isNull);
    });

    test('a message the session never records is said not to have arrived',
        () async {
      final host = _LiveHost('0\n');
      final chat = watcher(
        host,
        deliveryTimeout: const Duration(milliseconds: 200),
      );
      await chat.continueFrom(_live);

      chat.send('hello?');
      await Future<void>.delayed(const Duration(milliseconds: 1800));

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('did not record'));
      expect(host.terminals.single.closed.single, isTrue);
    });

    test('a session that never comes up to type into is let go', () async {
      final host = _LiveHost('0\n')..terminalsDraw = false;
      final chat = watcher(
        host,
        deliveryTimeout: const Duration(milliseconds: 200),
      );
      await chat.continueFrom(_live);

      chat.send('hello?');
      await Future<void>.delayed(const Duration(milliseconds: 600));

      expect(host.terminals.single.typed, isEmpty);
      expect(host.terminals.single.closed.single, isTrue);
      expect(
        chat.entries.whereType<ChatSaid>().single.delivery,
        Delivery.failed,
      );
    });

    group('somebody started at a terminal', () {
      test('in a tmux pane, it is typed into there — no attach — and shows '
          'as sent only once the session has recorded it', () async {
        final host = _LiveHost('0\n', interactive: true);
        final chat = watcher(host);
        await chat.continueFrom(_interactive);

        // Found by the pane its terminal is, and said so; nothing read-only.
        final find = host.commands.singleWhere((c) => c.contains('list-panes'));
        expect(find, contains('p=${_live.pid};'));
        expect(chat.readOnly, isNull);
        expect(
          chat.entries.whereType<ChatNotice>().last.text,
          'Watching “${_interactive.name}” live, in tmux pane %3.',
        );

        chat.send('!is the build green?');
        await Future<void>.delayed(const Duration(milliseconds: 100));

        // Its keystrokes on stdin, as for the attach: a space before the !,
        // and the host told exactly how many bytes to take.
        final typing = host.paneTyping.single;
        expect(typing.stdin, [' !is the build green?']);
        expect(typing.command, contains('dd bs=1 count=21 '));
        expect(host.terminals, isEmpty);
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.delivery, Delivery.sending);

        host.adds({
          'type': 'user',
          'message': {'role': 'user', 'content': ' !is the build green?'},
        });
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final mine = chat.entries.whereType<ChatSaid>().single;
        expect(mine.text, '!is the build green?');
        expect(mine.delivery, isNull);
      });

      // Mid-turn a permission prompt can come up at any moment, and a digit
      // alone answers one, measured; at one, it is already up.
      for (final (status, waitingFor) in [
        ('busy', null),
        ('waiting', 'permission prompt'),
      ]) {
        test('${waitingFor ?? status}, it is not typed into', () async {
          final host = _LiveHost(
            '0\n',
            interactive: true,
            status: status,
            waitingFor: waitingFor,
          );
          final chat = watcher(host);
          await chat.continueFrom(_interactive);

          chat.send('1 more thing');
          await Future<void>.delayed(const Duration(milliseconds: 100));

          expect(host.paneTyping, isEmpty);
          // Mid-turn, or at a prompt, it is held here until the session is
          // waiting for a message: queued, never refused, never typed.
          final said = chat.entries.whereType<ChatSaid>().single;
          expect(said.delivery, Delivery.queued);
          expect(chat.isHeld(said), isTrue);
        });
      }

      test('in no tmux pane, it is read-only, and says why rather than that '
          'somebody is typing', () async {
        final host = _LiveHost('0\n', interactive: true)
          ..pane = 'sshbox:no pane\n';
        final chat = watcher(host);
        await chat.continueFrom(_interactive);

        expect(chat.readOnly, contains('outside tmux'));
        final notice = chat.entries.whereType<ChatNotice>().last.text;
        expect(notice, contains('”, read-only: it runs in a terminal '
            'outside tmux'));
        expect(notice, isNot(contains('somebody is typing')));

        chat.send('anything');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(host.paneTyping, isEmpty);
        expect(
          chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.failed,
        );
      });

      test('what the host refuses at the last moment is said, and a message '
          'typed but not sent says where it is', () async {
        final host = _LiveHost('0\n', interactive: true)
          ..typedAnswer = 'sshbox:no draft\n';
        final chat = watcher(host);
        await chat.continueFrom(_interactive);

        chat.send('first');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        host.typedAnswer = 'sshbox:pasted\nsshbox:no dialog\n';
        chat.send('second');
        await Future<void>.delayed(const Duration(milliseconds: 100));

        final [first, second] = chat.entries.whereType<ChatSaid>().toList();
        expect(first.delivery, Delivery.failed);
        expect(first.why, startsWith('Not typed: Something is typed into'));
        expect(second.delivery, Delivery.failed);
        expect(second.why, startsWith('Typed into “nginx look” but not sent'));
        expect(second.why, contains('in its input line'));
      });
    });
  });

  group('typing into a tmux pane, through a real shell and a real tmux', () {
    final hasTmux =
        Process.runSync('sh', ['-c', 'command -v tmux']).exitCode == 0;
    late Directory dir;

    /// What a host's exec channel runs under: no tty, no locale, and a tmux
    /// server of this test's own under [dir], so the machine's own sessions
    /// are never touched. HOME is [dir] too, so the state file the host reads
    /// is the one the test wrote.
    Map<String, String> env() => {
      'HOME': dir.path,
      'PATH': '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
      'SHELL': '/bin/sh',
      'TMUX_TMPDIR': dir.path,
    };

    /// tmux against this test's own server only — never the parent's
    /// environment, whose `$TMUX` would point it at the one the tests run in.
    Future<String> tmux(List<String> args) async {
      final result = await Process.run(
        'tmux',
        args,
        environment: {...env(), 'LANG': 'C.UTF-8'},
        includeParentEnvironment: false,
      );
      return (result.stdout as String).trim();
    }

    /// Runs [command] as the host would, [stdin] written to it as the chat
    /// writes it, and hands back what it printed.
    Future<String> host(String command, [String stdin = '']) async {
      final process = await Process.start(
        '/bin/sh',
        ['-c', command],
        environment: env(),
        includeParentEnvironment: false,
      );
      unawaited(process.stdin.done.catchError((Object _) {}));
      process.stdin.add(utf8.encode(stdin));
      final out = process.stdout.transform(utf8.decoder).join();
      await process.exitCode.timeout(const Duration(seconds: 20));
      return out;
    }

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sshbox-chat-pane');
    });
    tearDown(() async {
      if (hasTmux) await tmux(['kill-server']);
      await dir.delete(recursive: true);
    });

    /// A stand-in for Claude Code in a pane: its terminal raw, so nothing it
    /// is sent is a signal, an echo or a translated key; Claude Code's input
    /// line drawn, `❯` and a no-break space with the cursor after them — or
    /// [screen] instead; and every byte it reads kept in [file].
    String recorder(String file, {String screen = r'\342\235\257\302\240'}) =>
        "stty raw -echo; printf '\\n$screen'; exec cat > '${dir.path}/$file'";

    /// The pane [target]'s program, once it has drawn: the process whose pid
    /// `claude agents` would give, with its state file written as Claude
    /// Code writes it.
    Future<int> started(String target, {String status = 'idle'}) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while ((await tmux(['capture-pane', '-p', '-t', target])).isEmpty) {
        if (DateTime.now().isAfter(deadline)) fail('the pane never drew');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final pid = int.parse(
        await tmux(['display', '-p', '-t', target, '#{pane_pid}']),
      );
      File('${dir.path}/.claude/sessions/$pid.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'pid': pid,
            'sessionId': _live.sessionId,
            'kind': 'interactive',
            'status': status,
          }),
        );
      return pid;
    }

    String got(String file) {
      final kept = File('${dir.path}/$file');
      return kept.existsSync() ? kept.readAsStringSync() : '';
    }

    /// [file] once it holds [expected], or what it holds after 5 s. tmux writes
    /// a paste to the pane's tty after the command that pasted it has
    /// exited, and the stand-in `cat` writes it on from there, so reading the
    /// file the moment the command ends can miss the last bytes, the `\r`
    /// that comes last in the first place.
    Future<String> arrived(String file, String expected) async {
      final end = DateTime.now().add(const Duration(seconds: 5));
      while (got(file) != expected && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      return got(file);
    }

    test(
      'an answer goes into the pane only after the host has shown its '
      'screen and been told to, and only while the session asks',
      () async {
        await tmux([
          'new-session', '-d', '-s', 'sshbox-chat-ask', '-x', '80', '-y',
          '20', recorder('claude', screen: 'Which colours?'),
        ]);
        final pid = await started('sshbox-chat-ask');
        final state = File('${dir.path}/.claude/sessions/$pid.json');
        state.writeAsStringSync(jsonEncode({
          'pid': pid,
          'sessionId': _live.sessionId,
          'kind': 'interactive',
          'status': 'idle',
          'waitingFor': 'input needed',
        }));
        final command = ClaudeChat.askPaneCommand(
          _live.sessionId,
          pid: pid,
          lengths: [1, 3, 14],
        );
        final paste = const AskText('a \$(touch x)').bytes;

        // Told no: nothing typed.
        var answer = await host(command, 'n');
        expect(answer, contains('sshbox:screen\n'));
        expect(answer, contains('Which colours?'));
        expect(answer, contains('sshbox:no stopped'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(got('claude'), isEmpty);

        // Told yes: each piece, exactly, and nothing else.
        answer = await host(
          ClaudeChat.askPaneCommand(
            _live.sessionId,
            pid: pid,
            lengths: [1, 3, utf8.encode(paste).length],
          ),
          'y \x1b[B$paste',
        );
        expect(answer, contains('sshbox:typed %'));
        expect(await arrived('claude', ' \x1b[B$paste'), ' \x1b[B$paste');
        expect(File('${dir.path}/x').existsSync(), isFalse);

        // No longer asking: it stops before the screen.
        state.writeAsStringSync(jsonEncode({
          'pid': pid,
          'sessionId': _live.sessionId,
          'status': 'idle',
        }));
        answer = await host(command, 'y \x1b[B');
        expect(answer.trim(), 'sshbox:no asking');
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );

    test(
      'a message full of what a shell or tmux would act on reaches the pane '
      'as its own text, runs nothing, and reaches no pane beside it',
      () async {
        await tmux([
          'new-session', '-d', '-s', 'sshbox-chat-live', '-x', '80', '-y',
          '20', recorder('claude'),
        ]);
        await tmux([
          'split-window', '-t', 'sshbox-chat-live', recorder('beside'),
        ]);
        // What would make send-keys type into every pane of the window.
        await tmux([
          'set-window-option', '-t', 'sshbox-chat-live',
          'synchronize-panes', 'on',
        ]);
        final [pane, beside] = (await tmux([
          'list-panes', '-t', 'sshbox-chat-live', '-F', '#{pane_id}',
        ])).split('\n');
        final pid = await started(pane);
        await started(beside);

        final follow = StreamController<Uint8List>();
        final chat = ClaudeChat(
          open: (command) async {
            if (command.contains('agents --json')) {
              return (
                output: Stream.value(
                  Uint8List.fromList(
                    utf8.encode(
                      jsonEncode([
                        {
                          'pid': pid,
                          'cwd': _live.cwd,
                          'kind': 'interactive',
                          'sessionId': _live.sessionId,
                          'name': _live.name,
                          'status': 'idle',
                        },
                      ]),
                    ),
                  ),
                ),
                write: (Uint8List data) {},
                close: () {},
              );
            }
            // Finding the pane and typing into it: run for real. First, as
            // tmux's finder has a ` -f ` of its own.
            if (!command.contains('list-panes')) {
              if (command.contains(' -f ')) {
                return (
                  output: follow.stream,
                  write: (Uint8List data) {},
                  close: () {},
                );
              }
              return _noHistory();
            }
            final process = await Process.start(
              '/bin/sh',
              ['-c', command],
              environment: env(),
              includeParentEnvironment: false,
            );
            unawaited(process.stdin.done.catchError((Object _) {}));
            return (
              output: process.stdout.map(Uint8List.fromList),
              write: process.stdin.add,
              close: process.kill,
            );
          },
        );
        addTearDown(chat.dispose);
        await chat.continueFrom(
          ClaudeAgent(
            sessionId: _live.sessionId,
            name: _live.name,
            cwd: _live.cwd,
            kind: 'interactive',
            status: 'idle',
            pid: pid,
          ),
        );
        expect(chat.readOnly, isNull);
        expect(
          chat.entries.whereType<ChatNotice>().last.text,
          contains('in tmux pane $pane'),
        );

        final pwned = '${dir.path}/pwned';
        final message =
            "!touch $pwned-bang; it's \$(touch $pwned-sub) and "
            '`touch $pwned-tick` "q" \x1b[201~\x03 end';
        chat.send(message);
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (!got('claude').endsWith('\r')) {
          final said = chat.entries.whereType<ChatSaid>().single;
          if (said.delivery == Delivery.failed ||
              DateTime.now().isAfter(deadline)) {
            fail('never typed: ${said.why}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }

        // Its own text, then Enter: a space before the !, and no escape and
        // no Ctrl+C, so the paste cannot be ended and nothing interrupted.
        final typed =
            " !touch $pwned-bang; it's \$(touch $pwned-sub) and "
            '`touch $pwned-tick` "q" [201~ end';
        expect(got('claude'), '$typed\r');
        // The pane beside it, synchronised, was sent nothing at all.
        expect(got('beside'), isEmpty);
        // Nothing on the way ran any of it.
        expect(
          dir
              .listSync()
              .map((entry) => entry.path)
              .where((path) => path.startsWith(pwned)),
          isEmpty,
        );
        // And tmux keeps no copy of it.
        expect(await tmux(['list-buffers']), isEmpty);

        // Sent once the session records it, as for the attach.
        final recorded = jsonEncode({
          'type': 'user',
          'message': {'role': 'user', 'content': typed},
        });
        follow.add(Uint8List.fromList(utf8.encode('$recorded\n')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(chat.entries.whereType<ChatSaid>().single.delivery, isNull);
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );

    test(
      'a picture\'s path goes in as a paste of its own between the text, '
      'from stdin, and nothing in it runs',
      () async {
        await tmux([
          'new-session', '-d', '-s', 'sshbox-chat-pic', '-x', '80', '-y', '20',
          recorder('claude'),
        ]);
        final pid = await started('sshbox-chat-pic');
        final pwned = '${dir.path}/pwned';
        final parts = ClaudeChat.segments('look [Image #1] here', {
          1: "/tmp/it's \$(touch $pwned-sub)\n`touch $pwned-tick`; x.png",
        });
        final bytes = [for (final part in parts) utf8.encode(part.keys)];
        final watch = Stopwatch()..start();
        final answer = await host(
          ClaudeChat.paneCommand(
            _live.sessionId,
            pid: pid,
            parts: [
              for (final (index, part) in parts.indexed)
                (
                  length: bytes[index].length,
                  picture: part.picture,
                  tokens: 0,
                ),
            ],
            chipWait: const Duration(seconds: 2),
          ),
          utf8.decode([for (final piece in bytes) ...piece]),
        );
        expect(answer, contains('sshbox:typed'));
        // The recorder draws no chip: the host waited for one as long as it
        // was told to, and no longer.
        expect(watch.elapsed, greaterThan(const Duration(seconds: 2)));
        expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
        // One line: the newline taken out of the path, the rest as it is.
        final pasted =
            'look \x1b[200~/tmp/it\'s \$(touch $pwned-sub)`touch $pwned-tick`; '
            'x.png\x1b[201~ here\r';
        expect(await arrived('claude', pasted), pasted);
        expect(
          dir
              .listSync()
              .map((entry) => entry.path)
              .where((path) => path.startsWith(pwned)),
          isEmpty,
        );
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );

    test('-S goes to paste-buffer where this tmux takes it, and never where '
        'it does not', () async {
      for (final (listing, want) in [
        ('paste-buffer (pasteb) [-dprS] [-s separator] [-b buffer-name]', '-S'),
        ('paste-buffer (pasteb) [-dpr] [-s separator] [-b buffer-name]', ''),
        ('paste-buffer (pasteb) [-dpSr] [-b buffer-name]', '-S'),
        ('', ''),
      ]) {
        final fake = File('${dir.path}/tmux-fake')
          ..writeAsStringSync('#!/bin/sh\necho "$listing"\n');
        await Process.run('chmod', ['700', fake.path]);
        final out = await Process.run('sh', [
          '-c',
          't=${fake.path}; ${ClaudeChat.pasteRaw} echo "[\$S]"',
        ]);
        expect((out.stdout as String).trim(), '[$want]', reason: listing);
      }
      // And both pasting commands use it.
      expect(
        ClaudeChat.paneCommand(
          _live.sessionId,
          pid: 1,
          parts: [(length: 1, picture: false, tokens: 0)],
        ),
        allOf(contains('list-commands paste-buffer'), contains(r'paste-buffer $S')),
      );
      expect(
        ClaudeChat.askPaneCommand(_live.sessionId, pid: 1, lengths: [1]),
        allOf(contains('list-commands paste-buffer'), contains(r'paste-buffer $S')),
      );
    });

    test(
      'nothing is typed where a keystroke could land anywhere but an empty '
      'input line, nor into anything on no pane',
      () async {
        // Each: what its pane shows, what its state file says, and why it is
        // refused.
        final cases = [
          // A dialog: measured, every one says one of these. The input line
          // may still be drawn below it, with the cursor on it.
          (
            screen:
                r'Enter to confirm \302\267 Esc to cancel\r\n'
                r'\342\235\257\302\240',
            status: 'idle',
            refused: 'dialog',
          ),
          // A picker or a prompt hides the cursor, measured.
          (
            screen: r'\033[?25l\342\235\257\302\240',
            status: 'idle',
            refused: 'dialog',
          ),
          // Somebody's draft, which Enter would send with the message.
          (
            screen: r'\342\235\257\302\240half typed',
            status: 'idle',
            refused: 'draft',
          ),
          // Mid-turn, by the state file the host reads at the last moment.
          (screen: r'\342\235\257\302\240', status: 'busy', refused: 'busy'),
        ];
        for (final (index, setup) in cases.indexed) {
          final session = 'sshbox-chat-no$index';
          await tmux([
            'new-session', '-d', '-s', session, '-x', '80', '-y', '20',
            recorder('got$index', screen: setup.screen),
          ]);
          final pid = await started(session, status: setup.status);
          final answer = await host(
            ClaudeChat.paneCommand(_live.sessionId, pid: pid, typing: 2),
            '1\r',
          );
          expect(
            answer.trim(),
            'sshbox:no ${setup.refused}',
            reason: setup.screen,
          );
          expect(got('got$index'), isEmpty, reason: setup.screen);
        }

        // A shell in front of it — Claude suspended, say: the process is on
        // the pane's terminal, and not what reads it.
        await tmux([
          'new-session', '-d', '-s', 'sshbox-chat-behind', '-x', '80', '-y',
          '20',
          "set -m; sleep 300 & echo \$! > '${dir.path}/behind'; "
              '${recorder('front')}',
        ]);
        await started('sshbox-chat-behind');
        final behind = int.parse(
          File('${dir.path}/behind').readAsStringSync().trim(),
        );
        File('${dir.path}/.claude/sessions/$behind.json').writeAsStringSync(
          jsonEncode({'sessionId': _live.sessionId, 'status': 'idle'}),
        );
        final answer = await host(
          ClaudeChat.paneCommand(_live.sessionId, pid: behind, typing: 2),
          '1\r',
        );
        expect(answer.trim(), 'sshbox:no foreground');
        expect(got('front'), isEmpty);

        // On no terminal at all: no pane, so read-only.
        final loose = await Process.start('sleep', ['60']);
        addTearDown(loose.kill);
        final probe = await host(
          ClaudeChat.paneCommand(_live.sessionId, pid: loose.pid),
        );
        expect(probe.trim(), 'sshbox:no terminal');
      },
      skip: hasTmux ? false : 'tmux is not installed here',
    );
  });

  group('a new chat', () {
    /// What `claude --bg` printed on this machine, colours and all.
    const printed =
        'backgrounded · \x1b[36m9e1f2a3b\x1b[39m · nginx look\n'
        '\x1b[2m  claude agents             list sessions\x1b[22m\n'
        '\x1b[2m  claude attach 9e1f2a3b    open in this terminal\x1b[22m\n';

    test('the id is read back from what claude --bg printed', () {
      expect(ClaudeChat.backgroundId(printed), '9e1f2a3b');
      expect(
        ClaudeChat.backgroundId(
          'backgrounded · \x1b[36me02182f4\x1b[39m · x\x1b[2m (idle — send '
          'a prompt to start)\x1b[22m\n',
        ),
        'e02182f4',
      );
      // The host saying why instead, or an id that is no id.
      expect(ClaudeChat.backgroundId("error: unknown option '--bg'"), isNull);
      expect(ClaudeChat.backgroundId('backgrounded · ;rm'), isNull);
    });

    test('its first message starts a background session, which is then '
        'watched, and nothing of this chat\'s own is started', () async {
      final host = _LiveHost(
        '${utf8.encode(jsonEncode(_said('Looking.'))).length}\n'
        '${jsonEncode(_said('Looking.'))}\n',
      );
      final commands = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) {
            return (
              output: Stream.value(Uint8List.fromList(utf8.encode(printed))),
              write: (Uint8List data) {},
              close: () {},
            );
          }
          return host.open(command);
        },
        cwd: '/srv/app',
      );
      addTearDown(chat.dispose);
      expect(chat.composing, isTrue);

      // What the listing has once it has started.
      host.listed = {
        'pid': 7,
        'id': '9e1f2a3b',
        'cwd': '/srv/app',
        'kind': 'background',
        'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
        'name': 'nginx look',
        'status': 'busy',
        'state': 'working',
      };
      await chat.send('why is nginx slow?');

      expect(commands.first, contains(' --bg '));
      expect(chat.composing, isFalse);
      expect(chat.watching?.id, '9e1f2a3b');
      expect(chat.pickedFrom, '9e1f2a3b-0000-4000-8000-000000000000');
      // Its history, waited for, then followed.
      expect(
        commands.where((c) => c.contains('.jsonl')).first,
        contains('sleep 1'),
      );
      expect(commands.last, contains(' -f '));
      expect(host.startedClaude, isFalse);
      expect(chat.entries.whereType<ChatSaid>().first.text, 'Looking.');
    });

    test('a transcript that appears after the first wait is still waited '
        'for, then shown and followed (bug #400)', () async {
      final host = _LiveHost(
        '${utf8.encode(jsonEncode(_said('Looking.'))).length}\n'
        '${jsonEncode(_said('Looking.'))}\n',
      );
      final commands = <String>[];
      var misses = 0;
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) {
            return _says(printed);
          }
          // The host's ten-second wait ends with no transcript, twice.
          if (command.contains('sleep 1') && misses < 2) {
            misses++;
            return _says('No transcript for this session on the host.\n');
          }
          return host.open(command);
        },
        cwd: '/srv/app',
      );
      addTearDown(chat.dispose);
      host.listed = {
        'pid': 7,
        'id': '9e1f2a3b',
        'cwd': '/srv/app',
        'kind': 'background',
        'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
        'name': 'nginx look',
        'status': 'busy',
        'state': 'working',
      };
      await chat.send('why is nginx slow?');

      expect(misses, 2);
      expect(chat.watching?.id, '9e1f2a3b');
      expect(commands.last, contains(' -f '));
      expect(chat.entries.whereType<ChatSaid>().first.text, 'Looking.');
      expect(
        chat.entries.whereType<ChatNotice>().where(
          (n) => n.text.contains('No transcript'),
        ),
        isEmpty,
      );
    });

    test('a transcript that never appears is said, with a Retry that waits '
        'again and sends nothing (bug #400)', () async {
      final host = _LiveHost(
        '${utf8.encode(jsonEncode(_said('Looking.'))).length}\n'
        '${jsonEncode(_said('Looking.'))}\n',
      );
      final commands = <String>[];
      var missing = true;
      final rounds = ClaudeChat.transcriptRounds;
      ClaudeChat.transcriptRounds = 2;
      addTearDown(() => ClaudeChat.transcriptRounds = rounds);
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) return _says(printed);
          if (command.contains('sleep 1') && missing) {
            return _says('No transcript for this session on the host.\n');
          }
          return host.open(command);
        },
        cwd: '/srv/app',
      );
      addTearDown(chat.dispose);
      host.listed = {
        'pid': 7,
        'id': '9e1f2a3b',
        'cwd': '/srv/app',
        'kind': 'background',
        'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
        'name': 'nginx look',
        'status': 'busy',
        'state': 'working',
      };
      await chat.send('why is nginx slow?');

      final notice = chat.entries.whereType<ChatNotice>().single;
      expect(notice.text, contains('hasn\'t written anything yet'));
      expect(notice.failed, isTrue);
      expect(notice.retry, isNotNull);
      expect(chat.waitingForTranscript, isTrue);
      expect(chat.watching, isNull);

      missing = false;
      await notice.retry!();

      expect(chat.waitingForTranscript, isFalse);
      expect(chat.watching?.id, '9e1f2a3b');
      expect(commands.last, contains(' -f '));
      expect(commands.where((c) => c.contains(' --bg ')), hasLength(1));
      expect(
        chat.entries.whereType<ChatNotice>().where(
          (n) => n.text.contains('hasn\'t written'),
        ),
        isEmpty,
      );
    });

    /// The session `--bg` started, as `claude agents` lists it: with [pid],
    /// or as it was first listed on a user's host, idle with none yet.
    Map<String, Object?> startedRow({int? pid}) => {
      'pid': ?pid,
      'id': '9e1f2a3b',
      'cwd': '/srv/app',
      'kind': 'background',
      'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
      'name': 'hello',
      'status': 'idle',
      'state': 'done',
    };

    ({_LiveHost host, ClaudeChat chat, List<String> commands}) bgChat() {
      final host = _LiveHost('0\n');
      final commands = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) return _says(printed);
          return host.open(command);
        },
        cwd: '/srv/app',
        startLook: const Duration(milliseconds: 1),
      );
      addTearDown(chat.dispose);
      return (host: host, chat: chat, commands: commands);
    }

    test('one listed first with no pid is looked for again until it has '
        'one, then watched, and never resumed', () async {
      final (:host, :chat, :commands) = bgChat();
      host.listings.addAll([startedRow(), startedRow()]);
      host.listed = startedRow(pid: 7);

      await chat.send('hello');

      expect(chat.watching?.id, '9e1f2a3b');
      expect(chat.watching?.pid, 7);
      expect(chat.heldLive, isNull);
      expect(host.listings, isEmpty);
      expect(commands.any((c) => c.contains('--resume')), isFalse);
      expect(host.startedClaude, isFalse);
      expect(
        chat.entries.whereType<ChatNotice>().map((n) => n.text),
        isNot(contains(startsWith('Continuing'))),
      );
      expect(commands.last, contains(' -f '));
    });

    test('one never listed with a pid is said so, held, and not resumed; '
        'Restart looks for it again and watches it', () async {
      final (:host, :chat, :commands) = bgChat();
      host.listed = startedRow();

      await chat.send('hello');

      expect(commands.where((c) => c.contains('agents --json')), hasLength(10));
      expect(chat.watching, isNull);
      expect(chat.heldLive?.id, '9e1f2a3b');
      expect(chat.composing, isFalse);
      expect(commands.any((c) => c.contains('--resume')), isFalse);
      expect(host.startedClaude, isFalse);
      final notice = chat.entries.whereType<ChatNotice>().last;
      expect(notice.failed, isTrue);
      expect(notice.text, contains('lists no process for it to follow'));
      expect(notice.text, contains('`claude attach 9e1f2a3b`'));
      expect(chat.unsendable, contains('no process listed to follow'));

      host.listed = startedRow(pid: 7);
      await chat.restart();

      expect(chat.watching?.pid, 7);
      expect(chat.heldLive, isNull);
      expect(chat.unsendable, isNull);
      expect(commands.any((c) => c.contains('--resume')), isFalse);
      expect(host.startedClaude, isFalse);
    });

    test('a tab closed while it is looked for asks nothing more', () async {
      final host = _LiveHost('0\n');
      final commands = <String>[];
      late final ClaudeChat chat;
      chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) return _says(printed);
          if (command.contains('agents --json')) chat.dispose();
          return host.open(command);
        },
        startLook: const Duration(milliseconds: 1),
      );
      host.listed = startedRow();

      await chat.send('hello');

      expect(commands.where((c) => c.contains('agents --json')), hasLength(1));
      expect(commands.any((c) => c.contains('stream-json')), isFalse);
    });

    test('a running session picked with no pid is held, not resumed', () async {
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);

      await chat.continueFrom(
        const ClaudeAgent(
          sessionId: '9e1f2a3b-0000-4000-8000-000000000000',
          name: 'hello',
          cwd: '/srv/app',
          kind: 'background',
          id: '9e1f2a3b',
          status: 'idle',
        ),
      );

      expect(chat.heldLive?.id, '9e1f2a3b');
      expect(host.startedClaude, isFalse);
      // One that has finished, with no status, is continued as before.
      const finished = ClaudeAgent(
        sessionId: '9e1f2a3b-0000-4000-8000-000000000000',
        name: 'hello',
        cwd: '/srv/app',
        kind: 'background',
        id: '9e1f2a3b',
        state: 'done',
      );
      expect(finished.liveWithoutPid, isFalse);
      expect(
        const ClaudeAgent(
          sessionId: 's',
          name: 'n',
          cwd: '',
          kind: 'background',
          state: 'working',
        ).liveWithoutPid,
        isTrue,
      );
    });

    group('a resume the CLI refuses as running in the background', () {
      const refusal =
          'Error: That session is running in the background (9e1f2a3b). Run '
          '`claude attach 9e1f2a3b` to open it, or `claude stop 9e1f2a3b` '
          'first to resume it here. Add --fork-session to branch off a copy '
          'instead.\n';
      const finished = ClaudeAgent(
        sessionId: '9e1f2a3b-0000-4000-8000-000000000000',
        name: 'hello',
        cwd: '/srv/app',
        kind: 'background',
        id: '9e1f2a3b',
        state: 'done',
      );

      Future<void> settled() async {
        for (var i = 0; i < 20; i++) {
          await _settle();
        }
      }

      test('watches that session instead, resumed once and never stopped '
          'or forked', () async {
        final host = _LiveHost('0\n')
          ..claudeSays = refusal
          ..listed = startedRow(pid: 7);
        final chat = ClaudeChat(open: host.open);
        addTearDown(chat.dispose);

        await chat.continueFrom(finished);
        await settled();

        expect(chat.watching?.pid, 7);
        expect(
          host.commands.where((c) => c.contains('--resume')),
          hasLength(1),
        );
        expect(host.commands.any((c) => c.contains(' stop ')), isFalse);
        expect(host.commands.any((c) => c.contains('--fork-session')), isFalse);
        expect(
          chat.entries.whereType<ChatNotice>().map((n) => n.text),
          isNot(contains('Claude is no longer running on this host.')),
        );
      });

      test(
        'listed with no pid, it is held rather than resumed again',
        () async {
          final host = _LiveHost('0\n')
            ..claudeSays = refusal
            ..listed = {...startedRow(), 'status': null};
          final chat = ClaudeChat(open: host.open);
          addTearDown(chat.dispose);

          await chat.continueFrom(finished);
          await settled();

          expect(chat.heldLive?.id, '9e1f2a3b');
          expect(
            host.commands.where((c) => c.contains('--resume')),
            hasLength(1),
          );
        },
      );

      test('not listed, or not listable, it says so', () async {
        final host = _LiveHost('0\n')
          ..claudeSays = refusal
          ..listed = {...startedRow(), 'sessionId': 'other', 'id': 'aaaa1111'};
        final chat = ClaudeChat(open: host.open);
        addTearDown(chat.dispose);
        await chat.continueFrom(finished);
        await settled();
        expect(
          chat.entries.whereType<ChatNotice>().last.text,
          contains('does not list it. Open it with `claude attach 9e1f2a3b`'),
        );

        final failing = _LiveHost('0\n')
          ..claudeSays = refusal
          ..agentsFail = true;
        final other = ClaudeChat(open: failing.open);
        addTearDown(other.dispose);
        await other.continueFrom(finished);
        await settled();
        expect(
          other.entries.whereType<ChatNotice>().last.text,
          contains('could not be listed to watch it'),
        );
      });
    });

    test('a host that will not start one says what it said, and the chat '
        'is still new', () async {
      final chat = ClaudeChat(
        open: (command) async => (
          output: Stream.value(
            Uint8List.fromList(
              utf8.encode("error: unknown option '--bg'\n"),
            ),
          ),
          write: (Uint8List data) {},
          close: () {},
        ),
      );
      addTearDown(chat.dispose);

      await chat.send('hello');

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains("unknown option '--bg'"));
      expect(chat.composing, isTrue);
      expect(chat.busy, isFalse);
    });

    test('New chat leaves a watched session running and untouched', () async {
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      expect(chat.watching, isNotNull);

      await chat.newChat();

      expect(host.followClosed, isTrue);
      expect(chat.watching, isNull);
      expect(chat.entries, isEmpty);
      expect(chat.composing, isTrue);
      expect(chat.pickedFrom, isNull);
      // Nothing stopped, nothing started.
      expect(host.commands.any((c) => c.contains(' stop ')), isFalse);
      expect(host.startedClaude, isFalse);
    });

    test('the first message reaches claude --bg exactly as typed, and the '
        'directory too, through a real shell', () async {
      final root = await Directory.systemTemp.createTemp('chat-bg');
      addTearDown(() => root.delete(recursive: true));
      final bin = await Directory('${root.path}/bin').create();
      File('${bin.path}/claude')
          .writeAsStringSync('#!/bin/sh\npwd\nprintf "%s\\n" "\$@"\n');
      await Process.run('chmod', ['+x', '${bin.path}/claude']);

      for (final (name, prompt) in [
        ('my dir', "it's a quote"),
        (r'$(touch RAN)', r'$(touch RAN) and `touch RAN`'),
        ('a;b', 'a; touch RAN'),
        ('plain', '--help: a message that opens with a dash'),
      ]) {
        final dir = await Directory('${root.path}/$name').create();
        final result = await Process.run(
          'sh',
          [
            '-c',
            ClaudeChat.backgroundCommand(
              prompt,
              cwd: dir.path,
              permission: ChatPermission.plan,
            ),
          ],
          environment: {'PATH': '${bin.path}:/usr/bin:/bin'},
          workingDirectory: root.path,
        );
        expect((result.stdout as String).split('\n').take(6), [
          dir.path,
          '--bg',
          '--permission-mode',
          'plan',
          '--',
          prompt,
        ], reason: name);
      }
      expect(File('${root.path}/RAN').existsSync(), isFalse);
    });

    test('a transcript not written yet is waited for, through a real shell',
        () async {
      final root = await Directory.systemTemp.createTemp('chat-wait');
      addTearDown(() => root.delete(recursive: true));
      final projects = await Directory('${root.path}/config/projects/-srv')
          .create(recursive: true);
      final result = Process.run(
        'sh',
        ['-c', ClaudeChat.historyCommand(_live.sessionId, wait: true)],
        environment: {
          'HOME': '${root.path}/nowhere',
          'CLAUDE_CONFIG_DIR': '${root.path}/config',
          'PATH': '/usr/bin:/bin',
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      File('${projects.path}/${_live.sessionId}.jsonl')
          .writeAsStringSync('{"n":1}\n');
      final out = await result;
      expect((out.stdout as String).split('\n'), ['8', '{"n":1}', '']);
    });
  });

  group('which Claude Code chat needs', () {
    test('a version is three numbers, and nothing else is one', () {
      expect(ClaudeChat.parseVersion('2.1.277 (Claude Code)\n'), (2, 1, 277));
      expect(ClaudeChat.parseVersion('2.1.259'), (2, 1, 259));
      // stderr comes along: a warning before the version does not hide it.
      expect(
        ClaudeChat.parseVersion('warning: old node\n2.1.277 (Claude Code)\n'),
        (2, 1, 277),
      );
      for (final other in [
        '',
        'claude: command not found',
        '2.1 (Claude Code)',
        '2.1.277-beta (Claude Code)',
        'v2.1.277',
        '2.1.277 (Claude Code)\nwarning: after it',
        '2.1.277 (Something Else)',
        '99999999999999999999.1.1',
      ]) {
        expect(ClaudeChat.parseVersion(other), isNull, reason: other);
      }
    });

    test('versions compare as numbers, part by part', () {
      expect(ClaudeChat.minimumVersion, (2, 1, 259));
      expect(ClaudeChat.meetsMinimum((2, 1, 259)), isTrue);
      expect(ClaudeChat.meetsMinimum((2, 1, 277)), isTrue);
      expect(ClaudeChat.meetsMinimum((2, 1, 1000)), isTrue);
      expect(ClaudeChat.meetsMinimum((2, 2, 0)), isTrue);
      expect(ClaudeChat.meetsMinimum((3, 0, 0)), isTrue);
      expect(ClaudeChat.meetsMinimum((2, 1, 258)), isFalse);
      expect(ClaudeChat.meetsMinimum((2, 0, 999)), isFalse);
      expect(ClaudeChat.meetsMinimum((1, 99, 999)), isFalse);
    });

    test('2.1.100 is newer than 2.1.99, which a string compare gets wrong',
        () {
      expect('2.1.100'.compareTo('2.1.99') < 0, isTrue);
      expect(ClaudeChat.meetsMinimum((2, 1, 100), (2, 1, 99)), isTrue);
      expect(ClaudeChat.meetsMinimum((2, 1, 99), (2, 1, 100)), isFalse);
      expect(ClaudeChat.meetsMinimum((2, 10, 0), (2, 9, 99)), isTrue);
      expect(ClaudeChat.meetsMinimum((10, 0, 0), (9, 99, 99)), isTrue);
    });

    test('what the host answers becomes the reason chat is shut, or none',
        () {
      expect(ClaudeChat.versionRefusal('2.1.277 (Claude Code)\n'), isNull);
      expect(
        ClaudeChat.versionRefusal('2.0.14 (Claude Code)\n'),
        'Claude Code 2.0.14 on this host is too old for chat — it needs '
        '2.1.259 or newer.',
      );
      // Not a version is not new enough.
      expect(
        ClaudeChat.versionRefusal('bash: claude: bad interpreter'),
        allOf(contains('Could not tell'), contains('bad interpreter'),
            contains('2.1.259')),
      );
      expect(ClaudeChat.versionRefusal(''), contains('answered nothing'));
      // No Claude at all keeps what it said before.
      final missing = ClaudeChat.versionRefusal(
        'Claude Code is not installed on this host (looked on PATH, in '
        '~/.local/bin, ~/.claude/local and the usual package managers)\n',
      );
      expect(missing, startsWith('Claude Code is not installed'));
      expect(missing, isNot(contains('too old')));
    });

    test('the version is asked of the Claude chat finds, through a real '
        'shell', () async {
      final root = await Directory.systemTemp.createTemp('chat-version');
      addTearDown(() => root.delete(recursive: true));
      final bin = await Directory('${root.path}/bin').create();
      File('${bin.path}/claude').writeAsStringSync(
        '#!/bin/sh\n[ "\$1" = --version ] && echo "2.0.14 (Claude Code)"\n',
      );
      await Process.run('chmod', ['+x', '${bin.path}/claude']);

      final found = await Process.run(
        'sh',
        ['-c', ClaudeChat.versionCommand()],
        environment: {'PATH': '${bin.path}:/usr/bin:/bin'},
      );
      expect(ClaudeChat.parseVersion(found.stdout as String), (2, 0, 14));

      final none = await Process.run(
        'sh',
        ['-c', ClaudeChat.versionCommand()],
        environment: {
          'PATH': '/usr/bin:/bin',
          'HOME': '${root.path}/nowhere',
          'SHELL': '/bin/sh',
        },
      );
      expect(
        ClaudeChat.versionRefusal(none.stdout as String),
        startsWith('Claude Code is not installed on this host'),
      );
    });
  });

  test('the listing puts pinned ones first, then running, then finished, '
      'each newest first', () async {
    final claude = _FakeClaude();
    final chat = ClaudeChat(open: _routed(claude));
    addTearDown(chat.dispose);
    Map<String, Object?> row(String id, int started, {bool live = false}) => {
      if (live) 'pid': 1,
      'id': id,
      'cwd': '/srv',
      'kind': 'background',
      'startedAt': started,
      'sessionId': '$id-0000-0000-0000-000000000000',
      'name': id,
      'state': 'done',
    };
    claude.line(jsonEncode([
      row('done0old', 100),
      row('live0old', 200, live: true),
      row('done0new', 300),
      row('pin00old', 50),
      row('live0new', 400, live: true),
      row('pin00new', 500, live: true),
    ]));
    claude.line('--- pins');
    claude.line('["pin00old","pin00new"]');
    final listing = chat.agents(all: true);
    await claude.end();

    expect((await listing).map((agent) => agent.id), [
      'pin00old',
      'pin00new',
      'live0new',
      'live0old',
      'done0new',
      'done0old',
    ]);
  });

  test('the finished sessions are asked for with --all, through a real shell',
      () async {
    final root = await Directory.systemTemp.createTemp('chat-all');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/bin').create();
    File('${bin.path}/claude')
        .writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$@"\n');
    await Process.run('chmod', ['+x', '${bin.path}/claude']);
    Future<List<String>> args({required bool all}) async {
      final result = await Process.run(
        'sh',
        ['-c', ClaudeChat.agentsCommand(all: all)],
        environment: {'PATH': '${bin.path}:/usr/bin:/bin'},
      );
      return (result.stdout as String)
          .split('\n--- pins\n')
          .first
          .trim()
          .split('\n');
    }

    expect(await args(all: true), ['agents', '--json', '--all']);
    expect(await args(all: false), ['agents', '--json']);
  });

  test('the attach command reaches Claude with the id exactly as given, '
      'through a real shell', () async {
    final root = await Directory.systemTemp.createTemp('chat-attach');
    addTearDown(() => root.delete(recursive: true));
    final bin = await Directory('${root.path}/bin').create();
    File('${bin.path}/claude')
        .writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$@"\n');
    await Process.run('chmod', ['+x', '${bin.path}/claude']);

    for (final id in ["it's", 'has a space', r'$(touch RAN)', 'a;b']) {
      final result = await Process.run(
        'sh',
        ['-c', ClaudeChat.attachCommand(id)],
        environment: {'PATH': '${bin.path}:/usr/bin:/bin'},
        workingDirectory: root.path,
      );
      expect((result.stdout as String).split('\n').take(2), ['attach', id],
          reason: id);
    }
    expect(File('${root.path}/RAN').existsSync(), isFalse);
  });

  group('earlier turns, through a real shell', () {
    late Directory root;
    late File transcript;
    final started = <Process>[];

    setUp(() async {
      root = await Directory.systemTemp.createTemp('chat-earlier');
      final projects = await Directory(
        '${root.path}/config/projects/-srv',
      ).create(recursive: true);
      transcript = File('${projects.path}/${_live.sessionId}.jsonl');
    });
    tearDown(() async {
      for (final process in started) {
        process.kill();
      }
      started.clear();
      await root.delete(recursive: true);
    });

    /// This machine as the host: every command the chat sends to read the
    /// transcript runs through a real `sh`, exactly as it was built. Claude
    /// itself is never run: that command gets a channel that ends at once.
    Future<CommandChannel> host(String command) async {
      if (!command.contains('.jsonl')) {
        return (
          output: const Stream<Uint8List>.empty(),
          write: (Uint8List data) {},
          close: () {},
        );
      }
      final process = await Process.start(
        'sh',
        ['-c', command],
        environment: {
          'HOME': '${root.path}/nowhere',
          'CLAUDE_CONFIG_DIR': '${root.path}/config',
          'PATH': '/usr/bin:/bin',
        },
      );
      started.add(process);
      unawaited(process.stderr.drain<void>());
      return (
        output: process.stdout.map(Uint8List.fromList),
        write: (Uint8List data) => process.stdin.add(data),
        // What the channel closing looks like to the host: stdin at its end.
        close: () => unawaited(process.stdin.close().catchError((_) {})),
      );
    }

    /// One line of the transcript, [pad] bytes bigger than [event] alone.
    String line(Map<String, Object?> event, [int pad = 0]) =>
        jsonEncode({...event, 'pad': 'x' * pad});

    int sizeOf(Iterable<String> lines) =>
        lines.fold(0, (all, line) => all + utf8.encode(line).length + 1);

    /// Lines of about [size] bytes in all, each a thing Claude said, named
    /// [word] and a number — sized unevenly, so that chunks end inside lines
    /// — with what each said added to [said], in order.
    List<String> talk(String word, int size, List<String> said) {
      final lines = <String>[];
      for (var n = 0; sizeOf(lines) < size; n++) {
        // A character of three bytes, so a cut can fall inside one too.
        final text = '$word $n ✓';
        said.add(text);
        lines.add(line(_said(text), 700 + n * 7919 % 50000));
      }
      return lines;
    }

    Map<String, Object?> toolUse(String id, String name, String key,
        String value) => {
      'type': 'assistant',
      'message': {
        'role': 'assistant',
        'content': [
          {
            'type': 'tool_use',
            'id': id,
            'name': name,
            'input': {key: value},
          },
        ],
      },
    };

    Map<String, Object?> toolResult(String id, String content) => {
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'tool_result', 'tool_use_id': id, 'content': content},
        ],
      },
    };

    test('they come back chunk by chunk, every event whole and in order — '
        'the one the first read cut, and the ones chunks cut', () async {
      final said = <String>[];
      final call = line(
        toolUse('toolu_edge', 'Bash', 'command', 'make test'),
        40000,
      );
      final result = line(toolResult('toolu_edge', 'all 12 passed'));
      final before = [
        ...talk('early', 3 * 1024 * 1024, said),
        // Bigger than a whole chunk: no chunk holds it whole, so it is left
        // out, and said to be.
        line(_said('too big to hold'), ClaudeChat.earlierChunk + 100000),
        ...talk('middle', 3 * 1024 * 1024, said),
        call,
        result,
      ];
      // The tail, sized so that where the first read starts falls in the
      // middle of the tool call: it reads the call's result, not the call.
      final tailSize =
          ClaudeChat.historyLimit - sizeOf([result]) - sizeOf([call]) ~/ 2;
      final after = talk('late', tailSize - 100000, said);
      final filler = line({'type': 'mode'});
      after.add(
        line({'type': 'mode'}, tailSize - sizeOf(after) - sizeOf([filler])),
      );
      final lines = [...before, ...after];
      transcript.writeAsStringSync('${lines.join('\n')}\n');
      final size = transcript.lengthSync();
      final cutAt = size - ClaudeChat.historyLimit;
      final callStarts = sizeOf(before) - sizeOf([call, result]);
      expect(cutAt, inExclusiveRange(callStarts, callStarts + sizeOf([call])));

      final chat = ClaudeChat(open: host);
      addTearDown(chat.dispose);
      await chat.continueFrom(_finished);

      // At first only the tail: the call cut off, its result read, nothing
      // earlier.
      expect(chat.entries.whereType<ChatSaid>().first.text, 'late 0 ✓');
      expect(chat.entries.whereType<ChatToolRun>(), isEmpty);
      expect(chat.hasEarlier, isTrue);

      var pages = 0;
      while (chat.canLoadEarlier) {
        await chat.loadEarlier();
        pages++;
      }

      expect(pages, greaterThan(2));
      expect(chat.hasEarlier, isFalse);
      // Every event but the one too big, once each, in the order written, and
      // no character broken where a chunk cut through it.
      expect(chat.entries.whereType<ChatSaid>().map((e) => e.text), said);
      // The call the first read cut is read whole from an earlier chunk, and
      // its result, read before it, is folded into it rather than lost.
      final run = chat.entries.whereType<ChatToolRun>().single;
      expect(run.summary, 'make test');
      expect(run.result, 'all 12 passed');
      // Where the big one was, the chat says so, once.
      final texts = [
        for (final entry in chat.entries)
          switch (entry) {
            ChatSaid(:final text) => text,
            ChatNotice(:final text) => text,
            ChatToolRun() => 'tool',
            ChatCommand(:final name) => '/$name',
            ChatQuestion() => 'question',
            ChatCompacted() => 'compacted',
            ChatPermissionRequest() => 'permission',
          },
      ];
      final gap = texts.indexWhere((text) => text.contains('left out'));
      expect(texts[gap - 1], startsWith('early '));
      expect(texts[gap + 1], 'middle 0 ✓');
      expect(texts.where((text) => text.contains('left out')), hasLength(1));
      // All of it above where the chat opened.
      expect(chat.earlier, texts.indexOf('late 0 ✓'));
    });

    test('a compaction in turns loaded earlier is drawn and says nothing of '
        'the context now', () async {
      final said = <String>[];
      final before = [
        ...talk('early', 64 * 1024, said),
        line({
          'type': 'system',
          'subtype': 'compact_boundary',
          'compactMetadata': {'trigger': 'auto'},
        }),
        line({
          'type': 'user',
          'isCompactSummary': true,
          'message': {'role': 'user', 'content': 'Summary: old'},
        }),
      ];
      final after = [
        ...talk('late', ClaudeChat.historyLimit, said),
        line({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'model': 'claude-opus-5-5',
            'stop_reason': 'end_turn',
            'usage': {'input_tokens': 5, 'cache_read_input_tokens': 90000},
            'content': [
              {'type': 'text', 'text': 'now'},
            ],
          },
        }),
      ];
      transcript.writeAsStringSync('${[...before, ...after].join('\n')}\n');

      final chat = ClaudeChat(open: host);
      addTearDown(chat.dispose);
      await chat.continueFrom(_finished);
      expect(chat.entries.whereType<ChatCompacted>(), isEmpty);
      expect(chat.context!.tokens, 90005);

      while (chat.canLoadEarlier) {
        await chat.loadEarlier();
      }
      final marker = chat.entries.whereType<ChatCompacted>().single;
      expect(marker.auto, isTrue);
      expect(marker.summary, 'Summary: old');
      expect(chat.context!.recounting, isFalse);
      expect(chat.context!.tokens, 90005);
    });

    test('while a running session is watched, what it adds still goes in '
        'below, and a call in the earlier part gets its result live',
        () async {
      final said = <String>[];
      final before = [
        line(toolUse('toolu_long', 'Task', 'description', 'audit the repo')),
        ...talk('earlier', 1024 * 1024, said),
      ];
      final after = talk('tail', ClaudeChat.historyLimit, said);
      transcript.writeAsStringSync('${[...before, ...after].join('\n')}\n');
      final alive = await Process.start('sleep', ['60']);
      started.add(alive);

      final chat = ClaudeChat(open: host);
      addTearDown(chat.dispose);
      await chat.continueFrom(
        ClaudeAgent(
          sessionId: _live.sessionId,
          name: _live.name,
          cwd: _live.cwd,
          kind: 'background',
          id: _live.id,
          pid: alive.pid,
        ),
      );
      expect(chat.watching, isNotNull);

      Future<void> shows(String text) async {
        for (var look = 0; look < 100; look++) {
          if (chat.entries.whereType<ChatSaid>().any((e) => e.text == text)) {
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        fail('“$text” never showed');
      }

      transcript.writeAsStringSync(
        '${line(_said('live 1'))}\n',
        mode: FileMode.append,
      );
      await shows('live 1');

      while (chat.canLoadEarlier) {
        await chat.loadEarlier();
      }
      final run = chat.entries.whereType<ChatToolRun>().single;
      // Nothing has answered it yet, and the session is still running.
      expect(run.done, isFalse);

      transcript.writeAsStringSync(
        '${line(toolResult('toolu_long', 'clean'))}\n'
        '${line(_said('live 2'))}\n',
        mode: FileMode.append,
      );
      await shows('live 2');

      expect(run.result, 'clean');
      expect(chat.entries.first, same(run));
      expect(
        chat.entries.whereType<ChatSaid>().map((e) => e.text),
        [...said, 'live 1', 'live 2'],
      );
    });
  });

  group('the turn in flight', () {
    // A turn as 2.1.286 wrote it, measured on a throwaway background
    // session: the prompt, a message calling Bash, its result, and a
    // message of two blocks — thinking, then text — each block on a line of
    // its own repeating the message's usage, then the turn's duration.
    Map<String, Object?> prompt() => {
      'type': 'user',
      'timestamp': '2026-10-01T12:06:10.643Z',
      'isSidechain': false,
      'message': {'role': 'user', 'content': 'run the tests'},
    };
    Map<String, Object?> callsBash() => {
      'type': 'assistant',
      'timestamp': '2026-10-01T12:06:19.547Z',
      'message': {
        'id': 'msg_01ma8teqDx',
        'role': 'assistant',
        'stop_reason': 'tool_use',
        'usage': {'input_tokens': 2, 'output_tokens': 87},
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_t1',
            'name': 'Bash',
            'input': {'command': 'npm test', 'description': 'Run the tests'},
          },
        ],
      },
    };
    Map<String, Object?> bashResult() => {
      'type': 'user',
      'timestamp': '2026-10-01T12:06:28.899Z',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'tool_result', 'tool_use_id': 'toolu_t1', 'content': 'ok'},
        ],
      },
    };
    Map<String, Object?> answers(String type, {String? stop = 'end_turn'}) => {
      'type': 'assistant',
      'timestamp': '2026-10-01T12:06:37.713Z',
      'message': {
        'id': 'msg_01ofPoDr74',
        'role': 'assistant',
        'stop_reason': stop,
        'usage': {'input_tokens': 2, 'output_tokens': 1313},
        'content': [
          type == 'text'
              ? {'type': 'text', 'text': 'All green.'}
              : {'type': 'thinking', 'thinking': '', 'signature': 'CAQS'},
        ],
      },
    };
    const turnDuration = {
      'type': 'system',
      'subtype': 'turn_duration',
      'durationMs': 29623,
      'isMeta': false,
    };

    Future<(ClaudeChat, _LiveHost)> watch({
      String? waitingFor,
      String state = 'working',
    }) async {
      final host = _LiveHost(
        '0\n',
        state: state,
        status: waitingFor == null ? null : 'waiting',
        waitingFor: waitingFor,
      );
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      return (chat, host);
    }

    test('starts at the prompt\'s own time, names the tool running, and '
        'counts each message once', () async {
      final (chat, host) = await watch();
      expect(chat.progress, isNull);

      host.adds(prompt());
      await _settle();
      expect(chat.progress?.started, DateTime.utc(2026, 10, 1, 12, 6, 10, 643));
      expect(chat.progress?.tokens, 0);
      expect(chat.progress?.tool, isNull);

      host.adds(callsBash());
      await _settle();
      expect(chat.progress?.tool?.name, 'Bash');
      expect(chat.progress?.tool?.summary, 'npm test');
      expect(chat.progress?.tokens, 87);

      host.adds(bashResult());
      await _settle();
      expect(chat.progress?.tool, isNull);
      expect(chat.progress?.tokens, 87);

      // Two lines of one message: its usage counted once, not twice. The
      // first block of the last message says the turn is over, too, so
      // here the message is still open: written with no stop yet.
      host.adds(answers('thinking', stop: null));
      host.adds(answers('text', stop: null));
      await _settle();
      expect(chat.progress?.tokens, 87 + 1313);
      expect(ChatProgress.count(chat.progress!.tokens), '1.4k');

      host.adds(turnDuration);
      await _settle();
      expect(chat.progress, isNull);
    });

    test('a message that ends the turn clears the line at once', () async {
      final (chat, host) = await watch();
      host
        ..adds(prompt())
        ..adds(callsBash())
        ..adds(bashResult())
        ..adds(answers('thinking'));
      await _settle();
      expect(chat.progress, isNull);
    });

    test(
      'a session picked up mid-turn shows the turn from its real start',
      () async {
        final text = [prompt(), callsBash()].map(jsonEncode).join('\n');
        final size = utf8.encode('$text\n').length;
        final host = _LiveHost('$size\n$text\n', state: 'working');
        final chat = ClaudeChat(open: host.open);
        addTearDown(chat.dispose);
        await chat.continueFrom(_live);
        expect(
          chat.progress?.started,
          DateTime.utc(2026, 10, 1, 12, 6, 10, 643),
        );
        expect(chat.progress?.tool?.summary, 'npm test');
      },
    );

    test('a finished session\'s history leaves no turn open', () async {
      final text = [prompt(), callsBash()].map(jsonEncode).join('\n');
      final size = utf8.encode('$text\n').length;
      final host = _LiveHost('$size\n$text\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_finished);
      expect(chat.progress, isNull);
    });

    test('at a permission prompt it says what it waits for, from the '
        'listing', () async {
      final (chat, host) = await watch();
      host
        ..adds(prompt())
        ..adds(callsBash());
      await _settle();
      expect(chat.progress?.waitingFor, isNull);

      host
        ..state = 'blocked'
        ..status = 'waiting'
        ..waitingFor = 'permission prompt';
      await chat.checkState();
      expect(chat.progress?.waitingFor, 'permission prompt');

      // Answered at the terminal: working again.
      host
        ..state = 'working'
        ..status = null
        ..waitingFor = null;
      await chat.checkState();
      expect(chat.progress?.waitingFor, isNull);
      expect(chat.progress, isNotNull);
    });

    test('idle at two looks running, a turn whose end was missed stops '
        'spinning', () async {
      final (chat, host) = await watch();
      host.adds(prompt());
      await _settle();
      host.state = 'done';
      await chat.checkState();
      expect(chat.progress, isNotNull);
      await chat.checkState();
      expect(chat.progress, isNull);
    });

    // A listing that hangs, once, at [where]: the look gives up rather than
    // holding every later look off, and the backstop still ends the turn.
    Future<void> hangsOnce(String where) async {
      final host = _LiveHost('0\n', state: 'working');
      var hang = false;
      final closed = <bool>[];
      final late = Completer<void>();
      Future<CommandChannel> open(String command) async {
        if (!hang || !command.contains('agents --json')) {
          return host.open(command);
        }
        hang = false;
        if (where == 'open') {
          // Opens only once the look has given up.
          await late.future;
        }
        final i = closed.length;
        closed.add(false);
        return (
          output: where == 'open'
              ? const Stream<Uint8List>.empty()
              : StreamController<Uint8List>().stream,
          write: (Uint8List data) {},
          close: () => closed[i] = true,
        );
      }

      final chat = ClaudeChat(
        open: open,
        listingTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      host.adds(prompt());
      await _settle();
      host.state = 'done';
      hang = true;
      // The hung look ends of itself, well before the test would.
      await chat.checkState().timeout(const Duration(seconds: 2));
      expect(chat.progress, isNotNull);
      late.complete();
      await _settle();
      // Whatever was opened for the hung look is closed, late or not.
      expect(closed, [true]);
      await chat.checkState().timeout(const Duration(seconds: 2));
      expect(chat.progress, isNotNull);
      await chat.checkState().timeout(const Duration(seconds: 2));
      expect(chat.progress, isNull);
    }

    test('a listing that never ends does not keep the backstop off', () async {
      await hangsOnce('read');
    });

    test('a listing that never opens does not keep the backstop off', () async {
      await hangsOnce('open');
    });

    // Under the widget binding, which fails a test that leaves a timer
    // pending, as chat_page_test's do.
    testWidgets('a chat disposed while it lists leaves no timer behind', (
      tester,
    ) async {
      final chat = ClaudeChat(
        open: (_) => Completer<CommandChannel>().future,
      );
      unawaited(chat.agents().then((_) {}, onError: (_) {}));
      await tester.pump();
      chat.dispose();
    });

    testWidgets('a chat closed while it lists ends the listing, and a channel '
        'opened after that is closed at once', (tester) async {
      final closed = <bool>[];
      final open = Completer<CommandChannel>();
      final chat = ClaudeChat(open: (_) => open.future);
      Object? why;
      unawaited(chat.agents().then((_) {}, onError: (Object e) => why = e));
      await tester.pump();
      chat.dispose();
      await tester.pump();
      expect(why, isA<StateError>());
      open.complete((
        output: const Stream<Uint8List>.empty(),
        write: (Uint8List data) {},
        close: () => closed.add(true),
      ));
      await tester.pump();
      expect(closed, [true]);
    });

    testWidgets('a listing nobody waits for any more gives up, its timer and '
        'its channel gone, while the chat stays', (tester) async {
      final closed = <bool>[];
      final open = Completer<CommandChannel>();
      final chat = ClaudeChat(open: (_) => open.future);
      addTearDown(chat.dispose);
      final gone = Completer<void>();
      Object? why;
      unawaited(
        chat
            .agents(until: gone.future)
            .then((_) {}, onError: (Object e) => why = e),
      );
      await tester.pump();
      gone.complete();
      await tester.pump();
      expect(why, isA<StateError>());
      // Opened after it gave up: closed at once.
      open.complete((
        output: const Stream<Uint8List>.empty(),
        write: (Uint8List data) {},
        close: () => closed.add(true),
      ));
      await tester.pump();
      expect(closed, [true]);
    });

    testWidgets('a listing that answers leaves no timer behind', (
      tester,
    ) async {
      final chat = ClaudeChat(
        open: (_) async => (
          output: Stream.value(Uint8List.fromList(utf8.encode('[]'))),
          write: (Uint8List data) {},
          close: () {},
        ),
      );
      addTearDown(chat.dispose);
      final listed = await tester.runAsync(chat.agents);
      expect(listed, isEmpty);
    });

    test('a listing that answers in time is read whole', () async {
      final (chat, host) = await watch();
      host.adds(prompt());
      await _settle();
      host.state = 'done';
      await chat.checkState();
      await chat.checkState();
      expect(chat.progress, isNull);
      expect(await chat.agents(), hasLength(1));
    });

    test(
      'idle shows nothing, and a turn that ends goes from the line',
      () async {
        final (chat, host) = await watch(state: 'done');
        expect(chat.progress, isNull);
        host.adds(prompt());
        await _settle();
        final started = chat.progress?.started;
        expect(started, isNotNull);
        host.adds(turnDuration);
        await _settle();
        expect(chat.progress, isNull);
      },
    );

    test('an interrupted turn clears the line', () async {
      final (chat, host) = await watch();
      host
        ..adds(prompt())
        ..adds({
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '[Request interrupted by user]'},
            ],
          },
        });
      await _settle();
      expect(chat.progress, isNull);
    });

    test('the session going clears the line', () async {
      final (chat, host) = await watch();
      host.adds(prompt());
      await _settle();
      host.adds('sshbox:ended\n');
      await host.follow!.close();
      await _settle();
      expect(chat.progress, isNull);
    });

    test(
      'a turn of this chat\'s own runs from the send to the result',
      () async {
        final claude = _FakeClaude();
        final chat = ClaudeChat(open: _routed(claude));
        addTearDown(chat.dispose);
        await chat.start();
        final before = DateTime.now();
        await chat.send('hello');
        expect(chat.progress!.started.isBefore(before), isFalse);
        claude.event(callsBash());
        await _settle();
        expect(chat.progress?.tokens, 87);
        claude.event({'type': 'result', 'subtype': 'success'});
        await _settle();
        expect(chat.progress, isNull);
      },
    );

    test('a look that comes back after its turn ended says nothing of the '
        'next one', () async {
      final (chat, host) = await watch();
      host.adds(prompt());
      await _settle();
      final gate = Completer<void>();
      host
        ..agentsGate = gate.future
        ..state = 'blocked'
        ..status = 'waiting'
        ..waitingFor = 'permission prompt';
      final look = chat.checkState();
      await _settle();
      // Answered and finished meanwhile, and the next turn begun.
      host
        ..adds(turnDuration)
        ..adds({...prompt(), 'timestamp': '2026-10-01T12:07:00.000Z'});
      await _settle();
      gate.complete();
      await look;
      expect(chat.progress, isNotNull);
      expect(chat.progress?.waitingFor, isNull);
    });

    test('an idle look from the last turn does not count against the next',
        () async {
      final (chat, host) = await watch();
      host.adds(prompt());
      await _settle();
      final gate = Completer<void>();
      host
        ..agentsGate = gate.future
        ..state = 'done';
      final look = chat.checkState();
      await _settle();
      host
        ..adds(turnDuration)
        ..adds({...prompt(), 'timestamp': '2026-10-01T12:07:00.000Z'});
      await _settle();
      gate.complete();
      await look;
      host.agentsGate = null;
      // One idle look at the new turn: not yet two.
      await chat.checkState();
      expect(chat.progress, isNotNull);
    });

    test('times and counts read as Claude Code writes them', () {
      expect(ChatProgress.elapsed(const Duration(seconds: 33)), '33s');
      expect(ChatProgress.elapsed(const Duration(seconds: 125)), '2m 5s');
      expect(ChatProgress.elapsed(const Duration(minutes: 64)), '1h 4m');
      expect(ChatProgress.elapsed(const Duration(seconds: -3)), '0s');
      expect(ChatProgress.count(87), '87');
      expect(ChatProgress.count(1000), '1k');
      expect(ChatProgress.count(1400), '1.4k');
      expect(ChatProgress.count(12345), '12k');
    });
  });

  group('the session\'s checklist', () {
    // Shapes measured on 2.1.286: a TaskCreate has no id, which its result
    // gives; a TaskUpdate names it, with a status of in_progress, completed
    // or deleted. The words are this test's own.
    Map<String, Object?> call(
      String id,
      String name,
      Map<String, Object?> input,
    ) => {
      'type': 'assistant',
      'message': {
        'id': 'msg_$id',
        'stop_reason': 'tool_use',
        'content': [
          {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
        ],
      },
    };
    Map<String, Object?> result(String id, String text, {bool error = false}) =>
        {
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': id,
                'content': text,
                'is_error': error,
              },
            ],
          },
        };
    List<Map<String, Object?>> made(int n, String subject, {String? form}) => [
      call('c$n', 'TaskCreate', {
        'subject': subject,
        'description': 'd',
        'activeForm': ?form,
      }),
      result('c$n', 'Task #$n created successfully: $subject'),
    ];
    // A TaskUpdate and its result, which says it took.
    List<Map<String, Object?>> update(
      int n,
      Map<String, Object?> input, {
      bool fails = false,
    }) {
      final id = 'u$n${input.hashCode}';
      return [
        call(id, 'TaskUpdate', {'taskId': '$n', ...input}),
        result(id, fails ? 'Task not found' : 'Updated task #$n status', error: fails),
      ];
    }

    void adds(_LiveHost host, List<Map<String, Object?>> lines) {
      for (final line in lines) {
        host.adds(line);
      }
    }

    List<Map<String, Object?>> todo(String id, Map<String, Object?> input) => [
      call(id, 'TodoWrite', input),
      result(id, 'Todos have been modified successfully'),
    ];

    Future<(ClaudeChat, _LiveHost)> watch([
      List<Object?> history = const [],
    ]) async {
      final text = history.map(jsonEncode).join('\n');
      final host = _LiveHost(
        history.isEmpty ? '0\n' : '${utf8.encode('$text\n').length}\n$text\n',
        state: 'working',
      );
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      return (chat, host);
    }

    List<String> labels(ClaudeChat chat) => [
      for (final t in chat.openTasks) '${t.status}:${t.label}',
    ];

    test('TaskCreate gets its id from the result, and TaskUpdate moves it '
        'along, live', () async {
      final (chat, host) = await watch();
      expect(chat.openTasks, isEmpty);
      for (final line in [
        ...made(1, 'Fix the bug', form: 'Fixing the bug'),
        ...made(2, 'Write the tests'),
      ]) {
        host.adds(line);
      }
      await _settle();
      expect(labels(chat), ['pending:Fix the bug', 'pending:Write the tests']);

      adds(host, update(1, {'status': 'in_progress'}));
      await _settle();
      // In progress, it reads as its active form.
      expect(labels(chat), [
        'in_progress:Fixing the bug',
        'pending:Write the tests',
      ]);

      adds(host, update(1, {'status': 'completed'}));
      await _settle();
      expect(labels(chat), ['pending:Write the tests']);
      expect(chat.tasksDone, 1);

      adds(host, update(2, {'status': 'deleted'}));
      await _settle();
      expect(chat.openTasks, isEmpty);
    });

    test(
      'a session opened mid-way rebuilds its list from the history',
      () async {
        final (chat, _) = await watch([
          ...made(1, 'One'),
          ...made(2, 'Two', form: 'Doing two'),
          ...update(2, {'status': 'in_progress'}),
          ...made(3, 'Three'),
          ...update(3, {'status': 'completed'}),
        ]);
        expect(labels(chat), ['pending:One', 'in_progress:Doing two']);
        expect(chat.tasksDone, 1);
      },
    );

    test('TodoWrite carries the whole list every time', () async {
      final (chat, host) = await watch();
      adds(host, todo('t1', {
          'todos': [
            {
              'content': 'First',
              'status': 'in_progress',
              'activeForm': 'Firsting',
            },
            {
              'content': 'Second',
              'status': 'pending',
              'activeForm': 'Seconding',
            },
          ],
        }));
      await _settle();
      expect(labels(chat), ['in_progress:Firsting', 'pending:Second']);
      adds(host, todo('t2', {
          'todos': [
            {
              'content': 'Second',
              'status': 'in_progress',
              'activeForm': 'Seconding',
            },
          ],
        }));
      await _settle();
      // The list shrank: what it no longer names is gone, not kept.
      expect(labels(chat), ['in_progress:Seconding']);
      expect(chat.tasksDone, 0);
    });

    test('a failed TaskUpdate or TodoWrite leaves the list as it was', () async {
      final (chat, host) = await watch();
      for (final line in made(1, 'Keep me')) {
        host.adds(line);
      }
      await _settle();
      adds(host, update(1, {'status': 'completed'}, fails: true));
      adds(host, update(1, {'status': 'deleted'}, fails: true));
      host
        ..adds(call('tw', 'TodoWrite', {'todos': <Object?>[]}))
        ..adds(result('tw', 'refused', error: true));
      await _settle();
      expect(labels(chat), ['pending:Keep me']);
      expect(chat.tasksDone, 0);
    });

    test('a result read before its call still makes the task', () async {
      // The tail of a transcript cut mid-way: the result first.
      final (chat, host) = await watch([
        result('c1', 'Task #1 created successfully: Late'),
        call('c1', 'TaskCreate', {'subject': 'Late', 'description': 'd'}),
      ]);
      expect(labels(chat), ['pending:Late']);
      host.adds(result('x', 'unrelated'));
    });

    // One task as the CLI's store holds it, a file of JSON.
    String stored(int n, String subject, String status, {String? form}) =>
        jsonEncode({
          'id': '$n',
          'subject': subject,
          'description': 'd',
          'activeForm': form ?? subject,
          'status': status,
          'blocks': <String>[],
          'blockedBy': <String>[],
        });

    test('tasks made before the part of the transcript read are all there, '
        'from the session\'s own store', () async {
      tasksOnHost = [
        stored(1, 'Early one', 'completed'),
        stored(2, 'Early two', 'completed'),
        stored(3, 'Early three', 'in_progress', form: 'Doing early three'),
        stored(4, 'Early four', 'pending'),
        stored(5, 'Recent', 'pending'),
      ].join('\n');
      addTearDown(() => tasksOnHost = '');
      // The transcript read holds only the newest task, and an update of one
      // it never saw made.
      final (chat, _) = await watch([
        ...made(5, 'Recent'),
        ...update(3, {'status': 'in_progress'}),
      ]);
      await _settle();
      expect(labels(chat), [
        'in_progress:Doing early three',
        'pending:Early four',
        'pending:Recent',
      ]);
      expect(chat.tasksDone, 2);
    });

    test('the header\'s counts: all of them, done, in progress and open',
        () async {
      tasksOnHost = [
        stored(1, 'a', 'completed'),
        stored(2, 'b', 'completed'),
        stored(3, 'c', 'in_progress'),
        stored(4, 'd', 'pending'),
        stored(5, 'e', 'pending'),
        stored(6, 'f', 'pending'),
      ].join('\n');
      addTearDown(() => tasksOnHost = '');
      final (chat, _) = await watch();
      await _settle();
      expect(
        (
          chat.tasksTotal,
          chat.tasksDone,
          chat.tasksInProgress,
          chat.tasksPending,
        ),
        (6, 2, 1, 3),
      );
    });

    test('a TaskCreate or TaskUpdate result makes it read the store again',
        () async {
      tasksOnHost = stored(1, 'One', 'pending');
      addTearDown(() => tasksOnHost = '');
      final (chat, host) = await watch();
      await _settle();
      int reads() => host.commands.where((c) => c.contains('/tasks')).length;
      final before = reads();
      expect(labels(chat), ['pending:One']);

      // A create arrives, and the store has a task beside it that the
      // transcript never carried.
      tasksOnHost = [
        stored(1, 'One', 'pending'),
        stored(7, 'Seven', 'pending'),
        stored(8, 'Eight', 'pending'),
      ].join('\n');
      for (final line in made(7, 'Seven')) {
        host.adds(line);
      }
      await _settle();
      await _settle();
      expect(labels(chat), [
        'pending:One',
        'pending:Seven',
        'pending:Eight',
      ]);

      // The store moved on, with a task the transcript never carried.
      tasksOnHost = [
        stored(1, 'One', 'completed'),
        stored(2, 'Two', 'in_progress', form: 'Doing two'),
        stored(9, 'Nine', 'pending'),
      ].join('\n');
      adds(host, update(1, {'status': 'completed'}));
      await _settle();
      await _settle();
      expect(reads(), greaterThan(before));
      expect(labels(chat), ['in_progress:Doing two', 'pending:Nine']);
      expect(chat.tasksDone, 1);
    });

    test('a store with nothing readable leaves what the transcript made',
        () async {
      tasksOnHost = 'no such directory\nnot json';
      addTearDown(() => tasksOnHost = '');
      final (chat, host) = await watch();
      for (final line in made(1, 'From the transcript')) {
        host.adds(line);
      }
      await _settle();
      await _settle();
      expect(labels(chat), ['pending:From the transcript']);
    });

    test('an id too long to be a number is left out, and the others load, '
        'with controls cleaned from what is drawn', () {
      final tasks = ClaudeChat.tasksFrom([
        jsonEncode({
          'id': '99999999999999999999',
          'subject': 'huge',
          'status': 'pending',
        }),
        jsonEncode({
          'id': '1',
          'subject': 'esc\u001b[31mred\u009b and \u0007bell',
          'activeForm': 'doing\u001b[0m it',
          'status': 'pending',
        }),
        stored(2, 'two', 'pending'),
      ].join('\n'));
      expect([for (final t in tasks) t.id], ['1', '2']);
      expect(tasks.first.subject, 'esc[31mred and bell');
      expect(tasks.first.activeForm, 'doing[0m it');
    });

    test('only a task as the CLI writes one is read, in the order of its '
        'number', () {
      final tasks = ClaudeChat.tasksFrom([
        stored(10, 'ten', 'pending'),
        stored(2, 'two', 'completed'),
        jsonEncode({'id': 'x1', 'subject': 'bad id', 'status': 'pending'}),
        jsonEncode({'id': '3', 'subject': 'bad status', 'status': 'weird'}),
        jsonEncode({'id': '4', 'status': 'pending'}),
        jsonEncode(['not', 'a', 'task']),
        'not json',
      ].join('\n'));
      expect([for (final t in tasks) t.id], ['2', '10']);
    });

    test('the store is read through a real shell: its files by number, the '
        'id as a value, a cap on how many, nothing run', () async {
      final dir = Directory.systemTemp.createTempSync('sshbox-tasks-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const id = "it's \$(touch pwned-sub) `touch pwned-tick`";
      final tasks = Directory('${dir.path}/tasks/$id')
        ..createSync(recursive: true);
      for (var n = 1; n <= ClaudeChat.taskFiles + 20; n++) {
        File('${tasks.path}/$n.json')
            .writeAsStringSync('{\n  "id": "$n",\n  "subject": "t$n",\n'
                '  "status": "pending"\n}\n');
      }
      // Not a task's file name: never read.
      File('${tasks.path}/notes.txt').writeAsStringSync('{"id":"999"}');
      final run = await Process.run(
        'sh',
        ['-c', ClaudeChat.tasksCommand(id)],
        environment: {'CLAUDE_CONFIG_DIR': dir.path},
        workingDirectory: dir.path,
      );
      final lines = const LineSplitter().convert('${run.stdout}');
      expect(lines.length, ClaudeChat.taskFiles);
      expect(
        lines.every((line) => !line.contains('999') && line.startsWith('{')),
        isTrue,
      );
      expect(ClaudeChat.tasksFrom('${run.stdout}'), hasLength(ClaudeChat.taskFiles));
      expect(File('${dir.path}/pwned-sub').existsSync(), isFalse);
      expect(File('${dir.path}/pwned-tick').existsSync(), isFalse);
      // And a session with no store says nothing, and succeeds.
      final none = await Process.run(
        'sh',
        ['-c', ClaudeChat.tasksCommand('e2e00000-0000-4000-8000-000000000000')],
        environment: {'CLAUDE_CONFIG_DIR': dir.path},
      );
      expect((none.stdout as String).trim(), isEmpty);
      expect(none.exitCode, 0);
    });

    test('a task it never saw made, and a create that failed, are not '
        'invented', () async {
      final (chat, host) = await watch();
      host
        ..adds(update(9, {'status': 'in_progress'}).first)
        ..adds(
          call('bad', 'TaskCreate', {'subject': 'Nope', 'description': 'd'}),
        )
        ..adds(result('bad', 'no such tool', error: true));
      await _settle();
      expect(chat.openTasks, isEmpty);
    });

    test(
      'this chat\'s own turns fill it too, and a new chat empties it',
      () async {
        final claude = _FakeClaude();
        final chat = ClaudeChat(open: _routed(claude));
        addTearDown(chat.dispose);
        await chat.start();
        for (final line in made(1, 'Own task')) {
          claude.event(line);
        }
        await _settle();
        expect(labels(chat), ['pending:Own task']);
        await chat.newChat();
        expect(chat.openTasks, isEmpty);
        expect(chat.tasksDone, 0);
      },
    );
  });

  group('pictures', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('sshbox-pictures'));
    tearDown(() => dir.deleteSync(recursive: true));

    ChatPicture picture(String name, int number, [List<int>? bytes]) {
      final file = File('${dir.path}/$name')
        ..writeAsBytesSync(bytes ?? [0x89, 0x50, 0x4e, 0x47, number]);
      return ChatPicture(path: file.path, name: name, number: number);
    }

    test('to this chat\'s own Claude they go as image blocks after the text, '
        'read from here', () async {
      final claude = _FakeClaude();
      final chat = ClaudeChat(open: _routed(claude));
      addTearDown(chat.dispose);
      await chat.start();

      final shot = picture('shot.jpg', 1, [1, 2, 3]);
      await chat.send('what is [Image #1]?', pictures: [shot]);

      final content =
          (claude.sent.single['message'] as Map)['content'] as List<Object?>;
      expect(content, [
        {'type': 'text', 'text': 'what is [Image #1]?'},
        {
          'type': 'image',
          'source': {
            'type': 'base64',
            'media_type': 'image/jpeg',
            'data': base64Encode([1, 2, 3]),
          },
        },
      ]);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.pictures.single.path, shot.path);
      expect(chat.nextPicture, 2);
    });

    test('into a running session each is uploaded and pasted as a path of '
        'its own where its [Image #N] is, the text typed around it once its '
        'chip is in, and it is sent once the session records it', () async {
      final host = _LiveHost('0\n')..drawChips = true;
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        chipTimeout: const Duration(seconds: 10),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      final uploaded = <String>[];
      final watch = Stopwatch()..start();
      await chat.send(
        'compare [Image #1] with [Image #2], and [Image #7] stays text',
        pictures: [picture('a.png', 1), picture('b.png', 2)],
        upload: (picture) async {
          uploaded.add(picture.name);
          return '/tmp/${picture.name}';
        },
      );
      while (host.terminals.isEmpty ||
          !host.terminals.single.typed.contains('\r')) {
        if (watch.elapsed > const Duration(seconds: 8)) fail('never sent');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(uploaded, ['a.png', 'b.png']);
      expect(host.terminals.single.typed, [
        'compare ',
        '\x1b[200~/tmp/a.png\x1b[201~',
        ' with ',
        '\x1b[200~/tmp/b.png\x1b[201~',
        ', and [Image #7] stays text',
        '\r',
      ]);
      // What follows a picture waited for its chip, and not the whole
      // timeout.
      expect(host.chipsWhenTyped, [0, 0, 1, 1, 2, 2]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));

      // Claude numbers the chips itself, and the message is still its own.
      host.adds({
        'type': 'user',
        'imagePasteIds': [4, 5],
        'message': {
          'role': 'user',
          'content': [
            {
              'type': 'text',
              'text': 'compare [Image #4] with [Image #5], and [Image #7] '
                  'stays text',
            },
            {
              'type': 'image',
              'source': {'type': 'base64', 'data': base64Encode([9])},
            },
            {
              'type': 'image',
              'source': {'type': 'base64', 'data': base64Encode([8])},
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final mine = chat.entries.whereType<ChatSaid>().single;
      expect(mine.delivery, isNull);
      expect([for (final p in mine.pictures) p.bytes], [
        [9],
        [8],
      ]);
      expect([for (final p in mine.pictures) p.number], [4, 5]);
      expect(chat.nextPicture, 6);
    });

    // The gate (see ClaudeChat._current) holds for a picture message as for
    // any other: its upload and its writes are for the target it was sent
    // for, and a failed one is retried with its pictures.
    test('moved off while its picture is uploading: no terminal is opened '
        'and nothing is typed, and it says so with what was written',
        () async {
      final host = _LiveHost('0\n')..drawChips = true;
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        chipTimeout: const Duration(seconds: 10),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      final upload = Completer<String>();
      await chat.send(
        'look at [Image #1]',
        pictures: [picture('a.png', 1)],
        upload: (_) => upload.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await chat.newChat();
      upload.complete('/tmp/a.png');
      await Future<void>.delayed(const Duration(milliseconds: 600));

      expect(host.terminals, isEmpty);
      final told = chat.entries
          .whereType<ChatNotice>()
          .where((n) => n.failed && n.text.startsWith('Not sent to “'));
      expect(told, hasLength(1));
      expect(told.single.text, contains('look at [Image #1]'));
    });

    test('moved off between its parts: the text before a picture was typed, '
        'the rest is not, and Enter is held back', () async {
      final host = _LiveHost('0\n')..drawChips = true;
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        chipTimeout: const Duration(seconds: 10),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      await chat.send(
        'a [Image #1] b [Image #2] c',
        pictures: [picture('a.png', 1), picture('b.png', 2)],
        upload: (picture) async => '/tmp/${picture.name}',
      );
      // After the first picture's path is typed, before the second part.
      while (host.terminals.isEmpty ||
          host.terminals.single.typed.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await chat.newChat();
      await Future<void>.delayed(const Duration(milliseconds: 1500));

      final typed = host.terminals.single.typed;
      expect(typed, isNot(contains('\r')));
      expect(typed.join(), isNot(contains('b.png')));
      expect(host.terminals.single.closed.single, isTrue);
      // Said as what it is: part of it is in the session's input line.
      final notice = chat.entries.whereType<ChatNotice>().last;
      expect(notice.text, startsWith('Typed into “'));
      expect(notice.text, contains('a [Image #1] b [Image #2] c'));
    });

    test('a tmux pane: moved off while its picture is uploading, no key '
        'reaches the pane', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_interactive);

      final upload = Completer<String>();
      await chat.send(
        'look at [Image #1]',
        pictures: [picture('a.png', 1)],
        upload: (_) => upload.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await chat.newChat();
      upload.complete('/tmp/a.png');
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(host.paneTyping, isEmpty);
      expect(host.terminals, isEmpty);
    });

    test('a failed picture message is retried with its pictures, uploaded '
        'again, once, through the gate; the failed one is gone', () async {
      final host = _LiveHost('0\n')..drawChips = true;
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        chipTimeout: const Duration(seconds: 10),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      var attempts = 0;
      final uploaded = <String>[];
      Future<String> upload(ChatPicture picture) async {
        uploaded.add(picture.name);
        if (++attempts == 1) throw const FileSystemException('disk full');
        return '/tmp/${picture.name}';
      }

      await chat.send(
        'look at [Image #1]',
        pictures: [picture('a.png', 1)],
        upload: upload,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final failed = chat.entries.whereType<ChatSaid>().single;
      expect(failed.delivery, Delivery.failed);
      expect(failed.why, contains('could not be put on the host'));
      expect(host.terminals, isEmpty);

      expect(chat.retry(failed, upload: upload), isNull);
      final watch = Stopwatch()..start();
      while (host.terminals.isEmpty ||
          !host.terminals.single.typed.contains('\r')) {
        if (watch.elapsed > const Duration(seconds: 8)) fail('never sent');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(uploaded, ['a.png', 'a.png']);
      expect(host.terminals.single.typed, [
        'look at ',
        '\x1b[200~/tmp/a.png\x1b[201~',
        '\r',
      ]);
      expect(chat.entries, isNot(contains(failed)));
      expect(chat.entries.whereType<ChatSaid>().single.pictures, hasLength(1));
    });

    test('Retry of a picture message whose file has gone says so, and the '
        'failed message stays', () async {
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      final shot = picture('a.png', 1);
      await chat.send(
        'look at [Image #1]',
        pictures: [shot],
        upload: (_) async => throw const FileSystemException('disk full'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final failed = chat.entries.whereType<ChatSaid>().single;
      File(shot.path!).deleteSync();

      expect(chat.retry(failed, upload: (p) async => '/tmp/${p.name}'),
          contains('no longer on this device'));
      expect(chat.entries, contains(failed));
      expect(host.terminals, isEmpty);
    });

    test('to this chat\'s own Claude: a picture message is written only to '
        'the process it was sent for, and a failed one is retried to the '
        'new one with its pictures', () async {
      final claudes = <_FakeClaude>[];
      final chat = ClaudeChat(
        open: (command) async {
          if (command.contains('.jsonl')) return _noHistory();
          final claude = _FakeClaude();
          claudes.add(claude);
          return claude.channel;
        },
      );
      addTearDown(chat.dispose);
      await chat.start();
      final shot = picture('a.png', 1);
      await chat.send('what is [Image #1]?', pictures: [shot]);
      expect(claudes.single.sent, hasLength(1));
      // The process ends before it answers; the message did arrive there, so
      // it is not failed. A new one is sent after a restart, and a picture
      // message refused while Claude is down is not lost.
      await claudes.single.end();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await chat.send('and [Image #2]?', pictures: [picture('b.png', 2)]);
      expect(claudes.single.sent, hasLength(1));
      final notice = chat.entries.whereType<ChatNotice>().last;
      expect(notice.failed, isTrue);
      expect(notice.text, startsWith('Not sent:'));
      expect(notice.text, contains('and [Image #2]?'));
    });

    test('an [Image #N] typed as text does not stand for a chip: what '
        'follows a picture still waits for that picture\'s own', () async {
      // Slow enough that the text's own [Image #1] is on the line first.
      final host = _LiveHost('0\n')
        ..drawChips = true
        ..chipDelay = const Duration(milliseconds: 400);
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        chipTimeout: const Duration(seconds: 10),
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      await chat.send(
        '[Image #1] is text, [Image #2] is the picture',
        pictures: [picture('b.png', 2)],
        upload: (picture) async => '/tmp/${picture.name}',
      );
      final watch = Stopwatch()..start();
      while (host.terminals.isEmpty ||
          !host.terminals.single.typed.contains('\r')) {
        if (watch.elapsed > const Duration(seconds: 8)) fail('never sent');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(host.terminals.single.typed, [
        '[Image #1] is text, ',
        '\x1b[200~/tmp/b.png\x1b[201~',
        ' is the picture',
        '\r',
      ]);
      // The text after the picture came once its chip was drawn, though the
      // line already held an [Image #1] of the user's own.
      expect(host.chipsWhenTyped, [0, 0, 1, 1]);
    });

    test('a picture that cannot go up says so, and nothing is typed', () async {
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open, openTerminal: host.openTerminal);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      await chat.send(
        'see [Image #1]',
        pictures: [picture('a.png', 1)],
        upload: (_) async => throw const FileSystemException('disk full'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      var said = chat.entries.whereType<ChatSaid>().last;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('a.png could not be put on the host'));

      // A connection that cannot put a file there at all.
      await chat.send('see [Image #1]', pictures: [picture('a.png', 1)]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      said = chat.entries.whereType<ChatSaid>().last;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('cannot put a picture on the host'));
      expect(host.terminals, isEmpty);
    });

    test('a new chat with pictures starts with no prompt, and the message is '
        'pasted into it', () async {
      final host = _LiveHost('0\n')..drawChips = true;
      final commands = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) {
            return (
              output: Stream.value(
                Uint8List.fromList(
                  utf8.encode('backgrounded · 9e1f2a3b (idle — send a '
                      'prompt to start)\n'),
                ),
              ),
              write: (Uint8List data) {},
              close: () {},
            );
          }
          return host.open(command);
        },
        openTerminal: host.openTerminal,
      );
      addTearDown(chat.dispose);
      host.listed = {
        'pid': 7,
        'id': '9e1f2a3b',
        'cwd': '/srv/app',
        'kind': 'background',
        'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
        'name': '9e1f2a3b',
        'status': 'idle',
        'state': 'blocked',
      };

      await chat.send(
        '[Image #1] what is this?',
        pictures: [picture('a.png', 1)],
        upload: (picture) async => '/tmp/${picture.name}',
      );

      final start = commands.firstWhere((c) => c.contains(' --bg '));
      expect(start, isNot(contains(' -- ')));
      expect(start, isNot(contains('what is this')));
      expect(host.terminals.single.typed, [
        '\x1b[200~/tmp/a.png\x1b[201~',
        ' what is this?',
        '\r',
      ]);
      expect(chat.watching?.id, '9e1f2a3b');
    });

    /// A new chat whose `claude --bg` starts 9e1f2a3b, which [listed] says
    /// the host lists, or not, with what it ran in `commands`.
    (ClaudeChat, _LiveHost, List<String>) startingWithPictures({
      bool listed = true,
    }) {
      final host = _LiveHost('0\n');
      final commands = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains(' --bg ')) {
            return _says(
              'backgrounded · 9e1f2a3b (idle — send a prompt to start)\n',
            );
          }
          return host.open(command);
        },
        openTerminal: host.openTerminal,
        startLook: const Duration(milliseconds: 1),
      );
      addTearDown(chat.dispose);
      if (listed) {
        host.listed = {
          'pid': 7,
          'id': '9e1f2a3b',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
          'name': '9e1f2a3b',
          'status': 'idle',
          'state': 'blocked',
        };
      }
      return (chat, host, commands);
    }

    test('a new chat whose session started but whose pictures could not be '
        'put in it is failed, and Retry sends nobody a second session',
        () async {
      final (chat, _, commands) = startingWithPictures();
      await chat.send(
        '[Image #1] what is this?',
        pictures: [picture('a.png', 1)],
        upload: (picture) async => throw StateError('no room on the host'),
      );

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.startedAs, '9e1f2a3b');
      expect(chat.retry(said), contains('started as 9e1f2a3b'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(commands.where((c) => c.contains(' --bg ')), hasLength(1));
    });

    test('a new chat with pictures whose session started and is not listed '
        'is failed, pointing to that session, and Retry starts no other',
        () async {
      final (chat, _, commands) = startingWithPictures(listed: false);
      await chat.send(
        '[Image #1] what is this?',
        pictures: [picture('a.png', 1)],
        upload: (picture) async => '/tmp/${picture.name}',
      );

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.startedAs, '9e1f2a3b');
      expect(said.why, startsWith('Not sent: '));
      expect(said.why, contains('claude attach 9e1f2a3b'));
      expect(chat.retry(said), contains('started as 9e1f2a3b'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(commands.where((c) => c.contains(' --bg ')), hasLength(1));
    });

    test('a transcript\'s pictures are kept to draw, numbered as it numbered '
        'them, and one too big is left out', () async {
      final big = 'A' * (ClaudeChat.pictureLimit * 2);
      // Live: a line this long is past what the history's first read takes.
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open, openTerminal: host.openTerminal);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      host.adds({
        'type': 'user',
        'imagePasteIds': [2, 3],
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '[Image #2] [Image #3] which?'},
            {
              'type': 'image',
              'source': {'type': 'base64', 'data': big},
            },
            {
              'type': 'image',
              'source': {'type': 'base64', 'data': base64Encode([7])},
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.pictures.single.bytes, [7]);
      expect(said.pictures.single.number, 3);
      expect(chat.nextPicture, 4);
    });

    test('the pane waits for chips counted from what its line held, with '
        'each [Image #N] typed as text on the way', () {
      final command = ClaudeChat.paneCommand(
        _live.sessionId,
        pid: 1,
        parts: [
          (length: 20, picture: false, tokens: 1),
          (length: 30, picture: true, tokens: 0),
          (length: 9, picture: false, tokens: 2),
          (length: 30, picture: true, tokens: 0),
        ],
      );
      // From c0, read before anything is typed: one typed token, then the
      // picture's chip; two more typed, then the second picture's.
      expect(command, contains('c0=\$(chips); '));
      expect(command, contains(r'-lt $((c0 + $1))'));
      expect(
        RegExp(r'chip (\d+);').allMatches(command).map((m) => m[1]),
        ['2', '5'],
      );
      expect(
        command.indexOf('c0=\$(chips); '),
        lessThan(command.indexOf('dd bs=1 count=20 ')),
      );
    });

    test('a token whose number no int holds is typed as text, and counted on '
        'the screen as Claude draws it', () {
      final parts = ClaudeChat.segments('[Image #99999999999999999999] hi [Image #1]', {
        1: '/tmp/a.png',
      });
      expect([for (final part in parts) part.keys], [
        '[Image #99999999999999999999] hi ',
        '\x1b[200~/tmp/a.png\x1b[201~',
      ]);
      expect(ClaudeChat.chipsIn(['❯ [Image #99999999999999999999] [Image #1]']), 2);
    });

    test('the chips counted are the input line\'s, not the turns above it', () {
      expect(
        ClaudeChat.chipsIn([
          '❯ [Image #1] an earlier one',
          '● Red',
          '────',
          '❯ [Image #2] [Image #3]',
          '  [Image #4]',
          '────',
          '  Opus 5.5',
        ]),
        3,
      );
      expect(ClaudeChat.chipsIn(['no prompt here [Image #1]']), 0);
    });
  });

  group('context and plan usage', () {
    setUp(ClaudeChat.forgetQuotas);
    // Shapes measured on 2.1.300 (numbers made up): an assistant message's
    // usage, a result's modelUsage, a rate_limit_event, and /usage under -p.
    Map<String, Object?> said(
      Map<String, Object?> usage, {
      String model = 'claude-opus-5-5',
    }) => {
      'type': 'assistant',
      'message': {
        'id': 'm${usage.hashCode}',
        'model': model,
        'stop_reason': 'tool_use',
        'usage': usage,
        'content': [
          {'type': 'text', 'text': 'x'},
        ],
      },
    };

    test('context is what the last request carried: input, cache and output',
        () {
      final context = ChatContext.from({
        'model': 'claude-opus-5-5',
        'usage': {
          'input_tokens': 10,
          'cache_creation_input_tokens': 1000,
          'cache_read_input_tokens': 90000,
          'output_tokens': 500,
        },
      })!;
      expect(context.tokens, 91510);
      expect(context.window, 200000);
      expect(context.fraction, closeTo(0.45755, 1e-9));
    });

    test('the window is a million past 200k or for a [1m] model, and what a '
        'result reported wins', () {
      expect(
        const ChatContext(tokens: 250000, model: 'claude-opus-5-5').window,
        1000000,
      );
      expect(const ChatContext(tokens: 1000, model: 'x[1m]').window, 1000000);
      expect(
        const ChatContext(tokens: 250000, reportedWindow: 400000).window,
        400000,
      );
    });

    test('a synthetic message, an odd shape and zeros say nothing', () {
      expect(
        ChatContext.from({
          'model': '<synthetic>',
          'usage': {'input_tokens': 5},
        }),
        isNull,
      );
      expect(ChatContext.from({'usage': 'lots'}), isNull);
      expect(ChatContext.from({'usage': {'input_tokens': -4}}), isNull);
      expect(ChatContext.from('nope'), isNull);
    });

    test('a session\'s context is its last request, from history and live',
        () async {
      final text = [
        said({
          'input_tokens': 1,
          'cache_read_input_tokens': 50000,
          'output_tokens': 10,
        }),
        said({
          'input_tokens': 1,
          'cache_read_input_tokens': 120000,
          'output_tokens': 40,
        }),
      ].map(jsonEncode).join('\n');
      final host = _LiveHost('${utf8.encode('$text\n').length}\n$text\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      expect(chat.context!.tokens, 120041);

      host.adds(
        said({
          'input_tokens': 1,
          'cache_read_input_tokens': 130000,
          'output_tokens': 5,
        }),
      );
      await _settle();
      expect(chat.context!.tokens, 130006);
    });

    test('a result gives the window, and a new chat clears the context',
        () async {
      final claude = _FakeClaude();
      final chat = ClaudeChat(open: _routed(claude));
      addTearDown(chat.dispose);
      await chat.start();
      claude.event(said({'input_tokens': 3, 'output_tokens': 2}));
      await _settle();
      expect(chat.context!.window, 200000);
      claude.event({
        'type': 'result',
        'subtype': 'success',
        'modelUsage': {
          'claude-opus-5-5': {'contextWindow': 1000000},
        },
      });
      await _settle();
      expect(chat.context!.window, 1000000);
      await chat.newChat();
      expect(chat.context, isNull);
    });

    // A compaction as 2.1.287 records it in a transcript: the boundary, the
    // summary as a user line nobody typed, then the command and its output.
    const summaryText =
        'This session is being continued from a previous conversation that '
        'ran out of context. The summary below covers the earlier portion.\n\n'
        'Summary:\n1. Primary Request and Intent: fix the ring.';
    List<Map<String, Object?>> compaction({String trigger = 'manual'}) => [
      {
        'type': 'system',
        'subtype': 'compact_boundary',
        'content': 'Conversation compacted',
        'compactMetadata': {
          'trigger': trigger,
          'preTokens': 766115,
          'postTokens': 7000,
        },
      },
      {
        'type': 'user',
        'isVisibleInTranscriptOnly': true,
        'isCompactSummary': true,
        'message': {'role': 'user', 'content': summaryText},
      },
      {
        'type': 'user',
        'isMeta': true,
        'message': {
          'role': 'user',
          'content': '<local-command-caveat>Caveat.</local-command-caveat>',
        },
      },
      {
        'type': 'user',
        'message': {
          'role': 'user',
          'content':
              '<command-name>/compact</command-name>\n'
              '<command-message>compact</command-message>\n'
              '<command-args></command-args>',
        },
      },
      {
        'type': 'user',
        'message': {
          'role': 'user',
          'content':
              '<local-command-stdout>\u001b[2mCompacted\u001b[22m'
              '</local-command-stdout>',
        },
      },
    ];

    test('a watched session\'s compaction is a marker holding its summary, '
        'never the user\'s message, and the ring waits for the next request',
        () async {
      final text = [
        said({'input_tokens': 1, 'cache_read_input_tokens': 760000}),
        ...compaction(),
      ].map(jsonEncode).join('\n');
      final host = _LiveHost('${utf8.encode('$text\n').length}\n$text\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      expect(
        chat.entries.whereType<ChatSaid>().where((e) => e.mine),
        isEmpty,
      );
      final marker = chat.entries.whereType<ChatCompacted>().single;
      expect(marker.summary, summaryText);
      expect(marker.auto, isFalse);
      // The command and what it printed stay as they were drawn.
      expect(chat.entries.whereType<ChatCommand>().single.output, 'Compacted');
      // Not 760001, and not the boundary's 7000.
      expect(chat.context!.recounting, isTrue);
      expect(chat.context!.tokens, 0);
      expect(chat.context!.fraction, 0);
      expect(chat.context!.model, 'claude-opus-5-5');

      host.adds(
        said({
          'input_tokens': 2,
          'cache_creation_input_tokens': 42000,
          'output_tokens': 446,
        }),
      );
      await _settle();
      expect(chat.context!.recounting, isFalse);
      expect(chat.context!.tokens, 42448);
    });

    test('Claude Code compacting by itself says so; a summary whose boundary '
        'was not read gets a marker of its own; an empty one none', () async {
      final text = [
        compaction()[1],
        ...compaction(trigger: 'auto').take(1),
        {
          'type': 'user',
          'isCompactSummary': true,
          'message': {'role': 'user', 'content': '  '},
        },
        {'type': 'user', 'isCompactSummary': true, 'message': 'odd'},
      ].map(jsonEncode).join('\n');
      final host = _LiveHost('${utf8.encode('$text\n').length}\n$text\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);

      final markers = chat.entries.whereType<ChatCompacted>().toList();
      expect(markers, hasLength(2));
      expect(markers[0].summary, summaryText);
      expect(markers[0].auto, isFalse);
      expect(markers[1].auto, isTrue);
      expect(markers[1].summary, isNull);
      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
      // Nothing was known of the context, and a compaction tells nothing.
      expect(chat.context, isNull);
    });

    test('the chat\'s own stream: the boundary, then its summary under it, the '
        'result keeping the recount, and the next request counting', () async {
      final claude = _FakeClaude();
      final chat = ClaudeChat(open: _routed(claude));
      addTearDown(chat.dispose);
      await chat.start();
      claude.event(
        said({'input_tokens': 10, 'cache_creation_input_tokens': 33625}),
      );
      await _settle();
      // Shapes measured on 2.1.287 under -p stream-json.
      claude.event({
        'type': 'system',
        'subtype': 'compact_boundary',
        'compact_metadata': {
          'trigger': 'manual',
          'pre_tokens': 33679,
          'post_tokens': 1260,
        },
      });
      claude.event({
        'type': 'user',
        'isReplay': false,
        'isSynthetic': true,
        'message': {'role': 'user', 'content': summaryText},
      });
      claude.event({
        'type': 'user',
        'isReplay': true,
        'message': {
          'role': 'user',
          'content': '<local-command-stdout>Compacted </local-command-stdout>',
        },
      });
      claude.event({
        'type': 'result',
        'subtype': 'success',
        'modelUsage': {
          'claude-haiku-4-5': {'contextWindow': 200000},
        },
      });
      await _settle();
      expect(
        chat.entries.whereType<ChatCompacted>().single.summary,
        summaryText,
      );
      expect(chat.entries.whereType<ChatSaid>().where((e) => e.mine), isEmpty);
      expect(chat.context!.recounting, isTrue);
      expect(chat.context!.window, 200000);

      // A synthetic line anywhere else is not taken for a summary.
      claude.event({
        'type': 'user',
        'isSynthetic': true,
        'message': {'role': 'user', 'content': 'other'},
      });
      claude.event(
        said({
          'input_tokens': 10,
          'cache_read_input_tokens': 32219,
          'cache_creation_input_tokens': 2054,
          'output_tokens': 3,
        }),
      );
      await _settle();
      expect(chat.entries.whereType<ChatCompacted>(), hasLength(1));
      expect(chat.context!.recounting, isFalse);
      expect(chat.context!.tokens, 34286);
    });

    test('a rate_limit_event of the stream gives the windows, utilization as '
        'a fraction and the reset in epoch seconds', () {
      final quota = ChatQuota.fromRateLimitEvent({
        'type': 'rate_limit_event',
        'rate_limit_info': {
          'status': 'allowed',
          'utilization': 0.28,
          'unifiedWindows': {
            'five_hour': {'utilization': 0.64, 'resetsAt': 1790931600},
            'seven_day': {'utilization': 0.28, 'resetsAt': 1791489600},
          },
        },
      }, asOf: DateTime.utc(2026, 10, 2))!;
      expect([for (final w in quota.windows) w.label], [
        'Session (5 h)',
        'Weekly',
      ]);
      expect(quota.windows.first.percent, closeTo(64, 1e-9));
      expect(
        quota.windows.first.resetsAt,
        DateTime.fromMillisecondsSinceEpoch(1790931600 * 1000, isUtc: true),
      );
    });

    test('a rate_limit_event arriving in a turn of the chat\'s own sets the '
        'quota with no ask of the host', () async {
      final claude = _FakeClaude();
      final commands = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          return claude.channel;
        },
      );
      addTearDown(chat.dispose);
      await chat.start();
      claude.event({
        'type': 'rate_limit_event',
        'rate_limit_info': {
          'unifiedWindows': {
            'seven_day': {'utilization': 0.5, 'resetsAt': 1791489600},
          },
        },
      });
      await _settle();
      expect(chat.quota!.windows.single.label, 'Weekly');
      expect(chat.quota!.windows.single.percent, 50);
      expect(commands.where((c) => c.contains('/usage')), isEmpty);
    });

    test('/usage as Claude Code prints it under -p: each limit, its percent '
        'and its reset as printed; the rest is ignored', () {
      final quota = ChatQuota.fromUsageText(
        'You are currently using your subscription to power Claude Code\n'
        '\n'
        'Current session: 65% used · resets Oct 2, 3:59pm (Asia/Example)\n'
        'Current week (all models): 28% used · resets Oct 9, 2:59am (Asia/Example)\n'
        'Current week (Fable): 0% used · resets Oct 9, 3am (Asia/Example)\n'
        'Extra usage this month: 54% used · resets Nov 1\n'
        '\n'
        "What's contributing to your limits usage?\n"
        'Last 24h · 5689 requests · 47 sessions\n'
        '  100% of your usage was at >150k context\n',
        asOf: DateTime.utc(2026, 10, 2),
      )!;
      expect([for (final w in quota.windows) w.label], [
        'Current session',
        'Current week (all models)',
        'Current week (Fable)',
        'Extra usage this month',
      ]);
      expect([for (final w in quota.windows) w.percent], [65, 28, 0, 54]);
      expect(quota.windows.first.resetsText, 'Oct 2, 3:59pm (Asia/Example)');
    });

    test('a reset out of range, a negative one and a string are left out, '
        'and the rest of the event is kept', () {
      final quota = ChatQuota.fromRateLimitEvent({
        'type': 'rate_limit_event',
        'rate_limit_info': {
          'unifiedWindows': {
            'five_hour': {'utilization': 0.1, 'resetsAt': 1e13},
            'seven_day': {'utilization': 0.2, 'resetsAt': -5},
            'other': {'utilization': 0.3, 'resetsAt': 'soon'},
            'more': {'utilization': 0.4, 'resetsAt': 1790931600},
          },
        },
      }, asOf: DateTime.utc(2026))!;
      expect([for (final w in quota.windows) w.resetsAt == null], [
        true,
        true,
        true,
        false,
      ]);
    });

    test('controls in /usage text are cleaned from what is drawn', () {
      final quota = ChatQuota.fromUsageText(
        'Current \u001b[1msession\u001b[0m: 5% used · resets \u001b[2mlater\u009b\n',
        asOf: DateTime.utc(2026),
      )!;
      expect(quota.windows.single.label, 'Current [1msession[0m');
      expect(quota.windows.single.resetsText, '[2mlater');
    });

    test('usage nobody can read is no quota, and never throws', () {
      final at = DateTime.utc(2026);
      expect(ChatQuota.fromUsageText('', asOf: at), isNull);
      expect(ChatQuota.fromUsageText('Error: not logged in', asOf: at), isNull);
      expect(
        ChatQuota.fromUsageText('Current session: lots% used', asOf: at),
        isNull,
      );
      expect(ChatQuota.fromJson({'rate_limits': 'x'}, asOf: at), isNull);
      expect(
        ChatQuota.fromJson({
          'five_hour': {'used_percentage': 'many', 'resets_at': 'soon'},
          'seven_day': {'used_percentage': 12.5, 'resets_at': 'never'},
        }, asOf: at)!.windows.single.percent,
        12.5,
      );
    });

    test('the plan is asked once a minute at most for a host, and what it '
        'said is shared between the chats of the host', () async {
      usageOnHost = 'Current session: 10% used · resets later';
      addTearDown(() => usageOnHost = '');
      var now = DateTime.utc(2026, 10, 2, 12);
      final real = chatNow;
      chatNow = () => now;
      addTearDown(() => chatNow = real);
      final commands = <String>[];
      Future<CommandChannel> open(String command) async {
        commands.add(command);
        return command.contains('/usage') ? _says(usageOnHost) : _noHistory();
      }

      final one = ClaudeChat(open: open, hostKey: 'box');
      final two = ClaudeChat(open: open, hostKey: 'box');
      addTearDown(one.dispose);
      addTearDown(two.dispose);
      int asked() => commands.where((c) => c.contains('/usage')).length;

      await one.refreshQuota();
      await two.refreshQuota();
      expect(asked(), 1);
      expect(one.quota!.windows.single.percent, 10);
      expect(two.quota, same(one.quota));

      now = now.add(const Duration(seconds: 59));
      await one.refreshQuota();
      expect(asked(), 1);
      now = now.add(const Duration(seconds: 2));
      usageOnHost = 'Current session: 40% used';
      await two.refreshQuota();
      expect(asked(), 2);
      expect(one.quota!.windows.single.percent, 40);
    });

    test('an answer with no limit says it was not reported and keeps the '
        'last', () async {
      usageOnHost = 'Current session: 10% used';
      addTearDown(() => usageOnHost = '');
      final chat = ClaudeChat(
        open: (c) async => _says(usageOnHost),
        hostKey: 'unreported-box',
      );
      addTearDown(chat.dispose);
      await chat.refreshQuota(force: true);
      usageOnHost = 'Usage is not available.';
      await chat.refreshQuota(force: true);
      expect(chat.quotaNotReported, isTrue);
      expect(chat.quota!.windows.single.percent, 10);
    });
  });

  group('sub-agents', () {
    // Shapes measured on 2.1.300 (words made up): the files are
    // <session>/subagents/agent-<id>.jsonl and .meta.json, every line of a
    // sub-agent's `isSidechain: true`, its meta naming the tool_use that
    // started it.
    String meta(String toolUseId, {String type = 'general-purpose', String description = 'look around'}) =>
        jsonEncode({
          'agentType': type,
          'description': description,
          'toolUseId': toolUseId,
          'spawnDepth': 1,
          'requestNonInteractive': false,
        });
    String line(String file, String json, {int tools = 2, int size = 1000, String last = '2026-10-02T08:23:25.503Z'}) =>
        [file, json, '$tools', '$size', last].join('\t');
    Map<String, Object?> side(Map<String, Object?> event) => {
      ...event,
      'isSidechain': true,
      'agentId': 'xyz',
    };

    test('a sub-agent is linked to its tool_use by the meta, and what is not a '
        'file or an id is left out', () {
      final found = SubAgent.allIn([
        line('agent-aaa111', meta('toolu_01A', description: 'esc\u001b[31m it')),
        line('agent-bbb222', meta('toolu_02B'), tools: 7, size: 3 * 1024 * 1024),
        line('agent-c c', meta('toolu_03C')),
        line('agent-ddd', meta(r'toolu_$(touch pwned)')),
        line('notagent', meta('toolu_04D')),
        line('agent-eee', 'not json'),
        'too\tfew',
      ].join('\n'));
      expect([for (final a in found) a.toolUseId], ['toolu_01A', 'toolu_02B']);
      expect(found.first.description, 'esc[31m it');
      expect(found.first.type, 'general-purpose');
      expect(found.first.tools, 2);
      expect(found.first.toolsAtLeast, isFalse);
      expect(found.last.tools, 7);
      expect(found.last.toolsAtLeast, isTrue);
      expect(found.first.last, DateTime.utc(2026, 10, 2, 8, 23, 25, 503));
    });

    test('the session lists its sub-agents from the host, and an Agent row '
        'finds its own', () async {
      final host = _LiveHost('0\n')
        ..subAgentsOut = line('agent-aaa111', meta('toolu_agent1'));
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_agent1',
              'name': 'Agent',
              'input': {'description': 'look around', 'prompt': 'p'},
            },
          ],
        },
      });
      await _settle();
      await _settle();
      expect(chat.subAgentOf('toolu_agent1')!.file, 'agent-aaa111');
      expect(chat.subAgentOf('toolu_other'), isNull);
      expect(
        host.commands.where((c) => c.contains('/subagents')),
        isNotEmpty,
      );
    });

    test('an Agent row whose sub-agent has no files yet is asked about again '
        'until it has, and not for ever', () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 30);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_late',
              'name': 'Agent',
              'input': {'description': 'late'},
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(chat.subAgentOf('toolu_late'), isNull);
      // Its files appear a moment after the call, as Claude Code writes them.
      host.subAgentsOut = line('agent-late1', meta('toolu_late'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(chat.subAgentOf('toolu_late')!.file, 'agent-late1');
      int asked() =>
          host.commands.where((c) => c.contains('ls "\$dir"')).length;
      final n = asked();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Found: no more asking.
      expect(asked(), n);
    });

    test('a retry left waiting while unseen is forgotten when the session is '
        'replaced, so showing it asks nothing for the new one', () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 30);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      int asked() => host.commands.where((c) => c.contains('ls "\$dir"')).length;
      chat.setSeen(false);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_wait',
              'name': 'Agent',
              'input': {'description': 'wait'},
            },
          ],
        },
      });
      // The retry comes due while it cannot be seen, and waits.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      // The session is replaced while still unseen.
      await chat.continueFrom(_finished);
      final n = asked();
      chat.setSeen(true);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(asked(), n);
    });

    test('a covered sub-agent view still finds a sub-agent whose files came '
        'late: its retry does not wait for it to be on top', () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 30);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n')
        ..subAgentsOut = line('agent-aaa111', meta('toolu_agent1'));
      final parent = ClaudeChat(open: host.open);
      addTearDown(parent.dispose);
      await parent.continueFrom(_live);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_agent1',
              'name': 'Agent',
              'input': {'description': 'a'},
            },
          ],
        },
      });
      await _settle();
      await _settle();
      // View A holds a call of its own whose sub-agent is not listed yet.
      host.subAgentLines = [
        jsonEncode({
          'type': 'assistant',
          'isSidechain': true,
          'message': {
            'id': 'sa1',
            'stop_reason': 'tool_use',
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_nested',
                'name': 'Agent',
                'input': {'description': 'nested'},
              },
            ],
          },
        }),
      ];
      final a = ClaudeChat.subAgent(
        open: host.open,
        parent: parent,
        agent: parent.subAgentOf('toolu_agent1')!,
        isRunning: () => true,
      );
      addTearDown(a.dispose);
      await a.openSubAgent();
      // The reads its opening started settle first, and find nothing for the
      // nested call: the retry is what is left to find it.
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(a.subAgentOf('toolu_nested'), isNull);
      // The user opens B over it, so A is covered, before the retry comes due.
      a.setSubVisible(false);
      host.subAgentsOut = [
        line('agent-aaa111', meta('toolu_agent1')),
        line('agent-nested1', meta('toolu_nested')),
      ].join('\n');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Back on A: its strip is there.
      expect(a.subAgentOf('toolu_nested')!.file, 'agent-nested1');
    });

    test('each call has its own retries: one that never appears does not '
        'hold back the next', () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 10);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      Map<String, Object?> call(String id) => {
        'type': 'assistant',
        'message': {
          'id': 'm$id',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': id,
              'name': 'Agent',
              'input': {'description': id},
            },
          ],
        },
      };
      // One whose files never come, until its retries are used up.
      host.adds(call('toolu_never'));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      // A second, whose sub-agent appears late.
      host.adds(call('toolu_second'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      host.subAgentsOut = line('agent-second1', meta('toolu_second'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(chat.subAgentOf('toolu_second')!.file, 'agent-second1');
      expect(chat.subAgentOf('toolu_never'), isNull);
    });

    test('the retry waits while the chat cannot be seen, and asks once when '
        'it can', () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 30);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      int asked() => host.commands.where((c) => c.contains('ls "\$dir"')).length;
      chat.setSeen(false);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_late',
              'name': 'Agent',
              'input': {'description': 'late'},
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 120));
      // Asked once when the call arrived, and the retry that came due waits.
      final n = asked();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(asked(), n);
      host.subAgentsOut = line('agent-late1', meta('toolu_late'));
      chat.setSeen(true);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(asked(), n + 1);
      expect(chat.subAgentOf('toolu_late')!.file, 'agent-late1');
    });

    test('a retry that comes due after the session was replaced asks nothing',
        () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 60);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_gone',
              'name': 'Agent',
              'input': {'description': 'gone'},
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      int asked() => host.commands.where((c) => c.contains('ls "\$dir"')).length;
      final n = asked();
      // Picked again, as a reconnect does: what is shown is thrown away, and
      // the session is the same one the retry would ask about.
      await chat.continueFrom(_finished);
      final after = asked();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(asked(), after);
      expect(after, greaterThanOrEqualTo(n));
    });

    test('a sub-agent that never gets files is asked about a handful of '
        'times, then left', () async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 10);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final host = _LiveHost('0\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_none',
              'name': 'Agent',
              'input': {'description': 'none'},
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final n = host.commands.where((c) => c.contains('ls "\$dir"')).length;
      expect(n, lessThanOrEqualTo(10));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(host.commands.where((c) => c.contains('ls "\$dir"')).length, n);
    });

    test('its view replays the sub-agent\'s own lines, read-only, and goes on '
        'reading while it runs, then stops', () async {
      final host = _LiveHost('0\n')
        ..subAgentsOut = line('agent-aaa111', meta('toolu_agent1'));
      final parent = ClaudeChat(open: host.open);
      addTearDown(parent.dispose);
      await parent.continueFrom(_live);
      host.adds({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'tool_use',
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_agent1',
              'name': 'Agent',
              'input': {'description': 'look around'},
            },
          ],
        },
      });
      await _settle();
      await _settle();
      final run = parent.entries.whereType<ChatToolRun>().single;
      var running = true;
      host.subAgentLines = [
        side({
          'type': 'user',
          'message': {'role': 'user', 'content': 'go and look'},
        }),
        side({
          'type': 'assistant',
          'message': {
            'id': 'sa1',
            'content': [
              {'type': 'text', 'text': 'Looking now.'},
            ],
          },
        }),
      ].map(jsonEncode).toList();
      final view = ClaudeChat.subAgent(
        open: host.open,
        parent: parent,
        agent: parent.subAgentOf('toolu_agent1')!,
        isRunning: () => running && !run.done,
      );
      addTearDown(view.dispose);
      await view.openSubAgent();
      expect([
        for (final e in view.entries)
          if (e is ChatSaid) e.text,
      ], ['go and look', 'Looking now.']);
      expect(view.subAgent!.file, 'agent-aaa111');

      // The sub-agent writes more; the next look has it.
      host.subAgentLines.add(
        jsonEncode(side({
          'type': 'assistant',
          'message': {
            'id': 'sa2',
            'content': [
              {'type': 'text', 'text': 'Found it.'},
            ],
          },
        })),
      );
      await Future<void>.delayed(ClaudeChat.subAgentEvery + const Duration(milliseconds: 200));
      expect(
        [for (final e in view.entries) if (e is ChatSaid) e.text].last,
        'Found it.',
      );

      // Done: one more look, and then it stops asking.
      running = false;
      await Future<void>.delayed(ClaudeChat.subAgentEvery + const Duration(milliseconds: 200));
      final asked = host.commands.where((c) => c.contains('tail -c +')).length;
      await Future<void>.delayed(ClaudeChat.subAgentEvery + const Duration(milliseconds: 200));
      expect(host.commands.where((c) => c.contains('tail -c +')).length, asked);
    });

    test('through a real shell, tools and the last time are read from JSON '
        'with spaces after its colons too', () async {
      final dir = Directory.systemTemp.createTempSync('sshbox-subsp-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const sid = '3cae97ea-5874-4a0b-b8bd-6ad88edf0e2f';
      final project = Directory('${dir.path}/projects/-srv-app')
        ..createSync(recursive: true);
      File('${project.path}/$sid.jsonl').writeAsStringSync('{"type": "mode"}\n');
      final subs = Directory('${project.path}/$sid/subagents')
        ..createSync(recursive: true);
      File('${subs.path}/agent-spaced1.jsonl').writeAsStringSync(
        '{"type": "user", "timestamp": "2026-10-02T08:21:00.000Z"}\n'
        '{"type": "assistant", "timestamp": "2026-10-02T08:22:00.000Z", '
        '"message": {"content": [{"type": "tool_use", "id": "t1"}]}}\n'
        '{"type": "assistant", "timestamp": "2026-10-02T08:23:00.000Z", '
        '"message": {"content": [{"type": "tool_use", "id": "t2"}]}}\n',
      );
      File('${subs.path}/agent-spaced1.meta.json')
          .writeAsStringSync('{"toolUseId": "toolu_01A", "agentType": "Explore"}');
      final r = await Process.run(
        'sh',
        ['-c', ClaudeChat.subAgentsCommand(sid)],
        environment: {'CLAUDE_CONFIG_DIR': dir.path},
      );
      final listed = SubAgent.allIn('${r.stdout}');
      expect(listed.single.tools, 2);
      expect(listed.single.last, DateTime.utc(2026, 10, 2, 8, 23));
    });

    test('through a real shell, a link in the way is not followed: a linked '
        'subagents folder, session folder or agent file', () async {
      final dir = Directory.systemTemp.createTempSync('sshbox-sublink-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const sid = '3cae97ea-5874-4a0b-b8bd-6ad88edf0e2f';
      final project = Directory('${dir.path}/projects/-srv-app')
        ..createSync(recursive: true);
      File('${project.path}/$sid.jsonl').writeAsStringSync('{"type":"mode"}\n');
      // Somewhere else on the host, with a sub-agent in it that a link names.
      final elsewhere = Directory('${dir.path}/elsewhere/subagents')
        ..createSync(recursive: true);
      File('${elsewhere.path}/agent-abc123.jsonl')
          .writeAsStringSync('{"type":"assistant","secret":"private"}\n');
      File('${elsewhere.path}/agent-abc123.meta.json')
          .writeAsStringSync('{"toolUseId":"toolu_01A"}');

      Future<String> run(String command) async {
        final r = await Process.run(
          'sh',
          ['-c', command],
          environment: {'CLAUDE_CONFIG_DIR': dir.path},
          workingDirectory: dir.path,
        );
        return '${r.stdout}';
      }

      // Each case is a session of its own: its transcript, and the way in
      // that a link takes somewhere else.
      void session(String id) =>
          File('${project.path}/$id.jsonl').writeAsStringSync('{"type":"mode"}\n');
      const linkedSubs = '11111111-1111-4111-8111-111111111111';
      const linkedFolder = '22222222-2222-4222-8222-222222222222';
      const linkedFile = '33333333-3333-4333-8333-333333333333';

      // The subagents folder is a link.
      session(linkedSubs);
      Directory('${project.path}/$linkedSubs').createSync();
      Link('${project.path}/$linkedSubs/subagents').createSync(elsewhere.path);
      expect(await run(ClaudeChat.subAgentsCommand(linkedSubs)), isEmpty);
      expect(
        await run(ClaudeChat.historyCommand(linkedSubs, agent: 'agent-abc123')),
        isNot(contains('private')),
      );

      // The session's own folder is a link to a folder holding subagents.
      session(linkedFolder);
      Link('${project.path}/$linkedFolder').createSync('${dir.path}/elsewhere');
      expect(await run(ClaudeChat.subAgentsCommand(linkedFolder)), isEmpty);
      expect(
        await run(ClaudeChat.historyCommand(linkedFolder, agent: 'agent-abc123')),
        isNot(contains('private')),
      );

      // Only the agent file is a link, in folders that are real.
      session(linkedFile);
      final real = Directory('${project.path}/$linkedFile/subagents')
        ..createSync(recursive: true);
      Link('${real.path}/agent-abc123.jsonl')
          .createSync('${elsewhere.path}/agent-abc123.jsonl');
      File('${real.path}/agent-abc123.meta.json')
          .writeAsStringSync('{"toolUseId":"toolu_01A"}');
      expect(await run(ClaudeChat.subAgentsCommand(linkedFile)), isEmpty);
      final read = await run(
        ClaudeChat.historyCommand(linkedFile, agent: 'agent-abc123'),
      );
      expect(read, isNot(contains('private')));
      expect(read, contains('No transcript for this sub-agent'));
    });

    test('a session\'s own view still leaves a sub-agent\'s lines out', () async {
      final text = [
        jsonEncode({
          'type': 'assistant',
          'isSidechain': true,
          'message': {
            'id': 'x',
            'content': [
              {'type': 'text', 'text': 'sub-agent chatter'},
            ],
          },
        }),
      ].join('\n');
      final host = _LiveHost('${utf8.encode('$text\n').length}\n$text\n');
      final chat = ClaudeChat(open: host.open);
      addTearDown(chat.dispose);
      await chat.continueFrom(_live);
      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
    });

    test('through a real shell: the sub-agents are listed from the session\'s '
        'folder, read from a byte, bounded, and a bad name reads nothing',
        () async {
      final dir = Directory.systemTemp.createTempSync('sshbox-sub-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const sid = '3cae97ea-5874-4a0b-b8bd-6ad88edf0e2f';
      final project = Directory('${dir.path}/projects/-srv-app')
        ..createSync(recursive: true);
      File('${project.path}/$sid.jsonl').writeAsStringSync('{"type":"mode"}\n');
      final subs = Directory('${project.path}/$sid/subagents')
        ..createSync(recursive: true);
      final lines = [
        for (var n = 1; n <= 3; n++)
          jsonEncode({
            'type': 'assistant',
            'timestamp': '2026-10-02T08:2$n:00.000Z',
            'message': {
              'content': [
                {'type': 'tool_use', 'id': 't$n', 'name': 'Bash', 'input': {}},
              ],
            },
          }),
      ];
      File('${subs.path}/agent-abc123.jsonl').writeAsStringSync('${lines.join('\n')}\n');
      File('${subs.path}/agent-abc123.meta.json').writeAsStringSync(
        '{\n  "agentType": "Explore",\n  "description": "it\'s \$(touch pwned-sub)",\n'
        '  "toolUseId": "toolu_01A"\n}\n',
      );
      File('${subs.path}/notes.meta.json').writeAsStringSync('{"toolUseId":"x"}');

      Future<String> run(String command) async {
        final r = await Process.run(
          'sh',
          ['-c', command],
          environment: {'CLAUDE_CONFIG_DIR': dir.path},
          workingDirectory: dir.path,
        );
        return '${r.stdout}';
      }

      final listed = SubAgent.allIn(await run(ClaudeChat.subAgentsCommand(sid)));
      expect(listed, hasLength(1));
      expect(listed.single.toolUseId, 'toolu_01A');
      expect(listed.single.type, 'Explore');
      expect(listed.single.description, r"it's $(touch pwned-sub)");
      expect(listed.single.tools, 3);
      expect(listed.single.last, DateTime.utc(2026, 10, 2, 8, 23));
      expect(File('${dir.path}/pwned-sub').existsSync(), isFalse);

      // The whole history, and a read from a byte on.
      final history = await run(ClaudeChat.historyCommand(sid, agent: 'agent-abc123'));
      expect(history.split('\n').first, '${utf8.encode('${lines.join('\n')}\n').length}');
      expect(history, contains('"id":"t1"'));
      final from = utf8.encode('${lines.first}\n').length;
      final tail = await run(
        ClaudeChat.subAgentTailCommand(sid, 'agent-abc123', from: from),
      );
      expect(tail, isNot(contains('"id":"t1"')));
      expect(tail, contains('"id":"t2"'));

      // A name that is not a sub-agent's file reads nothing, and never the
      // session's own transcript in its place.
      for (final bad in [r'agent-$(touch pwned-name)', 'agent-', 'x', 'agent-a b']) {
        final out = await run(ClaudeChat.historyCommand(sid, agent: bad));
        expect(out, contains('No transcript for this sub-agent'));
        expect(out, isNot(contains('"type":"mode"')));
      }
      expect(File('${dir.path}/pwned-name').existsSync(), isFalse);
      // A session with none: nothing, and success.
      expect(await run(ClaudeChat.subAgentsCommand('e2e00000-0000-4000-8000-000000000000')), isEmpty);
    });
  });

  group('the folder a new chat starts in', () {
    test('only an absolute path with no control character is a folder', () {
      expect(ClaudeChat.folderProblem('/srv/app'), isNull);
      expect(ClaudeChat.folderProblem('  /srv/my app '), isNull);
      expect(ClaudeChat.folderProblem(''), isNotNull);
      expect(ClaudeChat.folderProblem('srv/app'), isNotNull);
      expect(ClaudeChat.folderProblem('/srv/a\nb'), contains('control'));
      expect(ClaudeChat.folderProblem('/srv/a\x1bb'), contains('control'));
    });

    test('the chosen folder is where --bg starts, quoted once, and a bad one '
        'changes nothing', () async {
      final commands = <String>[];
      final chat = ClaudeChat(
        cwd: '/home/me',
        open: (command) async {
          commands.add(command);
          return _says('');
        },
      );
      addTearDown(chat.dispose);
      expect(chat.startFolder, '/home/me');
      expect(chat.startIn('/srv/it\'s \$(touch pwned)/'), isNull);
      expect(chat.startFolder, "/srv/it's \$(touch pwned)");
      expect(chat.startIn('/srv/a\nb'), isNotNull);
      expect(chat.startFolder, "/srv/it's \$(touch pwned)");
      expect(chat.startIn('/'), isNull);
      expect(chat.startFolder, '/');

      chat.startIn('/srv/proj');
      await chat.send('hello');
      final started = commands.firstWhere((c) => c.contains(' --bg '));
      expect(started, contains('/srv/proj'));
      expect(started, isNot(contains('/home/me')));
    });

    test('a start refused as untrusted names the folder, and says which '
        'folder, where another start does not', () async {
      final chat = ClaudeChat(
        cwd: '/home/me',
        open: (command) async => _says(
          'Workspace not trusted. The home directory is trusted one session '
          'at a time.\n',
        ),
      );
      addTearDown(chat.dispose);
      await chat.send('hello');
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.refusedFolder, '/home/me');
      expect(said.why, contains('Not started in /home/me'));
      expect(said.why, contains('Claude Code itself'));

      final other = ClaudeChat(
        open: (command) async => _says('claude: command not found\n'),
      );
      addTearDown(other.dispose);
      await other.send('hello');
      final failed = other.entries.whereType<ChatSaid>().single;
      expect(failed.refusedFolder, isNull);
      expect(failed.why, startsWith('Not started: '));
    });
  });

  group('a picked session is continued in its own directory', () {
    // The script is quoted for two shells, so only the path itself is read.
    String cwdOf(String command) => command.contains('/srv/app')
        ? '/srv/app'
        : command.contains('/home/me')
        ? '/home/me'
        : '';

    test('a finished session resumes from the cwd claude agents reports, not '
        "the chat's", () async {
      final commands = <String>[];
      final chat = ClaudeChat(
        cwd: '/home/me',
        open: (command) async {
          if (command.contains('stream-json')) {
            commands.add(command);
            return _FakeClaude().channel;
          }
          return _noHistory();
        },
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_finished);
      expect(commands.single, contains('--resume'));
      expect(cwdOf(commands.single), '/srv/app');
      // A restart (a mode change, a reconnect) keeps to it too.
      await chat.restart(permission: ChatPermission.plan);
      expect(cwdOf(commands.last), '/srv/app');
    });

    test('a chat that picked nothing keeps the chat folder, and a new chat '
        'forgets the picked cwd', () async {
      final commands = <String>[];
      final chat = ClaudeChat(
        cwd: '/home/me',
        open: (command) async {
          if (command.contains('stream-json')) commands.add(command);
          return command.contains('stream-json')
              ? _FakeClaude().channel
              : _noHistory();
        },
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_finished);
      await chat.newChat();
      await chat.start();
      expect(cwdOf(commands.last), '/home/me');
      expect(commands.last, isNot(contains('--resume')));
    });
  });

  group('going back to the last message to revise it', () {
    const sid = '11111111-1111-4111-8111-111111111111';
    const before = '22222222-2222-4222-8222-222222222222';

    String transcript({String prompt = 'first idea'}) {
      final rows = [
        {
          'type': 'user',
          'uuid': 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          'parentUuid': null,
          'message': {'role': 'user', 'content': 'earlier'},
        },
        {
          'type': 'user',
          'uuid': '33333333-3333-4333-8333-333333333333',
          'parentUuid': before,
          'message': {'role': 'user', 'content': prompt},
        },
        {
          'type': 'user',
          'uuid': '44444444-4444-4444-8444-444444444444',
          'parentUuid': '33333333-3333-4333-8333-333333333333',
          'message': {
            'role': 'user',
            'content': [
              {'type': 'tool_result', 'content': 'x'},
            ],
          },
        },
      ].map(jsonEncode).join('\n');
      return '${utf8.encode(rows).length}\n$rows\n';
    }

    Future<
      ({ClaudeChat chat, List<String> commands, List<_FakeClaude> procs})
    >
    started({String host = ''}) async {
      final procs = <_FakeClaude>[];
      final commands = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains('.jsonl')) {
            return _says(host.isEmpty ? transcript() : host);
          }
          if (!command.contains('stream-json')) return _says('');
          final claude = _FakeClaude();
          procs.add(claude);
          return claude.channel;
        },
      );
      addTearDown(chat.dispose);
      await chat.start();
      procs.single.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': sid,
      });
      await _settle();
      return (chat: chat, commands: commands, procs: procs);
    }

    /// A chat over [sid] whose transcript read waits on [gate] while [hold].
    Future<
      ({
        ClaudeChat chat,
        List<String> commands,
        List<_FakeClaude> procs,
        Completer<void> gate,
        void Function(bool) hold,
        void Function(bool) failStart,
      })
    >
    gated() async {
      final procs = <_FakeClaude>[];
      final commands = <String>[];
      final gate = Completer<void>();
      var holding = false;
      var failing = false;
      final chat = ClaudeChat(
        open: (command) async {
          commands.add(command);
          if (command.contains('.jsonl')) {
            if (holding) await gate.future;
            return _says(transcript());
          }
          if (!command.contains('stream-json')) return _says('');
          if (failing) throw StateError('no connection');
          final claude = _FakeClaude();
          procs.add(claude);
          return claude.channel;
        },
      );
      addTearDown(chat.dispose);
      await chat.start();
      procs.single.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': sid,
      });
      await _settle();
      final sent = chat.send('first idea');
      await _settle();
      procs.single.event({'type': 'result', 'subtype': 'success'});
      await sent;
      await _settle();
      return (
        chat: chat,
        commands: commands,
        procs: procs,
        gate: gate,
        hold: (v) => holding = v,
        failStart: (v) => failing = v,
      );
    }

    test('while the transcript is being read nothing can be sent and a '
        'second ↑ does nothing, and the revision still goes through',
        () async {
      final t = await gated();
      t.hold(true);
      final revising = t.chat.reviseLast();
      await _settle();

      expect(t.chat.unsendable, contains('Going back'));
      final writes = t.procs.single.written.length;
      await t.chat.send('too soon');
      expect(t.procs.single.written, hasLength(writes), reason: 'not sent');
      expect(
        t.chat.entries.whereType<ChatNotice>().last.text,
        contains('Not sent: Going back'),
      );
      expect(await t.chat.reviseLast(), isNull, reason: 'a second ↑');

      t.gate.complete();
      expect(await revising, 'first idea');
      expect(t.chat.unsendable, isNull);
    });

    test('a chat that changed while the transcript was read is not gone '
        'back in, and says so', () async {
      final t = await gated();
      t.hold(true);
      final revising = t.chat.reviseLast();
      await _settle();
      // Claude goes away while the read waits.
      await t.procs.single.end();
      await _settle();
      t.gate.complete();

      expect(await revising, isNull);
      expect(
        t.chat.entries.whereType<ChatNotice>().map((n) => n.text),
        contains(contains('changed while the session was read')),
      );
      expect(t.commands.where((c) => c.contains('--fork-session')), isEmpty);
      expect(t.chat.unsendable, isNot(contains('Going back')));
    });

    test('a revision whose restart fails does not say it went back, and '
        'leaves no fork for the next start', () async {
      final t = await gated();
      t.failStart(true);

      expect(await t.chat.reviseLast(), isNull);
      expect(
        t.chat.entries.whereType<ChatNotice>().map((n) => n.text),
        isNot(contains(startsWith('Went back'))),
      );
      expect(
        t.chat.entries.whereType<ChatNotice>().map((n) => n.text),
        contains(contains('Could not go back')),
      );
      t.failStart(false);
      await t.chat.restart();
      final last = t.commands.lastWhere((c) => c.contains('stream-json'));
      expect(last, isNot(contains('resume-session-at')));
      expect(last, isNot(contains('--fork-session')));
    });

    test('the cut of a revision never leaks into the next session picked',
        () async {
      final t = await gated();
      expect(await t.chat.reviseLast(), 'first idea');
      // The fork has not reported itself (no init); another session is
      // picked, a finished one, continued by a start of its own.
      await t.chat.continueFrom(
        const ClaudeAgent(
          sessionId: '55555555-5555-4555-8555-555555555555',
          name: 'other',
          cwd: '/srv',
          kind: 'background',
          id: 'cafe0001',
        ),
      );
      final last = t.commands.lastWhere((c) => c.contains('stream-json'));
      expect(last, contains('55555555-5555-4555-8555-555555555555'));
      expect(last, isNot(contains('resume-session-at')));
      expect(last, isNot(contains('--fork-session')));
    });

    test('the point to cut at is the row before the prompt, and only for '
        'the prompt that was meant', () {
      expect(ClaudeChat.revisionPoint(transcript(), 'first idea'), before);
      // Not a prompt this chat said: nothing is cut.
      expect(ClaudeChat.revisionPoint(transcript(), 'something else'), isNull);
      // A tool result is not a prompt.
      expect(ClaudeChat.revisionPoint('0\n', 'x'), isNull);
      // A parent that is not a uuid never reaches the command line.
      expect(
        ClaudeChat.revisionPoint(
          '0\n${jsonEncode({
            'type': 'user',
            'parentUuid': r'$(touch pwned)',
            'message': {'role': 'user', 'content': 'x'},
          })}\n',
          'x',
        ),
        isNull,
      );
      expect(
        ClaudeChat.command(resume: sid, resumeAt: r'$(touch pwned)', fork: true),
        isNot(contains('resume-session-at')),
      );
    });

    test('a prompt whose content is text blocks is found, and a tool result '
        'is not a prompt', () {
      String t(Object content) {
        final row = jsonEncode({
          'type': 'user',
          'parentUuid': before,
          'message': {'role': 'user', 'content': content},
        });
        return '0\n$row\n';
      }

      expect(
        ClaudeChat.revisionPoint(
          t([
            {'type': 'text', 'text': 'first '},
            {'type': 'text', 'text': 'idea'},
          ]),
          'first idea',
        ),
        before,
      );
      expect(
        ClaudeChat.revisionPoint(
          t([
            {'type': 'tool_result', 'content': 'x'},
          ]),
          'x',
        ),
        isNull,
      );
    });

    test('the fork starts in the directory of the session it forks, not the '
        "chat's folder", () async {
      final commands = <String>[];
      final procs = <_FakeClaude>[];
      final chat = ClaudeChat(
        cwd: '/chat/folder',
        open: (command) async {
          commands.add(command);
          if (command.contains('.jsonl')) return _says(transcript());
          if (!command.contains('stream-json')) return _says('');
          final claude = _FakeClaude();
          procs.add(claude);
          return claude.channel;
        },
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(
        const ClaudeAgent(
          sessionId: sid,
          name: 'old',
          cwd: '/where/it/ran',
          kind: 'background',
        ),
      );
      procs.last.event({'type': 'system', 'subtype': 'init', 'session_id': sid});
      await _settle();
      await chat.send('first idea');
      procs.last.event({'type': 'result', 'subtype': 'success'});
      await _settle();
      expect(await chat.reviseLast(), 'first idea');
      final fork = commands.last;
      expect(fork, contains('--fork-session'));
      expect(fork, contains('/where/it/ran'));
      expect(fork, isNot(contains('/chat/folder')));
    });

    test('a revision restarts as a fork cut before the prompt, drops what '
        'followed, and hands back the text', () async {
      final t = await started();
      final sent = t.chat.send('first idea');
      await _settle();
      t.procs.single.event({
        'type': 'assistant',
        'message': {
          'id': 'm1',
          'stop_reason': 'end_turn',
          'content': [
            {'type': 'text', 'text': 'an answer'},
          ],
        },
      });
      t.procs.single.event({'type': 'result', 'subtype': 'success'});
      await sent;
      await _settle();
      expect(t.chat.entries.whereType<ChatSaid>(), hasLength(2));

      final text = await t.chat.reviseLast();
      expect(text, 'first idea');
      expect(t.procs.first.closed, isTrue);
      final fork = t.commands.last;
      expect(fork, contains('--resume '));
      expect(fork, contains(sid));
      expect(fork, contains('--resume-session-at $before'));
      expect(fork, contains('--fork-session'));
      // The user's message and Claude's answer are gone from the view; the
      // notice says what became of the old branch and the files.
      expect(t.chat.entries.whereType<ChatSaid>(), isEmpty);
      final notice = t.chat.entries.whereType<ChatNotice>().last.text;
      expect(notice, contains('earlier branch stays'));
      expect(notice, contains('not put back'));

      // Once the fork reports itself, a later restart resumes it whole.
      t.procs.last.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': '55555555-5555-4555-8555-555555555555',
      });
      await _settle();
      await t.chat.restart();
      expect(t.commands.last, contains('55555555-5555'));
      expect(t.commands.last, isNot(contains(sid)));
      expect(t.commands.last, isNot(contains('--resume-session-at')));
    });

    test('nothing is cut while Claude answers, or for a message with no '
        'transcript row', () async {
      final t = await started();
      unawaited(t.chat.send('first idea'));
      await _settle();
      final before = t.commands.length;
      expect(await t.chat.reviseLast(), isNull);
      expect(t.chat.entries.whereType<ChatNotice>().last.text,
          contains('Claude is answering'));
      expect(t.commands.length, before);

      final u = await started(host: '0\n');
      await u.chat.send('first idea');
      u.procs.single.event({'type': 'result', 'subtype': 'success'});
      await _settle();
      expect(await u.chat.reviseLast(), isNull);
      expect(u.chat.entries.whereType<ChatNotice>().last.text,
          contains('not in the session’s transcript'));
      expect(u.chat.entries.whereType<ChatSaid>(), hasLength(1));
      expect(u.procs, hasLength(1));
    });

    test('no session yet, or a host that will not hand over its transcript, '
        'says so and cuts nothing', () async {
      final early = ClaudeChat(open: (_) async => _FakeClaude().channel);
      addTearDown(early.dispose);
      await early.start();
      await early.send('hello');
      expect(await early.reviseLast(), isNull);
      expect(early.entries.whereType<ChatNotice>().last.text,
          contains('no conversation of this chat'));

      final procs = <_FakeClaude>[];
      final broken = ClaudeChat(
        open: (command) async {
          if (command.contains('.jsonl')) throw StateError('host went away');
          if (!command.contains('stream-json')) return _says('');
          final claude = _FakeClaude();
          procs.add(claude);
          return claude.channel;
        },
      );
      addTearDown(broken.dispose);
      await broken.start();
      procs.single.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': sid,
      });
      await _settle();
      await broken.send('hello');
      procs.single.event({'type': 'result', 'subtype': 'success'});
      await _settle();
      expect(await broken.reviseLast(), isNull);
      expect(broken.entries.whereType<ChatNotice>().last.text,
          contains('host went away'));
      expect(procs, hasLength(1));
      expect(broken.entries.whereType<ChatSaid>(), hasLength(1));
    });

    test('a cut without a fork still resumes at the row', () {
      final command = ClaudeChat.command(resume: sid, resumeAt: before);
      expect(command, contains('--resume-session-at $before'));
      expect(command, isNot(contains('--fork-session')));
    });

    test('a message with a picture is not revised from here', () async {
      final t = await started();
      await t.chat.send(
        'look [Image #1]',
        pictures: [
          ChatPicture(
            bytes: Uint8List.fromList(const [137, 80, 78, 71]),
            name: 'a.png',
            number: 1,
          ),
        ],
      );
      t.procs.single.event({'type': 'result', 'subtype': 'success'});
      await _settle();
      final commands = t.commands.length;
      expect(await t.chat.reviseLast(), isNull);
      expect(t.chat.entries.whereType<ChatNotice>().last.text,
          contains('pictures cannot be revised'));
      expect(t.chat.entries.whereType<ChatSaid>(), hasLength(1));
      expect(t.commands.length, commands);
    });

    test('with no message of the user\'s there is nothing to go back to',
        () async {
      final t = await started();
      expect(await t.chat.reviseLast(), isNull);
      expect(t.chat.entries, isEmpty);
    });
  });

  group('the outbox', () {
    late Directory dir;
    late String root;
    final key = OutboxStore.keyOf('h1', _live.sessionId);

    setUp(() {
      dir = Directory.systemTemp.createTempSync('chat-outbox');
      root = '${dir.path}/chat_outbox';
    });
    tearDown(() => dir.deleteSync(recursive: true));

    OutboxStore store() => OutboxStore(() async => Directory(root));
    Future<OutboxBox> onDisk([String? k]) => store().load(k ?? key);

    /// [onDisk] once it holds what [ok] wants, looked at every 20 ms for up
    /// to 10 s: a save goes to the disk in the background, after the chat has
    /// moved on.
    Future<OutboxBox> onDiskOnce(bool Function(OutboxBox box) ok) async {
      final end = DateTime.now().add(const Duration(seconds: 10));
      var box = await onDisk();
      while (!ok(box) && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        box = await onDisk();
      }
      return box;
    }

    ClaudeChat make(
      _LiveHost host, {
      Duration? Function(int)? backoff,
      OutboxStore? outbox,
      Duration? deliveryTimeout,
      bool Function()? connected,
    }) {
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        hostKey: 'h1',
        outbox: outbox ?? store(),
        backoff: backoff ?? (_) => null,
        deliveryTimeout: deliveryTimeout ?? const Duration(seconds: 30),
        connected: connected,
      )..holdEvery = const Duration(milliseconds: 40);
      addTearDown(chat.dispose);
      return chat;
    }

    Future<void> wait([int ms = 400]) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    /// Until [ok], looked at every 20 ms for up to [ms]: a slow machine
    /// makes these tests longer, never wrong.
    Future<void> until(bool Function() ok, {int ms = 10000}) async {
      final end = DateTime.now().add(Duration(milliseconds: ms));
      while (!ok() && DateTime.now().isBefore(end)) {
        await wait(20);
      }
    }

    /// The transcript the history command answers: its size, then the lines.
    String transcript(List<(String, String)> turns) {
      final at = DateTime.now().toUtc().add(const Duration(minutes: 1));
      final body = [
        for (final (i, turn) in turns.indexed)
          jsonEncode({
            'type': 'user',
            'uuid': turn.$1,
            'timestamp': at.add(Duration(seconds: i)).toIso8601String(),
            'message': {'role': 'user', 'content': turn.$2},
          }),
      ].join('\n');
      return '${body.length}\n$body\n';
    }

    Map<String, Object?> userLine(String uuid, String text) => {
      'type': 'user',
      'uuid': uuid,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'message': {'role': 'user', 'content': text},
    };

    test('a message is on disk before anything is typed, and is deleted only '
        'once the session records it, its proof remembered', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);

      host.paneTyping.clear();
      chat.send('hello there');
      await wait();

      expect(host.paneTyping.single.stdin, ['hello there']);
      var box = await onDisk();
      expect(box.entries.single.text, 'hello there');
      expect(box.entries.single.failed, isFalse);
      // Typed is not delivered.
      expect(chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.sending);
      host.adds(userLine('u-1', 'hello there'));
      await wait();
      box = await onDisk();
      expect(box.entries, isEmpty);
      expect(box.consumed, ['u-1']);
      expect(chat.entries.whereType<ChatSaid>().single.delivery, isNull);
    });

    test('with a disk that cannot be written the message is not sent and '
        'says so, instead of looking sent', () async {
      File('${dir.path}/blocked').writeAsStringSync('x');
      final blocked = OutboxStore(
        () async => Directory('${dir.path}/blocked/chat_outbox'),
      );
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, outbox: blocked);
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      await chat.send('never queued');
      await wait();

      expect(host.paneTyping, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('on this device'));
    });

    test('Retry looks in the transcript first: a message it already holds is '
        'delivered, not typed again', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('did it land?');
      await wait();
      await until(() => chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.failed);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(host.paneTyping, hasLength(1));
      expect((await onDisk()).entries.single.failed, isTrue);

      // The session had it after all.
      host.history = transcript([('t1', 'did it land?')]);
      expect(chat.retry(said), isNull);
      await wait();

      expect(host.paneTyping, hasLength(1), reason: 'nothing typed twice');
      final now = chat.entries.whereType<ChatSaid>().single;
      expect(now.delivery, isNull);
      final box = await onDisk();
      expect(box.entries, isEmpty);
      expect(box.consumed, ['t1']);
    });

    test('Retry types it when the transcript does not hold it', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('not there');
      await wait();
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';

      expect(chat.retry(chat.entries.whereType<ChatSaid>().single), isNull);
      await wait();

      expect(host.paneTyping, hasLength(2));
      expect(chat.entries.whereType<ChatSaid>(), hasLength(1));
    });

    test('two identical messages are two messages: one turn proves one, and '
        'a retry after both are recorded sends nothing', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('ok');
      await wait();
      chat.send('ok');
      await wait();
      expect((await onDisk()).entries, hasLength(2));
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';
      host.paneTyping.clear();

      // One "ok" in the transcript: one retry is proven delivered, the other
      // is typed.
      host.history = transcript([('t1', 'ok')]);
      for (final said in chat.entries.whereType<ChatSaid>().toList()) {
        chat.retry(said);
        await wait();
      }
      expect(host.paneTyping, hasLength(1));

      // Both recorded: nothing more goes, however often Retry is pressed.
      host.history = transcript([('t1', 'ok'), ('t2', 'ok')]);
      for (final said in chat.entries.whereType<ChatSaid>().toList()) {
        if (said.delivery == Delivery.failed) chat.retry(said);
        await wait();
      }
      expect(host.paneTyping, hasLength(1));
    });

    test('both recorded at once: two identical messages give two deliveries '
        'and nothing is typed', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('ok');
      await wait();
      chat.send('ok');
      await wait();
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';
      host.paneTyping.clear();
      host.history = transcript([('t1', 'ok'), ('t2', 'ok')]);

      for (final said in chat.entries.whereType<ChatSaid>().toList()) {
        chat.retry(said);
        await wait();
      }

      expect(host.paneTyping, isEmpty);
      expect(
        chat.entries.whereType<ChatSaid>().map((said) => said.delivery),
        [null, null],
      );
      final box = await onDisk();
      expect(box.entries, isEmpty);
      expect(box.consumed, unorderedEquals(['t1', 't2']));
    });

    test('a transcript that cannot be read is no reason to send again: it '
        'stays failed and says so', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('maybe');
      await wait();
      host.history = 'Permission denied\n';
      host.paneTyping.clear();

      chat.retry(chat.entries.whereType<ChatSaid>().single);
      await wait();

      expect(host.paneTyping, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('whether this already arrived'));
      expect((await onDisk()).entries.single.failed, isTrue);
    });

    test('after a restart a message left waiting is sent by itself once the '
        'session is followed, looking in its transcript first', () async {
      await store().save(
        key,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'e1',
              text: 'left waiting',
              createdAt: DateTime.now().toUtc(),
            ),
          ],
        ),
      );
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      await wait();

      // The transcript was read for it, then it was typed, once.
      expect(host.commands.where((c) => c.contains('.jsonl')), isNotEmpty);
      expect(host.paneTyping.single.stdin, ['left waiting']);
      expect(chat.entries.whereType<ChatSaid>().single.text, 'left waiting');

      host.adds(userLine('u-9', 'left waiting'));
      await wait();
      await onDiskOnce((box) => box.entries.isEmpty);
      expect((await onDisk()).entries, isEmpty);
    });

    test('after a restart a message its session already recorded is not '
        'sent: it is shown delivered and forgotten', () async {
      await store().save(
        key,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'e1',
              text: 'already there',
              createdAt: DateTime.now().toUtc(),
            ),
          ],
        ),
      );
      final host = _LiveHost(
        transcript([('t1', 'already there')]),
        interactive: true,
      );
      final chat = make(host);
      await chat.continueFrom(_interactive);
      await wait();

      expect(host.paneTyping, isEmpty);
      final box = await onDisk();
      expect(box.entries, isEmpty);
      expect(box.consumed, ['t1']);
    });

    test('a message that had failed stays failed after a restart, shown with '
        'its reason and sent only by Retry', () async {
      await store().save(
        key,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'e1',
              text: 'went wrong',
              createdAt: DateTime.now().toUtc(),
              failed: true,
              why: 'Not typed: something is typed there.',
            ),
          ],
        ),
      );
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      await wait();

      expect(host.paneTyping, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('something is typed there'));

      expect(chat.retry(said), isNull);
      await wait();
      expect(host.paneTyping.single.stdin, ['went wrong']);
    });

    test('what was written for another session is neither shown nor sent '
        'in this one', () async {
      await store().save(
        OutboxStore.keyOf('h1', 'a-different-session'),
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'e1',
              text: 'for someone else',
              createdAt: DateTime.now().toUtc(),
            ),
          ],
        ),
      );
      await store().save(
        OutboxStore.keyOf('h2', _live.sessionId),
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'e2',
              text: 'for another host',
              createdAt: DateTime.now().toUtc(),
            ),
          ],
        ),
      );
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      await wait();

      expect(chat.entries.whereType<ChatSaid>(), isEmpty);
      expect(host.paneTyping, isEmpty);
    });

    test('mid-turn, a message for a tmux pane is queued and typed when the '
        'turn is over; at a prompt nothing is typed until it is answered',
        () async {
      final host = _LiveHost('0\n', interactive: true, status: 'busy');
      final chat = make(host);
      await chat.continueFrom(_interactive);

      chat.send('after the turn');
      await wait();
      expect(host.paneTyping, isEmpty);
      expect(chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.queued);
      expect((await onDisk()).entries.single.failed, isFalse);

      // A question is up at the terminal: idle for the list, but asking.
      host.status = 'waiting';
      host.waitingFor = 'permission prompt';
      await wait();
      expect(host.paneTyping, isEmpty);

      host.status = 'idle';
      host.waitingFor = null;
      await wait(300);
      expect(host.paneTyping.single.stdin, ['after the turn']);
    });

    test('a transient failure is tried again by itself with the backoff, and '
        'when the steps run out it stays failed with the reason', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no busy\n';
      final chat = make(
        host,
        backoff: (n) => n < 2 ? const Duration(milliseconds: 30) : null,
      );
      await chat.continueFrom(_interactive);
      chat.send('persistent');
      await until(
        () =>
            host.paneTyping.length >= 3 &&
            chat.entries.whereType<ChatSaid>().single.delivery ==
                Delivery.failed,
      );
      await wait(100);

      // First go and two automatic ones.
      expect(host.paneTyping, hasLength(3));
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('started a turn'));
      // attempts reads 2 from the moment the last automatic try is scheduled,
      // while the entry is still marked as going again; the file holds the
      // final state only once the failure of that try is saved too, which
      // goes to the disk in the background.
      final entry = (await onDiskOnce((box) {
        final e = box.entries.singleOrNull;
        return e != null && e.attempts == 2 && e.failed;
      })).entries.single;
      expect(entry.failed, isTrue);
      expect(entry.attempts, 2);
    });

    test('a transient failure that clears is delivered by the retry', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no busy\n';
      final chat = make(host, backoff: (_) => const Duration(milliseconds: 400));
      await chat.continueFrom(_interactive);
      chat.send('second time lucky');
      await until(() => host.paneTyping.length == 1);
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';
      await until(() => host.paneTyping.length == 2);

      expect(host.paneTyping, hasLength(2));
      expect(chat.entries.whereType<ChatSaid>(), hasLength(1));
      host.adds(userLine('u-2', 'second time lucky'));
      await wait();
      await onDiskOnce((box) => box.entries.isEmpty);
      expect((await onDisk()).entries, isEmpty);
    });

    test('a question still on the pane\'s screen when the keys were about to '
        'go keeps the message waiting, and it is typed once the screen is '
        'clear: a dialog refusal is tried again, not given up on', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no dialog\n';
      final chat = make(host, backoff: (_) => const Duration(milliseconds: 400));
      await chat.continueFrom(_interactive);
      chat.send('after the question');
      await until(
        () =>
            host.paneTyping.length == 1 &&
            chat.entries.whereType<ChatSaid>().single.delivery ==
                Delivery.queued,
      );
      expect(host.paneTyping, hasLength(1));
      expect(chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.queued);

      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';
      await until(() => host.paneTyping.length == 2);

      expect(host.paneTyping, hasLength(2));
      host.adds(userLine('u-q', 'after the question'));
      await wait();
      await onDiskOnce((box) => box.entries.isEmpty);
      expect((await onDisk()).entries, isEmpty);
    });

    test('a host that cannot list its sessions when the message goes leaves '
        'it failed with the reason, tried again by itself, and typed once '
        'the host answers', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, backoff: (_) => const Duration(milliseconds: 400));
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();
      host.agentsFail = true;

      chat.send('while the host is down');
      await until(
        () =>
            chat.entries.whereType<ChatSaid>().isNotEmpty &&
            chat.entries.whereType<ChatSaid>().single.delivery ==
                Delivery.queued,
      );
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.why, contains('Could not check on it first'));
      expect(said.delivery, Delivery.queued, reason: 'waiting to try again');
      expect(host.paneTyping, isEmpty);

      host.agentsFail = false;
      await until(() => host.paneTyping.length == 1);
      expect(host.paneTyping.single.stdin, ['while the host is down']);
    });

    test('a pane that will not open is a visible failure, tried again by '
        'itself, and typed once it opens', () async {
      final host = _LiveHost('0\n', interactive: true)..paneOpenFails = true;
      final chat = make(host, backoff: (_) => const Duration(milliseconds: 400));
      await chat.continueFrom(_interactive);

      chat.send('into a pane that is down');
      await until(
        () =>
            chat.entries.whereType<ChatSaid>().isNotEmpty &&
            (chat.entries.whereType<ChatSaid>().single.why?.contains(
                  'would not open',
                ) ??
                false),
      );
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.why, contains('would not open'));
      expect((await onDisk()).entries.single.text,
          'into a pane that is down');

      host.paneOpenFails = false;
      await until(() => host.paneTyping.isNotEmpty);
      expect(host.paneTyping.single.stdin, ['into a pane that is down']);
    });

    test('typed into the pane but never recorded: said after the timeout, '
        'kept as failed, and tried again with a look at the transcript',
        () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(
        host,
        deliveryTimeout: const Duration(milliseconds: 100),
      );
      await chat.continueFrom(_interactive);

      chat.send('typed, never recorded');
      await wait(400);

      expect(host.paneTyping, hasLength(1));
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('did not record it within'));
      expect((await onDisk()).entries.single.failed, isTrue);

      // It had in fact arrived, late: Retry only marks it delivered.
      host.history = transcript([('late-1', 'typed, never recorded')]);
      expect(chat.retry(said), isNull);
      await wait();
      expect(host.paneTyping, hasLength(1), reason: 'not typed twice');
      expect((await onDisk()).entries, isEmpty);
    });

    /// A chat's own Claude, answered once, over a store that can be held up,
    /// whose transcript read can be held up too.
    Future<
      ({
        ClaudeChat chat,
        _FlakyStore flaky,
        _FakeClaude claude,
        void Function(bool) hold,
        Completer<void> readGate,
      })
    >
    ownOverFlaky() async {
      const sid = '11111111-1111-4111-8111-111111111111';
      final row = jsonEncode({
        'type': 'user',
        'uuid': '33333333-3333-4333-8333-333333333333',
        'parentUuid': '22222222-2222-4222-8222-222222222222',
        'message': {'role': 'user', 'content': 'first idea'},
      });
      final claude = _FakeClaude();
      final readGate = Completer<void>();
      var holding = false;
      final flaky = _FlakyStore(OutboxStore.memory());
      final chat = ClaudeChat(
        open: (command) async {
          if (command.contains('.jsonl')) {
            if (holding) await readGate.future;
            return _says('${utf8.encode(row).length}\n$row\n');
          }
          if (!command.contains('stream-json')) return _says('');
          return claude.channel;
        },
        hostKey: 'h1',
        outbox: flaky,
        backoff: (_) => null,
      );
      addTearDown(chat.dispose);
      await chat.start();
      claude.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': sid,
      });
      await _settle();
      await chat.send('first idea');
      claude.event(_said('answer'));
      claude.event({'type': 'result', 'subtype': 'success'});
      await _settle();
      return (
        chat: chat,
        flaky: flaky,
        claude: claude,
        hold: (v) => holding = v,
        readGate: readGate,
      );
    }

    test('a message being saved while the chat starts going back to an '
        'earlier one is shown not sent, and kept as failed', () async {
      final t = await ownOverFlaky();
      t.flaky.saveGate = Completer<void>();
      final sent = t.chat.send('late one');
      await _settle();
      t.hold(true);
      final revising = t.chat.reviseLast();
      await _settle();
      t.flaky.saveGate!.complete();
      await sent;
      await wait(50);

      final late = t.chat.entries
          .whereType<ChatSaid>()
          .lastWhere((s) => s.text == 'late one');
      expect(late.delivery, Delivery.failed);
      expect(late.why, contains('Going back'));
      final box = await t.flaky.inner.load(
        OutboxStore.keyOf('h1', '11111111-1111-4111-8111-111111111111'),
      );
      expect(box.entries.single.text, 'late one');
      expect(box.entries.single.failed, isTrue);
      t.readGate.complete();
      await revising;
    });

    test('a Retry waiting behind another send, when the chat can no longer '
        'send, fails visibly instead of staying queued', () async {
      final t = await ownOverFlaky();
      final picture = File('${dir.path}/shot.png')..writeAsBytesSync([1, 2]);
      await Process.run('chmod', ['000', picture.path]);
      addTearDown(() => Process.run('chmod', ['644', picture.path]));
      // A message whose picture cannot be read fails, kept in the outbox.
      await t.chat.send(
        'with [Image #1]',
        pictures: [ChatPicture(path: picture.path, name: 'shot.png', number: 1)],
      );
      final failed = t.chat.entries
          .whereType<ChatSaid>()
          .lastWhere((s) => s.text == 'with [Image #1]');
      expect(failed.delivery, Delivery.failed);

      t.flaky.saveGate = Completer<void>();
      final slow = t.chat.send('slow one');
      await _settle();
      expect(t.chat.retry(failed), isNull, reason: 'queued behind the slow one');
      expect(failed.delivery, Delivery.queued);
      // Claude goes away while both wait.
      await t.claude.end();
      await _settle();
      t.flaky.saveGate!.complete();
      await slow;
      await wait(100);

      expect(failed.delivery, Delivery.failed);
      expect(failed.why, contains('Claude is not running'));
      final box = await t.flaky.inner.load(
        OutboxStore.keyOf('h1', '11111111-1111-4111-8111-111111111111'),
      );
      expect(
        box.entries.firstWhere((e) => e.text == 'with [Image #1]').failed,
        isTrue,
      );
    });

    test('a refusal that is the session\'s own (something typed at its '
        'terminal) is never retried by itself', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host, backoff: (_) => const Duration(milliseconds: 20));
      await chat.continueFrom(_interactive);
      chat.send('manual only');
      // Until it has failed, however long the outbox's save on disk takes;
      // then ten of its retry steps, in which a retry would have typed it.
      ChatSaid? said() => chat.entries.whereType<ChatSaid>().firstOrNull;
      await until(() => said()?.delivery == Delivery.failed);
      await wait(200);
      expect(host.paneTyping, hasLength(1));
      expect(chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.failed);
    });

    test('a message is never typed into a session the chat has moved off: '
        'it is kept as failed for the one it was written for', () async {
      final gate = Completer<void>();
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      host.agentsGate = gate.future;
      host.paneTyping.clear();

      chat.send('for the first');
      await wait(60);
      await chat.newChat();
      gate.complete();
      await wait();

      expect(host.paneTyping, isEmpty);
      final box = await onDisk();
      expect(box.entries.single.text, 'for the first');
      expect(box.entries.single.failed, isTrue);
    });

    test('its words never reach the app log, only fixed event names',
        () async {
      final mark = appLog.length;
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('zebra-passphrase-4471');
      await wait();
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';
      chat.retry(chat.entries.whereType<ChatSaid>().single);
      await wait();
      host.adds(userLine('u-5', 'zebra-passphrase-4471'));
      await wait();

      final written = appLog.current.split('\n').skip(mark).join('\n');
      expect(written, contains('outbox: queued'));
      expect(written, contains('outbox: failed'));
      expect(written, contains('outbox: delivered'));
      expect(written, isNot(contains('zebra')));
      expect(written, isNot(contains('4471')));
    });

    test('Remove takes a failed message out of the outbox too, so it does '
        'not come back', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('drop me');
      await wait();
      chat.remove(chat.entries.whereType<ChatSaid>().single);
      await wait();
      await onDiskOnce((box) => box.entries.isEmpty);
      expect((await onDisk()).entries, isEmpty);
    });

    test('a picture is copied into the outbox, so a retry still has it, and '
        'the copy goes with the chat after delivery', () async {
      final source = File('${dir.path}/shot.png')..writeAsBytesSync([1, 2, 3]);
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send(
        'see [Image #1]',
        pictures: [
          ChatPicture(path: source.path, name: 'shot.png', number: 1),
        ],
        upload: (picture) async => '/tmp/${picture.name}',
      );
      await wait();
      final entry = (await onDisk()).entries.single;
      final copy = File(entry.pictures.single.path);
      expect(copy.existsSync(), isTrue);
      expect(copy.path, isNot(source.path));
      // The cache the picture came from is gone; the retry still has it.
      source.deleteSync();
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.pictures.single.path, copy.path);
      expect(chat.retry(said), isNull);
    });

    test('a chat\'s own Claude: kept until it answers; one that goes away '
        'first leaves the message failed with Retry', () async {
      final claude = _FakeClaude();
      final chat = ClaudeChat(
        open: _routed(claude),
        hostKey: 'h1',
        outbox: store(),
        backoff: (n) => n < 2 ? const Duration(milliseconds: 20) : null,
      );
      addTearDown(chat.dispose);
      await chat.start();
      claude.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': _live.sessionId,
      });
      await _settle();

      await chat.send('own message');
      await _settle();
      expect(claude.sent, hasLength(1));
      expect(chat.entries.whereType<ChatSaid>().single.delivery,
          Delivery.sending);
      // Written down in the background, after the chat has moved on.
      expect(
        (await onDiskOnce((box) => box.entries.length == 1)).entries.single.text,
        'own message',
      );

      claude.event(_said('got it'));
      await until(
        () =>
            chat.entries
                .whereType<ChatSaid>()
                .firstWhere((s) => s.mine)
                .delivery ==
            null,
      );
      expect(
        chat.entries.whereType<ChatSaid>().firstWhere((s) => s.mine).delivery,
        isNull,
      );
      expect((await onDiskOnce((box) => box.entries.isEmpty)).entries, isEmpty);

      // The next one: the process goes before it answers.
      claude.event({'type': 'result', 'subtype': 'success'});
      await wait();
      await chat.send('lost one');
      await _settle();
      await claude.end();
      // Tried again twice by itself while Claude stayed gone, then left
      // failed with the last reason. attempts reads 2 from the moment the
      // last automatic try is scheduled, while the entry is still going
      // again; the file holds the final state only once the failure of that
      // try is saved too, in the background, so the file is what is waited
      // for.
      final box = await onDiskOnce((box) {
        final e = box.entries.singleOrNull;
        return e != null && e.attempts == 2 && e.failed;
      });
      final entry = box.entries.single;
      expect(entry.failed, isTrue);
      expect(entry.attempts, 2);
      final lost = chat.entries.whereType<ChatSaid>().lastWhere((s) => s.mine);
      expect(lost.delivery, Delivery.failed);
      expect(lost.why, contains('Claude is not running'));
    });

    test('messages sent back to back are written down and sent in the order '
        'they were sent', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      chat.send('first');
      chat.send('second');
      chat.send('third');
      // One message goes at a time: the next once the session has recorded
      // the one before.
      for (final (i, words) in ['first', 'second', 'third'].indexed) {
        await wait();
        expect(host.paneTyping, hasLength(i + 1));
        host.adds(userLine('o$i', words));
      }
      await wait();

      expect([for (final t in host.paneTyping) t.stdin.join()], [
        'first',
        'second',
        'third',
      ]);
      // All three were recorded, so nothing is left, and each proof kept.
      final box = await onDisk();
      expect(box.entries, isEmpty);
      expect(box.consumed, ['o0', 'o1', 'o2']);
    });

    test('a disk that fails while saving the message leaves nothing kept and '
        'says so', () async {
      final failing = _FlakyStore(store())..failSave = true;
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, outbox: failing);
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      await chat.send('not saved');
      await wait();

      expect(host.paneTyping, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('could not be saved'));
      failing.failSave = false;
      expect((await onDisk()).entries, isEmpty);
    });

    test('a failure to update what is kept is logged, never silent, and does '
        'not stop the message being shown as failed', () async {
      final mark = appLog.length;
      final flaky = _FlakyStore(store());
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host, outbox: flaky);
      await chat.continueFrom(_interactive);
      flaky.failSave = false;
      chat.send('will fail');
      await wait();
      flaky.failSave = true;
      host.typedAnswer = 'sshbox:no dialog\n';
      chat.retry(chat.entries.whereType<ChatSaid>().single);
      await wait();

      expect(
        chat.entries.whereType<ChatSaid>().single.delivery,
        Delivery.failed,
      );
      expect(
        appLog.current.split('\n').skip(mark).join('\n'),
        contains('outbox: save failed'),
      );
    });

    test('a picture that has no file, and one whose file cannot be copied, '
        'are told apart: bytes are kept as they are, a missing file is a '
        'visible failure', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      await chat.send(
        'bytes [Image #1]',
        pictures: [
          ChatPicture(
            bytes: Uint8List.fromList(const [1, 2]),
            name: 'a.png',
            number: 1,
          ),
        ],
        upload: (p) async => '/tmp/a.png',
      );
      await wait();
      expect(host.paneTyping, isNotEmpty);

      host.paneTyping.clear();
      await chat.send(
        'gone [Image #1]',
        pictures: [
          ChatPicture(path: '${dir.path}/absent.png', name: 'b.png', number: 1),
        ],
        upload: (p) async => '/tmp/b.png',
      );
      await wait();
      expect(host.paneTyping, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().last;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('picture could not be saved'));
    });

    test('what was left with a picture comes back with it', () async {
      final shot = File('${dir.path}/shot.png')..writeAsBytesSync([1, 2, 3]);
      await store().save(
        key,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'p1',
              text: 'with [Image #1]',
              createdAt: DateTime.now().toUtc(),
              failed: true,
              why: 'Not delivered.',
              pictures: [
                OutboxPicture(name: 'shot.png', path: shot.path, number: 1),
              ],
            ),
          ],
        ),
      );
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      await wait();

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.pictures.single.path, shot.path);
      expect(said.pictures.single.number, 1);
    });

    test('what was left waiting is shown not sent when this chat cannot send '
        'yet, with the reason', () async {
      await store().save(
        OutboxStore.keyOf('h1', OutboxStore.newChat),
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'w1',
              text: 'cannot go yet',
              createdAt: DateTime.now().toUtc(),
            ),
          ],
        ),
      );
      final chat = ClaudeChat(
        open: (_) async => throw StateError('no connection'),
        hostKey: 'h1',
        outbox: store(),
        backoff: (_) => null,
      );
      addTearDown(chat.dispose);
      await chat.start();
      await chat.restoreOutbox();
      await wait();
      await until(() => chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.failed);

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, startsWith('Not sent:'));
    });

    test('a turn the transcript wrote with no uuid is remembered by its '
        'timestamp', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('no uuid');
      await wait();
      host.adds({
        'type': 'user',
        'timestamp': '2026-10-10T10:00:00.000Z',
        'message': {'role': 'user', 'content': 'no uuid'},
      });
      await wait();
      expect((await onDisk()).consumed, ['2026-10-10T10:00:00.000Z']);
    });

    test('a new chat\'s first message: kept as failed when the host starts '
        'nothing, and gone from the outbox once a session exists, even if '
        'listing it then fails', () async {
      final newKey = OutboxStore.keyOf('h1', OutboxStore.newChat);
      var answer = 'claude: something went wrong\n';
      final chat = ClaudeChat(
        open: (command) async {
          if (command.contains(' --bg ')) {
            return (
              output: Stream.value(Uint8List.fromList(utf8.encode(answer))),
              write: (Uint8List _) {},
              close: () {},
            );
          }
          return _noHistory();
        },
        hostKey: 'h1',
        outbox: store(),
        backoff: (_) => null,
      );
      addTearDown(chat.dispose);

      await chat.send('start something');
      var said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      await wait();
      var box = await onDisk(newKey);
      expect(box.entries.single.text, 'start something');
      expect(box.entries.single.failed, isTrue);

      // Retry: the host starts a session this time, which then cannot be
      // listed. The message went; the failure is about the listing.
      answer = 'backgrounded · e2e0c0de · x\n';
      expect(chat.retry(said), isNull);
      await wait(400);
      box = await onDisk(newKey);
      expect(box.entries, isEmpty);
    });

    /// A chat's own Claude on session [_live], every start a new process in
    /// `claudes`, the transcript read answering [history].
    Future<({ClaudeChat chat, List<_FakeClaude> claudes, List<String> opened})>
    own({
      String Function()? history,
      bool Function()? connected,
      Duration? Function(int)? backoff,
      OutboxStore? outbox,
    }) async {
      final settle = ClaudeChat.settleDelay;
      ClaudeChat.settleDelay = Duration.zero;
      addTearDown(() => ClaudeChat.settleDelay = settle);
      final claudes = <_FakeClaude>[];
      final opened = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          opened.add(command);
          if (command.contains('.jsonl')) {
            return _says(history?.call() ?? '0\n');
          }
          if (!command.contains('stream-json')) return _says('');
          final claude = _FakeClaude();
          claudes.add(claude);
          return claude.channel;
        },
        hostKey: 'h1',
        outbox: outbox ?? store(),
        backoff: backoff ?? (_) => null,
        connected: connected,
      );
      addTearDown(chat.dispose);
      await chat.start();
      claudes.last.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': _live.sessionId,
      });
      await _settle();
      return (chat: chat, claudes: claudes, opened: opened);
    }

    /// What [claude] was sent as the user's words.
    List<String> userTexts(_FakeClaude claude) => [
      for (final sent in claude.sent)
        if (sent['type'] == 'user')
          for (final part in (sent['message'] as Map)['content'] as List)
            if (part is Map && part['type'] == 'text') part['text'] as String,
    ];

    test('a message waiting for the connection after its Claude went away is '
        'sent to the Claude started again for the same session, once the '
        'transcript shows it did not arrive', () async {
      var down = false;
      final t = await own(
        connected: () => !down,
        backoff: (_) => const Duration(milliseconds: 20),
      );
      await t.chat.send('keep me');
      await _settle();
      expect(userTexts(t.claudes.single), ['keep me']);

      down = true;
      await t.claudes.single.end();
      await wait(100);
      await until(() => t.chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.queued);
      final said = t.chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.queued);
      expect(said.why, contains('Waiting for the connection'));

      down = false;
      await t.chat.resume();
      await until(() => t.claudes.length == 2 && t.claudes.last.sent.isNotEmpty);

      expect(t.claudes, hasLength(2));
      expect(userTexts(t.claudes.last), ['keep me']);
      final now = t.chat.entries.whereType<ChatSaid>().single;
      expect(now.text, 'keep me');
      expect(now.delivery, Delivery.sending);
      expect(
        (await onDiskOnce(
          (box) => box.entries.singleOrNull?.failed == false,
        )).entries.single.failed,
        isFalse,
      );
    });

    test('a message waiting for its next try when Claude is restarted from '
        'the menu goes to the new process at once', () async {
      final t = await own(backoff: (_) => const Duration(seconds: 30));
      await t.chat.send('again please');
      await _settle();
      await t.claudes.single.end();
      await wait(100);
      await until(() => t.chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.queued);
      final said = t.chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.queued);
      expect(said.why, contains('Trying again in 30 s'));

      await t.chat.restart();
      await until(() => t.claudes.length == 2 && t.claudes.last.sent.isNotEmpty);

      expect(userTexts(t.claudes.last), ['again please']);
      final now = t.chat.entries.whereType<ChatSaid>().single;
      expect(now.text, 'again please');
      expect(now.delivery, Delivery.sending);
    });

    test('a message sent while another is still being sent, for a session '
        'the chat then leaves, is kept for that session and never typed into '
        'the one picked meanwhile', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, outbox: flaky);
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      final behind = chat.send('yes, delete them');
      await _settle();

      final other = ClaudeAgent(
        sessionId: '99999999-9999-4999-8999-999999999999',
        name: 'other',
        cwd: '/srv',
        kind: 'interactive',
        status: 'idle',
        pid: 4242,
      );
      await chat.continueFrom(other);
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await behind;
      await wait();

      expect(
        [for (final typed in host.paneTyping) typed.stdin.join()],
        isNot(contains('yes, delete them')),
      );
      final otherKey = OutboxStore.keyOf('h1', other.sessionId);
      expect((await flaky.inner.load(otherKey)).entries, isEmpty);
      final kept = (await flaky.inner.load(key)).entries
          .where((e) => e.text == 'yes, delete them')
          .single;
      expect(kept.failed, isTrue);
      expect(kept.transient, isFalse);
      expect(
        chat.entries.whereType<ChatNotice>().last.text,
        contains('moved to another session'),
      );
    });

    test('a message sent while another is still being sent, in a chat then '
        'closed, is kept on the device for its session', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true);
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        hostKey: 'h1',
        outbox: flaky,
        backoff: (_) => null,
      );
      await chat.continueFrom(_interactive);
      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      final behind = chat.send('written before closing');
      await _settle();
      chat.dispose();
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await behind;
      await wait(100);

      final kept = (await flaky.inner.load(key)).entries
          .where((e) => e.text == 'written before closing')
          .single;
      expect(kept.failed, isTrue);
      expect(kept.why, contains('closed'));
    });

    test('a Retry waiting behind a slow send, for a session the chat then '
        'leaves, stays failed and kept for that session', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host, outbox: flaky);
      await chat.continueFrom(_interactive);
      chat.send('try me later');
      await wait(400);
      await until(() => chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.failed);
      final failed = chat.entries.whereType<ChatSaid>().single;
      expect(failed.delivery, Delivery.failed);
      host.paneTyping.clear();
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';

      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      expect(chat.retry(failed), isNull);
      await _settle();
      final other = ClaudeAgent(
        sessionId: '99999999-9999-4999-8999-999999999999',
        name: 'other',
        cwd: '/srv',
        kind: 'interactive',
        status: 'idle',
        pid: 4242,
      );
      await chat.continueFrom(other);
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await wait();

      expect(
        [for (final typed in host.paneTyping) typed.stdin.join()],
        isNot(contains('try me later')),
      );
      final kept = (await flaky.inner.load(key)).entries
          .where((e) => e.text == 'try me later')
          .single;
      expect(kept.failed, isTrue);
      expect(kept.why, contains('moved to another session'));
    });

    test('a Retry waiting behind a slow send, in a chat then closed, is kept '
        'failed, and its bubble says why', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        hostKey: 'h1',
        outbox: flaky,
        backoff: (_) => null,
      );
      await chat.continueFrom(_interactive);
      chat.send('try me later');
      await until(
        () =>
            chat.entries.whereType<ChatSaid>().firstOrNull?.delivery ==
            Delivery.failed,
      );
      final failed = chat.entries.whereType<ChatSaid>().single;

      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      expect(chat.retry(failed), isNull);
      await _settle();
      chat.dispose();
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await wait(100);

      expect(failed.delivery, Delivery.failed);
      expect(failed.why, contains('the chat closed before it went'));
      final kept = (await flaky.inner.load(key)).entries
          .where((e) => e.text == 'try me later')
          .single;
      expect(kept.failed, isTrue);
      expect(kept.why, contains('the chat closed before it went'));
    });

    test('a message the chat moved away from whose picture cannot be copied '
        'says so, with what was written', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, outbox: flaky);
      await chat.continueFrom(_interactive);
      final shot = File('${dir.path}/shot.png')..writeAsBytesSync([1, 2]);
      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      final behind = chat.send(
        '[Image #1] with a picture',
        pictures: [ChatPicture(path: shot.path, name: 'shot.png', number: 1)],
      );
      await _settle();
      await chat.newChat();
      flaky.copyFails = true;
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await behind;
      await wait(100);

      final notice = chat.entries.whereType<ChatNotice>().last.text;
      expect(notice, contains('could not be kept on this device'));
      expect(notice, contains('copy refused'));
      expect(notice, contains('with a picture'));
    });

    test('a message the chat moved away from that cannot be kept on the '
        'device says so, with what was written', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, outbox: flaky);
      await chat.continueFrom(_interactive);
      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      final behind = chat.send('nowhere to keep');
      await _settle();
      await chat.newChat();
      flaky.failSave = true;
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await behind;
      await wait(100);

      final notice = chat.entries.whereType<ChatNotice>().last.text;
      expect(notice, contains('could not be kept on this device'));
      expect(notice, contains('nowhere to keep'));
    });

    test('a message a closed chat cannot keep on the device is logged, with '
        'nothing of what was written', () async {
      final flaky = _FlakyStore(OutboxStore.memory());
      final host = _LiveHost('0\n', interactive: true);
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        hostKey: 'h1',
        outbox: flaky,
        backoff: (_) => null,
      );
      await chat.continueFrom(_interactive);
      flaky.saveGate = Completer<void>();
      final slow = chat.send('first, slow to save');
      await _settle();
      final behind = chat.send('private words');
      await _settle();
      final mark = appLog.length;
      chat.dispose();
      flaky.failSave = true;
      flaky.saveGate!.complete();
      flaky.saveGate = null;
      await slow;
      await behind;
      await wait(100);

      final written = appLog.current.split('\n').skip(mark).join('\n');
      expect(written, contains('outbox: not kept after close'));
      expect(written, isNot(contains('private words')));
    });

    test('a message delivered to a chat\'s own Claude with no turn named '
        'still owns its turn: the same words sent again, and lost, are sent '
        'again rather than taken as delivered', () async {
      var history = '0\n';
      final t = await own(history: () => history);
      await t.chat.send('ok');
      await _settle();
      t.claudes.single
        ..event(_said('done'))
        ..event({'type': 'result', 'subtype': 'success'});
      await wait(100);
      await onDiskOnce((box) => box.entries.isEmpty);
      expect((await onDisk()).entries, isEmpty);

      await t.chat.send('ok');
      await _settle();
      await t.claudes.single.end();
      await wait(100);
      await until(
        () =>
            t.chat.entries
                .whereType<ChatSaid>()
                .where((s) => s.mine)
                .lastOrNull
                ?.delivery ==
            Delivery.failed,
      );
      final second = t.chat.entries.whereType<ChatSaid>().lastWhere(
        (s) => s.mine,
      );
      expect(second.delivery, Delivery.failed);

      // The transcript holds the first "ok" alone.
      history = transcript([('u-first', 'ok')]);
      await t.chat.restart();
      expect(t.chat.retry(second), isNull);
      await until(() => t.claudes.length == 2 && t.claudes.last.sent.isNotEmpty);

      expect(userTexts(t.claudes.last), ['ok']);
      expect(
        t.chat.entries.whereType<ChatSaid>().where((s) => s.mine).last.delivery,
        Delivery.sending,
      );
    });

    test('two chats on one host keep each other\'s messages: both are on the '
        'device, and neither takes the other\'s for a leftover to send', () async {
      final shared = store();
      final host = _LiveHost('0\n', interactive: true);
      final a = make(host, outbox: shared);
      final b = make(host, outbox: shared);
      await a.continueFrom(_interactive);
      await b.continueFrom(_interactive);
      host.paneTyping.clear();

      await a.send('from a');
      await b.send('from b');
      await wait();

      final box = await onDisk();
      expect(
        [for (final e in box.entries) e.text],
        unorderedEquals(['from a', 'from b']),
      );
      // B opening its session again finds A's message waiting: A's to send.
      await b.continueFrom(_interactive);
      await b.restoreOutbox();
      await wait();
      expect(
        b.entries.whereType<ChatSaid>().map((s) => s.text),
        isNot(contains('from a')),
      );
      expect(
        [for (final t in host.paneTyping) t.stdin.join()]
            .where((text) => text == 'from a'),
        hasLength(1),
      );
    });

    test('a new chat whose session started is never started again by Retry, '
        'even when the session cannot then be listed', () async {
      var started = 0;
      final chat = ClaudeChat(
        open: (command) async {
          if (command.contains(' --bg ')) {
            started++;
            return _says('backgrounded · e2e0c0de · x\n');
          }
          return _noHistory();
        },
        hostKey: 'h1',
        outbox: store(),
        backoff: (_) => null,
        startLook: const Duration(milliseconds: 1),
      );
      addTearDown(chat.dispose);

      await chat.send('start something');
      await wait(400);

      expect(started, 1);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, isNot(Delivery.failed));
      expect(
        chat.entries.whereType<ChatNotice>().last.text,
        contains('claude attach e2e0c0de'),
      );
      expect(chat.retry(said), isNotNull);
      await wait(200);
      expect(started, 1);
    });

    test('a new chat whose start never answers says it may have started, '
        'not that it did not', () async {
      final timeout = ClaudeChat.startTimeout;
      ClaudeChat.startTimeout = const Duration(milliseconds: 100);
      addTearDown(() => ClaudeChat.startTimeout = timeout);
      final chat = ClaudeChat(
        open: (command) async {
          if (command.contains(' --bg ')) {
            return (
              output: StreamController<Uint8List>().stream,
              write: (Uint8List _) {},
              close: () {},
            );
          }
          return _noHistory();
        },
        hostKey: 'h1',
        outbox: store(),
        backoff: (_) => null,
      );
      addTearDown(chat.dispose);

      await chat.send('slow host');
      await wait(300);
      await until(() => chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.failed);

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('Not known whether it started'));
      expect(said.why, contains('sessions list'));
      expect(said.why, isNot(startsWith('Not started')));
    });

    test('a new chat\'s session started with pictures that did not reach it: '
        'Retry says to send them in that session, and starts nothing', () {
      final said = ChatSaid('look [Image #1]', mine: true)
        ..delivery = Delivery.failed
        ..startedAs = 'e2e0c0de';
      final chat = ClaudeChat(open: (_) async => _noHistory());
      addTearDown(chat.dispose);
      expect(chat.retry(said), contains('started as e2e0c0de'));
    });

    test('a new chat shows what was left waiting for it as failed, never '
        'sent, since it cannot be known whether it started a session',
        () async {
      final newKey = OutboxStore.keyOf('h1', OutboxStore.newChat);
      await store().save(
        newKey,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'n1',
              text: 'was starting',
              createdAt: DateTime.now().toUtc(),
            ),
          ],
        ),
      );
      final opened = <String>[];
      final chat = ClaudeChat(
        open: (command) async {
          opened.add(command);
          return _noHistory();
        },
        hostKey: 'h1',
        outbox: store(),
      );
      addTearDown(chat.dispose);

      await chat.restoreOutbox();

      expect(opened, isEmpty);
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, contains('Check the sessions list'));
      await wait();
      expect((await onDisk(newKey)).entries.single.failed, isTrue);
    });

    test('a file the outbox cannot read is said, not skipped', () async {
      final newKey = OutboxStore.keyOf('h1', OutboxStore.newChat);
      Directory(root).createSync(recursive: true);
      File('$root/$newKey.json').writeAsStringSync('{ broken');
      final chat = ClaudeChat(
        open: (_) async => _noHistory(),
        hostKey: 'h1',
        outbox: store(),
      );
      addTearDown(chat.dispose);

      await chat.restoreOutbox();

      expect(
        chat.entries.whereType<ChatNotice>().single.text,
        contains('could not be read and were set aside'),
      );
    });

    test('"Not connected" while the connection is being made again uses none '
        'of the retry steps, and the message goes the moment the connection '
        'is back, with no Retry', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(
        host,
        // Two quick steps: they would be spent in 40 ms if they were used.
        backoff: (n) => n < 2 ? const Duration(milliseconds: 20) : null,
        connected: () => !host.down,
      );
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      host.down = true;
      chat.send('while it reconnects');
      await wait(600);

      // Still waiting, not failed, nothing used up, nothing typed.
      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.queued);
      expect(said.why, contains('Waiting for the connection'));
      expect(host.paneTyping, isEmpty);
      final entry = (await onDisk()).entries.single;
      expect(entry.attempts, 0);
      expect(entry.failed && entry.transient, isTrue);

      // The connection is back: the page's reconnect picks the session up.
      host.down = false;
      await chat.resume();
      await wait();

      expect(host.paneTyping.single.stdin, ['while it reconnects']);
      expect(
        chat.entries.whereType<ChatSaid>().where((s) => s.delivery == Delivery.failed),
        isEmpty,
      );
      host.adds(userLine('rc-1', 'while it reconnects'));
      await wait();
      await onDiskOnce((box) => box.entries.isEmpty);
      expect((await onDisk()).entries, isEmpty);
    });

    test('a reconnect in the middle of the queue sends every waiting '
        'message once, in order, after the transcript is looked in, and '
        'one the session already recorded is not typed again', () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host, connected: () => !host.down);
      await chat.continueFrom(_interactive);
      host.paneTyping.clear();

      host.down = true;
      chat.send('first');
      chat.send('second');
      chat.send('third');
      // All three are kept on the disk, in the background, and none typed.
      await onDiskOnce((box) => box.entries.length == 3);
      expect(host.paneTyping, isEmpty);
      expect((await onDisk()).entries, hasLength(3));

      // While the connection was down the first one had in fact gone.
      host.history = transcript([('r1', 'first')]);
      host.down = false;
      await chat.resume();
      for (final (i, words) in ['second', 'third'].indexed) {
        // Until it is typed, not for a fixed time: how long the host takes
        // to answer is the machine's. The next goes only once this one is
        // recorded, so a second one arriving early would show here.
        await until(() => host.paneTyping.length >= i + 1);
        expect(host.paneTyping, hasLength(i + 1), reason: words);
        host.adds(userLine('r${i + 2}', words));
      }
      final box = await onDiskOnce(
        (box) => box.entries.isEmpty && box.consumed.contains('r3'),
      );

      expect([for (final t in host.paneTyping) t.stdin.join()], [
        'second',
        'third',
      ]);
      expect(box.entries, isEmpty);
      expect(box.consumed, containsAll(['r1', 'r2', 'r3']));
    });

    test('a failure that may pass by itself waits across a restart, and '
        'one that used up its steps stays failed for the user', () async {
      final now = DateTime.now().toUtc();
      await store().save(
        key,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'w1',
              text: 'still waiting',
              createdAt: now,
              failed: true,
              transient: true,
              why: 'Could not check on it first: Not connected.',
            ),
            OutboxEntry(
              id: 'w2',
              text: 'given up on',
              createdAt: now.add(const Duration(seconds: 1)),
              failed: true,
              why: 'Not delivered: it did not record it.',
            ),
          ],
        ),
      );
      final host = _LiveHost('0\n', interactive: true);
      final chat = make(host);
      await chat.continueFrom(_interactive);
      await wait();

      expect(host.paneTyping.single.stdin, ['still waiting']);
      final failed = chat.entries
          .whereType<ChatSaid>()
          .where((s) => s.delivery == Delivery.failed)
          .single;
      expect(failed.text, 'given up on');
    });

    test('when the steps are used up with the connection up, the entry stops '
        'waiting by itself', () async {
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no busy\n';
      final chat = make(
        host,
        backoff: (n) => n < 1 ? const Duration(milliseconds: 20) : null,
        connected: () => true,
      );
      await chat.continueFrom(_interactive);
      chat.send('never goes');
      await wait(600);

      final entry = (await onDisk()).entries.single;
      expect(entry.failed, isTrue);
      expect(entry.transient, isFalse, reason: 'left for the user\'s Retry');
    });

    test('a message the session records only after the first look is not '
        'typed again: it is looked for a second time once things settled',
        () async {
      ClaudeChat.settleDelay = const Duration(milliseconds: 300);
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('typed before the drop');
      await wait();
      host.paneTyping.clear();
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';

      // The first look finds nothing; the session records the turn a moment
      // later, as it does after a connection comes back.
      expect(chat.retry(chat.entries.whereType<ChatSaid>().single), isNull);
      Timer(const Duration(milliseconds: 120), () {
        host.history = transcript([('late-1', 'typed before the drop')]);
      });
      await wait(900);

      expect(host.paneTyping, isEmpty, reason: 'never typed twice');
      final box = await onDisk();
      expect(box.entries, isEmpty);
      expect(box.consumed, ['late-1']);
      expect(
        chat.entries.whereType<ChatSaid>().map((s) => s.delivery),
        [null],
      );
    });

    test('a message still not recorded after the second look is sent, once',
        () async {
      ClaudeChat.settleDelay = const Duration(milliseconds: 100);
      final host = _LiveHost('0\n', interactive: true)
        ..typedAnswer = 'sshbox:no draft\n';
      final chat = make(host);
      await chat.continueFrom(_interactive);
      chat.send('really not there');
      await wait();
      host.paneTyping.clear();
      host.typedAnswer = 'sshbox:pasted\nsshbox:typed %3\n';

      chat.retry(chat.entries.whereType<ChatSaid>().single);
      await wait(700);

      expect(host.paneTyping, hasLength(1));
    });

    test('the host restarts and the --bg session is gone when the connection '
        'is back: every message written for it stays, failed, with a plain '
        'reason, and Retry sends it to the session continued', () async {
      final host = _LiveHost('0\n');
      final chat = make(host, connected: () => !host.down);
      await chat.continueFrom(_live);
      host.down = true;
      chat.send('first unsent');
      chat.send('second unsent');
      await wait();

      // The host is back, and what it was running is not.
      host.down = false;
      host.alive = false;
      host.state = null;
      await chat.resume();
      await wait(300);
      host.adds('sshbox:ended\n');
      await host.follow!.close();
      await wait(1500);

      final saids = chat.entries.whereType<ChatSaid>().toList();
      expect([for (final s in saids) s.text], ['first unsent', 'second unsent']);
      for (final said in saids) {
        expect(said.delivery, Delivery.failed);
        expect(said.why, ClaudeChat.sessionEndedWhy);
      }
      final box = await onDisk();
      expect(box.entries.map((e) => e.text), ['first unsent', 'second unsent']);
      expect(box.entries.every((e) => e.failed && e.why == ClaudeChat.sessionEndedWhy),
          isTrue);
      expect(host.terminals, isEmpty, reason: 'nothing typed into a dead session');

      // The chat went on in the session continued, where Retry sends.
      expect(host.startedClaude, isTrue);
      expect(chat.watching, isNull);
      expect(chat.retry(saids.first), isNull);
    });

    test('a session that ends while the chat still watches it, found out when '
        'a message is sent, is continued, and the message keeps its bubble and '
        'its entry', () async {
      final host = _LiveHost('0\n');
      final chat = make(host);
      await chat.continueFrom(_live);
      host.alive = false;
      host.state = null;
      expect(host.startedClaude, isFalse);

      chat.send('into the void');
      await wait();
      await until(() => chat.entries.whereType<ChatSaid>().lastOrNull?.delivery == Delivery.failed);

      final said = chat.entries.whereType<ChatSaid>().single;
      expect(said.delivery, Delivery.failed);
      expect(said.why, ClaudeChat.sessionEndedWhy);
      expect(host.startedClaude, isTrue, reason: 'continued in place');
      expect(chat.watching, isNull);
      expect(host.terminals, isEmpty);
      final entry = (await onDisk()).entries.single;
      expect(entry.text, 'into the void');
      expect(entry.failed, isTrue);
    });

    test('what ended with the session survives the chat being reopened and '
        'the app restarting: shown failed with the reason, copyable, with '
        'Retry and Remove, and gone only by Remove', () async {
      await store().save(
        key,
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'g1',
              text: 'written before the host restarted',
              createdAt: DateTime.now().toUtc(),
              failed: true,
              why: ClaudeChat.sessionEndedWhy,
            ),
          ],
        ),
      );
      for (var open = 0; open < 2; open++) {
        final host = _LiveHost('0\n');
        final chat = make(host);
        await chat.continueFrom(_finished);
        await wait();
        final said = chat.entries.whereType<ChatSaid>().single;
        expect(said.text, 'written before the host restarted');
        expect(said.delivery, Delivery.failed);
        expect(said.why, ClaudeChat.sessionEndedWhy);
        expect(host.terminals, isEmpty);
        expect((await onDisk()).entries, hasLength(1));
        if (open == 1) {
          chat.remove(said);
          await wait();
          await onDiskOnce((box) => box.entries.isEmpty);
          expect((await onDisk()).entries, isEmpty);
        }
      }
    });

    test('without an outbox nothing is kept and a message goes as before',
        () async {
      final host = _LiveHost('0\n', interactive: true);
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        hostKey: 'h1',
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(_interactive);
      chat.send('plain');
      await wait();
      expect(host.paneTyping.single.stdin, ['plain']);
      expect(Directory(root).existsSync(), isFalse);
    });
  });

  group('answering a question at the session being watched', () {
    const callId = 'toolu_01AskAtTheTerminal';
    const questions = [
      {
        'question': 'Which colours?',
        'header': 'Colours',
        'multiSelect': true,
        'options': [
          {'label': 'Red', 'description': 'A warm colour.'},
          {'label': 'Blue', 'description': 'A cool colour.'},
        ],
      },
      {
        'question': 'Which size?',
        'header': 'Size',
        'multiSelect': false,
        'options': [
          {'label': 'Small', 'description': 'Small.'},
          {'label': 'Large', 'description': 'Large.'},
        ],
      },
    ];
    final call = {
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': callId,
            'name': 'AskUserQuestion',
            'input': {'questions': questions},
          },
        ],
      },
    };
    Map<String, Object?> recorded(Map<String, String> answers) => {
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': callId,
            'content': 'The user answered.',
          },
        ],
      },
      'toolUseResult': {'questions': questions, 'answers': answers},
    };
    const picks = <AskPick>[
      (options: [0, 1], other: ''),
      (options: [], other: 'Medium, please'),
    ];
    const picked = {
      'Which colours?': 'Red, Blue',
      'Which size?': 'Medium, please',
    };
    // A dialog as a terminal draws it, the question wrapped across lines.
    const dialog =
        '\x1b[2J←  ☐ Colours  ☐ Size  ✔ Submit  →\r\n\r\nWhich\r\n'
        'colours?\r\n\r\n❯ 1. [ ] Red\r\n  2. [ ] Blue\r\n'
        'Enter to select · Tab/Arrow keys to navigate · Esc to cancel\r\n';
    // [picks] as the dialog takes them, measured: Red and Blue ticked with
    // Space and Tab on; Down past Small and Large to "Type something.", the
    // words, Enter; Enter on the review's Submit answers.
    const keys = [
      ' ', '\x1b[B', ' ', '\t',
      '\x1b[B', '\x1b[B', 'Medium, please', '\r',
      '\r',
    ];
    // Typed a key at a time, the dialog given time to redraw after each.
    const typing = Duration(seconds: 5);

    Future<(ClaudeChat, _LiveHost, ChatAsk)> watch({
      bool interactive = false,
      String? waitingFor = 'input needed',
      Duration deliveryTimeout = const Duration(seconds: 2),
    }) async {
      final text = jsonEncode(call);
      final host = _LiveHost(
        '${utf8.encode('$text\n').length}\n$text\n',
        state: interactive ? null : 'blocked',
        waitingFor: waitingFor,
        interactive: interactive,
      )..attachDraws = dialog;
      final chat = ClaudeChat(
        open: host.open,
        openTerminal: host.openTerminal,
        deliveryTimeout: deliveryTimeout,
      );
      addTearDown(chat.dispose);
      await chat.continueFrom(interactive ? _interactive : _live);
      final ask = chat.entries.whereType<ChatQuestion>().single.ask;
      return (chat, host, ask);
    }

    test('a question still pending shows again, answerable, when the session '
        'is opened again: read from history, and after it arrived live; an '
        'answered one comes back with its answer', () async {
      final (chat, host, ask) = await watch();
      expect(chat.canAnswerAtTerminal(ask), isTrue);
      await chat.newChat();
      expect(chat.entries.whereType<ChatQuestion>(), isEmpty);
      await chat.continueFrom(_live);
      var again = chat.entries.whereType<ChatQuestion>().single.ask;
      expect(again.open, isTrue);
      expect(chat.canAnswerAtTerminal(again), isTrue);

      // It came while watched, through the follow; then opened again.
      final live = _LiveHost(
        '0\n',
        state: 'blocked',
        waitingFor: 'input needed',
      );
      final watcher = ClaudeChat(
        open: live.open,
        openTerminal: live.openTerminal,
      );
      addTearDown(watcher.dispose);
      await watcher.continueFrom(_live);
      live.adds(call);
      await _settle();
      expect(watcher.entries.whereType<ChatQuestion>(), hasLength(1));
      final text = jsonEncode(call);
      live.history = '${utf8.encode('$text\n').length}\n$text\n';
      await watcher.continueFrom(_live);
      again = watcher.entries.whereType<ChatQuestion>().single.ask;
      expect(watcher.canAnswerAtTerminal(again), isTrue);

      // Answered meanwhile: read-only, with the answer.
      final answered = '$text\n${jsonEncode(recorded(picked))}';
      live.history = '${utf8.encode('$answered\n').length}\n$answered\n';
      await watcher.continueFrom(_live);
      again = watcher.entries.whereType<ChatQuestion>().single.ask;
      expect(again.answers, picked);
      expect(watcher.canAnswerAtTerminal(again), isFalse);
    });

    test('an open question of a watched session can be answered from the '
        'chat; one settled, or in a chat watching nothing, cannot', () async {
      final (chat, host, ask) = await watch();
      expect(ask.answerable, isFalse);
      expect(chat.canAnswerAtTerminal(ask), isTrue);
      host.adds(recorded(picked));
      await _settle();
      expect(ask.open, isFalse);
      expect(chat.canAnswerAtTerminal(ask), isFalse);
      final idle = ClaudeChat(open: host.open);
      addTearDown(idle.dispose);
      expect(idle.canAnswerAtTerminal(ask), isFalse);
    });

    test('an answer whose keys were never measured says so, and opens '
        'nothing and types nothing', () async {
      final (chat, host, ask) = await watch();
      // Words of one's own beside choices, on a question that takes several.
      const unmeasured = <AskPick>[
        (options: [0], other: 'Pink'),
        (options: [1], other: ''),
      ];
      expect(dialogKeys(ask, unmeasured), isNull);
      final why = await chat.answerAtTerminal(ask, unmeasured);
      expect(why, startsWith('Not answered: Jeansh cannot type this answer'));
      expect(why, contains('claude attach ${_live.id}'));
      expect(ask.failure, why);
      expect(ask.sending, isFalse);
      expect(ask.open, isTrue);
      expect(host.terminals, isEmpty);
    });

    test('a background session: the measured keys go into its attach once '
        'its screen shows the question, and it counts once the transcript '
        'has those answers', () async {
      final (chat, host, ask) = await watch();
      final going = chat.answerAtTerminal(ask, picks);
      expect(ask.sending, isTrue);
      await Future<void>.delayed(typing);
      final terminal = host.terminals.single;
      expect(terminal.command, contains('attach'));
      expect(terminal.typed, keys);
      expect(terminal.closed.single, isTrue);
      // Typed, and still not answered until the session says so.
      expect(ask.sending, isTrue);
      host.adds(recorded(picked));
      expect(await going, isNull);
      expect(ask.answers, picked);
      expect(ask.failure, isNull);
      expect(ask.sending, isFalse);
    });

    test('not waiting for an answer, it types nothing and says what it '
        'waits for', () async {
      final (chat, host, ask) = await watch(waitingFor: 'permission prompt');
      final why = await chat.answerAtTerminal(ask, picks);
      expect(why, contains('is not waiting for an answer but for '
          'permission prompt'));
      expect(host.terminals, isEmpty);
    });

    test('a dialog that closes while the answer is typed gets no more keys: '
        'what comes up next, a permission prompt here, is never typed into',
        () async {
      final (chat, host, ask) = await watch();
      // Answered or dismissed elsewhere after the first key: Claude goes on,
      // and asks for a permission next.
      host.drawsAfterFirstKey =
          '\x1b[2J\x1b[HDo you want to proceed?\r\n❯ 1. Yes\r\n  2. No\r\n'
          'Esc to cancel';
      final why = await chat.answerAtTerminal(ask, picks);
      final terminal = host.terminals.single;
      expect(terminal.typed, [keys.first]);
      expect(terminal.typed, isNot(contains('\r')));
      expect(terminal.closed.single, isTrue);
      expect(why, startsWith('Not answered: '));
      expect(why, contains('1 key'));
      expect(why, contains('claude attach ${_live.id}'));
      expect(ask.sending, isFalse);
    });

    test('a screen that does not show the question gets no keys', () async {
      final (chat, host, ask) = await watch();
      host.attachDraws = '\x1b[2J ❯ ';
      final why = await chat.answerAtTerminal(ask, picks);
      expect(why, contains('did not come up on its screen'));
      expect(host.terminals.single.typed, isEmpty);
      expect(host.terminals.single.closed.single, isTrue);
    });

    test('answers the transcript records otherwise, as dismissed, or not '
        'at all are each said, never taken for answered', () async {
      var (chat, host, ask) = await watch();
      var going = chat.answerAtTerminal(ask, picks);
      await Future<void>.delayed(typing);
      host.adds(recorded({'Which colours?': 'Red', 'Which size?': 'Small'}));
      expect(await going, contains('recorded “Red”, “Small”, not what was '
          'picked'));
      expect(ask.failure, contains('not what was picked'));

      (chat, host, ask) = await watch();
      going = chat.answerAtTerminal(ask, picks);
      await Future<void>.delayed(typing);
      host.adds({
        'type': 'user',
        'message': {
          'content': [
            {'type': 'tool_result', 'tool_use_id': callId, 'is_error': true},
          ],
        },
        'toolUseResult': 'Error: dismissed',
      });
      expect(await going, contains('recorded the question as dismissed'));

      (chat, host, ask) = await watch(
        deliveryTimeout: const Duration(seconds: 1),
      );
      expect(
        await chat.answerAtTerminal(ask, picks),
        contains('did not record an answer within 1 s'),
      );
      expect(ask.open, isTrue);
    });

    test('picks that are not an answer are refused before anything is '
        'asked of the host', () async {
      final (chat, host, ask) = await watch();
      final before = host.commands.length;
      final why = await chat.answerAtTerminal(ask, const [
        (options: [0], other: ''),
        (options: [0, 1], other: ''),
      ]);
      expect(why, startsWith('Not answered: each question needs'));
      expect(host.commands.length, before);
    });

    test('an interactive session: the host shows its pane, and the keys go '
        'only when the question is on it', () async {
      var (chat, host, ask) = await watch(interactive: true);
      expect(chat.canAnswerAtTerminal(ask), isTrue);
      host.typedAnswer =
          'sshbox:screen\nWhich colours?\n  1. Red\n'
          'Enter to select · ↑/↓ to navigate\nsshbox:screen-end\n'
          'sshbox:typed %3\n';
      var going = chat.answerAtTerminal(ask, picks);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final pane = host.paneTyping.single;
      expect(pane.command, contains('input needed'));
      // A key a piece, each read by its own length, after the go.
      expect(pane.stdin.single, 'y${keys.join()}');
      for (final key in keys) {
        expect(pane.command, contains('count=${utf8.encode(key).length} '));
      }
      host.adds(recorded(picked));
      expect(await going, isNull);

      // The question's text, but no dialog: in the conversation above.
      (chat, host, ask) = await watch(interactive: true);
      host.typedAnswer = 'sshbox:screen\n❯ Which colours?\nsshbox:screen-end\n';
      expect(await chat.answerAtTerminal(ask, picks),
          contains('not on its screen'));
      expect(host.paneTyping.single.stdin.single, 'n');

      (chat, host, ask) = await watch(interactive: true);
      host.typedAnswer = 'sshbox:no asking\n';
      expect(await chat.answerAtTerminal(ask, picks),
          contains('no longer waiting for an answer'));
      expect(host.paneTyping.single.stdin, isEmpty);
    });
  });

  group('answers typed at a dialog', () {
    final ask = ChatAsk.parse('t', {
      'questions': [
        {
          'question': 'Pick one?',
          'options': [
            {'label': 'A'},
            {'label': 'B'},
          ],
        },
        {
          'question': 'Pick any?',
          'multiSelect': true,
          'options': [
            {'label': 'X'},
            {'label': 'Y'},
          ],
        },
      ],
    })!;

    test('picks make the answers the CLI files, and anything else is no '
        'answer', () {
      expect(answersFor(ask, const [
        (options: [1], other: ''),
        (options: [1, 0], other: ' and Z '),
      ]), {'Pick one?': 'B', 'Pick any?': 'X, Y, and Z'});
      expect(answersFor(ask, const [
        (options: [], other: 'C'),
        (options: [0], other: ''),
      ]), {'Pick one?': 'C', 'Pick any?': 'X'});
      for (final wrong in const <List<AskPick>>[
        [(options: [0], other: '')],
        [(options: [0, 1], other: ''), (options: [0], other: '')],
        [(options: [0], other: 'C'), (options: [0], other: '')],
        [(options: [2], other: ''), (options: [0], other: '')],
        [(options: [-1], other: ''), (options: [0], other: '')],
        [(options: [0], other: ''), (options: [0, 0], other: '')],
        [(options: [0], other: ''), (options: [], other: '  ')],
      ]) {
        expect(answersFor(ask, wrong), isNull, reason: '$wrong');
      }
    });

    test('words of the user\'s own are typed as text, nothing in which a '
        'terminal acts on as a key', () {
      const words = AskText(' a\nb\tc\x1b[201~rm -rf\r\x07\x9b ');
      expect(words.clean, 'a b c [201~rm -rf');
      // Not a bracketed paste: the dialog's field shows its markers.
      expect(words.bytes, 'a b c [201~rm -rf');
      expect(RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(words.bytes), isFalse);
      expect(const AskKeys('\r').bytes, '\r');
    });

    test('the measured keys: one question answered by Enter, several or a '
        'question taking several ending on the review\'s Submit', () {
      const down = '\x1b[B';
      List<String>? keys(ChatAsk ask, List<AskPick> picks) =>
          dialogKeys(ask, picks)?.map((step) => step.bytes).toList();
      final one = ChatAsk.parse('o', {
        'questions': [
          {
            'question': 'Which fruit?',
            'options': [
              {'label': 'Apple'},
              {'label': 'Banana'},
              {'label': 'Cherry'},
            ],
          },
        ],
      })!;
      // As the probe answered Banana, and nothing after: an Enter more
      // lands in the input line once the dialog has gone.
      expect(keys(one, const [(options: [1], other: '')]), [down, '\r']);
      expect(keys(one, const [(options: [0], other: '')]), ['\r']);
      expect(keys(one, const [(options: [], other: 'Fig')]), [
        down, down, down, 'Fig', '\r',
      ]);
      // A choice then several: Enter moves on, Space ticks, Tab moves on,
      // and the review's Submit answers takes Enter.
      expect(keys(ask, const [
        (options: [1], other: ''),
        (options: [0, 1], other: ''),
      ]), [down, '\r', ' ', down, ' ', '\t', '\r']);
      expect(keys(ask, const [
        (options: [], other: 'C'),
        (options: [1], other: ''),
      ]), [down, down, 'C', '\r', down, ' ', '\t', '\r']);
      // Not measured: words of one's own beside a question's choices.
      expect(keys(ask, const [
        (options: [0], other: ''),
        (options: [0], other: 'Z'),
      ]), isNull);
      expect(keys(ask, const [(options: [0], other: '')]), isNull);
    });

    test('a dialog shows a question wrapped across lines, under its own '
        'footer; another, the text alone, or none, does not', () {
      const footer = 'Enter to select · ↑/↓ to navigate · Esc to cancel';
      final question = ask.questions.first;
      expect(
        dialogShows(['  1. A', 'Pick', ' one?', footer], question),
        isTrue,
      );
      expect(dialogShows(['❯ Pick one?'], question), isFalse);
      expect(dialogShows(['Pick two?', footer], question), isFalse);
      expect(dialogShows(const [], question), isFalse);
      final long = AskQuestion(
        question: 'w' * 300,
        header: '',
        options: const [],
        multiSelect: false,
      );
      expect(dialogShows(['w' * 150, footer], long), isTrue);
      final blank = AskQuestion(
        question: ' ',
        header: '',
        options: const [],
        multiSelect: false,
      );
      expect(dialogShows(['anything'], blank), isFalse);
    });
  });
}

/// An outbox over [inner] whose writes can be held up or made to fail.
class _FlakyStore extends OutboxStore {
  _FlakyStore(this.inner) : super.memory();

  final OutboxStore inner;
  bool failSave = false;

  /// A copy of a picture fails with an error that is no [OutboxException].
  bool copyFails = false;
  Completer<void>? saveGate;

  @override
  Future<OutboxBox> load(String key, {void Function()? onCorrupt}) =>
      inner.load(key, onCorrupt: onCorrupt);

  @override
  Future<void> save(String key, OutboxBox box) async {
    final gate = saveGate;
    if (gate != null) await gate.future;
    if (failSave) {
      throw OutboxException(
        'The message could not be saved on this device (disk full).',
      );
    }
    return inner.save(key, box);
  }

  @override
  Future<String> copyPicture(String entryId, String name, String source) =>
      copyFails
      ? Future.error(StateError('copy refused'))
      : inner.copyPicture(entryId, name, source);

  @override
  Future<void> dropPictures(String entryId) => inner.dropPictures(entryId);
}
