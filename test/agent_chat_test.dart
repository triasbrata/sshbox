import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/chat/claude_chat.dart';
import 'package:sshbox/src/session/terminal_session.dart';

/// One attach as the host's jeansh-agent would carry it: lines in, lines out.
class _Attach {
  final out = StreamController<Uint8List>();
  final written = <Map<String, dynamic>>[];
  bool closed = false;

  CommandChannel get channel => (
    output: out.stream,
    write: (data) {
      for (final line in utf8.decode(data).split('\n')) {
        if (line.trim().isNotEmpty) {
          written.add(jsonDecode(line) as Map<String, dynamic>);
        }
      }
    },
    close: () => closed = true,
  );

  void say(Map<String, dynamic> envelope) =>
      out.add(utf8.encode('${jsonEncode(envelope)}\n'));

  int _seq = 0;
  void ev(Map<String, dynamic> ev) => say({'seq': ++_seq, 'ev': ev});
  void relay(String kind, [Map<String, dynamic> more = const {}]) => say({
    'seq': 0,
    'ev': {'relay': kind, ...more},
  });
  void logged(String kind, [Map<String, dynamic> more = const {}]) =>
      ev({'relay': kind, ...more});

  Future<void> flush() => Future<void>.delayed(Duration.zero);
}

Map<String, dynamic> _text(String t) => {
  'type': 'assistant',
  'message': {
    'role': 'assistant',
    'content': [
      {'type': 'text', 'text': t},
    ],
  },
};

Map<String, dynamic> _canUse(
  String id,
  String tool,
  Map<String, dynamic> input, {
  String? call,
}) => {
  'type': 'control_request',
  'request_id': id,
  'request': {
    'subtype': 'can_use_tool',
    'tool_name': tool,
    'input': input,
    'tool_use_id': ?call,
  },
};

Future<(AgentChat, _Attach, List<String>)> _open({
  AgentHistory? history,
  String? sessionId,
}) async {
  final attach = _Attach();
  final commands = <String>[];
  final chat = AgentChat(
    open: (command) async {
      commands.add(command);
      return attach.channel;
    },
    ws: 'blur',
    tab: 'svc-main',
    device: 'mac',
    history: history,
    sessionId: sessionId,
    reconnectDelay: const Duration(milliseconds: 10),
  );
  await chat.connect();
  attach.relay('attached', {'protocol': 1});
  attach.relay('live', {'upto': 0});
  await attach.flush();
  return (chat, attach, commands);
}

void main() {
  test(
    'it attaches from the start, then from after the last seq seen',
    () async {
      final (chat, attach, commands) = await _open();
      expect(
        commands.single,
        contains("--ws 'blur' --tab 'svc-main' --from 0"),
      );
      expect(commands.single, contains("--label 'mac'"));
      attach.ev(_text('hello'));
      attach.ev(_text('again'));
      await attach.flush();
      expect(chat.lastSeq, 2);
      // The attach drops; it comes back from seq 3.
      await attach.out.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(commands.length, greaterThanOrEqualTo(2));
      expect(commands[1], contains('--from 3'));
      chat.dispose();
    },
  );

  test('Claude\'s text and the user\'s messages (from any device) become the '
      'chat\'s entries; a tool call and its result are one row', () async {
    final (chat, a, _) = await _open();
    a.logged('user', {
      'by': 'tablet',
      'message': {
        'type': 'user',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'run the tests'},
          ],
        },
      },
    });
    a.ev(_text('# Plan\n\n| a | b |\n|---|---|\n| 1 | 2 |'));
    a.ev({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 't1',
            'name': 'Bash',
            'input': {'command': 'cargo test'},
          },
        ],
      },
    });
    a.ev({
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 't1',
            'content': '38 passed',
            'is_error': false,
          },
        ],
      },
    });
    await a.flush();
    final e = chat.entries;
    expect(e, hasLength(3));
    expect((e[0] as ChatSaid).mine, isTrue);
    expect((e[0] as ChatSaid).text, 'run the tests');
    expect((e[1] as ChatSaid).text, startsWith('# Plan'));
    final run = e[2] as ChatToolRun;
    expect(run.summary, 'cargo test');
    expect(run.result, '38 passed');
    expect(run.failed, isFalse);
    expect(chat.working, isTrue);
    a.ev({'type': 'result', 'subtype': 'success', 'is_error': false});
    await a.flush();
    expect(chat.working, isFalse);
    chat.dispose();
  });

  test('send writes the user line only while attached', () async {
    final attach = _Attach();
    final chat = AgentChat(
      open: (_) async => attach.channel,
      ws: 'w',
      tab: 't',
      device: 'd',
    );
    expect(chat.send('too early'), isFalse);
    await chat.connect();
    attach.relay('live');
    await attach.flush();
    expect(chat.send('  hello  '), isTrue);
    expect(chat.send('   '), isFalse);
    expect(attach.written, hasLength(1));
    final line = attach.written.single;
    expect(line['type'], 'user');
    expect(line['message']['content'], 'hello');
    chat.dispose();
  });

  group('the permission card', () {
    Future<(AgentChat, _Attach, ChatPermissionRequest)> ask() async {
      final (chat, a, _) = await _open();
      a.ev(_canUse('r1', 'Bash', {'command': 'git push'}, call: 'c1'));
      await a.flush();
      final card = chat.entries.single as ChatPermissionRequest;
      return (chat, a, card);
    }

    test(
      'Allow writes one control_response with the call\'s own input, once',
      () async {
        final (chat, a, card) = await ask();
        expect(card.tool, 'Bash');
        expect(card.pending, isTrue);
        expect(chat.allow(card), isTrue);
        // Every other press is refused and writes nothing.
        expect(chat.allow(card), isFalse);
        expect(chat.deny(card), isFalse);
        expect(a.written, hasLength(1));
        final r = a.written.single['response'] as Map;
        expect(a.written.single['type'], 'control_response');
        expect(r['request_id'], 'r1');
        expect(r['response'], {
          'behavior': 'allow',
          'updatedInput': {'command': 'git push'},
        });
        expect(card.state, PermissionState.allowed);
        chat.dispose();
      },
    );

    test('Deny writes one deny with a message, once', () async {
      final (chat, a, card) = await ask();
      expect(chat.deny(card), isTrue);
      expect(chat.deny(card), isFalse);
      expect(chat.allow(card), isFalse);
      expect(a.written, hasLength(1));
      final resp = (a.written.single['response'] as Map)['response'] as Map;
      expect(resp['behavior'], 'deny');
      expect(resp['message'], isNotEmpty);
      expect(card.state, PermissionState.denied);
      chat.dispose();
    });

    test('answered from another device closes it, and no answer is written '
        'afterwards', () async {
      final (chat, a, card) = await ask();
      a.logged('answered', {'request_id': 'r1', 'by': 'tablet'});
      await a.flush();
      expect(card.state, PermissionState.answeredElsewhere);
      expect(card.answeredBy, 'tablet');
      expect(chat.allow(card), isFalse);
      expect(chat.deny(card), isFalse);
      expect(a.written, isEmpty);
      chat.dispose();
    });

    test(
      'our answer that lost the race says another device answered',
      () async {
        final (chat, a, card) = await ask();
        chat.allow(card);
        a.relay('dropped_answer', {'request_id': 'r1'});
        await a.flush();
        expect(card.state, PermissionState.answeredElsewhere);
        expect(a.written, hasLength(1));
        chat.dispose();
      },
    );

    test('replayed with its answer, the card is closed from the start; a '
        'restart or exit withdraws one still open', () async {
      final (chat, a, _) = await _open();
      a.ev(_canUse('old', 'Bash', {'command': 'ls'}));
      a.logged('answered', {'request_id': 'old', 'by': 'mac'});
      a.ev(_canUse('open', 'Edit', {'file_path': '/x'}));
      await a.flush();
      final cards = chat.entries.whereType<ChatPermissionRequest>().toList();
      expect(cards[0].pending, isFalse);
      expect(cards[1].pending, isTrue);
      a.logged('started', {'pid': 1, 'session_id': 's', 'resumed': true});
      await a.flush();
      expect(cards[1].state, PermissionState.withdrawn);
      expect(chat.allow(cards[1]), isFalse);
      chat.dispose();
    });

    test('Claude withdrawing the request closes the card', () async {
      final (chat, a, card) = await ask();
      a.ev({'type': 'control_cancel_request', 'request_id': 'r1'});
      await a.flush();
      expect(card.state, PermissionState.withdrawn);
      expect(chat.allow(card), isFalse);
      chat.dispose();
    });
  });

  group('a question Claude asks', () {
    final input = {
      'questions': [
        {
          'question': 'Which colour?',
          'header': 'Colour',
          'multiSelect': false,
          'options': [
            {'label': 'Blue', 'description': 'cool'},
            {'label': 'Red', 'description': 'warm'},
          ],
        },
      ],
    };

    test('is answered once with the answers added to its own input', () async {
      final (chat, a, _) = await _open();
      a.ev(_canUse('q1', 'AskUserQuestion', input, call: 'c9'));
      await a.flush();
      final q = chat.entries.single as ChatQuestion;
      expect(q.ask.answerable, isTrue);
      expect(chat.answerAsk(q.ask, {'Which colour?': 'Blue'}), isTrue);
      expect(chat.answerAsk(q.ask, {'Which colour?': 'Red'}), isFalse);
      expect(a.written, hasLength(1));
      final resp = (a.written.single['response'] as Map)['response'] as Map;
      expect(resp['behavior'], 'allow');
      expect(resp['updatedInput']['answers'], {'Which colour?': 'Blue'});
      chat.dispose();
    });

    test('answered on another device closes it with its name', () async {
      final (chat, a, _) = await _open();
      a.ev(_canUse('q1', 'AskUserQuestion', input, call: 'c9'));
      a.logged('answered', {'request_id': 'q1', 'by': 'tablet'});
      await a.flush();
      final q = chat.entries.single as ChatQuestion;
      expect(q.ask.answerable, isFalse);
      expect(chat.askHint(q.ask), 'Answered on tablet.');
      expect(chat.answerAsk(q.ask, {'Which colour?': 'Blue'}), isFalse);
      expect(a.written, isEmpty);
      chat.dispose();
    });
  });

  test('sleeping, waking and started set the state a tab shows', () async {
    final (chat, a, _) = await _open();
    a.logged('sleeping');
    await a.flush();
    expect(chat.sleep, 'sleeping');
    expect(chat.working, isFalse);
    a.logged('waking');
    await a.flush();
    expect(chat.sleep, 'waking');
    a.logged('started', {'pid': 2, 'resumed': true});
    await a.flush();
    expect(chat.sleep, isNull);
    a.logged('exited', {'code': 0});
    await a.flush();
    expect((chat.entries.last as ChatNotice).text, contains('exited'));
    chat.dispose();
  });

  test('a gap reads the Claude transcript, drops the replay\'s content and '
      'keeps what comes live after it', () async {
    final asked = <String>[];
    final transcript = [
      jsonEncode({
        'type': 'user',
        'message': {'role': 'user', 'content': 'from the transcript'},
      }),
      jsonEncode({
        'type': 'assistant',
        'message': {
          'content': [
            {'type': 'text', 'text': 'old answer'},
          ],
        },
      }),
      jsonEncode({
        'type': 'assistant',
        'isSidechain': true,
        'message': {
          'content': [
            {'type': 'text', 'text': 'a sub-agent\'s'},
          ],
        },
      }),
    ];
    final attach = _Attach();
    final chat = AgentChat(
      open: (_) async => attach.channel,
      ws: 'w',
      tab: 't',
      device: 'd',
      sessionId: 'sess-1',
      history: (id) async {
        asked.add(id);
        return transcript;
      },
    );
    await chat.connect();
    attach.relay('attached');
    attach.relay('gap', {'requested': 1, 'first_seq': 500});
    attach.ev(_text('replayed, also in the transcript'));
    attach.relay('live', {'upto': 600});
    attach.ev(_text('brand new'));
    await attach.flush();
    await attach.flush();
    expect(asked, ['sess-1']);
    final texts = [
      for (final e in chat.entries)
        if (e is ChatSaid) e.text,
    ];
    expect(texts, ['from the transcript', 'old answer', 'brand new']);
    chat.dispose();
  });

  test('an attach that fails for good says so and does not retry', () async {
    final attach = _Attach();
    var opens = 0;
    final chat = AgentChat(
      open: (_) async {
        opens++;
        return attach.channel;
      },
      ws: 'w',
      tab: 't',
      device: 'd',
      reconnectDelay: const Duration(milliseconds: 5),
    );
    await chat.connect();
    attach.out.add(
      utf8.encode(
        '${jsonEncode({'error': 'attach: agent w/t is not running'})}\n',
      ),
    );
    await attach.out.close();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(chat.link, AgentLink.closed);
    expect(opens, 1);
    expect((chat.entries.last as ChatNotice).failed, isTrue);
    chat.dispose();
  });

  test('what Claude reports of the session is kept for the composer: the '
      'model and mode, the context, the cost and tokens, the limits — and '
      'nothing it did not say', () async {
    final (chat, a, _) = await _open();
    expect(chat.context, isNull);
    expect(chat.costUsd, isNull);
    expect(chat.quota, isNull);
    expect(chat.permission, isNull);
    a.ev({
      'type': 'system',
      'subtype': 'init',
      'model': 'claude-opus-5-5',
      'permissionMode': 'plan',
    });
    a.ev({
      'type': 'assistant',
      'message': {
        'role': 'assistant',
        'model': 'claude-opus-5-5',
        'usage': {'input_tokens': 1, 'cache_read_input_tokens': 55999},
        'content': [
          {'type': 'text', 'text': 'ok'},
        ],
      },
    });
    a.ev({
      'type': 'rate_limit_event',
      'rate_limit_info': {
        'status': 'allowed',
        'unifiedWindows': {
          'five_hour': {'utilization': 0.9, 'resetsAt': 1797083400},
        },
      },
    });
    a.ev({
      'type': 'result',
      'subtype': 'success',
      'total_cost_usd': 0.42,
      'usage': {'input_tokens': 5, 'output_tokens': 7},
      'modelUsage': {
        'claude-opus-5-5': {'contextWindow': 1000000},
      },
    });
    a.ev({
      'type': 'system',
      'subtype': 'status',
      'permissionMode': 'bypassPermissions',
    });
    await a.flush();
    expect(chat.modelId, 'claude-opus-5-5');
    expect(chat.permission, ChatPermission.bypass);
    expect(chat.context!.tokens, 56000);
    expect(chat.context!.window, 1000000);
    expect(chat.costUsd, 0.42);
    expect(chat.tokensIn, 5);
    expect(chat.tokensOut, 7);
    expect(chat.quota!.windows.single.percent.round(), 90);
    chat.dispose();
  });

  test('a change of mode, model or effort goes to the relay as a control '
      'request with this device\'s id, and what the relay announces is '
      'kept for every device', () async {
    final (chat, a, _) = await _open();
    expect(chat.canChange, isTrue);
    expect(chat.setPermission(ChatPermission.plan), isTrue);
    expect(chat.setModel('haiku'), isTrue);
    expect(chat.setEffort('xhigh'), isTrue);
    // Not a model this app offers, not a level it knows: nothing is sent.
    expect(chat.setModel('x; touch pwned'), isFalse);
    expect(chat.setModel('default'), isFalse);
    expect(chat.setEffort('turbo'), isFalse);
    expect(a.written.map((l) => l['request']), [
      {'subtype': 'set_permission_mode', 'mode': 'plan'},
      {'subtype': 'set_model', 'model': 'haiku'},
      {
        'subtype': 'apply_flag_settings',
        'settings': {'effortLevel': 'xhigh'},
      },
    ]);
    final ids = a.written.map((l) => l['request_id'] as String).toList();
    expect(ids.toSet(), hasLength(3));
    expect(ids.every((id) => id.startsWith('jeansh-mac-')), isTrue);

    // Another device's change reaches this one through the log.
    a.logged('settings_changed', {'by': 'tablet', 'model': 'sonnet'});
    a.logged('settings_changed', {
      'by': 'tablet',
      'permission_mode': 'auto',
      'effort': 'low',
    });
    await a.flush();
    expect(chat.modelAlias, 'sonnet');
    expect(chat.effort, 'low');
    expect(chat.permission, ChatPermission.auto);
    chat.dispose();
  });

  test(
    'Bypass is the relay\'s own restart line, never a live request',
    () async {
      final (chat, a, _) = await _open();
      expect(chat.setPermission(ChatPermission.bypass), isTrue);
      expect(a.written.single, {
        'type': 'jeansh_restart',
        'permission_mode': 'bypassPermissions',
      });
      chat.dispose();
    },
  );

  test('a change Claude refuses is said, and one it takes is not', () async {
    final (chat, a, _) = await _open();
    chat.setPermission(ChatPermission.auto);
    chat.setEffort('high');
    final ids = a.written.map((l) => l['request_id'] as String).toList();
    a.ev({
      'type': 'control_response',
      'response': {
        'subtype': 'error',
        'request_id': ids[0],
        'error': 'Cannot set permission mode to auto',
      },
    });
    a.ev({
      'type': 'control_response',
      'response': {'subtype': 'success', 'request_id': ids[1]},
    });
    await a.flush();
    final notices = chat.entries.whereType<ChatNotice>().toList();
    expect(notices, hasLength(1));
    expect(
      notices.single.text,
      'The mode was not changed: Cannot set permission mode to auto',
    );
    expect(notices.single.failed, isTrue);
    expect(chat.permission, isNull);
    chat.dispose();
  });

  test('a rejected change from the relay is a notice', () async {
    final (chat, a, _) = await _open();
    a.relay('rejected', {'reason': 'a turn is in progress'});
    await a.flush();
    expect(chat.entries.last, isA<ChatNotice>());
    chat.dispose();
  });

  test('nothing can be changed while the attach is down', () async {
    final attach = _Attach();
    final chat = AgentChat(
      open: (_) async => attach.channel,
      ws: 'blur',
      tab: 'svc-main',
      device: 'mac',
      reconnectDelay: const Duration(days: 1),
    );
    expect(chat.canChange, isFalse);
    chat.dispose();
  });
}
