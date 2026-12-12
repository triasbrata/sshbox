import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/agent/workspace.dart';
import 'package:sshbox/src/chat/claude_chat.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/agent/agent_tab_view.dart';
import 'package:sshbox/src/ui/tui.dart';

const _host = HostProfile(
  id: 'box',
  label: 'dev box',
  host: 'box.example',
  username: 'me',
);

class _Wire {
  final out = StreamController<Uint8List>();
  final written = <Map<String, dynamic>>[];
  int seq = 0;

  CommandChannel get channel => (
    output: out.stream,
    write: (data) {
      for (final l in utf8.decode(data).split('\n')) {
        if (l.trim().isNotEmpty) written.add(jsonDecode(l));
      }
    },
    close: () {},
  );

  void ev(Map<String, dynamic> ev) =>
      out.add(utf8.encode('${jsonEncode({'seq': ++seq, 'ev': ev})}\n'));
  void relay(String kind, [Map<String, dynamic> more = const {}]) => out.add(
    utf8.encode(
      '${jsonEncode({
        'seq': 0,
        'ev': {'relay': kind, ...more},
      })}\n',
    ),
  );
}

Future<(AgentChat, _Wire)> _chat() async {
  final wire = _Wire();
  final chat = AgentChat(
    open: (_) async => wire.channel,
    ws: 'w',
    tab: 'p-main',
    device: 'mac',
    reconnectDelay: const Duration(days: 1),
  );
  await chat.connect();
  wire.relay('attached');
  wire.relay('live');
  return (chat, wire);
}

Widget _view(AgentChat chat, {String? reveal, VoidCallback? onRevealed}) {
  final session = SessionManager().create(_host);
  const project = AgentProject(id: 'p', name: 'svc', path: '/srv/svc');
  const tab = AgentTab(id: 'p-main', name: 'main');
  return MaterialApp(
    theme: jeanshTheme(TermulPalette.paper),
    home: Scaffold(
      body: AgentTabView(
        tabContext: AgentTabContext(
          session: session,
          workspace: const Workspace(
            id: 'w',
            name: 'w',
            projects: [
              AgentProject(id: 'p', name: 'svc', path: '/srv/svc', tabs: [tab]),
            ],
          ),
          project: project,
          tab: tab,
          chat: chat,
          revealUuid: reveal,
          onRevealed: onRevealed,
        ),
      ),
    ),
  );
}

void _big(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1200, 900);
  addTearDown(tester.view.reset);
}

Map<String, dynamic> _ask(String id) => {
  'type': 'control_request',
  'request_id': id,
  'request': {
    'subtype': 'can_use_tool',
    'tool_name': 'Bash',
    'input': {'command': 'git push origin feature/export'},
    'tool_use_id': 'c-$id',
  },
};

void main() {
  testWidgets('an answer with a heading, a table and code is drawn as them; '
      'the markers are gone', (tester) async {
    _big(tester);
    final (chat, wire) = await _chat();
    await tester.pumpWidget(_view(chat));
    wire.ev({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'text',
            'text':
                '# Export plan\n\n| File | Change |\n|---|---|\n'
                '| export.rs | +42 |\n\n```rust\nfn go() {}\n```\n',
          },
        ],
      },
    });
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(find.text('Export plan'), findsOneWidget);
    expect(find.text('# Export plan'), findsNothing);
    expect(find.text('export.rs'), findsOneWidget);
    expect(find.byType(Table), findsOneWidget);
    expect(find.textContaining('fn go() {}'), findsOneWidget);
    expect(find.textContaining('```'), findsNothing);
    chat.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Allow writes one line, the card then says Allowed and offers '
      'nothing more', (tester) async {
    _big(tester);
    final (chat, wire) = await _chat();
    await tester.pumpWidget(_view(chat));
    wire.ev(_ask('r1'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Permission needed'), findsOneWidget);
    expect(
      find.textContaining('git push origin feature/export'),
      findsOneWidget,
    );
    // Only Allow and Deny: nothing that grants it for good.
    expect(
      find.bySemanticsLabel(RegExp('always', caseSensitive: false)),
      findsNothing,
    );
    expect(find.text('Allow'), findsNothing); // drawn in capitals by termul
    await tester.tap(find.bySemanticsLabel('Allow'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(wire.written, hasLength(1));
    expect(find.text('Allowed'), findsOneWidget);
    expect(find.bySemanticsLabel('Allow'), findsNothing);
    expect(find.bySemanticsLabel('Deny'), findsNothing);
    expect(wire.written, hasLength(1));
    chat.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('answered on another device: the card closes, shows where, and '
      'its buttons are gone; we write nothing', (tester) async {
    _big(tester);
    final (chat, wire) = await _chat();
    await tester.pumpWidget(_view(chat));
    wire.ev(_ask('r2'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.bySemanticsLabel('Deny'), findsOneWidget);
    wire.ev({'relay': 'answered', 'request_id': 'r2', 'by': 'tablet'});
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Answered on tablet'), findsOneWidget);
    expect(find.bySemanticsLabel('Allow'), findsNothing);
    expect(find.bySemanticsLabel('Deny'), findsNothing);
    expect(wire.written, isEmpty);
    chat.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('two devices see the same ask; the first answer wins and the '
      'card closes on both', (tester) async {
    _big(tester);
    final (a, wireA) = await _chat();
    final (b, wireB) = await _chat();
    // The host's relay, in miniature: one answer per request.
    final answered = <String>{};
    void host(_Wire from, _Wire other, String label) {
      for (final line in from.written) {
        final id = (line['response'] as Map)['request_id'] as String;
        if (answered.add(id)) {
          final ev = {'relay': 'answered', 'request_id': id, 'by': label};
          wireA.ev(ev);
          wireB.ev(ev);
        } else {
          from.relay('dropped_answer', {'request_id': id});
        }
      }
      from.written.clear();
    }

    await tester.pumpWidget(_view(a));
    final ask = _ask('r3');
    wireA.ev(ask);
    wireB.ev(ask);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    final cardA = a.entries.single as ChatPermissionRequest;
    final cardB = b.entries.single as ChatPermissionRequest;
    expect(cardA.pending && cardB.pending, isTrue);

    // Device B answers first.
    expect(b.deny(cardB), isTrue);
    host(wireB, wireA, 'tablet');
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(cardA.state, PermissionState.answeredElsewhere);
    expect(cardA.answeredBy, 'tablet');
    expect(cardB.state, PermissionState.denied);
    expect(find.text('Answered on tablet'), findsOneWidget);
    // A is too late: its button is gone, and a forced answer writes nothing.
    expect(a.allow(cardA), isFalse);
    expect(wireA.written, isEmpty);
    a.dispose();
    b.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'typing a message and Send writes it; a message needs an attach',
    (tester) async {
      _big(tester);
      final (chat, wire) = await _chat();
      await tester.pumpWidget(_view(chat));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.enterText(find.byType(EditableText), 'run the tests');
      await tester.tap(find.bySemanticsLabel('Send'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(wire.written, hasLength(1));
      expect(wire.written.single['message']['content'], 'run the tests');
      // Nothing shows until the host echoes it.
      expect(find.text('run the tests'), findsNothing);
      wire.ev({'relay': 'user', 'by': 'mac', 'message': wire.written.single});
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('run the tests'), findsWidgets);
      chat.dispose();
      await tester.pumpWidget(const SizedBox());
    },
  );

  group('scrolling to a message found by search', () {
    Map<String, dynamic> msg(int i) => {
      'type': 'assistant',
      'uuid': 'm$i',
      'message': {
        'content': [
          {'type': 'text', 'text': 'message number $i\n\nwith a second line'},
        ],
      },
    };

    testWidgets('a message far down a long conversation is scrolled to and '
        'flashed', (tester) async {
      _big(tester);
      final (chat, wire) = await _chat();
      for (var i = 0; i < 300; i++) {
        wire.ev(msg(i));
      }
      await tester.pump(const Duration(milliseconds: 50));
      var revealed = 0;
      await tester.pumpWidget(
        _view(chat, reveal: 'm40', onRevealed: () => revealed++),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(revealed, 1);
      expect(find.text('message number 40'), findsOneWidget);
      final box = tester.getRect(find.text('message number 40'));
      expect(box.top, greaterThan(0));
      expect(box.bottom, lessThan(900));
      // Flashed, then back to plain.
      final flash = find.byWidgetPredicate(
        (w) => w is Container && w.color != null && w.key is GlobalKey,
      );
      expect(flash, findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(
        find.byWidgetPredicate(
          (w) => w is Container && w.key is GlobalKey && w.color != null,
        ),
        findsNothing,
      );
      chat.dispose();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a message the relay no longer has is read from the transcript '
        'and scrolled to, a card still waiting kept', (tester) async {
      _big(tester);
      final wire = _Wire();
      final chat = AgentChat(
        open: (_) async => wire.channel,
        ws: 'w',
        tab: 'p-main',
        device: 'mac',
        sessionId: 'sess',
        reconnectDelay: const Duration(days: 1),
        history: (_) async => [
          for (var i = 0; i < 60; i++)
            jsonEncode({
              'type': 'assistant',
              'uuid': 'old$i',
              'message': {
                'content': [
                  {'type': 'text', 'text': 'old message $i'},
                ],
              },
            }),
        ],
      );
      await chat.connect();
      wire.relay('attached');
      wire.relay('live');
      wire.ev(msg(1));
      wire.ev(_ask('still-open'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(chat.entryOfUuid('old7'), isNull);
      await tester.pumpWidget(_view(chat, reveal: 'old7'));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(find.text('old message 7'), findsOneWidget);
      final cards = chat.entries.whereType<ChatPermissionRequest>().toList();
      expect(cards.single.pending, isTrue);
      chat.dispose();
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a message that is nowhere is not an error: nothing moves', (
      tester,
    ) async {
      _big(tester);
      final (chat, wire) = await _chat();
      wire.ev(msg(1));
      await tester.pump(const Duration(milliseconds: 50));
      var revealed = 0;
      await tester.pumpWidget(
        _view(chat, reveal: 'nope', onRevealed: () => revealed++),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(revealed, 1);
      expect(find.text('message number 1'), findsOneWidget);
      chat.dispose();
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('an agent opened without starting it offers Start, not a '
      'conversation', (tester) async {
    _big(tester);
    var started = 0;
    final session = SessionManager().create(_host);
    const tab = AgentTab(id: 'p-main', name: 'main');
    const project = AgentProject(id: 'p', name: 'svc', path: '/srv/svc');
    await tester.pumpWidget(
      MaterialApp(
        theme: jeanshTheme(TermulPalette.paper),
        home: Scaffold(
          body: AgentTabView(
            tabContext: AgentTabContext(
              session: session,
              workspace: const Workspace(
                id: 'w',
                name: 'w',
                projects: [project],
              ),
              project: project,
              tab: tab,
              chat: null,
              dormant: true,
              onStart: () => started++,
            ),
          ),
        ),
      ),
    );
    expect(find.text('This agent is not running.'), findsOneWidget);
    expect(find.byType(EditableText), findsNothing);
    await tester.tap(find.bySemanticsLabel('Start main'));
    expect(started, 1);
  });

  testWidgets('the mode chip changes the mode for the agent: a live request, '
      'and Bypass asks first and sends the relay\'s restart', (tester) async {
    _big(tester);
    final (chat, wire) = await _chat();
    await tester.pumpWidget(_view(chat));
    wire.ev({
      'type': 'system',
      'subtype': 'init',
      'model': 'claude-opus-5-5',
      'permissionMode': 'acceptEdits',
    });
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    Future<void> choose(String id) async {
      await tester.tap(find.byKey(const ValueKey('mode-chip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(ValueKey('choice-$id')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await choose('plan');
    expect(wire.written.single['request'], {
      'subtype': 'set_permission_mode',
      'mode': 'plan',
    });
    // Said by Claude's status event, for every device.
    wire.ev({'type': 'system', 'subtype': 'status', 'permissionMode': 'plan'});
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Plan'), findsOneWidget);

    // Bypass: Cancel sends nothing, Turn on sends the relay's restart.
    await choose('bypass');
    expect(find.text('TURN ON BYPASS?'), findsOneWidget);
    await tester.tap(find.text('CANCEL'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(wire.written, hasLength(1));
    await choose('bypass');
    await tester.tap(find.text('TURN ON BYPASS'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(wire.written.last, {
      'type': 'jeansh_restart',
      'permission_mode': 'bypassPermissions',
    });
    chat.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the info chip picks the model and the effort for the agent', (
    tester,
  ) async {
    _big(tester);
    final (chat, wire) = await _chat();
    await tester.pumpWidget(_view(chat));
    wire.ev({
      'type': 'system',
      'subtype': 'init',
      'model': 'claude-opus-5-5',
      'permissionMode': 'default',
    });
    await tester.pump(const Duration(milliseconds: 100));
    Future<void> pick(String row, String id) async {
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(ValueKey('detail-$row')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(ValueKey('choice-$id')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await pick('Model', 'haiku');
    await pick('Effort', 'high');
    expect(wire.written.map((l) => (l['request'] as Map)['subtype']), [
      'set_model',
      'apply_flag_settings',
    ]);
    wire.relay('settings_changed', {'model': 'haiku', 'effort': 'high'});
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('high'), findsOneWidget);
    chat.dispose();
    await tester.pumpWidget(const SizedBox());
  });
}
