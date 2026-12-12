import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/ui/db_browser_page.dart';
import 'package:sshbox/src/ui/toast.dart';

/// A PostgreSQL stand-in with [total] rows `id, name`, keeping every
/// statement it is asked to run and every transaction it is handed.
class _Engine implements SqlEngine {
  _Engine({this.total = 250});

  final bool fk = false;
  final bool primaryKey = true;

  final int total;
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

class _Session extends DbSession {
  _Session(this._engine);
  final _Engine _engine;

  @override
  SqlEngine? get sql => _engine;
  @override
  String get hint => '';
  @override
  Future<Map<String, List<DbObject>>> objects(
    String filter, {
    String? type,
  }) async => {
    'public': [(name: 'people', type: 'BASE TABLE')],
  };
  @override
  Future<String> queryFor(String group, String name) async => '';
  @override
  Future<DbResult> run(String query) async => const DbResult();
}

void main() {
  testWidgets('a phone goes tables, table, detail, and back out again', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => ToastLayer(child: child!),
        home: Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => DbBrowserPage(
              db: const DbConnection(
                id: 'db',
                kind: DbKind.postgres,
                hostId: 'h',
                port: 5432,
              ),
              title: 'Shop',
              open: (_, {required confirmHostKey, required onSignIn}) async =>
                  _Session(_Engine(total: 5)),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Level 1: the tables, with the engine on top, no table yet.
    expect(find.byKey(const ValueKey('phone-engine')), findsOneWidget);
    expect(find.text('people'), findsOneWidget);
    expect(find.byKey(const ValueKey('row-cards')), findsNothing);
    expect(find.byTooltip('Back'), findsNothing);

    // Level 2: the table, as cards, with a way back.
    await tester.tap(find.text('people'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('row-cards')), findsOneWidget);
    expect(find.byKey(const ValueKey('phone-engine')), findsNothing);

    // Level 3: a row's detail over it. Back closes it first.
    await tester.tap(find.byKey(const ValueKey('row-card-0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('detail-panel')), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('detail-panel')), findsNothing);
    expect(find.byKey(const ValueKey('row-cards')), findsOneWidget);

    // Back again: to the tables.
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('phone-engine')), findsOneWidget);
  });
}
