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

  group('the Raw filter', () {
    const page = (size: 50, index: 0);
    SqlTableView view(
      SqlDialect d,
      String raw, {
      List<String> key = const ['id'],
    }) => SqlTableView(
      dialect: d,
      schema: 'public',
      table: 'people',
      key: key,
      raw: raw,
    );

    test('stands in for the conditions, in the same paging path', () {
      final v = view(SqlDialect.postgres, "age > 30 AND city = 'x'");
      expect(
        v.pageQuery(page),
        '''SELECT * FROM "public"."people" WHERE (age > 30 AND city = 'x') '''
        'ORDER BY "id" LIMIT 51',
      );
      expect(
        v.countQuery,
        '''SELECT count(*) FROM "public"."people" WHERE (age > 30 AND city = 'x')''',
      );
      expect(v.filtered, isTrue);
    });

    test('an empty one asks nothing', () {
      final v = view(SqlDialect.postgres, '  ');
      expect(v.pageQuery(page), isNot(contains('WHERE')));
      expect(v.filtered, isFalse);
    });

    for (final bad in [
      '1=1; DROP TABLE x',
      '1=1;',
      '1=1 -- and so on',
      '1=1 /* x */',
      "name = 'open",
      '(1=1',
      '1=1) OR (2=2',
      r'$$ x $$',
    ]) {
      test('refuses ${bad.replaceAll('\n', ' ')}', () {
        expect(
          () => view(SqlDialect.postgres, bad).pageQuery(page),
          throwsA(isA<DbException>()),
        );
        expect(
          () => view(SqlDialect.postgres, bad).countQuery,
          throwsA(isA<DbException>()),
        );
      });
    }

    test('a ; or -- inside a string or a quoted name is only text', () {
      expect(
        view(
          SqlDialect.postgres,
          "note = 'a;b -- c' AND \"x;y\" = 1",
        ).pageQuery(page),
        contains("note = 'a;b -- c' AND \"x;y\" = 1"),
      );
      expect(
        view(SqlDialect.postgres, "name = 'it''s;'").pageQuery(page),
        contains("'it''s;'"),
      );
    });

    test('MySQL reads a backslash as an escape, so \\\' does not close', () {
      expect(
        () => view(
          SqlDialect.mysql,
          r"a = 'x\'; DROP TABLE t; -- '",
        ).pageQuery(page),
        // The string runs to the last quote: one string, one expression.
        returnsNormally,
      );
      expect(
        () =>
            view(SqlDialect.mysql, r"a = 'x\\'; DROP TABLE t").pageQuery(page),
        throwsA(isA<DbException>()),
      );
      // PostgreSQL does not: the backslash is text and the quote closes.
      expect(
        () => view(
          SqlDialect.postgres,
          r"a = 'x\'; DROP TABLE t",
        ).pageQuery(page),
        throwsA(isA<DbException>()),
      );
    });

    test('an error is placed by line and column inside the expression', () {
      final v = view(SqlDialect.postgres, 'age >\n  nope!');
      final sql = v.pageQuery(page);
      final at = sql.indexOf('nope') + 1;
      final note = rawErrorNote(
        'ERROR: column "nope" does not exist\nPosition: $at',
        sql,
        v.raw,
      );
      expect(note, startsWith('Error at line 2, column 3\n'));
      expect(rawErrorNote('ERROR: boom', sql, v.raw), 'ERROR: boom');
    });
  });

  test('the operator list is every comparison the design names', () {
    expect(
      [for (final o in SqlOp.values) o.label],
      containsAll([
        '=',
        '≠',
        '<',
        '≤',
        '>',
        '≥',
        'contains',
        'starts with',
        'in',
        'is null',
        'is not null',
        'between',
      ]),
    );
    expect(SqlOp.isNull.needsValue, isFalse);
    expect(SqlOp.isNotNull.needsValue, isFalse);
    expect(SqlOp.between.needsValue, isTrue);
  });

  group('the BETWEEN operator', () {
    String q(SqlDialect d, String v) => sqlCondition(d, 1, (
      on: true,
      column: 'age',
      op: SqlOp.between,
      value: v,
    ));

    test('takes low and high, on every engine', () {
      expect(
        q(SqlDialect.postgres, '10, 20'),
        '"age" BETWEEN E\'10\' AND E\'20\'',
      );
      expect(q(SqlDialect.mysql, '10,20'), contains('`age` BETWEEN'));
      expect(q(SqlDialect.sqlite, '1, 2'), contains('BETWEEN'));
    });

    test('refuses anything but two values', () {
      for (final v in ['10', '1, 2, 3', ', 5', '5,']) {
        expect(() => q(SqlDialect.postgres, v), throwsA(isA<DbException>()));
      }
    });
  });
}
