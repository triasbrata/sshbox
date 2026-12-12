import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart' show DbConnection, DbKind;
import 'package:sshbox/src/db/history/query_history.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart' hide SqlDialect;
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/wire.dart' show DbException;
import 'package:sshbox/src/ui/db_safety_dialogs.dart';
import 'package:sshbox/src/ui/sql/sql_editor.dart';
import 'package:sshbox/src/ui/toast.dart';
import 'package:sshbox/src/ui/tui.dart';

import 'db_safety/fakes.dart' show FakeBiometrics;

/// Answers each statement with one row naming it, refuses any holding FORM,
/// and keeps what it was asked.
class _Engine implements SqlEngine {
  _Engine({this.dialect = SqlDialect.postgres});

  @override
  final SqlDialect dialect;
  final runs = <String>[];
  var cancels = 0;

  @override
  Future<List<SqlResultSet>> run(String sql, {int maxRows = 1000}) async {
    runs.add(sql);
    if (sql.contains('FORM')) {
      throw const DbException('ERROR: syntax error at or near "FORM"');
    }
    if (sql.startsWith('UPDATE')) {
      return [const SqlResultSet(note: 'UPDATE 3', affected: 3)];
    }
    return [
      SqlResultSet(
        columns: ['q', 'n'],
        rows: [
          [sql, '1'],
          ['b', null],
        ],
      ),
    ];
  }

  @override
  Future<List<SqlRelation>> relations({String? schema}) async => [
    const SqlRelation(schema: 'public', name: 'people'),
  ];

  @override
  Future<SqlTableInfo> describe(String schema, String table) async =>
      SqlTableInfo(
        schema: schema,
        name: table,
        columns: const [
          SqlColumnInfo(name: 'id', type: 'int'),
          SqlColumnInfo(name: 'full_name', type: 'text'),
        ],
      );

  @override
  Future<void> runInTransaction(List<String> statements) async {}
  @override
  Future<String> serverVersion() async => '16';
  @override
  Future<List<String>> schemas() async => ['public'];
  @override
  Future<String> explain(String sql, {bool analyze = false}) async => '';
  @override
  bool get canCancel => true;
  @override
  Future<void> cancel() async => cancels++;
  @override
  Future<void> close() async {}
}

const _conn = DbConnection(
  id: 'db',
  kind: DbKind.postgres,
  hostId: 'h',
  port: 5432,
);

final _key = GlobalKey<SqlEditorState>();

Future<void> _open(
  WidgetTester tester,
  _Engine e, {
  DbSafetyGate? gate,
  QueryHistory? history,
  String text = '',
}) async {
  tester.view.physicalSize = const Size(1000, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => ToastLayer(child: child!),
      home: Scaffold(
        body: SqlEditor(
          key: _key,
          engine: e,
          connectionId: 'db',
          connectionName: 'Db',
          gate: gate,
          history: history,
          initialText: text,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _btn(String label) =>
    find.byWidgetPredicate((w) => w is TuiButton && w.label == label);

void _cursor(WidgetTester tester, int at) {
  final f = tester.widget<TextField>(find.byKey(const ValueKey('sql-box')));
  f.controller!.selection = TextSelection.collapsed(offset: at);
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

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('Run sends the statement at the cursor, through the gate', (
    tester,
  ) async {
    final e = _Engine();
    final gate = FakeSafetyGate(connection: _conn);
    const text = 'SELECT 1;\nSELECT 2;';
    await _open(tester, e, gate: gate, text: text);
    _cursor(tester, text.length - 3);
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(e.runs, ['SELECT 2']);
    expect(gate.checked.single.single.text, 'SELECT 2');
    expect(find.byKey(const ValueKey('sql-note')), findsOneWidget);
    expect(find.textContaining('2 rows'), findsOneWidget);
  });

  testWidgets('a selection runs alone; Run all runs every statement', (
    tester,
  ) async {
    final e = _Engine();
    const text = 'SELECT 1; SELECT 2; SELECT 3;';
    await _open(tester, e, text: text);
    tester
        .widget<TextField>(find.byKey(const ValueKey('sql-box')))
        .controller!
        .selection = const TextSelection(
      baseOffset: 10,
      extentOffset: 19,
    );
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(e.runs, ['SELECT 2']);
    e.runs.clear();
    await tester.tap(_btn('Run all'));
    await tester.pumpAndSettle();
    expect(e.runs, ['SELECT 1', 'SELECT 2', 'SELECT 3']);
    // A tab for each, and the last one's rows on show.
    expect(find.text('✓ 3'), findsOneWidget);
    await tester.tap(find.text('✓ 1'));
    await tester.pumpAndSettle();
    expect(find.text('SELECT 1'), findsWidgets);
  });

  testWidgets('after a gate dialog is answered, typing goes into the box with '
      'no tap (refused, then allowed)', (tester) async {
    // A desktop: a tap outside a text field takes its focus, as in the app.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final e = _Engine();
      final gate = SafetyGate(
        connection: const DbConnection(
          id: 'db',
          kind: DbKind.postgres,
          hostId: 'h',
          port: 5432,
          safety: DbSafety(env: DbEnvironment.staging, level: 3),
        ),
        label: 'Db',
        prompter: DialogGatePrompter(() => _key.currentContext!),
        biometrics: FakeBiometrics(),
        biometricsEnabled: () async => true,
      );
      await _open(
        tester,
        e,
        gate: gate,
        text: 'UPDATE t SET a = 1 WHERE id = 1',
      );
      String boxText() => tester
          .widget<TextField>(find.byKey(const ValueKey('sql-box')))
          .controller!
          .text;
      // Run asks; Cancel refuses; the user goes on typing.
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TuiButton, 'CANCEL'));
      await tester.pumpAndSettle();
      expect(e.runs, isEmpty);
      tester.testTextInput.enterText('UPDATE t SET a = 2 WHERE id = 2');
      await tester.pumpAndSettle();
      expect(boxText(), 'UPDATE t SET a = 2 WHERE id = 2');
      // Run asks; Send allows; and again the box takes the typing.
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TuiButton, 'SEND'));
      await tester.pumpAndSettle();
      expect(e.runs, ['UPDATE t SET a = 2 WHERE id = 2']);
      tester.testTextInput.enterText('SELECT 9');
      await tester.pumpAndSettle();
      expect(boxText(), 'SELECT 9');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a gate that says no runs nothing and says why', (tester) async {
    final e = _Engine();
    final gate = FakeSafetyGate(
      connection: _conn,
      result: const GateResult(
        GateOutcome.blockedReadOnly,
        'This tab is read-only',
      ),
    );
    await _open(tester, e, gate: gate, text: 'UPDATE t SET a = 1');
    await tester.tap(_btn('Run'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(e.runs, isEmpty);
    expect(find.text('This tab is read-only'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('an error says where, marks the token, stops the script, and '
      'is kept in the history', (tester) async {
    final e = _Engine();
    final h = InMemoryQueryHistory();
    const text = 'SELECT 1;\nSELECT * FORM people;\nSELECT 3;';
    await _open(tester, e, history: h, text: text);
    await tester.tap(_btn('Run all'));
    await tester.pumpAndSettle();
    expect(e.runs, ['SELECT 1', 'SELECT * FORM people']);
    expect(find.text('✕ 2'), findsOneWidget);
    await tester.tap(find.text('✕ 2'));
    await tester.pumpAndSettle();
    final err = (tester.widget(
      find.byKey(const ValueKey('sql-error')),
    ) as SelectableText).data!;
    expect(err, startsWith('Error at line 1, column 10'));
    expect(err, contains('syntax error at or near "FORM"'));
    final sel = tester
        .widget<TextField>(find.byKey(const ValueKey('sql-box')))
        .controller!
        .selection;
    expect(text.substring(sel.start, sel.end), 'FORM');
    final all = await h.entries();
    expect([for (final x in all) x.ok], [false, true]);
    expect(all.first.command, 'SELECT * FORM people');
    expect(all.first.error, startsWith('ERROR: syntax'));
  });

  testWidgets('a write shows what it changed, no grid', (tester) async {
    await _open(tester, _Engine(), text: 'UPDATE t SET a = 1');
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(find.textContaining('UPDATE 3'), findsOneWidget);
    expect(find.byType(TuiDataGrid), findsNothing);
  });

  testWidgets('completion: aliases, columns, tables; a tap inserts', (
    tester,
  ) async {
    await _open(tester, _Engine());
    final box = find.byKey(const ValueKey('sql-box'));
    await tester.enterText(box, 'SELECT p. FROM people p');
    _cursor(tester, 9);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hint-full_name')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('hint-full_name')));
    await tester.pumpAndSettle();
    final c = tester.widget<TextField>(box).controller!;
    expect(c.text, 'SELECT p.full_name FROM people p');
    // Nothing offered where nothing is being typed.
    await tester.enterText(box, 'SELECT 1 ');
    _cursor(tester, 9);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hints')), findsNothing);
    // Keywords, and a table once the word starts it.
    await tester.enterText(box, 'SELECT * FROM peo');
    _cursor(tester, 17);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hint-people')), findsOneWidget);
  });

  testWidgets('History lists what ran, searchable, and loads one', (
    tester,
  ) async {
    final h = InMemoryQueryHistory();
    await _open(tester, _Engine(), history: h, text: 'SELECT 1');
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('sql-box')), 'SELECT 22');
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    await tester.tap(_btn('History'));
    await tester.pumpAndSettle();
    final inDialog = find.byType(TuiDialog);
    Finder item(String t) =>
        find.descendant(of: inDialog, matching: find.text(t));
    expect(item('SELECT 1'), findsOneWidget);
    expect(item('SELECT 22'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('history-search')), '22');
    await tester.pumpAndSettle();
    expect(item('SELECT 1'), findsNothing);
    await tester.tap(item('SELECT 22'));
    await tester.pumpAndSettle();
    final c = tester
        .widget<TextField>(find.byKey(const ValueKey('sql-box')))
        .controller!;
    expect(c.text, 'SELECT 22');
  });

  testWidgets('Export offers the three formats; none for a write', (
    tester,
  ) async {
    await _open(tester, _Engine(), text: 'SELECT 1');
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    await tester.tap(_btn('Export'));
    await tester.pumpAndSettle();
    for (final k in ['csv', 'json', 'insert']) {
      expect(find.byKey(ValueKey('export-$k')), findsOneWidget);
    }
    await tester.tap(_btn('Cancel'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('sql-box')),
      'UPDATE t SET a = 1',
    );
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(_btn('Export'), findsNothing);
  });

  testWidgets('nothing to run says so, and cancel reaches the engine', (
    tester,
  ) async {
    final e = _Engine();
    await _open(tester, e, text: '  ');
    await tester.tap(_btn('Run'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Nothing to run'), findsOneWidget);
    expect(e.runs, isEmpty);
    await _key.currentState!.cancel();
    expect(e.cancels, 1);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('on a phone the box, buttons and a wide result fit', (
    tester,
  ) async {
    await _open(tester, _Engine(), text: 'SELECT 1');
    tester.view.physicalSize = const Size(400, 800);
    await tester.pumpAndSettle();
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(TuiDataGrid), findsOneWidget);
  });

  Future<String> tableAsked(WidgetTester tester, String sql) async {
    await _open(tester, _Engine(), text: sql);
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    await tester.tap(_btn('Export'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('export-insert')));
    await tester.pumpAndSettle();
    return (tester.widget(
      find.byKey(const ValueKey('export-table')),
    ) as TextField).controller!.text;
  }

  testWidgets('INSERT export asks for the table, the real one when the '
      'SELECT reads just one', (tester) async {
    expect(
      await tableAsked(tester, 'SELECT * FROM public.people'),
      'public.people',
    );
  });

  testWidgets('INSERT export defaults to table_name for a join', (
    tester,
  ) async {
    expect(
      await tableAsked(tester, 'SELECT * FROM a JOIN b ON a.id = b.id'),
      'table_name',
    );
    await tester.tap(_btn('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('export-table')), findsNothing);
  });

  group('DDL on MySQL', () {
    const ddl = 'ALTER TABLE t ADD c int';
    final note = find.text("DDL can't be rolled back on MySQL/MariaDB");

    testWidgets('says so, and runs only when told to', (tester) async {
      final e = _Engine(dialect: SqlDialect.mysql);
      await _open(tester, e, text: ddl);
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      expect(note, findsOneWidget);
      expect(e.runs, isEmpty);
      await tester.tap(_btn('Cancel'));
      await tester.pumpAndSettle();
      expect(e.runs, isEmpty);
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      await tester.tap(_btn('Run anyway'));
      await tester.pumpAndSettle();
      expect(e.runs, [ddl]);
    });

    testWidgets('not for a read', (tester) async {
      final e = _Engine(dialect: SqlDialect.mysql);
      await _open(tester, e, text: 'SELECT 1');
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      expect(note, findsNothing);
      expect(e.runs, ['SELECT 1']);
    });

    testWidgets('not on PostgreSQL', (tester) async {
      final e = _Engine();
      await _open(tester, e, text: ddl);
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      expect(note, findsNothing);
      expect(e.runs, [ddl]);
    });

    testWidgets('not where the gate asks about everything itself', (
      tester,
    ) async {
      final e = _Engine(dialect: SqlDialect.mysql);
      await _open(
        tester,
        e,
        gate: FakeSafetyGate(connection: _conn, level: 2),
        text: ddl,
      );
      await tester.tap(_btn('Run'));
      await tester.pumpAndSettle();
      expect(note, findsNothing);
      expect(e.runs, [ddl]);
    });
  });

  testWidgets('a result row copies as JSON from its menu', (tester) async {
    final copied = _captureClipboard(tester);
    await _open(tester, _Engine(), text: 'SELECT 1;');
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(copied, isEmpty);
    await tester.longPress(find.text('b'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy row as JSON'));
    await tester.pumpAndSettle();
    expect(jsonDecode(copied.single), {'q': 'b', 'n': null});
  });

  testWidgets('a tap on a result row shows it whole, with Copy', (
    tester,
  ) async {
    final copied = _captureClipboard(tester);
    await _open(tester, _Engine(), text: 'SELECT 1;');
    await tester.tap(_btn('Run'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('row-dialog')), findsNothing);
    await tester.tap(find.text('b'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('row-dialog')), findsOneWidget);
    expect(find.textContaining('n: NULL'), findsOneWidget);
    await tester.tap(_btn('Copy'));
    await tester.pumpAndSettle();
    expect(copied.single, 'q: b\nn: NULL');
  });
}
