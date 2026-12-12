import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart' show DbChanges;
import 'package:sshbox/src/db/sql_browse.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/wire.dart' show DbException;

SqlTableView _view(SqlDialect d, {String schema = 'public'}) =>
    SqlTableView(dialect: d, schema: schema, table: 'orders');

void main() {
  ddlTests();
  final pg = _view(SqlDialect.postgres);

  test('a page reads one row more than it holds, from its offset', () {
    expect(
      pg.pageQuery((size: 100, index: 0)),
      'SELECT * FROM "public"."orders" LIMIT 101',
    );
    expect(
      pg.pageQuery((size: 50, index: 3)),
      'SELECT * FROM "public"."orders" LIMIT 51 OFFSET 150',
    );
  });

  test('each engine quotes its own way', () {
    expect(
      _view(SqlDialect.mysql, schema: 'shop').pageQuery((size: 10, index: 0)),
      'SELECT * FROM `shop`.`orders` LIMIT 11',
    );
    expect(
      SqlTableView(
        dialect: SqlDialect.sqlite,
        schema: '',
        table: 'Or"ders',
      ).pageQuery((size: 10, index: 1)),
      'SELECT * FROM "Or""ders" ORDER BY rowid LIMIT 11 OFFSET 10',
    );
  });

  test('filters join by AND or OR, and a switched-off row asks nothing', () {
    const filters = <SqlFilter>[
      (on: true, column: 'status', op: SqlOp.eq, value: "o'k"),
      (on: false, column: 'city', op: SqlOp.eq, value: 'x'),
      (on: true, column: 'total', op: SqlOp.gt, value: '100'),
    ];
    final v = pg.copyWith(filters: filters);
    expect(
      v.pageQuery((size: 10, index: 0)),
      contains('''WHERE "status" = E'o''k' AND "total" > E'100' LIMIT'''),
    );
    expect(
      v.copyWith(any: true).pageQuery((size: 10, index: 0)),
      contains('''"status" = E'o''k' OR "total" > E'100\''''),
    );
    expect(v.filtered, isTrue);
    expect(
      pg
          .copyWith(
            filters: [(on: false, column: 'a', op: SqlOp.eq, value: 'b')],
          )
          .filtered,
      isFalse,
    );
    // The blank row the filter bar always holds asks nothing.
    expect(
      pg
          .copyWith(filters: [(on: true, column: '', op: SqlOp.eq, value: '')])
          .filtered,
      isFalse,
    );
  });

  test('contains escapes the value\'s own % _ and the escape character', () {
    String cond(SqlDialect d, SqlOp op, String v) =>
        sqlCondition(d, 1, (on: true, column: 'n', op: op, value: v));
    expect(
      cond(SqlDialect.postgres, SqlOp.contains, '50%_!'),
      '''"n"::text LIKE E'%50!%!_!!%' ESCAPE '!\'''',
    );
    expect(
      cond(SqlDialect.mysql, SqlOp.startsWith, 'a'),
      '''CAST(`n` AS CHAR) LIKE 'a%' ESCAPE '!\'''',
    );
    expect(
      cond(SqlDialect.sqlite, SqlOp.notContains, 'a'),
      '''CAST("n" AS TEXT) NOT LIKE '%a%' ESCAPE '!\'''',
    );
    expect(
      cond(SqlDialect.postgres, SqlOp.inList, 'a, b'),
      '''"n" IN (E'a', E'b')''',
    );
    expect(cond(SqlDialect.postgres, SqlOp.isNull, ''), '"n" IS NULL');
  });

  test('a half-filled row is named before anything is sent', () {
    for (final f in <SqlFilter>[
      (on: true, column: 'a', op: SqlOp.eq, value: ''),
      (on: true, column: '', op: SqlOp.eq, value: 'x'),
    ]) {
      expect(
        () => pg.copyWith(filters: [f]).pageQuery((size: 10, index: 0)),
        throwsA(isA<DbException>()),
      );
    }
  });

  test('a header orders ascending, then descending, then not at all', () {
    final a = nextSort(null, 'id');
    expect(a, (column: 'id', desc: false));
    final d = nextSort(a, 'id');
    expect(d, (column: 'id', desc: true));
    expect(nextSort(d, 'id'), isNull);
    expect(nextSort(d, 'city'), (column: 'city', desc: false));
    expect(
      pg.copyWith(sort: () => d).pageQuery((size: 10, index: 0)),
      'SELECT * FROM "public"."orders" ORDER BY "id" DESC LIMIT 11',
    );
  });

  test('the exact count follows the filters', () {
    expect(pg.countQuery, 'SELECT count(*) FROM "public"."orders"');
    expect(
      pg
          .copyWith(
            filters: [(on: true, column: 'a', op: SqlOp.eq, value: '1')],
          )
          .countQuery,
      '''SELECT count(*) FROM "public"."orders" WHERE "a" = E'1\'''',
    );
  });

  test('the page label says estimated, and never fewer pages than seen', () {
    expect(pageLabel(0, 100, const SqlTotal(12400)), '≈ 1 / 124');
    expect(pageLabel(0, 100, const SqlTotal(12400, exact: true)), '1 / 124');
    expect(pageLabel(4, 100, const SqlTotal(120)), '≈ 5 / 5');
    expect(pageLabel(2, 100, const SqlTotal.unknown()), '3');
  });

  group('pending changes as statements', () {
    final rows = <List<String?>>[
      ['1', 'ann', 'x'],
      ['2', null, 'y'],
      ['3', 'cy', 'z'],
    ];
    SqlEditTarget target(SqlDialect d) => (
      dialect: d,
      schema: 'public',
      table: 'people',
      columns: ['id', 'Name', 'note'],
      key: [0],
    );

    test('deletes, updates, then inserts, each found by its key', () {
      final c = DbChanges()
        ..deleted.add(2)
        ..set(rows, 0, 1, "o'neil")
        ..set(rows, 1, 2, null)
        ..added.add({1: 'new'});
      expect(sqlStatements(target(SqlDialect.postgres), c, rows), [
        'DELETE FROM "public"."people" WHERE "id" = E\'3\';',
        'UPDATE "public"."people" SET "Name" = E\'o\'\'neil\' WHERE "id" = E\'1\';',
        'UPDATE "public"."people" SET "note" = NULL WHERE "id" = E\'2\';',
        'INSERT INTO "public"."people" ("Name") VALUES (E\'new\');',
      ]);
    });

    test('an empty new row takes every default, as each engine says it', () {
      final c = DbChanges()..added.add({});
      expect(
        sqlStatements(target(SqlDialect.postgres), c, rows).single,
        'INSERT INTO "public"."people" DEFAULT VALUES;',
      );
      expect(
        sqlStatements(target(SqlDialect.mysql), c, rows).single,
        'INSERT INTO `public`.`people` () VALUES ();',
      );
    });

    test('an edit that sets a cell back to what it was is no change', () {
      final c = DbChanges()
        ..set(rows, 0, 1, 'x')
        ..set(rows, 0, 1, 'ann');
      expect(c.isEmpty, isTrue);
      expect(sqlStatements(target(SqlDialect.postgres), c, rows), isEmpty);
    });

    test('a duplicate copies every column but the key', () {
      expect(duplicateOf(rows, 0, [0]), {1: 'ann', 2: 'x'});
    });
  });
}

void ddlTests() {
  const info = SqlTableInfo(
    schema: 'public',
    name: 'orders',
    columns: [
      SqlColumnInfo(
        name: 'id',
        type: 'bigint',
        nullable: false,
        primaryKey: true,
      ),
      SqlColumnInfo(name: 'customer_id', type: 'bigint'),
      SqlColumnInfo(
        name: 'status',
        type: 'text',
        nullable: false,
        defaultValue: "'new'",
      ),
    ],
    indexes: [
      SqlIndexInfo(
        name: 'orders_pkey',
        columns: ['id'],
        unique: true,
        primary: true,
      ),
      SqlIndexInfo(name: 'orders_status', columns: ['status']),
    ],
    foreignKeys: [
      SqlForeignKey(
        name: 'orders_customer_fk',
        columns: ['customer_id'],
        refSchema: 'public',
        refTable: 'customers',
        refColumns: ['id'],
        onDelete: 'CASCADE',
      ),
    ],
  );

  test('the DDL reads the columns, keys and indexes back', () {
    expect(
      sqlDdl(SqlDialect.postgres, info),
      '''CREATE TABLE "public"."orders" (
  "id" bigint NOT NULL,
  "customer_id" bigint,
  "status" text NOT NULL DEFAULT 'new',
  PRIMARY KEY ("id"),
  CONSTRAINT "orders_customer_fk" FOREIGN KEY ("customer_id") REFERENCES "public"."customers" ("id") ON DELETE CASCADE
);
CREATE INDEX "orders_status" ON "public"."orders" ("status");''',
    );
    expect(
      sqlDdl(SqlDialect.mysql, info),
      startsWith('CREATE TABLE `orders` (\n  `id` bigint NOT NULL'),
    );
  });

  test('a jump follows a one-column foreign key only', () {
    expect(foreignKeyOf(info, 'customer_id')!.refTable, 'customers');
    expect(foreignKeyOf(info, 'status'), isNull);
  });

  group('the order a read has with no sort chosen', () {
    SqlTableView view(SqlDialect d, {List<String> key = const []}) =>
        SqlTableView(dialect: d, schema: 'public', table: 'people', key: key);
    const page = (size: 50, index: 0);

    test('is the primary key, every column of it, in order', () {
      final sql = view(SqlDialect.postgres, key: ['a', 'b']).pageQuery(page);
      expect(sql, contains('ORDER BY "a", "b"'));
    });

    test('a chosen sort wins over it', () {
      final v = view(
        SqlDialect.postgres,
        key: ['id'],
      ).copyWith(sort: () => (column: 'age', desc: true));
      expect(v.pageQuery(page), contains('ORDER BY "age" DESC'));
      expect(v.pageQuery(page), isNot(contains('"id"')));
    });

    test('SQLite with no key reads by rowid; others read unordered', () {
      expect(
        view(SqlDialect.sqlite).pageQuery(page),
        contains('ORDER BY rowid'),
      );
      expect(view(SqlDialect.sqlite).unordered, isFalse);
      final pg = view(SqlDialect.postgres);
      expect(pg.pageQuery(page), isNot(contains('ORDER BY')));
      expect(pg.unordered, isTrue);
      expect(view(SqlDialect.postgres, key: ['id']).unordered, isFalse);
    });

    test('MySQL quotes the key its own way', () {
      expect(
        view(SqlDialect.mysql, key: ['id']).pageQuery(page),
        contains('ORDER BY `id`'),
      );
    });
  });
}
