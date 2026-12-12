import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/history/query_history.dart';
import 'package:sshbox/src/db/redis.dart';
import 'package:sshbox/src/db/redis_ops.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart' hide SqlDialect;
import 'package:sshbox/src/security/app_lock.dart'
    show BiometricAuth, BiometricResult;
import 'package:sshbox/src/ui/db_safety_dialogs.dart';
import 'package:sshbox/src/ui/redis/redis_workspace.dart';
import 'package:sshbox/src/ui/tui.dart';

import 'tui_finders.dart';

class _Client implements RedisClient {
  _Client(this.ops);
  final _Ops ops;
  @override
  Future<Object?> command(List<String> args) async =>
      args.first == 'EXISTS' ? (ops.data.containsKey(args[1]) ? 1 : 0) : null;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// An in-memory keyspace: strings and one hash.
class _Ops extends RedisOps {
  _Ops() : super(_NoClient()) {
    // ignore: invalid_use_of_protected_member
  }
  final data = <String, String>{
    'user:1': 'string',
    'user:2': 'string',
    'user:3': 'string',
    'job:a': 'string',
    'plain': 'string',
    'h': 'hash',
  };
  final values = {'user:1': '{"a":1}', 'plain': 'hello'};
  final executed = <List<List<String>>>[];
  final cliRan = <String>[];
  final unlinked = <String>[];

  @override
  RedisClient get client => _Client(this);

  @override
  Future<RedisPage<String>> scan({
    String cursor = '0',
    String match = '*',
    String? type,
    int count = 500,
  }) async => (
    cursor: '0',
    items: [
      for (final k in data.keys)
        if (redisMatch(match, k) &&
            (type == null || type.isEmpty || data[k] == type))
          k,
    ],
  );

  @override
  Future<List<String>> types(List<String> keys) async => [
    for (final k in keys) data[k] ?? 'none',
  ];

  @override
  Future<int> dbSize() async => data.length;

  @override
  Future<RedisKeyInfo> info(String key) async => (
    type: data[key] ?? 'none',
    ttlMs: key == 'plain' ? 90000 : null,
    bytes: 64,
    length: 5,
  );

  @override
  Future<String?> getString(String key) async => values[key];

  @override
  Future<RedisPage<(String, String)>> hashPage(
    String key, {
    String cursor = '0',
    String match = '*',
    int count = 100,
  }) async => (cursor: '0', items: [('name', 'ann'), ('age', '3')]);

  @override
  Future<List<Object?>> exec(List<List<String>> commands) async {
    executed.add(commands);
    return const [];
  }

  @override
  Future<String> cli(String line) async {
    cliRan.add(line);
    return '"pong"';
  }

  @override
  Future<List<String>> commandNames() async => [
    'get',
    'getrange',
    'hget',
    'hgetall',
    'keys',
  ];

  @override
  Future<List<String>> keysMatching(
    String match, {
    String? type,
    int limit = 1 << 30,
    bool Function()? cancelled,
    void Function(int found)? onProgress,
  }) async => [
    for (final k in data.keys)
      if (redisMatch(match, k)) k,
  ]..sort();

  @override
  Future<int> unlink(
    List<String> keys, {
    int batch = 100,
    bool Function()? cancelled,
    void Function(int done)? onProgress,
  }) async {
    unlinked.addAll(keys);
    return keys.length;
  }
}

class _Bio implements BiometricAuth {
  @override
  Future<bool> available() async => false;
  @override
  Future<BiometricResult> authenticate(String reason) async =>
      BiometricResult.unavailable;
}

class _NoClient implements RedisClient {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Gate implements DbSafetyGate {
  _Gate();
  bool allow = true;
  final checked = <List<String>>[];
  final bulk = <int?>[];

  @override
  DbConnection get connection =>
      DbConnection(id: 'c', kind: DbKind.redis, hostId: 'h', port: 6379);
  @override
  DbSafety get safety => const DbSafety();
  @override
  Future<GateResult> check(
    List<PlannedCommand> commands, {
    int? affectedRows,
  }) async {
    checked.add([for (final c in commands) c.text]);
    bulk.addAll([for (final c in commands) c.bulkCount]);
    return allow
        ? GateResult.ok
        : const GateResult(GateOutcome.blockedReadOnly, 'Read-only');
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

Future<void> _pump(
  WidgetTester tester,
  _Ops ops,
  _Gate gate, {
  QueryHistory? history,
}) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: RedisWorkspace(ops: ops, gate: gate, history: history),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// What the app put on the clipboard, newest last.
List<String> _captureClipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return copied;
}

/// One key of [type] holding one entry, for a row's Copy.
class _One extends _Ops {
  _One(String type) {
    data
      ..clear()
      ..['k'] = type;
  }

  @override
  Future<RedisPage<String>> setPage(
    String key, {
    String cursor = '0',
    String match = '*',
    int count = 100,
  }) async => (cursor: '0', items: ['m1']);

  @override
  Future<List<String>> listRange(String key, int start, int count) async => [
    'v0',
  ];

  @override
  Future<List<(String, String)>> zsetRange(
    String key,
    int start,
    int count,
  ) async => [('m1', '1.5')];
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('keys fold into a tree with count and share, a key opens its '
      'header', (tester) async {
    final ops = _Ops();
    await _pump(tester, ops, _Gate());
    expect(find.text('user'), findsOneWidget);
    expect(find.text('3 · 50%'), findsOneWidget);
    expect(find.text('job'), findsOneWidget);
    expect(find.text('user:1'), findsNothing);
    await tester.tap(find.text('user'));
    await tester.pumpAndSettle();
    expect(find.text('1'), findsOneWidget);
    // A key at the top: the header shows type, TTL, size, length.
    await tester.tap(find.text('plain'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('1 min 30 s', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('64 B', findRichText: true), findsOneWidget);
    // List view, no folders.
    await tester.tap(findTuiButton('Tree'));
    await tester.pumpAndSettle();
    expect(find.text('user:1'), findsOneWidget);
    expect(find.text('3 · 50%'), findsNothing);
  });

  testWidgets('a string edit waits for Save, then SET … KEEPTTL goes through '
      'the gate; a refusal sends nothing', (tester) async {
    final ops = _Ops();
    final gate = _Gate();
    await _pump(tester, ops, gate);
    await tester.tap(find.text('plain'));
    await tester.pumpAndSettle();
    expect(find.text('1 unsaved change'), findsNothing);
    await tester.enterText(find.byType(TextField).last, 'bye');
    await tester.pumpAndSettle();
    expect(find.text('1 unsaved change'), findsOneWidget);
    expect(ops.executed, isEmpty);

    gate.allow = false;
    await tester.tap(findTuiButton('Save'));
    await tester.pumpAndSettle();
    expect(gate.checked.single, ['SET plain bye KEEPTTL']);
    expect(ops.executed, isEmpty);
    expect(find.text('1 unsaved change'), findsOneWidget);

    gate.allow = true;
    await tester.tap(findTuiButton('Save'));
    await tester.pumpAndSettle();
    expect(ops.executed.single, [
      ['SET', 'plain', 'bye', 'KEEPTTL'],
    ]);
    expect(find.text('1 unsaved change'), findsNothing);
  });

  testWidgets('a hash edit, delete and add are pending commands', (
    tester,
  ) async {
    final ops = _Ops();
    await _pump(tester, ops, _Gate());
    await tester.tap(find.text('h'));
    await tester.pumpAndSettle();
    expect(find.text('ann'), findsOneWidget);
    // Edit a value.
    await tester.tap(find.text('ann'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'bob');
    await tester.tap(findTuiButton('Set'));
    await tester.pumpAndSettle();
    // Delete the age row.
    await tester.tap(find.text('age'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('2 unsaved changes'), findsOneWidget);
    expect(ops.executed, isEmpty);
    await tester.tap(findTuiButton('Save'));
    await tester.pumpAndSettle();
    expect(ops.executed.single, [
      ['HSET', 'h', 'name', 'bob'],
      ['HDEL', 'h', 'age'],
    ]);
  });

  testWidgets('the CLI completes with Tab, remembers with ↑, asks before KEYS, '
      'and keeps reads in the history', (tester) async {
    final ops = _Ops();
    final gate = _Gate();
    final history = InMemoryQueryHistory();
    await _pump(tester, ops, gate, history: history);
    await tester.tap(find.text('CLI'));
    await tester.pumpAndSettle();
    final box = find.byType(TextField).last;
    await tester.enterText(box, 'hgeta');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(tester.widget<TextField>(box).controller!.text, 'HGETALL ');
    await tester.enterText(box, 'ge');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(tester.widget<TextField>(box).controller!.text, 'GET');

    await tester.enterText(box, 'GET plain');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    expect(ops.cliRan, ['GET plain']);
    expect(find.text('"pong"'), findsOneWidget);
    expect(gate.checked, isEmpty); // a read needs no gate
    expect((await history.entries()).single.command, 'GET plain');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(tester.widget<TextField>(box).controller!.text, 'GET plain');

    // A write goes to the gate and is not double-logged here.
    await tester.enterText(box, 'SET a b');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    expect(gate.checked.single, ['SET a b']);
    expect(ops.cliRan.last, 'SET a b');
    expect(await history.entries(), hasLength(1));

    // KEYS: asked first. No, and nothing runs; yes, and it does.
    await tester.enterText(box, 'KEYS *');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    expect(find.text('KEYS BLOCKS THE SERVER'), findsOneWidget);
    await tester.tap(findTuiButton('cancel'));
    await tester.pumpAndSettle();
    expect(ops.cliRan, isNot(contains('KEYS *')));
    await tester.enterText(box, 'KEYS *');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Run KEYS'));
    await tester.pumpAndSettle();
    expect(ops.cliRan, contains('KEYS *'));
  });

  testWidgets('the CLI box takes typing again, with no tap, after a gate '
      'dialog is refused and after it is allowed', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final ops = _Ops();
      late BuildContext ctx;
      final gate = SafetyGate(
        connection: const DbConnection(
          id: 'c',
          kind: DbKind.redis,
          hostId: 'h',
          port: 6379,
          safety: DbSafety(env: DbEnvironment.staging, level: 3),
        ),
        label: 'Redis',
        prompter: DialogGatePrompter(() => ctx),
        biometrics: _Bio(),
        biometricsEnabled: () async => true,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              ctx = c;
              return Scaffold(
                body: RedisWorkspace(ops: ops, gate: gate),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('CLI'));
      await tester.pumpAndSettle();
      final box = find.byType(TextField).last;
      await tester.enterText(box, 'SET a b');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pumpAndSettle();
      await tester.tap(findTuiButton('cancel'));
      await tester.pumpAndSettle();
      expect(ops.cliRan, isEmpty);
      tester.testTextInput.enterText('SET a c');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(box).controller!.text, 'SET a c');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pumpAndSettle();
      await tester.tap(findTuiButton('send'));
      await tester.pumpAndSettle();
      expect(ops.cliRan, ['SET a c']);
      tester.testTextInput.enterText('GET a');
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(box).controller!.text, 'GET a');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('delete by pattern counts first, goes through the gate with the '
      'count, then unlinks; Cancel unlinks nothing', (tester) async {
    final ops = _Ops();
    final gate = _Gate();
    await _pump(tester, ops, gate);
    await tester.enterText(find.widgetWithText(TextField, '').first, 'user:*');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete keys matching…'));
    await tester.pumpAndSettle();
    expect(find.text('DELETE 3 KEYS?'), findsOneWidget);
    // Cancel: nothing asked, nothing deleted.
    await tester.tap(findTuiButton('cancel'));
    await tester.pumpAndSettle();
    expect(gate.checked, isEmpty);
    expect(ops.unlinked, isEmpty);

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete keys matching…'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Continue'));
    await tester.pumpAndSettle();
    expect(gate.checked.single.single, startsWith('UNLINK'));
    expect(gate.bulk.single, 3);
    expect(ops.unlinked, ['user:1', 'user:2', 'user:3']);
  });

  testWidgets('New key refuses a name that exists, and creates with a TTL', (
    tester,
  ) async {
    final ops = _Ops();
    await _pump(tester, ops, _Gate());
    await tester.tap(find.byTooltip('New key'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), 'plain'); // exists
    await tester.enterText(fields.at(2), 'v');
    await tester.tap(findTuiButton('Create'));
    await tester.pumpAndSettle();
    expect(find.text('A key named plain already exists.'), findsOneWidget);
    expect(ops.executed, isEmpty);
    await tester.enterText(fields.at(0), 'fresh');
    await tester.enterText(fields.at(1), '5m');
    await tester.tap(findTuiButton('Create'));
    await tester.pumpAndSettle();
    expect(ops.executed.single, [
      ['SET', 'fresh', 'v'],
      ['EXPIRE', 'fresh', '300'],
    ]);
  });

  testWidgets(
    'the header edits the TTL, renames and deletes through the gate',
    (tester) async {
      final ops = _Ops();
      final gate = _Gate();
      await _pump(tester, ops, gate);
      await tester.tap(find.text('plain'));
      await tester.pumpAndSettle();

      await tester.tap(find.textContaining('1 min 30 s', findRichText: true));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '2h');
      await tester.tap(findTuiButton('Set'));
      await tester.pumpAndSettle();
      expect(gate.checked.last, ['EXPIRE plain 7200']);

      // A TTL that is no time sends nothing.
      final before = ops.executed.length;
      await tester.tap(find.textContaining('1 min 30 s', findRichText: true));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'soon');
      await tester.tap(findTuiButton('Set'));
      await tester.pumpAndSettle();
      expect(ops.executed.length, before);

      // Rename onto a key that exists is refused.
      await tester.tap(find.byTooltip('Rename'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'h');
      await tester.tap(findTuiButton('Rename'));
      await tester.pumpAndSettle();
      expect(
        gate.checked.where((c) => c.first.startsWith('RENAMENX')),
        isEmpty,
      );

      await tester.tap(find.byTooltip('Delete key'));
      await tester.pumpAndSettle();
      expect(gate.checked.last, ['DEL plain']);
      expect(ops.executed.last, [
        ['DEL', 'plain'],
      ]);
      expect(find.text('plain'), findsNothing);
    },
  );

  testWidgets('Save now writes one edited value at once through the gate; a '
      'refusal sends nothing and leaves it pending', (tester) async {
    final ops = _Ops();
    final gate = _Gate();
    await _pump(tester, ops, gate);
    await tester.tap(find.text('h'));
    await tester.pumpAndSettle();

    // Refused (read-only): checked, not sent, still pending.
    gate.allow = false;
    await tester.tap(find.text('ann'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'bob');
    await tester.tap(findTuiButton('Save now'));
    await tester.pumpAndSettle();
    expect(gate.checked.last, ['HSET h name bob']);
    expect(ops.executed, isEmpty);
    expect(find.text('1 unsaved change'), findsOneWidget);

    // Allowed: Enter in the editor is Save now.
    gate.allow = true;
    await tester.tap(find.text('bob'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'cy');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(ops.executed.single, [
      ['HSET', 'h', 'name', 'cy'],
    ]);

    // With another change already pending there is no Save now.
    await tester.tap(find.text('age'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3'));
    await tester.pumpAndSettle();
    expect(findTuiButton('Save now'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '4');
    await tester.tap(findTuiButton('Set'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ann'));
    await tester.pumpAndSettle();
    expect(findTuiButton('Save now'), findsNothing);
  });

  testWidgets('a string edit offers Save now beside the format row', (
    tester,
  ) async {
    final ops = _Ops();
    final gate = _Gate()..allow = false;
    await _pump(tester, ops, gate);
    await tester.tap(find.text('plain'));
    await tester.pumpAndSettle();
    expect(findTuiButton('Save now'), findsNothing);
    await tester.enterText(find.byType(TextField).last, 'bye');
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Save now'));
    await tester.pumpAndSettle();
    expect(gate.checked.single, ['SET plain bye KEEPTTL']);
    expect(ops.executed, isEmpty);
    gate.allow = true;
    await tester.tap(findTuiButton('Save now'));
    await tester.pumpAndSettle();
    expect(ops.executed.single, [
      ['SET', 'plain', 'bye', 'KEEPTTL'],
    ]);
  });

  testWidgets('a string value copies, and a copy is never made unasked', (
    tester,
  ) async {
    final copied = _captureClipboard(tester);
    await _pump(tester, _Ops(), _Gate());
    await tester.tap(find.text('plain'));
    await tester.pumpAndSettle();
    expect(copied, isEmpty);
    await tester.tap(find.byTooltip('Copy value'));
    await tester.pumpAndSettle();
    expect(copied, hasLength(1));
    expect(copied.single, isNotEmpty);
  });

  for (final (type, shown, expected) in [
    ('hash', 'ann', {'field': 'name', 'value': 'ann'}),
    ('list', 'v0', {'index': 0, 'value': 'v0'}),
    ('set', 'm1', {'member': 'm1'}),
    ('zset', 'm1', {'member': 'm1', 'score': 1.5}),
  ]) {
    testWidgets('a $type row copies as JSON from its menu', (tester) async {
      final copied = _captureClipboard(tester);
      await _pump(tester, _One(type), _Gate());
      await tester.tap(find.text('k'));
      await tester.pumpAndSettle();
      expect(copied, isEmpty);
      await tester.longPress(find.text(shown));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy row'));
      await tester.pumpAndSettle();
      expect(jsonDecode(copied.single), expected);
      // Nothing was edited or sent by it.
      expect(find.textContaining('unsaved'), findsNothing);
    });
  }
}
