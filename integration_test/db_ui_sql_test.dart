// The SQL browser (#498, db-sql) as a real app on a Linux desktop: filters,
// pending row edits, the detail panel, foreign-key jumps, structure, the SQL
// editor, history and export, against the job's PostgreSQL and MySQL
// (tools/e2e_db_services.sh) through its own sshd. Each test is a 2x2: what
// shows, and what must not. Whatever a test writes it puts back.
//
//   tools/e2e_desktop.sh linux --name 'db ui:'   with E2E_TESTS=this file
import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/ui/termul/tui_data_grid.dart' show TuiDataGrid;
import 'package:sshbox/src/ui/tui.dart' show TuiDialog;

import 'db_ui_support.dart';

/// Opens [table] of the PostgreSQL shop and waits for [firstCell].
Future<void> _openPg(
  WidgetTester tester,
  String table,
  String firstCell,
) async {
  await dbLaunchWith(tester, [
    (
      dbConn(
        'p',
        DbKind.postgres,
        dbPgPort,
        user: 'postgres',
        database: 'jeansh',
        name: 'PG sql',
      ),
      'pgsecret',
    ),
  ], 'PG sql');
  await dbUntil(tester, () => dbOn(dbHas(table, exact: true)), 'the tables');
  await tester.tap(dbHas(table, exact: true).first);
  await dbUntil(tester, () => dbOn(dbHas(firstCell, exact: true)), 'the rows');
}

Finder _key(String k) => find.byKey(ValueKey(k));

Finder _field(String label) => find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.labelText == label,
);

/// Picks [option] in the dropdown whose label reads [label], the [nth] such.
Future<void> _pick(
  WidgetTester tester,
  String label,
  String option, {
  int nth = 0,
}) async {
  await dbTap(tester, find.text(label).at(nth), 'the $label dropdown');
  // The open list is the topmost one; a plain select's is no ListView.
  await tester.pump(const Duration(milliseconds: 300));
  final inList = find.descendant(
    of: find.byType(ListView).last,
    matching: dbHas(option, exact: true),
  );
  await dbTap(
    tester,
    dbOn(inList) ? inList : dbHas(option, exact: true).last,
    'the option $option',
  );
}

/// A real right click on [target]: the row menu a desktop opens.
Future<void> _rightClick(WidgetTester tester, Finder target) async {
  final g = await tester.createGesture(
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await g.down(tester.getCenter(target.first));
  await tester.pump(const Duration(milliseconds: 50));
  await g.up();
  await tester.pumpAndSettle(dbStep);
}

/// Sets a field's text through its controller: `enterText` types into the
/// focused field only, and a tap on a button has taken the focus.
Future<void> _setText(WidgetTester tester, Finder field, String text) async {
  tester.widget<TextField>(field).controller!.text = text;
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _escape(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await tester.pumpAndSettle(dbStep);
}

Future<String> _mysql(String sql) async {
  final r = await Process.run('docker', [
    'exec',
    'dbe2e-mysql',
    'mysql',
    '-uroot',
    '-pmysecret',
    'jeansh',
    '-N',
    '-e',
    sql,
  ]);
  return (r.stdout as String).trim();
}

/// Where the next export is saved: the OS save dialog is replaced by a
/// platform that answers with a path, so what is written can be read back.
class _SavesTo extends FileSelectorPlatform {
  String? path;

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async => FileSaveLocation(path!);
}

TextField _box(WidgetTester tester) =>
    tester.widget<TextField>(_key('sql-box'));

Future<void> _type(WidgetTester tester, String sql) async {
  // The box's own controller: a typed line would go where the focus is, and
  // a button just pressed holds it.
  _box(tester).controller!.value = TextEditingValue(
    text: sql,
    selection: TextSelection.collapsed(offset: sql.length),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _openSqlTab(WidgetTester tester) async {
  await dbTap(tester, dbHas('SQL', exact: true), 'the SQL tab');
  await dbUntil(tester, () => dbOn(_key('sql-box')), 'the SQL box');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // What these tests write they put back; this puts the seed right again
  // should one stop half way, and says what the table held when it ended.
  Future<void> heal() => dbPsql(
    "insert into people (id, name, age, city) "
    "select g, 'person' || g, 20 + g % 40, "
    "case when g % 2 = 0 then 'Oslo' else 'Lima' end "
    "from generate_series(1, 250) g on conflict (id) do nothing",
  );
  setUp(() async {
    if (dbSkip == null) await heal();
  });
  tearDown(() async {
    if (dbSkip != null) return;
    debugPrint(
      'people at the end: '
      '${await dbPsql("select count(*) || ' rows, min id ' || min(id) from people")}',
    );
  });

  // ---- filters ---------------------------------------------------------------
  dbTest('filter: AND narrows, OR widens, and a condition with no value is '
      'refused', (tester) async {
    await dbOpenPeople(tester);
    await dbTap(tester, dbButton('Filter'), 'Filter');
    await _pick(tester, 'Column', 'city');
    await tester.enterText(_field('Value 1'), 'Oslo');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(
      tester,
      () =>
          dbOn(dbHas('person2', exact: true)) &&
          !dbOn(dbHas('person1', exact: true)),
      'the Oslo rows',
    );

    // A second condition, joined by AND: no city is both.
    await dbTap(tester, dbButton('Condition'), 'Condition');
    await _pick(tester, 'Column', 'city');
    await tester.enterText(_field('Value 2'), 'Lima');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(
      tester,
      () => !dbOn(dbHas('person2', exact: true)),
      'AND to empty the rows',
    );
    expect(dbOn(dbHas('person1', exact: true)), isFalse);

    // The same two conditions joined by OR: both cities are there.
    await _pick(tester, 'AND', 'OR');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(tester, () => dbOn(dbHas('person1', exact: true)), 'OR');
    expect(dbOn(dbHas('person2', exact: true)), isTrue);

    // A condition with no value says which, and is not sent as `= ''`.
    await dbTap(tester, dbButton('Condition'), 'Condition');
    await _pick(tester, 'Column', 'city');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(
      tester,
      () => dbOn(dbHas('Condition 3')) && dbOn(dbHas('has no value')),
      'the refusal of the empty condition',
    );
    expect(dbOn(dbHas('person2', exact: true)), isFalse);
  });

  // ---- raw filter -----------------------------------------------------------
  dbTest('raw filter: an expression is read through the same paging and '
      'count; a second statement is refused and the table is intact', (
    tester,
  ) async {
    final want = await dbPsql(
      "select count(*) from people where age > 30 and city = 'Oslo'",
    );
    await dbOpenPeople(tester);
    await dbTap(tester, dbButton('Filter'), 'Filter');
    await dbTap(tester, dbButton('Raw'), 'Raw');
    await dbUntil(tester, () => dbOn(_key('raw-filter')), 'the raw box');
    // The Builder's rows are gone while Raw shows.
    expect(dbOn(find.text('OPERATOR')), isFalse);

    await tester.enterText(_key('raw-filter'), "age > 30 AND city = 'Oslo'");
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(
      tester,
      () => dbOn(dbHas('of $want rows')),
      'the exact count of $want rows',
    );
    // Only Oslo rows (even ids) are there: person1 is Lima.
    expect(dbOn(dbHas('person1', exact: true)), isFalse);

    // A second statement: refused, with a word, and nothing is dropped.
    await _setText(tester, _key('raw-filter'), '1=1; drop table people');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(
      tester,
      () => dbOn(dbHas('Raw filter: one expression only')),
      'the refusal',
    );
    expect(await dbPsql('select count(*) from people'), '250');

    // A mistake in the expression says where.
    await _setText(tester, _key('raw-filter'), 'age >\n  nope_col');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    await dbUntil(
      tester,
      () => dbOn(dbHas('Error at line 2, column 3')),
      'the error position',
    );

    // Clear brings every row back.
    await dbTap(tester, dbButton('Clear'), 'Clear');
    await dbUntil(
      tester,
      () => dbOn(dbHas('person1', exact: true)),
      'every row again',
    );
  });

  // ---- phone filter sheet ----------------------------------------------------
  dbTest('phone: the filter is a bottom sheet with Builder and Raw, which '
      'applies, closes and keeps its state', (tester) async {
    await dbOpenPeople(tester);
    // Wide: the bar is inline, no sheet.
    await dbTap(tester, dbButton('Filter'), 'Filter');
    expect(dbOn(_key('filter-sheet')), isFalse);
    expect(dbOn(find.text('OPERATOR')), isTrue);
    await dbTap(tester, dbButton('Filter'), 'Filter off');

    tester.view.physicalSize = const Size(400, 800);
    await tester.pumpAndSettle(dbStep);
    await dbUntil(tester, () => dbOn(_key('row-cards')), 'the cards');
    await dbTap(tester, dbButton('Filter'), 'Filter');
    await dbUntil(tester, () => dbOn(_key('filter-sheet')), 'the sheet');
    await dbTap(tester, dbButton('Raw'), 'Raw');
    await dbUntil(tester, () => dbOn(_key('raw-filter')), 'the raw box');
    await tester.enterText(_key('raw-filter'), 'id <= 3');
    await dbTap(tester, dbButton('Apply'), 'Apply');
    // The sheet gives way to the three rows.
    await dbUntil(
      tester,
      () => !dbOn(_key('filter-sheet')) && dbOn(dbHas('of 3 rows')),
      'three rows and no sheet',
    );
    expect(dbOn(dbHas('person4', exact: true)), isFalse);
    // Again: what was typed is still there; Clear brings every row back.
    await dbTap(tester, dbButton('Filter'), 'Filter');
    await dbUntil(tester, () => dbOn(_key('filter-sheet')), 'the sheet again');
    expect(
      tester.widget<TextField>(_key('raw-filter')).controller!.text,
      'id <= 3',
    );
    await dbTap(tester, dbButton('Clear'), 'Clear');
    await dbUntil(
      tester,
      () => dbOn(dbHas('person4', exact: true)),
      'all rows',
    );
  });

  // ---- default order ---------------------------------------------------------
  dbTest('order: with no sort the rows come in key order, an updated row '
      'stays in place, and two pages share no row', (tester) async {
    // An UPDATE moves a row to the end of the heap: without ORDER BY the
    // table would then list person1 last, and page 2 would repeat rows.
    await dbPsql("update people set age = age where id <= 3");
    await dbOpenPeople(tester);
    final one = tester.getTopLeft(dbHas('person1', exact: true).first).dy;
    final two = tester.getTopLeft(dbHas('person2', exact: true).first).dy;
    final three = tester.getTopLeft(dbHas('person3', exact: true).first).dy;
    expect(one, lessThan(two));
    expect(two, lessThan(three));
    expect(dbOn(_key('unordered')), isFalse);
    // Page 1 ends at person100; page 2 starts right after, repeating none.
    await dbTap(tester, dbIconButton('Next page'), 'Next page');
    await dbUntil(
      tester,
      () => dbOn(dbHas('person101', exact: true)),
      'page 2',
    );
    expect(dbOn(dbHas('person100', exact: true)), isFalse);
    expect(dbOn(dbHas('person1', exact: true)), isFalse);
    // A table with no key says its order is not fixed.
    await tester.tap(dbHas('nokey', exact: true).first);
    await dbUntil(tester, () => dbOn(_key('unordered')), 'the unordered mark');
  });

  // ---- rows: duplicate, delete, read-only without a key ---------------------
  dbTest('rows: Duplicate and Delete wait as pending, then save in one go; '
      'Discard sends nothing', (tester) async {
    await dbOpenPeople(tester);
    // Editable once the table's key is known: the Row button shows then.
    await dbUntil(tester, () => dbOn(dbButton('Row')), 'an editable table');
    await _rightClick(tester, dbHas('person3', exact: true));
    await dbTap(tester, dbHas('Duplicate row', exact: true), 'Duplicate row');
    await dbUntil(tester, () => dbOn(dbHas('unsaved')), 'the pending bar');
    // Nothing is sent before Save.
    expect(
      await dbPsql("select count(*) from people where name='person3'"),
      '1',
    );
    await dbTap(tester, dbButton('Discard'), 'Discard');
    await dbUntil(tester, () => !dbOn(dbHas('unsaved')), 'Discard');
    expect(
      await dbPsql("select count(*) from people where name='person3'"),
      '1',
    );

    await dbUntil(tester, () => dbOn(dbButton('Row')), 'an editable table');
    await tester.pump(const Duration(milliseconds: 500));
    await _rightClick(tester, dbHas('person3', exact: true));
    await dbTap(tester, dbHas('Duplicate row', exact: true), 'Duplicate row');
    await dbTap(tester, dbButton('Save'), 'Save');
    await dbUntil(tester, () => !dbOn(dbHas('unsaved')), 'the save');
    expect(
      await dbPsql("select count(*) from people where name='person3'"),
      '2',
    );
    await dbPsql("delete from people where name='person3' and id <> 3");

    // Delete one row, saved.
    await _rightClick(tester, dbHas('person4', exact: true));
    await dbTap(tester, dbHas('Delete row', exact: true), 'Delete row');
    await dbUntil(tester, () => dbOn(dbHas('unsaved')), 'the pending delete');
    expect(await dbPsql("select count(*) from people where id=4"), '1');
    await dbTap(tester, dbButton('Save'), 'Save');
    await dbUntil(tester, () => !dbOn(dbHas('unsaved')), 'the save');
    expect(await dbPsql("select count(*) from people where id=4"), '0');
    await dbPsql(
      "insert into people (id, name, age, city) values (4, 'person4', 24, 'Oslo')",
    );
  });

  dbTest('rows: a table with no primary key reads only, and says so', (
    tester,
  ) async {
    await _openPg(tester, 'nokey', 'x');
    // The opposite of an editable table: no Row button, no cell editor.
    expect(dbOn(dbButton('Row')), isFalse);
    await tester.tap(dbHas('x', exact: true).first);
    await tester.pumpAndSettle(dbStep);
    expect(dbOn(find.byType(TuiDialog)), isFalse);
    expect(dbOn(dbHas('unsaved')), isFalse);
    expect(await dbPsql("select b from nokey where a = 1"), 'x');
    expect(dbOn(find.byIcon(Icons.lock_outline)), isTrue);
  });

  // ---- detail panel -----------------------------------------------------------
  dbTest('detail on a desktop pushes the table narrower and keeps its width; '
      'on a phone it is a drawer over the cards', (tester) async {
    await dbOpenPeople(tester);
    final workspace = tester.getRect(find.byType(TuiDataGrid));
    expect(_key('detail-panel'), findsNothing);

    await dbTap(tester, dbButton('Detail'), 'Detail');
    await dbUntil(tester, () => dbOn(_key('detail-slot')), 'the panel');
    final grid = tester.getRect(find.byType(TuiDataGrid));
    final divider = tester.getRect(_key('detail-divider'));
    final slot = tester.getRect(_key('detail-slot'));
    // Beside the table, not over it.
    expect(grid.right, divider.left);
    expect(slot.left, divider.right);
    expect(grid.width, lessThan(workspace.width));
    expect(dbOn(_key('detail-scrim')), isFalse);
    // The last column is still there to tap.
    await tester.tap(dbHas('Oslo', exact: true).first);
    await tester.pumpAndSettle(dbStep);
    expect(dbOn(find.byType(TuiDialog)), isTrue);
    await _escape(tester);

    // The divider drags the width; closing and opening keeps it.
    await tester.drag(_key('detail-divider'), const Offset(-120, 0));
    await tester.pumpAndSettle(dbStep);
    final wider = tester.getSize(_key('detail-slot')).width;
    expect(wider, greaterThan(slot.width + 60));
    await dbTap(tester, dbIconButton('Close detail'), 'Close detail');
    await dbUntil(tester, () => !dbOn(_key('detail-slot')), 'the panel gone');
    expect(tester.getRect(find.byType(TuiDataGrid)).width, workspace.width);
    await dbTap(tester, dbButton('Detail'), 'Detail');
    await dbUntil(tester, () => dbOn(_key('detail-slot')), 'the panel again');
    expect(tester.getSize(_key('detail-slot')).width, wider);

    // A phone: cards, and the detail a drawer over them with a scrim.
    tester.view.physicalSize = const Size(400, 800);
    await tester.pumpAndSettle(dbStep);
    await dbUntil(tester, () => dbOn(_key('row-cards')), 'the cards');
    expect(dbOn(find.byType(TuiDataGrid)), isFalse);
    // The detail is still open: now as the drawer, never beside the cards.
    await dbUntil(tester, () => dbOn(_key('detail-drawer')), 'the drawer');
    expect(dbOn(_key('detail-slot')), isFalse);
    expect(dbOn(_key('detail-scrim')), isTrue);
    expect(tester.getSize(_key('detail-drawer')).width, lessThan(400));
    expect(tester.getRect(_key('row-cards')).width, greaterThanOrEqualTo(390));
    await tester.tapAt(const Offset(4, 400));
    await tester.pumpAndSettle(dbStep);
    expect(dbOn(_key('detail-drawer')), isFalse);
    expect(dbOn(_key('row-cards')), isTrue);
    await dbTap(tester, _key('row-card-0'), 'the first card');
    await dbUntil(
      tester,
      () => dbOn(_key('detail-drawer')),
      'the drawer again',
    );
  });

  dbTest('a foreign key jumps to the row it points at, filtered; a column '
      'that is no key does not', (tester) async {
    await _openPg(tester, 'pets', 'rex');
    await dbTap(tester, dbButton('Detail'), 'Detail');
    await dbUntil(tester, () => dbOn(_key('fk-jump-owner_id')), 'the jump');
    expect(dbOn(_key('fk-jump-name')), isFalse);
    await tester.tap(_key('fk-jump-owner_id'));
    await dbUntil(
      tester,
      () => dbOn(dbHas('person1', exact: true)),
      "the owner's row",
    );
    expect(dbOn(dbHas('person2', exact: true)), isFalse);
    expect(dbOn(dbHas('rex', exact: true)), isFalse);
  });

  // ---- structure -------------------------------------------------------------
  dbTest('structure lists columns and shows the DDL, and sends nothing', (
    tester,
  ) async {
    await dbOpenPeople(tester);
    final before = await dbPsql(
      "select count(*) from information_schema.tables where table_schema='public'",
    );
    await dbTap(tester, dbHas('Structure', exact: true), 'Structure');
    await dbUntil(tester, () => dbOn(_key('structure')), 'the structure');
    expect(dbOn(dbHas('city', exact: true)), isTrue);
    expect(dbOn(dbHas('age', exact: true)), isTrue);
    await dbTap(tester, dbButton('DDL'), 'DDL');
    await dbUntil(tester, () => dbOn(_key('ddl')), 'the DDL');
    expect(dbOn(dbHas('CREATE TABLE')), isTrue);
    await dbTap(tester, dbButton('Close'), 'Close');
    expect(
      await dbPsql(
        "select count(*) from information_schema.tables where table_schema='public'",
      ),
      before,
    );
    expect(dbOn(dbHas('unsaved')), isFalse);
  });

  // ---- editor ------------------------------------------------------------------
  dbTest('editor: Run runs the statement at the cursor, a selection runs '
      'alone, Run all runs every one', (tester) async {
    await dbOpenPeople(tester);
    await _openSqlTab(tester);
    await _type(tester, 'select 1 as col_a; select 2 as col_b');
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(tester, () => dbOn(dbHas('col_b', exact: true)), 'col_b');
    expect(dbOn(dbHas('col_a', exact: true)), isFalse);
    expect(dbOn(dbHas('✓ 2')), isFalse);

    _box(tester).controller!.selection = const TextSelection(
      baseOffset: 0,
      extentOffset: 18,
    );
    await tester.pump();
    await dbTap(tester, dbButton('Run'), 'Run of the selection');
    await dbUntil(tester, () => dbOn(dbHas('col_a', exact: true)), 'col_a');
    expect(dbOn(dbHas('col_b', exact: true)), isFalse);

    await dbTap(tester, dbButton('Run all'), 'Run all');
    await dbUntil(tester, () => dbOn(dbHas('✓ 2')), 'a tab for each');
    expect(dbOn(dbHas('✓ 1')), isTrue);
  });

  dbTest('editor: an error says where, and a good run shows none', (
    tester,
  ) async {
    await dbOpenPeople(tester);
    await _openSqlTab(tester);
    await _type(tester, 'select 1');
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(tester, () => dbOn(_key('sql-note')), 'the result');
    expect(dbOn(_key('sql-error')), isFalse);
    await _type(tester, 'select * from nope_table');
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(tester, () => dbOn(_key('sql-error')), 'the error');
    final text = tester.widget<SelectableText>(_key('sql-error')).data!;
    expect(text, contains('Error at line 1, column'));
    expect(text, contains('nope_table'));
  });

  dbTest('editor: keywords, tables and columns complete; nothing is offered '
      'for a word that matches none', (tester) async {
    await dbOpenPeople(tester);
    await _openSqlTab(tester);
    Finder hint(String word) => find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey &&
          '${(w.key! as ValueKey).value}'.toLowerCase() == 'hint-$word',
    );
    await _type(tester, 'sel');
    await dbUntil(tester, () => dbOn(hint('select')), 'the keyword hint');
    await _type(tester, 'select * from peo');
    await dbUntil(tester, () => dbOn(hint('people')), 'the table hint');
    await tester.tap(hint('people').first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(_box(tester).controller!.text, contains('people'));
    await _type(tester, 'zzqq');
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(hint('select')), isFalse);
  });

  dbTest('history: newest first, failures kept, a write once, no rows stored', (
    tester,
  ) async {
    await dbOpenPeople(tester);
    await _openSqlTab(tester);
    for (final sql in [
      'select name from people where id = 1',
      'update people set age = age where id = 1',
      'select * from nope_table',
    ]) {
      await _type(tester, sql);
      await dbTap(tester, dbButton('Run'), 'Run $sql');
      await dbUntil(
        tester,
        () => dbOn(_key('sql-note')) || dbOn(_key('sql-error')),
        'the run',
      );
      await tester.pump(const Duration(milliseconds: 500));
    }
    await dbTap(tester, dbButton('History'), 'History');
    await dbUntil(tester, () => dbOn(_key('history-search')), 'the history');
    final failed = dbHas('select * from nope_table');
    final read = dbHas('select name from people where id = 1');
    await dbUntil(tester, () => dbOn(failed) && dbOn(read), 'the entries');
    // Newest first.
    expect(
      tester.getTopLeft(failed.first).dy,
      lessThan(tester.getTopLeft(read.first).dy),
    );
    // The failure says why; the write is there once, not twice.
    expect(dbOn(dbHas('does not exist')), isTrue);
    expect(
      find.text('update people set age = age where id = 1'),
      findsOneWidget,
    );
    // What a statement read is not kept: its rows are nowhere in it.
    await tester.enterText(_key('history-search'), 'person1');
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(dbHas('update people')), isFalse);
    expect(dbOn(dbHas('Nothing here yet')), isTrue);
    await tester.enterText(_key('history-search'), 'update people');
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(dbHas('update people set age')), isTrue);
  });

  // ---- export ----------------------------------------------------------------
  dbTest('export: CSV escapes a formula, JSON keeps it, INSERT asks for its '
      'table and prefills it', (tester) async {
    final saves = _SavesTo();
    FileSelectorPlatform.instance = saves;
    final dir = await Directory.systemTemp.createTemp('db-sql-export');
    addTearDown(() => dir.delete(recursive: true));
    await _openPg(tester, 'formulas', 'plain');

    Future<String> export(String format, String file) async {
      saves.path = '${dir.path}/$file';
      await dbTap(tester, dbButton('Export'), 'Export');
      await dbUntil(tester, () => dbOn(_key('export-$format')), 'the formats');
      await tester.tap(_key('export-$format'));
      await tester.pump(const Duration(milliseconds: 300));
      if (format == 'insert') {
        await dbUntil(tester, () => dbOn(_key('export-table')), 'the table');
        expect(
          tester.widget<TextField>(_key('export-table')).controller!.text,
          contains('formulas'),
        );
        await tester.tap(dbButton('Export').last);
        await tester.pump(const Duration(milliseconds: 300));
      }
      final f = File(saves.path!);
      await dbUntil(tester, () => f.existsSync(), 'the file $file');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      return f.readAsString();
    }

    final csv = await export('csv', 'out.csv');
    expect(csv, contains("'=1+1"));
    expect(csv, isNot(contains(',=1+1')));
    expect(csv, isNot(contains('\n=1+1')));
    final json = await export('json', 'out.json');
    expect(json, contains('=1+1'));
    expect(json, contains('plain'));
    final inserts = await export('insert', 'out.sql');
    expect(inserts, contains('INSERT INTO'));
    expect(inserts, contains('formulas'));
    expect(inserts, isNot(contains('person')));
  });

  // ---- DDL on MySQL vs PostgreSQL -------------------------------------------
  dbTest('a DDL statement on MySQL warns it cannot be rolled back; Cancel '
      'runs nothing, Run anyway runs it', (tester) async {
    await _mysql('drop table if exists e2e_ddl');
    addTearDown(() => _mysql('drop table if exists e2e_ddl'));
    await dbLaunchWith(tester, [
      (
        dbConn(
          'm',
          DbKind.mysql,
          dbMysqlPort,
          user: 'root',
          database: 'jeansh',
          name: 'MySQL sql',
        ),
        'mysecret',
      ),
    ], 'MySQL sql');
    await dbUntil(tester, () => dbOn(dbHas('people', exact: true)), 'tables');
    await tester.tap(dbHas('people', exact: true).first);
    await dbUntil(tester, () => dbOn(dbHas('ann', exact: true)), 'the rows');
    await _openSqlTab(tester);
    await _type(tester, 'create table e2e_ddl (a int)');
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(tester, () => dbOn(dbHas('rolled back')), 'the warning');
    await dbTap(tester, dbButton('Cancel'), 'Cancel');
    await tester.pumpAndSettle(dbStep);
    expect(await _mysql("show tables like 'e2e_ddl'"), isEmpty);
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(tester, () => dbOn(dbHas('rolled back')), 'the warning');
    await dbTap(tester, dbButton('Run anyway'), 'Run anyway');
    await dbUntil(tester, () => dbOn(_key('sql-note')), 'the run');
    expect(await _mysql("show tables like 'e2e_ddl'"), 'e2e_ddl');
  });

  dbTest('the same DDL on PostgreSQL runs with no such warning', (
    tester,
  ) async {
    await dbPsql('drop table if exists e2e_ddl');
    addTearDown(() => dbPsql('drop table if exists e2e_ddl'));
    await dbOpenPeople(tester);
    await _openSqlTab(tester);
    await _type(tester, 'create table e2e_ddl (a int)');
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(tester, () => dbOn(_key('sql-note')), 'the run');
    expect(dbOn(dbHas('rolled back')), isFalse);
    expect(await dbPsql("select to_regclass('e2e_ddl')"), 'e2e_ddl');
  });

  // ---- Copy row as JSON ------------------------------------------------------
  dbTest('Copy row as JSON copies that row, and looking copies nothing', (
    tester,
  ) async {
    await dbOpenPeople(tester);
    await Clipboard.setData(const ClipboardData(text: 'sentinel'));
    await tester.longPress(dbHas('person2', exact: true).first);
    await tester.pumpAndSettle(dbStep);
    expect(dbOn(dbHas('Copy row as JSON', exact: true)), isTrue);
    expect((await Clipboard.getData('text/plain'))?.text, 'sentinel');
    await tester.tap(dbHas('Copy row as JSON', exact: true).first);
    await tester.pumpAndSettle(dbStep);
    final copied = (await Clipboard.getData('text/plain'))?.text ?? '';
    expect(copied, contains('"name": "person2"'));
    expect(copied, contains('"city": "Oslo"'));
    expect(copied, isNot(contains('person3')));
  });
}
