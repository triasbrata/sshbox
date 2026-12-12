import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/mysql.dart';
import 'package:sshbox/src/db/mysql_engine.dart';
import 'package:sshbox/src/db/sql_browse.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/sqlite.dart';

/// The SQL browser's queries against real servers, one run per engine:
/// PostgreSQL (JEANSH_SQL_PG_HOST/PORT), MySQL (JEANSH_SQL_MYSQL_PORT, root
/// password `mysecret`, on 127.0.0.1) and the `sqlite3` on this machine. Each
/// skips itself where its server is not there.
Future<SqliteProcess> _localExec(String command) async {
  final process = await Process.start('sh', ['-c', command]);
  return (
    output: () async {
      final text = await process.stdout.transform(utf8.decoder).join();
      await process.exitCode;
      return text;
    }(),
    cancel: process.kill,
  );
}

Future<Socket?> _dial(String host, int port) async {
  try {
    return await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 2),
    );
  } on SocketException {
    return null;
  }
}

/// Numbers 1..250 as rows `g`, in the dialect's own way.
String _series(SqlDialect d, String into, String select) => switch (d) {
  SqlDialect.postgres =>
    'INSERT INTO $into SELECT $select FROM generate_series(1, 250) g',
  _ =>
    'INSERT INTO $into WITH RECURSIVE s(g) AS (SELECT 1 UNION ALL '
        'SELECT g + 1 FROM s WHERE g < 250) SELECT $select FROM s',
};

Future<void> _scenario(SqlEngine e, SqlDialect d, String schema) async {
  String q(String s) => d.quote(s);
  const cust = 'dbsql Cust', orders = 'dbsql_orders';
  Future<void> drop() => e.run(
    'DROP TABLE IF EXISTS ${d.qualified(schema, orders)};'
    'DROP TABLE IF EXISTS ${d.qualified(schema, cust)}',
  );
  await drop();
  addTearDown(drop);
  await e.run(
    'CREATE TABLE ${d.qualified(schema, cust)} (id int PRIMARY KEY, ${q('Na me')} '
    'varchar(40));'
    'CREATE TABLE ${d.qualified(schema, orders)} (id int PRIMARY KEY, cust int, '
    "note varchar(40) NOT NULL DEFAULT 'x', FOREIGN KEY (cust) REFERENCES "
    '${d == SqlDialect.sqlite ? q(cust) : d.qualified(schema, cust)}(id) ON DELETE CASCADE);'
    'INSERT INTO ${d.qualified(schema, cust)} VALUES (1, ${d.literal('ann')}), '
    "(2, ${d.literal("o'b\\rien")});"
    '${_series(d, d.qualified(schema, orders), "g, 1 + g % 2, 'n' || g".replaceAll("'n' || g", d == SqlDialect.postgres || d == SqlDialect.sqlite ? "'n' || g" : "concat('n', g)"))}',
  );

  final view = SqlTableView(dialect: d, schema: schema, table: orders);
  Future<List<List<String?>>> rows(String sql, {int max = 1000}) async =>
      (await e.run(sql, maxRows: max)).single.rows;
  Future<String?> one(String sql) async => (await rows(sql)).single.single;

  // A page holds 100 and says there are more; the last holds what is left.
  expect(
    await rows(view.pageQuery((size: 100, index: 0)), max: 101),
    hasLength(101),
  );
  final last = await rows(view.pageQuery((size: 100, index: 2)), max: 101);
  expect(last, hasLength(50));
  expect(last.first.first, '201');

  final desc = view.copyWith(sort: () => (column: 'id', desc: true));
  expect(
    [for (final r in await rows(desc.pageQuery((size: 3, index: 0)))) r.first],
    ['250', '249', '248', '247'],
  );

  // contains escapes its own wildcard; IN; AND and OR.
  final wild = view.copyWith(
    filters: [(on: true, column: 'note', op: SqlOp.contains, value: 'n2_')],
  );
  expect(await one(wild.countQuery), '0', reason: '_ is itself');
  final f2 = view.copyWith(
    filters: [
      (on: true, column: 'id', op: SqlOp.inList, value: '1, 2, 3'),
      (on: true, column: 'cust', op: SqlOp.eq, value: '2'),
    ],
  );
  expect(await one(f2.countQuery), '2');
  expect(await one(f2.copyWith(any: true).countQuery), '126');
  final starts = view.copyWith(
    filters: [(on: true, column: 'note', op: SqlOp.startsWith, value: 'n25')],
  );
  expect(await one(starts.countQuery), '2');

  // Structure, and a one-column foreign key.
  final info = await e.describe(schema, orders);
  expect(info.primaryKey, ['id']);
  expect(foreignKeyOf(info, 'cust')!.refTable, cust);
  expect(sqlDdl(d, info), contains('FOREIGN KEY'));

  // Pending changes: one transaction; a refused one leaves none.
  final target = (
    dialect: d,
    schema: schema,
    table: cust,
    columns: ['id', 'Na me'],
    key: [0],
  );
  final all = d.qualified(schema, cust);
  final before = await rows('SELECT * FROM $all ORDER BY 1');
  final good = DbChanges()
    ..set(before, 1, 1, "x'\\y")
    ..added.add({0: '3', 1: 'cy'})
    ..deleted.add(0);
  await e.runInTransaction(sqlStatements(target, good, before));
  final after = await rows('SELECT * FROM $all ORDER BY 1');
  expect(after, [
    ['2', "x'\\y"],
    ['3', 'cy'],
  ]);
  final bad = DbChanges()
    ..set(after, 0, 1, 'changed')
    ..added.add({0: '3', 1: 'dup'});
  await expectLater(
    e.runInTransaction(sqlStatements(target, bad, after)),
    throwsA(anything),
  );
  expect(await rows('SELECT * FROM $all ORDER BY 1'), after);
}

void main() {
  test('PostgreSQL', () async {
    final host = Platform.environment['JEANSH_SQL_PG_HOST'];
    final port =
        int.tryParse(Platform.environment['JEANSH_SQL_PG_PORT'] ?? '') ?? 5432;
    final socket = host == null ? null : await _dial(host, port);
    if (socket == null) return printOnFailure('skipped: no PostgreSQL');
    final session = await DbSession.over(
      (output: socket, input: socket),
      DbConnection(id: 'pg', kind: DbKind.postgres, hostId: 'b', port: port),
      'pgsecret',
    );
    addTearDown(session.close);
    final e = session.sql!;
    await _scenario(e, SqlDialect.postgres, 'public');
    // The catalog's estimate, never a count and never an error.
    await e.run('ANALYZE dbsql_orders');
    final rel = (await e.relations(schema: 'public'))
        .where((r) => r.name == 'dbsql_orders');
    // The save deleted customer 1, and its 125 orders went with it.
    expect(rel.single.rowEstimate, 125);
  });

  test('MySQL', () async {
    final port = int.tryParse(
      Platform.environment['JEANSH_SQL_MYSQL_PORT'] ?? '',
    );
    final socket = port == null ? null : await _dial('127.0.0.1', port);
    if (socket == null) return printOnFailure('skipped: no MySQL');
    final client = await MysqlClient.connect(
      (output: socket, input: socket),
      user: 'root',
      password: 'mysecret',
    );
    final e = MysqlEngine(
      client,
      redial: () async {
        final s = (await _dial('127.0.0.1', port!))!;
        return (output: s, input: s);
      },
      credentials: (user: 'root', password: 'mysecret', database: ''),
    );
    addTearDown(e.close);
    await e.run('CREATE DATABASE IF NOT EXISTS dbsqldb');
    addTearDown(() => e.run('DROP DATABASE IF EXISTS dbsqldb'));
    await _scenario(e, SqlDialect.mysql, 'dbsqldb');
  });

  test('SQLite', () async {
    final have =
        (await Process.run('sh', ['-c', 'command -v sqlite3'])).exitCode == 0;
    if (!have) return printOnFailure('skipped: no sqlite3');
    final dir = await Directory.systemTemp.createTemp('dbsql-sqlite');
    addTearDown(() => dir.delete(recursive: true));
    final e = await SqliteEngine.connect(
      _localExec,
      '${dir.path}/b.sqlite',
      readOnly: false,
      create: true,
    );
    addTearDown(e.close);
    await _scenario(e, SqlDialect.sqlite, 'main');
  });
}
