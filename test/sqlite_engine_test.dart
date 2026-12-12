import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/sqlite.dart';
import 'package:sshbox/src/db/wire.dart';

/// The host's exec channel, here a local `sh`: the engine only hands it a
/// command line.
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

Future<SqliteProcess> _noSqlite(String command) async =>
    (output: Future.value('missing\n'), cancel: () {});

void main() {
  group('splitSqlStatements', () {
    test('cuts at the semicolons that end a statement', () {
      expect(
        splitSqlStatements("select 1; select ';' ; /* ; */ select 2 -- ; x\n;"),
        ['select 1', "select ';'", '/* ; */ select 2 -- ; x'],
      );
      expect(splitSqlStatements('select "a;b", `c;d`, [e;f]'), [
        'select "a;b", `c;d`, [e;f]',
      ]);
      expect(splitSqlStatements("select 'it''s;'; select 2"), [
        "select 'it''s;'",
        'select 2',
      ]);
    });

    test('keeps a trigger whole', () {
      const trigger =
          'CREATE TRIGGER t AFTER INSERT ON a BEGIN '
          "UPDATE b SET x = CASE WHEN 1 THEN 2 END; INSERT INTO c VALUES (1); END";
      expect(splitSqlStatements('$trigger; select 1'), [trigger, 'select 1']);
    });

    test('drops blanks', () {
      expect(splitSqlStatements(' ; ;\n-- only a comment\n'), isEmpty);
    });
  });

  test('a host with no sqlite3 says how to get it', () async {
    await expectLater(
      SqliteEngine.connect(_noSqlite, '/x.db'),
      throwsA(
        isA<DbException>().having(
          (e) => e.message,
          'm',
          contains('apt install sqlite3'),
        ),
      ),
    );
    await expectLater(
      SqliteEngine.connect(_localExec, ' '),
      throwsA(isA<DbException>()),
    );
  });

  group('live, with the sqlite3 on this machine', () {
    late Directory dir;
    late String file;
    late bool have;

    setUpAll(() async {
      have =
          (await Process.run('sh', ['-c', 'command -v sqlite3'])).exitCode == 0;
      dir = await Directory.systemTemp.createTemp('dbeng-sqlite');
      file = '${dir.path}/it\'s a "db".sqlite';
    });
    tearDownAll(() => dir.delete(recursive: true));

    test('metadata, run, transaction, explain, read-only', () async {
      if (!have) return markTestSkipped('no sqlite3');
      // Make the database with a writable engine.
      final w = await SqliteEngine.connect(
        _localExec,
        file,
        readOnly: false,
        create: true,
      );
      expect(w.dialect, SqlDialect.sqlite);
      expect(await w.serverVersion(), startsWith('3.'));
      await w.run(
        'CREATE TABLE owner (id INTEGER PRIMARY KEY, name TEXT NOT NULL); '
        'CREATE TABLE pet (id INTEGER PRIMARY KEY AUTOINCREMENT, owner_id INT NOT NULL '
        "REFERENCES owner(id) ON DELETE CASCADE ON UPDATE RESTRICT, nick TEXT DEFAULT 'rex', raw BLOB); "
        'CREATE UNIQUE INDEX pet_nick ON pet (nick, owner_id); '
        'CREATE VIEW pet_v AS SELECT * FROM pet; '
        'CREATE TRIGGER pet_t AFTER INSERT ON pet BEGIN '
        'UPDATE owner SET name = name WHERE id = new.owner_id; END',
      );

      final inserted = await w.run(
        "INSERT INTO owner VALUES (1, 'ann'), (2, 'it''s\nmultiline, \"q\" \\ ü')",
      );
      expect(inserted.single.affected, 2);
      expect(inserted.single.insertId, 2);

      expect(await w.schemas(), ['main']);
      var rel = await w.relations();
      expect(
        [for (final r in rel) (r.name, r.kind)],
        [
          ('owner', SqlRelationKind.table),
          ('pet', SqlRelationKind.table),
          ('pet_v', SqlRelationKind.view),
        ],
      );
      expect(rel.every((r) => r.rowEstimate == null), isTrue);
      await w.run('ANALYZE');
      rel = await w.relations();
      expect(rel.firstWhere((r) => r.name == 'owner').rowEstimate, 2);

      final info = await w.describe('main', 'pet');
      expect(
        [
          for (final c in info.columns)
            '${c.name}:${c.type}:${c.nullable}:${c.defaultValue}:${c.primaryKey}',
        ],
        [
          'id:INTEGER:true:null:true',
          'owner_id:INT:false:null:false',
          "nick:TEXT:true:'rex':false",
          'raw:BLOB:true:null:false',
        ],
      );
      expect(
        info.indexes.map((i) => '${i.name}:${i.columns.join(',')}:${i.unique}'),
        contains('pet_nick:nick,owner_id:true'),
      );
      final fk = info.foreignKeys.single;
      expect(
        '${fk.columns}:${fk.refTable}:${fk.refColumns}',
        '[owner_id]:owner:[id]',
      );
      expect((fk.onDelete, fk.onUpdate), ('CASCADE', 'RESTRICT'));

      final rows = (await w.run(
        'SELECT id, name, id AS id, NULL AS n, x\'dead\' AS b FROM owner ORDER BY id',
      )).single;
      expect(rows.columns, ['id', 'name', 'id', 'n', 'b']);
      expect(rows.rows, [
        ['1', 'ann', '1', null, "X'dead'"],
        ['2', 'it\'s\nmultiline, "q" \\ ü', '2', null, "X'dead'"],
      ]);
      final capped = (await w.run('SELECT * FROM owner', maxRows: 1)).single;
      expect((capped.rows.length, capped.truncated), (1, true));
      // No rows still names its columns.
      final empty = (await w.run('SELECT id, name FROM owner WHERE 0')).single;
      expect(empty.columns, ['id', 'name']);
      expect(empty.rows, isEmpty);

      final many = await w.run(
        'SELECT 1 AS a; UPDATE owner SET name = name; SELECT 2 AS b',
      );
      expect(many.length, 3);
      expect(many[1].affected, 2);
      expect(many[2].columns, ['b']);

      // Foreign keys are enforced, and an error says why with no line number.
      await expectLater(
        w.run('INSERT INTO pet (owner_id) VALUES (99)'),
        throwsA(
          isA<DbException>().having(
            (e) => e.message,
            'm',
            allOf(contains('FOREIGN KEY'), isNot(contains('line'))),
          ),
        ),
      );

      await expectLater(
        w.runInTransaction([
          "INSERT INTO owner VALUES (3, 'cy');",
          "INSERT INTO owner VALUES (1, 'dup');",
        ]),
        throwsA(
          isA<DbException>().having((e) => e.message, 'm', contains('UNIQUE')),
        ),
      );
      expect((await w.run('SELECT count(*) FROM owner')).single.rows.single, [
        '2',
      ]);
      await w.runInTransaction(["INSERT INTO owner VALUES (3, 'cy')"]);
      expect((await w.run('SELECT count(*) FROM owner')).single.rows.single, [
        '3',
      ]);

      expect(
        await w.explain('SELECT * FROM owner WHERE id = 1'),
        contains('SEARCH owner'),
      );

      // Read-only, the default, refuses a write and leaves the file alone.
      final r = await SqliteEngine.connect(_localExec, file);
      expect((await r.run('SELECT count(*) FROM owner')).single.rows.single, [
        '3',
      ]);
      await expectLater(
        r.run("INSERT INTO owner VALUES (9, 'no')"),
        throwsA(
          isA<DbException>().having(
            (e) => e.message.toLowerCase(),
            'm',
            contains('readonly'),
          ),
        ),
      );
      expect((await w.run('SELECT count(*) FROM owner')).single.rows.single, [
        '3',
      ]);
    });

    test('a file that is no database, and a missing one, say so', () async {
      if (!have) return markTestSkipped('no sqlite3');
      final bad = File('${dir.path}/bad.db')
        ..writeAsStringSync('not a database at all, really');
      await expectLater(
        SqliteEngine.connect(_localExec, bad.path),
        throwsA(
          isA<DbException>().having(
            (e) => e.message,
            'm',
            contains('not a database'),
          ),
        ),
      );
      // Missing: refused, whether writable or not, and nothing is made.
      for (final ro in [true, false]) {
        await expectLater(
          SqliteEngine.connect(
            _localExec,
            '${dir.path}/missing.db',
            readOnly: ro,
          ),
          throwsA(
            isA<DbException>().having(
              (e) => e.message,
              'm',
              startsWith('File not found: '),
            ),
          ),
        );
      }
      expect(File('${dir.path}/missing.db').existsSync(), isFalse);
      // Asked to create it: opened empty, and the first write makes the file.
      final made = await SqliteEngine.connect(
        _localExec,
        '${dir.path}/missing.db',
        readOnly: false,
        create: true,
      );
      await made.run('CREATE TABLE t (a)');
      expect(File('${dir.path}/missing.db').existsSync(), isTrue);
    });

    test('too much SQL is refused before it is sent', () async {
      if (!have) return markTestSkipped('no sqlite3');
      final e = await SqliteEngine.connect(_localExec, file);
      await expectLater(
        e.run('SELECT \'${'x' * (SqliteEngine.maxScript + 10)}\''),
        throwsA(
          isA<DbException>().having(
            (x) => x.message,
            'm',
            contains('too much SQL'),
          ),
        ),
      );
    });
  });
}
