import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/postgres.dart';
import 'package:sshbox/src/db/postgres_engine.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/wire.dart';
import 'package:sshbox/src/session/terminal_session.dart';

Future<Tunnel?> _dial(int port) async {
  try {
    final socket = await Socket.connect(
      '127.0.0.1',
      port,
      timeout: const Duration(seconds: 2),
    );
    return (output: socket, input: socket);
  } on SocketException {
    return null;
  }
}

final _pgPort =
    int.tryParse(Platform.environment['JEANSH_PG_PORT'] ?? '') ?? 55432;

void main() {
  group('SqlDialect', () {
    test('quotes identifiers its own way', () {
      expect(SqlDialect.postgres.quote('a"b'), '"a""b"');
      expect(SqlDialect.sqlite.quote('a"b'), '"a""b"');
      expect(SqlDialect.mysql.quote('a`b'), '`a``b`');
      expect(SqlDialect.mariadb.qualified('db', 't'), '`db`.`t`');
      expect(SqlDialect.postgres.qualified('', 't'), '"t"');
    });

    test('literals read back as themselves', () {
      expect(SqlDialect.postgres.literal(null), 'NULL');
      expect(SqlDialect.postgres.literal(r"a\b'c"), r"E'a\\b''c'");
      expect(SqlDialect.mysql.literal(r"a\b'c"), r"'a\\b''c'");
      expect(SqlDialect.sqlite.literal(r"a\b'c"), r"'a\b''c'");
      expect(
        () => SqlDialect.sqlite.literal('a\u0000'),
        throwsA(isA<DbException>()),
      );
    });

    test('pages and explains per dialect', () {
      expect(
        SqlDialect.mysql.page('SELECT 1;', limit: 10, offset: 20),
        'SELECT 1 LIMIT 10 OFFSET 20',
      );
      expect(SqlDialect.sqlite.page('SELECT 1', limit: 5), 'SELECT 1 LIMIT 5');
      expect(
        SqlDialect.mysql.explainStatement('SELECT 1'),
        'EXPLAIN FORMAT=TREE SELECT 1',
      );
      expect(
        SqlDialect.mariadb.explainStatement('SELECT 1'),
        'EXPLAIN SELECT 1',
      );
      expect(
        SqlDialect.sqlite.explainStatement('SELECT 1'),
        'EXPLAIN QUERY PLAN SELECT 1',
      );
      expect(
        SqlDialect.postgres.explainStatement('SELECT 1', analyze: true),
        'EXPLAIN (ANALYZE, BUFFERS) SELECT 1',
      );
      expect(SqlDialect.mysql.transactionalDdl, isFalse);
      expect(SqlDialect.sqlite.transactionalDdl, isTrue);
      expect(
        SqlDialect.postgres.selectAll('public', 'T'),
        'SELECT * FROM "public"."T" LIMIT 100',
      );
    });
  });

  test(
    'PostgreSQL engine: metadata, run, transaction, explain, cancel',
    () async {
      final tunnel = await _dial(_pgPort);
      if (tunnel == null) {
        return printOnFailure('skipped: no server on $_pgPort');
      }
      final client = await PostgresClient.connect(
        tunnel,
        user: 'postgres',
        password: 'pgsecret',
      );
      final engine = PostgresEngine(
        client,
        redial: () async => (await _dial(_pgPort))!,
      );
      addTearDown(engine.close);
      expect(engine.dialect, SqlDialect.postgres);
      expect(await engine.serverVersion(), isNotEmpty);

      await engine.run(
        'DROP SCHEMA IF EXISTS dbeng CASCADE; CREATE SCHEMA dbeng; '
        'CREATE TABLE dbeng.owner (id int PRIMARY KEY, name text NOT NULL); '
        'CREATE TABLE dbeng.pet (id serial PRIMARY KEY, owner_id int NOT NULL '
        'REFERENCES dbeng.owner(id) ON DELETE CASCADE ON UPDATE RESTRICT, '
        "nick text DEFAULT 'rex'); "
        'CREATE INDEX pet_nick ON dbeng.pet (nick, owner_id); '
        'CREATE VIEW dbeng.pet_v AS SELECT * FROM dbeng.pet',
      );
      addTearDown(() => engine.run('DROP SCHEMA IF EXISTS dbeng CASCADE'));

      expect(await engine.schemas(), contains('dbeng'));
      final relations = await engine.relations(schema: 'dbeng');
      expect(
        [for (final r in relations) (r.name, r.kind)],
        [
          ('owner', SqlRelationKind.table),
          ('pet', SqlRelationKind.table),
          ('pet_v', SqlRelationKind.view),
        ],
      );
      expect(
        (await engine.relations()).any((r) => r.schema == 'pg_catalog'),
        isFalse,
      );

      final info = await engine.describe('dbeng', 'pet');
      expect(info.columns, const [
        SqlColumnInfo(
          name: 'id',
          type: 'integer',
          nullable: false,
          defaultValue: "nextval('dbeng.pet_id_seq'::regclass)",
          primaryKey: true,
        ),
        SqlColumnInfo(name: 'owner_id', type: 'integer', nullable: false),
        SqlColumnInfo(name: 'nick', type: 'text', defaultValue: "'rex'::text"),
      ]);
      expect(info.primaryKey, ['id']);
      expect(info.indexes, const [
        SqlIndexInfo(
          name: 'pet_nick',
          columns: ['nick', 'owner_id'],
          method: 'btree',
        ),
        SqlIndexInfo(
          name: 'pet_pkey',
          columns: ['id'],
          unique: true,
          primary: true,
          method: 'btree',
        ),
      ]);
      expect(info.foreignKeys, const [
        SqlForeignKey(
          name: 'pet_owner_id_fkey',
          columns: ['owner_id'],
          refSchema: 'dbeng',
          refTable: 'owner',
          refColumns: ['id'],
          onDelete: 'CASCADE',
          onUpdate: 'RESTRICT',
        ),
      ]);

      final inserted = await engine.run(
        "INSERT INTO dbeng.owner VALUES (1, 'ann'), (2, 'bo')",
      );
      expect(inserted.single.affected, 2);
      final rows = await engine.run(
        'SELECT * FROM dbeng.owner ORDER BY id',
        maxRows: 1,
      );
      expect(rows.single.rows, [
        ['1', 'ann'],
      ]);
      expect(rows.single.truncated, isTrue);

      // All or none.
      await expectLater(
        engine.runInTransaction([
          "INSERT INTO dbeng.owner VALUES (3, 'cy');",
          "INSERT INTO dbeng.owner VALUES (1, 'dup');",
        ]),
        throwsA(isA<DbException>()),
      );
      expect(
        (await engine.run('SELECT count(*) FROM dbeng.owner'))
            .single
            .rows
            .single,
        ['2'],
      );

      expect(
        await engine.explain('SELECT * FROM dbeng.owner'),
        contains('Seq Scan'),
      );

      // A cancel stops a running statement, and says why.
      expect(engine.canCancel, isTrue);
      final slow = engine.run('SELECT pg_sleep(30)');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await engine.cancel();
      await expectLater(
        slow,
        throwsA(
          isA<DbException>().having(
            (e) => e.message,
            'message',
            contains('cancel'),
          ),
        ),
      );
      expect((await engine.run('SELECT 1')).single.rows.single, ['1']);
    },
  );
}
