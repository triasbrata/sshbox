import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/agent/agent_search.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/agent/agent_palette.dart';
import 'package:sshbox/src/ui/tui.dart';

/// A fake `jeansh-agent search`: one run per command, lines pushed by hand.
class _Run {
  _Run(this.command);
  final String command;
  final out = StreamController<Uint8List>();
  bool closed = false;

  CommandChannel get channel =>
      (output: out.stream, write: (_) {}, close: () => closed = true);

  void hit(
    String ws,
    String tab,
    String snippet, {
    List<List<int>>? match,
  }) => out.add(
    utf8.encode(
      '${jsonEncode({
        'ws': ws,
        'ws_name': ws.toUpperCase(),
        'project': 'svc',
        'project_name': 'svc-auth',
        'tab': tab,
        'tab_name': tab,
        'session': 's',
        'path': '/x',
        'uuid': 'u-$tab',
        'role': 'assistant',
        'time': DateTime.now().toUtc().subtract(const Duration(minutes: 5)).toIso8601String(),
        'snippet': snippet,
        'match': match ?? [
              [0, 3],
            ],
      })}\n',
    ),
  );
  void done({bool truncated = false}) => out.add(
    utf8.encode(
      '${jsonEncode({'done': true, 'scanned': 3, 'truncated': truncated})}\n',
    ),
  );
}

class _Host {
  final runs = <_Run>[];
  Future<CommandChannel> open(String command) async {
    final run = _Run(command);
    runs.add(run);
    return run.channel;
  }
}

Future<void> _debounce(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump(const Duration(milliseconds: 20));
}

Widget _host(Widget Function(BuildContext) open) => MaterialApp(
  theme: jeanshTheme(TermulPalette.paper),
  home: Builder(builder: open),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('AgentSearch', () {
    test(
      'asks the host once after the typing pauses, quoting the query',
      () async {
        final host = _Host();
        final search = AgentSearch(host.open);
        search.query('x');
        search.query("don't \$(touch p) -rf");
        expect(host.runs, isEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 260));
        expect(host.runs, hasLength(1));
        final c = host.runs.single.command;
        expect(c, contains('search --limit 50 -- '));
        expect(c, contains(r"""'don'\''t $(touch p) -rf'"""));
        search.dispose();
      },
    );

    test(
      'hits show as they come, with highlights; done ends the search',
      () async {
        final host = _Host();
        final search = AgentSearch(host.open);
        search.query('exp');
        await Future<void>.delayed(const Duration(milliseconds: 260));
        final run = host.runs.single;
        run.hit(
          'blur',
          'backend',
          'export batch',
          match: [
            [0, 3],
            [99, 120], // outside the snippet: dropped
          ],
        );
        await Future<void>.delayed(Duration.zero);
        expect(search.state.searching, isTrue);
        expect(search.state.hits.single.match, [(0, 3)]);
        run.done(truncated: true);
        await Future<void>.delayed(Duration.zero);
        expect(search.state.searching, isFalse);
        expect(search.state.truncated, isTrue);
        expect(search.state.hits.single.where, 'BLUR › svc-auth › backend');
        search.dispose();
      },
    );

    test(
      'a cancelled run is closed and nothing it says afterwards is shown',
      () async {
        final host = _Host();
        final search = AgentSearch(host.open);
        search.query('old');
        await Future<void>.delayed(const Duration(milliseconds: 260));
        final first = host.runs.single;
        search.query('new');
        expect(first.closed, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 260));
        expect(host.runs, hasLength(2));
        // The old run still talks, as a closing channel may: not shown.
        first.hit('blur', 'stale', 'stale hit');
        first.done();
        host.runs[1].hit('blur', 'fresh', 'fresh hit');
        host.runs[1].done();
        await Future<void>.delayed(Duration.zero);
        expect([for (final h in search.state.hits) h.tab], ['fresh']);
        expect(search.state.query, 'new');
        search.dispose();
      },
    );

    test('an empty query stops the run and shows nothing', () async {
      final host = _Host();
      final search = AgentSearch(host.open);
      search.query('abc');
      await Future<void>.delayed(const Duration(milliseconds: 260));
      search.query('   ');
      expect(host.runs.single.closed, isTrue);
      expect(search.state.query, '');
      expect(search.state.hits, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(host.runs, hasLength(1));
      search.dispose();
    });

    test('an error line and an unreadable line are handled', () async {
      final host = _Host();
      final search = AgentSearch(host.open);
      search.query('q');
      await Future<void>.delayed(const Duration(milliseconds: 260));
      host.runs.single.out.add(utf8.encode('not json\n'));
      host.runs.single.out.add(utf8.encode('{"error":"search: nope"}\n'));
      await Future<void>.delayed(Duration.zero);
      expect(search.state.error, 'search: nope');
      search.dispose();
    });
  });

  test('recent agents are kept newest first, once each, per host', () async {
    final recent = AgentRecent('h1', keep: 3);
    await recent.touch('a', 't1');
    await recent.touch('a', 't2');
    await recent.touch('b', 't3');
    await recent.touch('a', 't1');
    await recent.touch('c', 't4');
    expect(
      [for (final r in await recent.load()) '${r.ws}/${r.tab}'],
      ['c/t4', 'a/t1', 'b/t3'],
    );
    expect(await AgentRecent('h2').load(), isEmpty);
  });

  group('the palette', () {
    Future<(AgentSearch, _Host, ValueNotifier<PaletteChoice?>)> open(
      WidgetTester tester, {
      List<PaletteRecent> recent = const [],
    }) async {
      final host = _Host();
      final search = AgentSearch(host.open);
      final choice = ValueNotifier<PaletteChoice?>(null);
      await tester.pumpWidget(
        _host(
          (context) => TextButton(
            onPressed: () async => choice.value = await showAgentPalette(
              context,
              search: search,
              recent: recent,
            ),
            child: const Text('open'),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return (search, host, choice);
    }

    testWidgets('typing, Down and Enter choose the second hit; the message '
        'uuid goes with it', (tester) async {
      final (search, host, choice) = await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'exp',
      );
      await _debounce(tester);
      host.runs.single
        ..hit('blur', 'one', 'export one')
        ..hit('blur', 'two', 'export two')
        ..done();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.textContaining('BLUR › svc-auth › one'), findsOneWidget);
      expect(find.textContaining('5 min ago'), findsNWidgets(2));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(choice.value, (ws: 'blur', tab: 'two', uuid: 'u-two'));
      search.dispose();
    });

    testWidgets('a click chooses a row; Escape closes with no choice', (
      tester,
    ) async {
      final (search, host, choice) = await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'exp',
      );
      await _debounce(tester);
      host.runs.single
        ..hit('blur', 'one', 'export one')
        ..done();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(choice.value, isNull);
      expect(find.byKey(const ValueKey('palette-field')), findsNothing);

      // Again, and a tap this time.
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'exp',
      );
      await _debounce(tester);
      host.runs.last
        ..hit('blur', 'one', 'export one')
        ..done();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.tap(find.byKey(const ValueKey('palette-row-0')));
      await tester.pumpAndSettle();
      expect(choice.value, (ws: 'blur', tab: 'one', uuid: 'u-one'));
      search.dispose();
    });

    testWidgets('with nothing typed it lists the recent agents, and Enter '
        'opens the first, with no message to scroll to', (tester) async {
      final (search, host, choice) = await open(
        tester,
        recent: const [
          PaletteRecent(
            ws: 'blur',
            tab: 'media-ui',
            where: 'blurface › media › ui',
            status: 'sleeping',
          ),
          PaletteRecent(
            ws: 'blur',
            tab: 'svc-main',
            where: 'blurface › svc › main',
          ),
        ],
      );
      expect(find.text('RECENT'), findsOneWidget);
      expect(find.text('blurface › media › ui'), findsOneWidget);
      // No search ran for it.
      expect(host.runs, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(choice.value, (ws: 'blur', tab: 'media-ui', uuid: null));
      search.dispose();
    });

    testWidgets('a meta hit has no message to scroll to', (tester) async {
      final (search, host, choice) = await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'opus',
      );
      await _debounce(tester);
      host.runs.single.out.add(
        utf8.encode(
          '${jsonEncode({'ws': 'blur', 'tab': 'one', 'role': 'meta', 'uuid': '', 'snippet': 'blur › svc › one', 'match': []})}\n',
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(choice.value, (ws: 'blur', tab: 'one', uuid: null));
      search.dispose();
    });

    testWidgets('no match says so; a search in progress says so', (
      tester,
    ) async {
      final (search, host, _) = await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('palette-field')),
        'zzz',
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text('Searching…'), findsOneWidget);
      await _debounce(tester);
      host.runs.single.done();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.text('No match.'), findsOneWidget);
      expect(find.text('Searching…'), findsNothing);
      search.dispose();
    });
  });
}
