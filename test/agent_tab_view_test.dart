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

Widget _view(AgentChat chat) {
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
      expect(
        wire.written.single['message']['content'][0]['text'],
        'run the tests',
      );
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
}
