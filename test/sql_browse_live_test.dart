import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/sql_browse.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/session/terminal_session.dart';

/// The SQL browser's queries against a real PostgreSQL: set JEANSH_SQL_PG_HOST
/// (and JEANSH_SQL_PG_PORT) to one, for instance a throwaway container.
/// Skips itself where there is none.
void main() {
  final host = Platform.environment['JEANSH_SQL_PG_HOST'];
  final port =
      int.tryParse(Platform.environment['JEANSH_SQL_PG_PORT'] ?? '') ?? 5432;

  Future<SqlEngine?> engine() async {
    if (host == null) return null;
    final Socket socket;
    try {
      socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 3),
      );
    } on SocketException {
      return null;
    }
    final session = await DbSession.over(
      (output: socket, input: socket),
      DbConnection(id: 'pg', kind: DbKind.postgres, hostId: 'box', port: port),
      'pgsecret',
    );
    addTearDown(session.close);
    return session.sql;
  }

  test('pages, sorts, filters, counts and one-transaction saves', () async {
    final e = await engine();
    if (e == null) return printOnFailure('skipped: no PostgreSQL');
    await e.run(
      'DROP TABLE IF EXISTS dbsql_orders; DROP TABLE IF EXISTS "dbsql Cust";'
      'CREATE TABLE "dbsql Cust" (id int PRIMARY KEY, "Na me" text);'
      'CREATE TABLE dbsql_orders (id int PRIMARY KEY, cust int REFERENCES '
      '"dbsql Cust"(id) ON DELETE CASCADE, note text NOT NULL DEFAULT \'x\');'
      "INSERT INTO \"dbsql Cust\" VALUES (1, 'ann'), (2, 'o''b\\\\rien');"
      'INSERT INTO dbsql_orders SELECT g, 1 + g % 2, \'n\' || g '
      'FROM generate_series(1, 250) g;',
    );
    addTearDown(
      () => e.run(
        'DROP TABLE IF EXISTS dbsql_orders; DROP TABLE IF EXISTS "dbsql Cust";',
      ),
    );
    const d = SqlDialect.postgres;
    const view = SqlTableView(
      dialect: d,
      schema: 'public',
      table: 'dbsql_orders',
    );

    // A page holds 100 and says there are more.
    var rows = (await e.run(
      view.pageQuery((size: 100, index: 0)),
      maxRows: 101,
    )).single.rows;
    expect(rows, hasLength(101));
    rows = (await e.run(
      view.pageQuery((size: 100, index: 2)),
      maxRows: 101,
    )).single.rows;
    expect(rows, hasLength(50));
    expect(rows.first.first, '201');

    // Sort, both ways.
    final desc = view.copyWith(sort: () => (column: 'id', desc: true));
    rows = (await e.run(desc.pageQuery((size: 3, index: 0)))).single.rows;
    expect([for (final r in rows) r.first], ['250', '249', '248', '247']);

    // Filters: contains escapes its own wildcard, IN, AND/OR.
    final f = view.copyWith(
      filters: [(on: true, column: 'note', op: SqlOp.contains, value: 'n2_')],
    );
    expect(
      (await e.run(f.countQuery)).single.rows.single.single,
      '0',
      reason: '_ is itself, not a wildcard',
    );
    final f2 = view.copyWith(
      filters: [
        (on: true, column: 'id', op: SqlOp.inList, value: '1, 2, 3'),
        (on: true, column: 'cust', op: SqlOp.eq, value: '2'),
      ],
    );
    expect((await e.run(f2.countQuery)).single.rows.single.single, '2');
    expect(
      (await e.run(f2.copyWith(any: true).countQuery))
          .single
          .rows
          .single
          .single,
      '126',
      reason: 'OR: ids 1-3 plus every odd id (cust 2): 125 odd, id 2 is the extra',
    );

    // The estimate is the catalog's, and never an error.
    await e.run('ANALYZE dbsql_orders');
    final rel = (await e.relations(schema: 'public'))
        .firstWhere((r) => r.name == 'dbsql_orders');
    expect(rel.rowEstimate, 250);

    // Structure reads back, and the foreign key is followed one-column.
    final info = await e.describe('public', 'dbsql_orders');
    expect(info.primaryKey, ['id']);
    expect(foreignKeyOf(info, 'cust')!.refTable, 'dbsql Cust');
    expect(
      sqlDdl(d, info),
      contains('REFERENCES "public"."dbsql Cust" ("id")'),
    );

    // Pending changes: one transaction, nothing half-made.
    final target = (
      dialect: d,
      schema: 'public',
      table: 'dbsql Cust',
      columns: ['id', 'Na me'],
      key: [0],
    );
    final custRows = (await e.run(
      'SELECT * FROM "public"."dbsql Cust" ORDER BY 1',
    )).single.rows;
    final good = DbChanges()
      ..set(custRows, 1, 1, "x'\\y")
      ..added.add({0: '3', 1: 'cy'})
      ..deleted.add(0);
    await e.runInTransaction(sqlStatements(target, good, custRows));
    final after = (await e.run(
      'SELECT * FROM "public"."dbsql Cust" ORDER BY 1',
    )).single.rows;
    expect(after, [
      ['2', "x'\\y"],
      ['3', 'cy'],
    ]);

    // A refused statement leaves none of the others made.
    final bad = DbChanges()
      ..set(after, 0, 1, 'changed')
      ..added.add({0: '3', 1: 'dup'});
    await expectLater(
      e.runInTransaction(sqlStatements(target, bad, after)),
      throwsA(anything),
    );
    final still = (await e.run(
      'SELECT * FROM "public"."dbsql Cust" ORDER BY 1',
    )).single.rows;
    expect(still, after);
  });
}
