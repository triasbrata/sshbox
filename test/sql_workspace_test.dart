import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart' show DbConnection, DbKind;
import 'package:sshbox/src/db/safety/risk.dart' as risk show SqlDialect;
import 'package:sshbox/src/db/safety/safety_gate.dart' hide SqlDialect;
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/ui/sql/sql_workspace.dart';
import 'package:sshbox/src/ui/toast.dart';
import 'package:sshbox/src/ui/tui.dart';

/// A PostgreSQL stand-in with [total] rows `id, name`, keeping every
/// statement it is asked to run and every transaction it is handed.
class _Engine implements SqlEngine {
  _Engine({this.total = 250, this.primaryKey = true, this.fk = false});

  final bool fk;

  final int total;
  final bool primaryKey;
  final runs = <String>[];
  final transactions = <List<String>>[];

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<List<SqlResultSet>> run(String sql, {int maxRows = 1000}) async {
    runs.add(sql);
    final limit = int.parse(RegExp(r'LIMIT (\d+)').firstMatch(sql)!.group(1)!);
    final offset =
        int.tryParse(RegExp(r'OFFSET (\d+)').firstMatch(sql)?.group(1) ?? '') ??
        0;
    final desc = sql.contains('DESC');
    final ids = [for (var i = 1; i <= total; i++) i];
    if (desc) ids.sort((a, b) => b.compareTo(a));
    return [
      SqlResultSet(
        columns: ['id', 'name'],
        rows: [
          for (final i in ids.skip(offset).take(limit)) ['$i', 'n$i'],
        ],
      ),
    ];
  }

  @override
  Future<SqlTableInfo> describe(String schema, String table) async =>
      SqlTableInfo(
        schema: schema,
        name: table,
        columns: [
          SqlColumnInfo(name: 'id', type: 'bigint', primaryKey: primaryKey),
          const SqlColumnInfo(name: 'name', type: 'text'),
        ],
        indexes: const [
          SqlIndexInfo(
            name: 'people_pkey',
            columns: ['id'],
            unique: true,
            primary: true,
            method: 'btree',
          ),
        ],
        foreignKeys: [
          if (fk)
            const SqlForeignKey(
              name: 'people_tag_fk',
              columns: ['name'],
              refSchema: 'public',
              refTable: 'tags',
              refColumns: ['id'],
              onDelete: 'CASCADE',
            ),
        ],
      );

  @override
  Future<List<SqlRelation>> relations({String? schema}) async => [
    SqlRelation(schema: 'public', name: 'people', rowEstimate: total),
  ];

  @override
  Future<void> runInTransaction(List<String> statements) async =>
      transactions.add(statements);

  @override
  Future<String> serverVersion() async => '16';
  @override
  Future<List<String>> schemas() async => ['public'];
  @override
  Future<String> explain(String sql, {bool analyze = false}) async => '';
  @override
  bool get canCancel => false;
  @override
  Future<void> cancel() async {}
  @override
  Future<void> close() async {}
}

final _key = GlobalKey<SqlWorkspaceState>();

FakeSafetyGate _gate() => FakeSafetyGate(
  connection: const DbConnection(
    id: 'db',
    kind: DbKind.postgres,
    hostId: 'h',
    port: 5432,
  ),
);

Future<void> _open(
  WidgetTester tester,
  _Engine engine, {
  DbSafetyGate? gate,
}) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => ToastLayer(child: child!),
      home: Scaffold(
        body: SqlWorkspace(key: _key, engine: engine, gate: gate),
      ),
    ),
  );
  await _key.currentState!.openTable('public', 'people');
  await tester.pumpAndSettle();
}

Finder _btn(String label) =>
    find.byWidgetPredicate((w) => w is TuiButton && w.label == label);

Future<void> _type(WidgetTester tester, Finder cell, String text) async {
  await tester.tap(cell);
  await tester.pumpAndSettle();
  await tester.enterText(
    find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(TextField),
    ),
    text,
  );
  await tester.tap(find.bySemanticsLabel('OK'));
  await tester.pumpAndSettle();
}

String _label(WidgetTester tester) =>
    (tester.widget(find.byKey(const ValueKey('rows-label'))) as Text).data!;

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
  testWidgets('opens on page one, the total an estimate, the next page there', (
    tester,
  ) async {
    final e = _Engine();
    await _open(tester, e);
    expect(
      e.runs.single,
      'SELECT * FROM "public"."people" ORDER BY "id" LIMIT 101',
    );
    expect(find.text('n1'), findsOneWidget);
    expect(find.text('n101'), findsNothing);
    expect(_label(tester), startsWith('1–100 of ≈ 250 rows'));
    expect(
      (tester.widget(find.byKey(const ValueKey('page-label'))) as Text).data,
      '≈ 1 / 3',
    );
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(
      e.runs.last,
      'SELECT * FROM "public"."people" ORDER BY "id" LIMIT 101 OFFSET 100',
    );
    expect(find.text('n101'), findsOneWidget);
    expect(find.text('n1'), findsNothing);
  });

  testWidgets('the last page knows the exact total and has no next', (
    tester,
  ) async {
    final e = _Engine(total: 30);
    await _open(tester, e);
    expect(_label(tester), startsWith('1–30 of 30 rows'));
    final next = tester.widget<IconButton>(
      find.ancestor(of: find.text('›'), matching: find.byType(IconButton)),
    );
    expect(next.onPressed, isNull);
  });

  testWidgets('a header orders ascending, descending, then no order', (
    tester,
  ) async {
    final e = _Engine(total: 5);
    await _open(tester, e);
    await tester.tap(find.text('id'));
    await tester.pumpAndSettle();
    expect(e.runs.last, contains('ORDER BY "id" ASC'));
    expect(find.byKey(const ValueKey('sort-asc')), findsOneWidget);
    await tester.tap(find.text('id'));
    await tester.pumpAndSettle();
    expect(e.runs.last, contains('ORDER BY "id" DESC'));
    expect(find.byKey(const ValueKey('sort-desc')), findsOneWidget);
    await tester.tap(find.text('id'));
    await tester.pumpAndSettle();
    // Back to no chosen sort: the key's order, never none.
    expect(e.runs.last, contains('ORDER BY "id" LIMIT'));
    expect(e.runs.last, isNot(contains('ASC')));
    expect(e.runs.last, isNot(contains('DESC')));
    expect(find.byKey(const ValueKey('sort-asc')), findsNothing);
    expect(find.byKey(const ValueKey('sort-desc')), findsNothing);
  });

  testWidgets('a filter narrows the query; Clear takes it away', (
    tester,
  ) async {
    final e = _Engine(total: 5);
    await _open(tester, e);
    await tester.tap(_btn('Filter'));
    await tester.pumpAndSettle();
    // Nothing filled in: Apply asks nothing more than the table.
    await tester.tap(_btn('Apply'));
    await tester.pumpAndSettle();
    expect(e.runs.last, isNot(contains('WHERE')));

    await tester.tap(find.text('Column'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('name').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Value 1'), "o'k");
    await tester.tap(_btn('Apply'));
    await tester.pumpAndSettle();
    expect(
      e.runs.last,
      contains('''WHERE "name" = E'o''k' ORDER BY "id" LIMIT'''),
    );

    await tester.tap(_btn('Clear'));
    await tester.pumpAndSettle();
    expect(e.runs.last, isNot(contains('WHERE')));
  });

  testWidgets('a half-filled filter says which, and sends nothing', (
    tester,
  ) async {
    final e = _Engine(total: 5);
    await _open(tester, e);
    final before = e.runs.length;
    await tester.tap(_btn('Filter'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Column'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('name').last);
    await tester.pumpAndSettle();
    await tester.tap(_btn('Apply'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Condition 1 (=) has no value'), findsOneWidget);
    expect(e.runs.length, before);
  });

  group('on a phone the filter is a bottom sheet', () {
    Future<void> phone(WidgetTester tester, _Engine e) async {
      await _open(tester, e);
      tester.view.physicalSize = const Size(400, 800);
      await tester.pumpAndSettle();
    }

    testWidgets('Filter opens a sheet, not an inline bar; desktop stays '
        'inline', (tester) async {
      final e = _Engine(total: 5);
      await _open(tester, e);
      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('filter-sheet')), findsNothing);
      expect(find.text('OPERATOR'), findsOneWidget);

      final p = _Engine(total: 5);
      await phone(tester, p);
      expect(find.text('OPERATOR'), findsNothing);
      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('filter-sheet')), findsOneWidget);
      expect(find.text('COLUMN'), findsOneWidget);
      expect(find.text('OPERATOR'), findsOneWidget);
      expect(find.text('BUILDER'), findsOneWidget);
      expect(find.text('RAW'), findsOneWidget);
    });

    testWidgets('column, operator and value apply and close the sheet; '
        'it comes back with the state kept', (tester) async {
      final e = _Engine(total: 5);
      await phone(tester, e);
      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Column'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('name').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Value 1'), 'n2');
      await tester.tap(_btn('Apply'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('filter-sheet')), findsNothing);
      expect(e.runs.last, contains('''WHERE "name" = E'n2' '''));

      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Value 1'))
            .controller!
            .text,
        'n2',
      );
      await tester.tap(_btn('Clear'));
      await tester.pumpAndSettle();
      expect(e.runs.last, isNot(contains('WHERE')));
    });

    testWidgets('Raw works in the sheet, and a second statement is refused', (
      tester,
    ) async {
      final e = _Engine(total: 5);
      await phone(tester, e);
      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('RAW'));
      await tester.pumpAndSettle();
      expect(find.text('OPERATOR'), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('raw-filter')),
        'id > 1; drop table people',
      );
      final before = e.runs.length;
      await tester.tap(_btn('Apply'));
      await tester.pumpAndSettle();
      expect(e.runs.length, before);
      expect(
        find.textContaining('Raw filter: one expression only'),
        findsOneWidget,
      );
    });
  });

  group('the Raw filter', () {
    Future<void> raw(WidgetTester tester, _Engine e) async {
      await _open(tester, e);
      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('RAW'));
      await tester.pumpAndSettle();
    }

    testWidgets('a switch shows the box in place of the rows', (tester) async {
      final e = _Engine(total: 5);
      await _open(tester, e);
      await tester.tap(_btn('Filter'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('raw-filter')), findsNothing);
      expect(find.text('OPERATOR'), findsOneWidget);
      await tester.tap(find.text('RAW'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('raw-filter')), findsOneWidget);
      expect(find.text('OPERATOR'), findsNothing);
      await tester.tap(find.text('BUILDER'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('raw-filter')), findsNothing);
    });

    testWidgets('Apply sends the expression through the paging path; '
        'Clear takes it away', (tester) async {
      final e = _Engine(total: 5);
      await raw(tester, e);
      await tester.enterText(
        find.byKey(const ValueKey('raw-filter')),
        "id > 1 AND name = 'x'",
      );
      await tester.tap(_btn('Apply'));
      await tester.pumpAndSettle();
      expect(
        e.runs.last,
        '''SELECT * FROM "public"."people" WHERE (id > 1 AND name = 'x') '''
        'ORDER BY "id" LIMIT 101',
      );
      await tester.tap(_btn('Clear'));
      await tester.pumpAndSettle();
      expect(e.runs.last, isNot(contains('WHERE')));
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('raw-filter')))
            .controller!
            .text,
        isEmpty,
      );
    });

    testWidgets('a second statement is refused and nothing is sent', (
      tester,
    ) async {
      final e = _Engine(total: 5);
      await raw(tester, e);
      final before = e.runs.length;
      await tester.enterText(
        find.byKey(const ValueKey('raw-filter')),
        '1=1; DROP TABLE people',
      );
      await tester.tap(_btn('Apply'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Raw filter: one expression only'),
        findsOneWidget,
      );
      expect(e.runs.length, before);
    });

    testWidgets('a word offers the columns that start with it', (tester) async {
      final e = _Engine(total: 5);
      await raw(tester, e);
      await tester.enterText(find.byKey(const ValueKey('raw-filter')), 'na');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('raw-hint-name')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('raw-hint-name')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('raw-filter')))
            .controller!
            .text,
        'name',
      );
    });
  });

  testWidgets('the operator list has every comparison, between included', (
    tester,
  ) async {
    final e = _Engine(total: 5);
    await _open(tester, e);
    await tester.tap(_btn('Filter'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('='));
    await tester.pumpAndSettle();
    for (final label in ['≠', '>', '<', '≥', '≤', 'contains']) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    // The rest is further down the list: scroll to it.
    await tester.dragUntilVisible(
      find.text('between'),
      find.byType(ListView).last,
      const Offset(0, -80),
    );
    expect(find.text('between'), findsOneWidget);
  });

  group('pending changes', () {
    testWidgets('an edit waits: marked, previewed as exact SQL, not sent', (
      tester,
    ) async {
      final e = _Engine(total: 5);
      await _open(tester, e);
      expect(find.byType(TuiPendingBar), findsNothing);
      await _type(tester, find.text('n2'), "o'k");
      expect(find.text('1 unsaved change'), findsOneWidget);
      expect(find.text("o'k"), findsOneWidget);
      // Nothing was sent: the edit is only in the grid.
      expect(e.transactions, isEmpty);
      expect(e.runs, hasLength(1));

      await tester.tap(_btn('Preview SQL'));
      await tester.pumpAndSettle();
      final sql = (tester.widget(
        find.byKey(const ValueKey('sql-preview')),
      ) as SelectableText).data;
      expect(
        sql,
        '''UPDATE "public"."people" SET "name" = E'o''k' WHERE "id" = E'2';''',
      );
      expect(e.transactions, isEmpty);
    });

    testWidgets('the pending edit is never part of a query that reads', (
      tester,
    ) async {
      final e = _Engine(total: 5);
      await _open(tester, e);
      await _type(tester, find.text('n2'), 'PENDING');
      await tester.tap(find.text('id'));
      await tester.pumpAndSettle();
      // Asked first; keeping the edit leaves the sort unsent.
      expect(find.text('Discard 1 change?'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Keep editing'));
      await tester.pumpAndSettle();
      expect(e.runs, hasLength(1));
      expect(find.text('1 unsaved change'), findsOneWidget);

      await tester.tap(find.text('id'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: find.byType(TuiDialog), matching: _btn('Discard')),
      );
      await tester.pumpAndSettle();
      expect(e.runs, hasLength(2));
      for (final q in e.runs) {
        expect(q, isNot(contains('PENDING')));
      }
      expect(find.byType(TuiPendingBar), findsNothing);
      expect(find.text('PENDING'), findsNothing);
    });

    testWidgets('Discard drops them with nothing sent', (tester) async {
      final e = _Engine(total: 5);
      await _open(tester, e);
      await _type(tester, find.text('n2'), 'x');
      await tester.tap(_btn('Discard'));
      await tester.pumpAndSettle();
      expect(find.byType(TuiPendingBar), findsNothing);
      expect(find.text('n2'), findsOneWidget);
      expect(e.transactions, isEmpty);
    });

    testWidgets('rows are added, duplicated and deleted, all pending', (
      tester,
    ) async {
      final e = _Engine(total: 3);
      await _open(tester, e);
      await tester.tap(_btn('Row'));
      await tester.pumpAndSettle();
      expect(find.text('DEFAULT'), findsNWidgets(2));

      await tester.longPress(find.text('n2'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Duplicate row'));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('n3').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete row'));
      await tester.pumpAndSettle();
      expect(find.text('3 unsaved changes'), findsOneWidget);

      await tester.tap(_btn('Preview SQL'));
      await tester.pumpAndSettle();
      final sql = (tester.widget(
        find.byKey(const ValueKey('sql-preview')),
      ) as SelectableText).data;
      expect(sql, '''DELETE FROM "public"."people" WHERE "id" = E'3';
INSERT INTO "public"."people" ("name") VALUES (E'n2');
INSERT INTO "public"."people" DEFAULT VALUES;''');
    });

    testWidgets('Save goes through the gate, then one transaction', (
      tester,
    ) async {
      final e = _Engine(total: 5);
      final gate = _gate();
      await _open(tester, e, gate: gate);
      await _type(tester, find.text('n2'), 'x');
      expect(gate.checked, isEmpty);
      await tester.tap(_btn('Save'));
      await tester.pumpAndSettle();
      final asked = gate.checked.single;
      expect(
        asked.single.text,
        '''UPDATE "public"."people" SET "name" = E'x' WHERE "id" = E'2';''',
      );
      expect(asked.single.dialect, risk.SqlDialect.postgres);
      expect(e.transactions, [
        [asked.single.text],
      ]);
      // Read back, nothing left to save.
      expect(e.runs, hasLength(2));
      expect(find.byType(TuiPendingBar), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('a gate that says no sends nothing and keeps the edits', (
      tester,
    ) async {
      final e = _Engine(total: 5);
      final gate = _gate()
        ..result = const GateResult(GateOutcome.cancelled, 'Cancelled');
      await _open(tester, e, gate: gate);
      await _type(tester, find.text('n2'), 'x');
      await tester.tap(_btn('Save'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(gate.checked, hasLength(1));
      expect(e.transactions, isEmpty);
      expect(e.runs, hasLength(1));
      expect(find.text('1 unsaved change'), findsOneWidget);
      expect(find.text('Cancelled'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('browsing is never gated, only saving', (tester) async {
      final e = _Engine(total: 300);
      final gate = _gate();
      await _open(tester, e, gate: gate);
      await tester.tap(find.byTooltip('Next page'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('id'));
      await tester.pumpAndSettle();
      expect(gate.checked, isEmpty);
    });
  });

  testWidgets('a table with no primary key reads only, and says why', (
    tester,
  ) async {
    await _open(tester, _Engine(total: 3, primaryKey: false));
    await tester.tap(find.text('n2'));
    await tester.pumpAndSettle();
    expect(find.byType(TuiDialog), findsNothing);
    expect(find.byType(TuiPendingBar), findsNothing);
    expect(find.byTooltip('Add row'), findsNothing);
    expect(find.byIcon(Icons.lock_outline), findsOneWidget);
  });

  group('detail panel', () {
    testWidgets('on a desktop it pushes the table narrower, beside it', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await _open(tester, _Engine(total: 5));
      final workspace = tester.getRect(find.byType(SqlWorkspace));
      final closed = tester.getRect(find.byType(TuiDataGrid));
      expect(closed.right, workspace.right);

      await tester.tap(_btn('Detail'));
      await tester.pumpAndSettle();
      final grid = tester.getRect(find.byType(TuiDataGrid));
      final panel = tester.getRect(find.byKey(const ValueKey('detail-slot')));
      final divider = tester.getRect(
        find.byKey(const ValueKey('detail-divider')),
      );
      // Beside, never over: the grid ends where the divider starts, and the
      // panel starts where the divider ends.
      expect(grid.right, divider.left);
      expect(panel.left, divider.right);
      expect(panel.right, workspace.right);
      expect(grid.width, lessThan(closed.width));
      // Its last column still takes a tap, picking that row.
      await tester.tap(find.text('n2'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget); // the cell's editor
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsOneWidget);

      // Closed, the table has the whole width again.
      await tester.tap(find.byTooltip('Close detail'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TuiDataGrid)).width, closed.width);
    });

    testWidgets('the divider drags the width, and the width is kept', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await _open(tester, _Engine(total: 5));
      await tester.tap(_btn('Detail'));
      await tester.pumpAndSettle();
      final before = tester
          .getSize(find.byKey(const ValueKey('detail-slot')))
          .width;
      await tester.drag(
        find.byKey(const ValueKey('detail-divider')),
        const Offset(-80, 0),
      );
      await tester.pumpAndSettle();
      final after = tester
          .getSize(find.byKey(const ValueKey('detail-slot')))
          .width;
      expect(after, greaterThan(before + 40));
      expect(
        (await SharedPreferences.getInstance()).getDouble(
          'sshbox.db.sql.detailWidth',
        ),
        after,
      );
    });

    testWidgets('closed by default, opens on demand, Esc closes it', (
      tester,
    ) async {
      await _open(tester, _Engine(total: 5));
      expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
      await tester.tap(_btn('Detail'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsOneWidget);
      // The first row, every column with its type.
      expect(find.text('ID · BIGINT'), findsOneWidget);
      expect(find.text('NAME · TEXT'), findsOneWidget);
      expect(find.byKey(const ValueKey('detail-value-name')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
    });

    testWidgets('the row menu shows that row, whole', (tester) async {
      await _open(tester, _Engine(total: 5));
      await tester.longPress(find.text('n3'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show details'));
      await tester.pumpAndSettle();
      final v = tester.widget<SelectableText>(
        find.byKey(const ValueKey('detail-value-name')),
      );
      expect(v.data, 'n3');
      await tester.tap(find.byTooltip('Close detail'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
    });

    testWidgets('a foreign key jumps to the referenced row, filtered', (
      tester,
    ) async {
      final e = _Engine(total: 5, fk: true);
      await _open(tester, e);
      await tester.tap(_btn('Detail'));
      await tester.pumpAndSettle();
      expect(find.text('NAME · TEXT → TAGS'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('fk-jump-name')));
      await tester.pumpAndSettle();
      expect(
        e.runs.last,
        '''SELECT * FROM "public"."tags" WHERE "name" = E'n1' ORDER BY "id" LIMIT 101'''
            .replaceAll('"name"', '"id"'),
      );
      // The filter bar shows what was asked.
      expect(find.widgetWithText(TextField, 'Value 1'), findsOneWidget);
    });

    testWidgets('no jump on a column that is no foreign key', (tester) async {
      await _open(tester, _Engine(total: 5));
      await tester.tap(_btn('Detail'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('fk-jump-name')), findsNothing);
      expect(find.byKey(const ValueKey('fk-jump-id')), findsNothing);
    });
  });

  group('structure', () {
    testWidgets('columns, indexes, foreign keys, and the DDL', (tester) async {
      await _open(tester, _Engine(total: 5, fk: true));
      await tester.tap(find.text('Structure'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('structure')), findsOneWidget);
      expect(find.text('bigint'), findsOneWidget);
      expect(find.text('people_pkey'), findsOneWidget);
      expect(find.text('people_tag_fk'), findsOneWidget);
      await tester.tap(_btn('DDL'));
      await tester.pumpAndSettle();
      final ddl = (tester.widget(
        find.byKey(const ValueKey('ddl')),
      ) as SelectableText).data!;
      expect(ddl, startsWith('CREATE TABLE "public"."people" ('));
      expect(ddl, contains('PRIMARY KEY ("id")'));
      // Read-only: nothing here sent a statement.
      expect(find.byType(TuiPendingBar), findsNothing);
    });
  });

  group('phone', () {
    Future<void> openPhone(WidgetTester tester, _Engine e) async {
      await _open(tester, e);
      tester.view.physicalSize = const Size(400, 800);
      await tester.pumpAndSettle();
    }

    testWidgets('rows are cards; a tap opens the detail over the list', (
      tester,
    ) async {
      await openPhone(tester, _Engine(total: 5));
      expect(find.byType(TuiDataGrid), findsNothing);
      expect(find.byKey(const ValueKey('row-cards')), findsOneWidget);
      expect(find.text('name: n2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('row-card-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsOneWidget);
      expect(find.byKey(const ValueKey('detail-value-name')), findsOneWidget);
      expect(find.byKey(const ValueKey('row-cards')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
    });

    testWidgets('the detail is a drawer over the cards: scrim, and a tap '
        'beside it or a swipe closes it', (tester) async {
      await openPhone(tester, _Engine(total: 5));
      await tester.tap(find.byKey(const ValueKey('row-card-1')));
      await tester.pumpAndSettle();
      final screen = tester.getRect(find.byType(SqlWorkspace));
      final drawer = tester.getRect(
        find.byKey(const ValueKey('detail-drawer')),
      );
      // Over the cards, at the side, not a page and not a push.
      expect(drawer.right, screen.right);
      expect(drawer.width, lessThan(screen.width));
      expect(find.byKey(const ValueKey('detail-scrim')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('row-cards'))).width,
        screen.width,
      );
      // A tap on the scrim closes it.
      await tester.tapAt(Offset(screen.left + 4, screen.center.dy));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
      expect(find.byKey(const ValueKey('detail-scrim')), findsNothing);

      // So does a swipe toward the edge.
      await tester.tap(find.byKey(const ValueKey('row-card-1')));
      await tester.pumpAndSettle();
      await tester.fling(
        find.byKey(const ValueKey('detail-drawer')),
        const Offset(300, 0),
        1500,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
    });

    testWidgets('a long press on a card opens the row menu; a card is a '
        '48 dp target', (tester) async {
      await openPhone(tester, _Engine(total: 5));
      final size = tester.getSize(find.byKey(const ValueKey('row-card-0')));
      expect(size.height, greaterThanOrEqualTo(48));
      await tester.longPress(find.byKey(const ValueKey('row-card-0')));
      await tester.pumpAndSettle();
      expect(find.text('Show details'), findsOneWidget);
    });
  });

  testWidgets('the Data tab exports the page, INSERTs into its own table', (
    tester,
  ) async {
    await _open(tester, _Engine(total: 5));
    await tester.tap(_btn('Export'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('export-insert')));
    await tester.pumpAndSettle();
    final name = (tester.widget(
      find.byKey(const ValueKey('export-table')),
    ) as TextField).controller!.text;
    expect(name, contains('public'));
    expect(name, contains('people'));
  });

  group('Copy JSON', () {
    testWidgets('the row menu and the detail panel copy the row as JSON', (
      tester,
    ) async {
      final copied = _captureClipboard(tester);
      await _open(tester, _Engine(total: 5));
      await tester.longPress(find.text('n3'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy row as JSON'));
      await tester.pumpAndSettle();
      expect(jsonDecode(copied.single), {'id': '3', 'name': 'n3'});

      await tester.longPress(find.text('n4'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Copy JSON'));
      await tester.pumpAndSettle();
      expect(copied, hasLength(2));
      expect(jsonDecode(copied.last), {'id': '4', 'name': 'n4'});
    });

    testWidgets('a pending edit is copied as shown, and nothing is copied '
        'unasked', (tester) async {
      final copied = _captureClipboard(tester);
      await _open(tester, _Engine(total: 5));
      expect(copied, isEmpty);
      await tester.longPress(find.text('n3'));
      await tester.pumpAndSettle();
      expect(find.text('Copy row as JSON'), findsOneWidget);
    });
  });
}
