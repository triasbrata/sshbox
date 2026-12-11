import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/sql_script.dart';

void main() {
  test('statements split at ; outside strings, names, comments, bodies', () {
    const s = '''SELECT 1;
-- a comment; with a semicolon
SELECT ';' AS x, "a;b", `c;d`, E'it\\'s; fine';
/* block; */ SELECT \$\$ ; \$\$;
SELECT 'it''s; ok'
''';
    expect(
      [for (final x in splitStatements(s)) x.text],
      [
        'SELECT 1',
        "-- a comment; with a semicolon\nSELECT ';' AS x, \"a;b\", `c;d`, E'it\\'s; fine'",
        '/* block; */ SELECT \$\$ ; \$\$',
        "SELECT 'it''s; ok'",
      ],
    );
  });

  test('a trigger stays whole, CASE … END inside it too', () {
    const trigger =
        'CREATE TRIGGER t AFTER INSERT ON a BEGIN '
        'UPDATE b SET x = CASE WHEN 1 THEN 2 END; INSERT INTO c VALUES (1); END';
    final all = splitStatements('SELECT 1; $trigger; SELECT 2');
    expect([for (final x in all) x.text], ['SELECT 1', trigger, 'SELECT 2']);
    // The cursor anywhere inside the body is in the trigger.
    final s = 'SELECT 1; $trigger; SELECT 2';
    expect(statementAt(s, s.indexOf('INSERT INTO c'))!.text, trigger);
    // A BEGIN outside a trigger splits as usual (a transaction).
    expect(
      [for (final x in splitStatements('BEGIN; SELECT 1; END')) x.text],
      ['BEGIN', 'SELECT 1', 'END'],
    );
  });

  test('empty and comment-only statements are dropped', () {
    expect(splitStatements(';;  ;\n-- nothing\n;/* x */;'), isEmpty);
    expect(splitStatements(''), isEmpty);
  });

  test('ranges point into the text', () {
    const s = 'SELECT 1;\n  SELECT 2;';
    final all = splitStatements(s);
    expect(s.substring(all[1].start, all[1].end), 'SELECT 2');
  });

  group('the statement at the cursor', () {
    const s = 'SELECT 1;\nSELECT 2;\n\nSELECT 3';
    String at(int o) => statementAt(s, o)!.text;
    test('inside, at its edges and on its semicolon', () {
      expect(at(3), 'SELECT 1');
      expect(at(0), 'SELECT 1');
      expect(at(8), 'SELECT 1');
      expect(at(9), 'SELECT 1');
      expect(at(s.indexOf('SELECT 2') + 4), 'SELECT 2');
      expect(at(s.length), 'SELECT 3');
    });
    test('between statements, the one before', () {
      expect(at(s.indexOf('\n\n') + 1), 'SELECT 2');
    });
    test('none in an empty script', () {
      expect(statementAt('  ', 1), isNull);
    });
  });

  test(
    'a selection runs alone, no selection runs the cursor, all runs all',
    () {
      const s = 'SELECT 1; SELECT 2; SELECT 3;';
      expect(
        [for (final x in toRun(s, selStart: 10, selEnd: 19)) x.text],
        ['SELECT 2'],
      );
      expect(
        [for (final x in toRun(s, selStart: 12, selEnd: 12)) x.text],
        ['SELECT 2'],
      );
      expect(toRun(s, selStart: 0, selEnd: 0, all: true), hasLength(3));
      expect(toRun('  ', selStart: 0, selEnd: 0), isEmpty);
      // A selection keeps offsets into the whole script.
      final sel = toRun(s, selStart: 10, selEnd: 19).single;
      expect(s.substring(sel.start, sel.end), 'SELECT 2');
    },
  );

  group('where an error points', () {
    test('the token PostgreSQL names', () {
      const st = 'SELECT * FORM people';
      final r = errorRange('ERROR: syntax error at or near "FORM"', st)!;
      expect(st.substring(r.start, r.end), 'FORM');
    });
    test('MySQL near', () {
      const st = 'SELEC 1';
      final r = errorRange(
        "You have an error ... near 'SELEC 1' at line 1",
        st,
      )!;
      expect(st.substring(r.start, r.end), 'SELEC 1');
    });
    test('a 1-based position', () {
      const st = 'SELECT nope FROM t';
      final r = errorRange(
        'ERROR: column "nope" does not exist\nPosition: 8',
        st,
      )!;
      expect(st.substring(r.start, r.end), 'nope');
    });
    test('nothing to point at', () {
      expect(errorRange('connection refused', 'SELECT 1'), isNull);
    });
  });

  group('the table a SELECT reads', () {
    String? t(String s) => singleTableOf(s);
    test('one table, with or without schema, quotes or an alias', () {
      expect(t('SELECT * FROM users'), 'users');
      expect(
        t('select id, name from public.users u where id > 1'),
        'public.users',
      );
      expect(
        t('SELECT * FROM "public"."users" ORDER BY 1 LIMIT 5;'),
        'public.users',
      );
      expect(t('SELECT * FROM `shop`.`orders` AS o'), 'shop.orders');
    });
    test('not a join, a list, a union or a subquery', () {
      expect(t('SELECT * FROM a JOIN b ON a.id = b.id'), isNull);
      expect(t('SELECT * FROM a, b'), isNull);
      expect(t('SELECT * FROM a UNION SELECT * FROM b'), isNull);
      expect(t('SELECT (SELECT 1) FROM a'), isNull);
      expect(t('SELECT 1'), isNull);
      expect(t('UPDATE a SET x = 1'), isNull);
    });
  });
}
