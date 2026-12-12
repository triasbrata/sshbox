import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/safety/classifier.dart';

CommandRisk pg(String s) => classifySql(s, SqlDialect.postgres).risk;
CommandRisk my(String s) => classifySql(s, SqlDialect.mysql).risk;
CommandRisk lite(String s) => classifySql(s, SqlDialect.sqlite).risk;

void main() {
  group('reads', () {
    test('plain reads', () {
      for (final s in [
        'SELECT 1',
        'select * from users where id = 1;',
        'EXPLAIN SELECT * FROM t',
        'SHOW TABLES',
        'DESCRIBE users',
        'VALUES (1),(2)',
        'TABLE users',
        '(SELECT 1) UNION (SELECT 2)',
        'WITH a AS (SELECT 1) SELECT * FROM a',
        'SELECT * FROM t FOR UPDATE',
        'SELECT * FROM t FOR NO KEY UPDATE',
        'BEGIN; SELECT 1; COMMIT',
        'SET search_path TO public',
        'USE shop',
        "SELECT 'DROP TABLE x'",
        'SELECT "update" FROM t',
        'SELECT 1 -- ; DROP TABLE x',
        'SELECT /* DELETE FROM t */ 1',
        r'SELECT $$ DROP TABLE x; $$',
        '',
        '  ;  ',
      ]) {
        expect(pg(s), CommandRisk.read, reason: s);
      }
    });

    test('a function named like a verb is not the verb', () {
      expect(my("SELECT INSERT('abc', 1, 1, 'x')"), CommandRisk.read);
      expect(my("SELECT REPLACE('abc', 'a', 'b')"), CommandRisk.read);
    });

    test('explain without analyze never runs the statement', () {
      expect(pg('EXPLAIN DELETE FROM t'), CommandRisk.read);
      expect(pg('EXPLAIN (VERBOSE) UPDATE t SET a = 1'), CommandRisk.read);
    });

    test('explain analyze runs it, so it takes the statement\'s class', () {
      expect(pg('EXPLAIN ANALYZE SELECT 1'), CommandRisk.read);
      expect(
        pg('EXPLAIN ANALYZE UPDATE t SET a = 1 WHERE id = 1'),
        CommandRisk.data,
      );
      expect(
        pg('EXPLAIN (ANALYZE, BUFFERS) DELETE FROM t'),
        CommandRisk.destructive,
      );
      expect(my('EXPLAIN ANALYZE DELETE FROM t WHERE a = 1'), CommandRisk.data);
    });
  });

  group('data-changing', () {
    test('dml with a where', () {
      for (final s in [
        "INSERT INTO t (a) VALUES (1)",
        'INSERT INTO t SELECT * FROM u',
        'UPDATE t SET a = 1 WHERE id = 3',
        'DELETE FROM t WHERE id = 3',
        'MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE',
        'WITH d AS (DELETE FROM t WHERE id = 1 RETURNING *) SELECT * FROM d',
        'WITH i AS (INSERT INTO t VALUES (1) RETURNING id) SELECT * FROM i',
        'INSERT INTO t VALUES (1) ON CONFLICT DO UPDATE SET a = 2',
        'COPY t FROM STDIN',
        'CALL do_things()',
        'SELECT nextval(\'seq\')',
        'SELECT pg_terminate_backend(12)',
        'SET default_transaction_read_only = off',
        'SET ROLE admin',
        'SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE',
        'SELECT * INTO backup FROM t', // creates a table: ddl in pg
      ]) {
        expect(pg(s).isWrite, isTrue, reason: s);
        expect(pg(s), isNot(CommandRisk.destructive), reason: s);
      }
      expect(pg('SELECT * INTO backup FROM t'), CommandRisk.ddl);
    });

    test('mysql and sqlite dialect bits', () {
      expect(my('REPLACE INTO t VALUES (1)'), CommandRisk.data);
      expect(
        my('INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = 2'),
        CommandRisk.data,
      );
      expect(my("SELECT 1 INTO OUTFILE '/tmp/x'"), CommandRisk.data);
      expect(my('SELECT a INTO @v FROM t'), CommandRisk.read);
      expect(my('SET GLOBAL max_connections = 10'), CommandRisk.ddl);
      expect(my('SET @a = 1'), CommandRisk.read);
      expect(lite('PRAGMA table_info(users)'), CommandRisk.read);
      expect(lite('PRAGMA foreign_keys'), CommandRisk.read);
      expect(lite('PRAGMA foreign_keys = OFF'), CommandRisk.data);
      expect(lite('PRAGMA journal_mode(wal)'), CommandRisk.data);
      expect(lite('INSERT OR REPLACE INTO t VALUES (1)'), CommandRisk.data);
      expect(lite('VACUUM'), CommandRisk.ddl);
    });

    test('unclassifiable counts as data-changing', () {
      final c = classifySql('FROBNICATE the thing', SqlDialect.postgres);
      expect(c.risk, CommandRisk.data);
      expect(c.unclassified, isTrue);
      expect(
        classifySql("SELECT 'unterminated", SqlDialect.postgres).risk,
        CommandRisk.data,
      );
      expect(
        classifySql('SELECT 1 /* never ends', SqlDialect.mysql).risk,
        CommandRisk.data,
      );
    });
  });

  group('ddl', () {
    test('structure changes', () {
      for (final s in [
        'CREATE TABLE t (a int)',
        'CREATE OR REPLACE VIEW v AS SELECT 1',
        'ALTER TABLE t ADD COLUMN b int',
        'ALTER TABLE t ALTER COLUMN b DROP DEFAULT',
        'ALTER TABLE t ALTER COLUMN b DROP NOT NULL',
        'CREATE INDEX i ON t (a)',
        'GRANT SELECT ON t TO bob',
        'COMMENT ON TABLE t IS \'x\'',
        'VACUUM',
        'REINDEX TABLE t',
      ]) {
        expect(pg(s), CommandRisk.ddl, reason: s);
      }
      expect(my('RENAME TABLE a TO b'), CommandRisk.ddl);
    });
  });

  group('destructive', () {
    test('drop names every object', () {
      final c = classifySql(
        'DROP TABLE IF EXISTS public.users, "Audit Log" CASCADE',
        SqlDialect.postgres,
      );
      expect(c.risk, CommandRisk.destructive);
      expect(c.targets.map((t) => t.name), ['public.users', 'Audit Log']);
      expect(c.targets.first.what, 'DROP TABLE');
      expect(
        classifySql('DROP DATABASE shop', SqlDialect.mysql).targets.single.name,
        'shop',
      );
      expect(
        classifySql('DROP INDEX i ON t', SqlDialect.mysql).targets.single.name,
        'i',
      );
      expect(
        classifySql(
          'DROP MATERIALIZED VIEW m',
          SqlDialect.postgres,
        ).targets.single.name,
        'm',
      );
    });

    test('truncate', () {
      final c = classifySql(
        'TRUNCATE TABLE ONLY a, b RESTART IDENTITY CASCADE',
        SqlDialect.postgres,
      );
      expect(c.risk, CommandRisk.destructive);
      expect(c.targets.map((t) => t.name), ['a', 'b']);
      expect(
        classifySql('TRUNCATE t', SqlDialect.mysql).risk,
        CommandRisk.destructive,
      );
    });

    test('delete and update without where', () {
      final d = classifySql('DELETE FROM public.users', SqlDialect.postgres);
      expect(d.risk, CommandRisk.destructive);
      expect(d.targets.single.name, 'public.users');
      expect(
        classifySql(
          'UPDATE users SET a = 1',
          SqlDialect.postgres,
        ).targets.single.name,
        'users',
      );
      expect(
        classifySql(
          'UPDATE ONLY users SET a = 1',
          SqlDialect.postgres,
        ).targets.single.name,
        'users',
      );
      expect(
        classifySql(
          'DELETE FROM `my table`',
          SqlDialect.mysql,
        ).targets.single.name,
        'my table',
      );
    });

    test('a where that matches everything is no where', () {
      expect(pg('DELETE FROM t WHERE TRUE'), CommandRisk.destructive);
      expect(pg('DELETE FROM t WHERE 1 = 1'), CommandRisk.destructive);
      expect(pg("UPDATE t SET a = 1 WHERE '1' = '1'"), CommandRisk.destructive);
      expect(pg('DELETE FROM t WHERE id = 1'), CommandRisk.data);
    });

    test('a where in a subquery is not the statement\'s where', () {
      expect(
        pg('DELETE FROM t USING (SELECT 1 WHERE true) s'),
        CommandRisk.destructive,
      );
      expect(
        pg('UPDATE t SET a = (SELECT 1 FROM u WHERE u.id = 1)'),
        CommandRisk.destructive,
      );
      expect(pg('UPDATE t SET a = (SELECT 1) WHERE id = 1'), CommandRisk.data);
    });

    test('a CTE that deletes everything', () {
      expect(
        pg('WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d'),
        CommandRisk.destructive,
      );
    });

    test('alter table drop', () {
      final c = classifySql(
        'ALTER TABLE users DROP COLUMN email',
        SqlDialect.postgres,
      );
      expect(c.risk, CommandRisk.destructive);
      expect(c.targets.single.name, 'email');
      expect(
        classifySql(
          'ALTER TABLE t DROP CONSTRAINT c',
          SqlDialect.postgres,
        ).targets.single.name,
        'c',
      );
    });

    test('several statements give the worst, and every target', () {
      final c = classifySql(
        "SELECT 1; INSERT INTO a VALUES (1); DROP TABLE b; TRUNCATE c",
        SqlDialect.postgres,
      );
      expect(c.risk, CommandRisk.destructive);
      expect(c.targets.map((t) => t.name), ['b', 'c']);
      expect(c.statements, 4);
    });
  });

  group('hiding a statement', () {
    test('comments do not hide or invent statements', () {
      expect(pg('SELECT 1; /* x */ DROP TABLE t'), CommandRisk.destructive);
      expect(pg('SELECT 1 /* ; DROP TABLE t */'), CommandRisk.read);
      expect(
        pg('/* a /* nested */ still comment */ SELECT 1'),
        CommandRisk.read,
      );
    });

    test('mysql runs the body of a versioned comment', () {
      expect(
        my('SELECT 1 /*!50000 ; DROP TABLE t */'),
        CommandRisk.destructive,
      );
      expect(my('/*!40101 SET NAMES utf8 */'), CommandRisk.read);
      expect(my('SELECT 1 /*! DELETE FROM t */'), CommandRisk.destructive);
      // an ordinary comment still is one
      expect(my('SELECT 1 /* DROP TABLE t */'), CommandRisk.read);
    });

    test('mysql comment rules', () {
      // "--1" is arithmetic in MySQL, so the DROP is code.
      expect(my('SELECT 1 --1; DROP TABLE t'), CommandRisk.destructive);
      expect(my('SELECT 1 -- DROP TABLE t'), CommandRisk.read);
      expect(my('SELECT 1 # DROP TABLE t'), CommandRisk.read);
      // # is an operator in PostgreSQL
      expect(pg('SELECT 1 # 2; DROP TABLE t'), CommandRisk.destructive);
    });

    test('quoting', () {
      expect(pg("SELECT 'it''s; DROP TABLE t'"), CommandRisk.read);
      expect(pg(r"SELECT E'it\'s; DROP TABLE t'"), CommandRisk.read);
      // standard strings: the backslash is a character, the quote ends it
      expect(pg(r"SELECT '\'; DROP TABLE t; --'"), CommandRisk.destructive);
      // mysql: the backslash escapes
      expect(my(r"SELECT 'a\'; DROP TABLE t; --'"), CommandRisk.read);
      expect(pg(r'SELECT $tag$ ; DROP TABLE t $tag$'), CommandRisk.read);
      expect(my('SELECT "a; DROP TABLE t"'), CommandRisk.read);
      expect(pg('DROP TABLE "a;b"').hashCode, isNotNull);
      expect(
        classifySql(
          'DROP TABLE "a;b"',
          SqlDialect.postgres,
        ).targets.single.name,
        'a;b',
      );
      expect(lite('SELECT [a;b] FROM t'), CommandRisk.read);
    });
  });
}
