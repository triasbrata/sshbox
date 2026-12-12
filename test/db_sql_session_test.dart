import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/sqlite.dart';
import 'package:sshbox/src/session/terminal_session.dart';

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

void main() {
  group('Import URI', () {
    test('mysql, mariadb', () {
      final my = parseDbUri('mysql://app:p%40ss@db.internal:3307/shop');
      expect(
        (my.kind, my.address, my.port, my.user, my.password, my.database),
        (DbKind.mysql, 'db.internal', 3307, 'app', 'p@ss', 'shop'),
      );
      final ma = parseDbUri('mariadb://root@localhost/');
      expect(
        (ma.kind, ma.port, ma.user, ma.password, ma.database),
        (DbKind.mariadb, 3306, 'root', null, ''),
      );
    });

    test('sqlite names a file on the host', () {
      expect(
        parseDbUri('sqlite:///var/lib/app/a.db').database,
        '/var/lib/app/a.db',
      );
      expect(
        parseDbUri('sqlite:////var/lib/app/a.db').database,
        '/var/lib/app/a.db',
      );
      expect(
        parseDbUri('sqlite://~/data/a%20b.db?mode=ro').database,
        '~/data/a b.db',
      );
      expect(parseDbUri('sqlite://a.db').database, 'a.db');
      final u = parseDbUri('sqlite:///x.db');
      expect(
        (u.kind, u.port, u.user, u.password),
        (DbKind.sqlite, 0, '', null),
      );
      expect(() => parseDbUri('sqlite://'), throwsFormatException);
      expect(
        () => parseDbUri('oracle://x'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'm',
            contains('sqlite://'),
          ),
        ),
      );
    });
  });

  test('DbKind knows its engine', () {
    expect(DbKind.mysql.dialect, SqlDialect.mysql);
    expect(DbKind.sqlite.isSql, isTrue);
    expect(DbKind.redis.dialect, isNull);
    expect(DbKind.sqlite.port, 0);
    const sqlite = DbConnection(
      id: 'a',
      kind: DbKind.sqlite,
      hostId: 'h',
      port: 0,
      database: '~/a.db',
    );
    expect(sqlite.summary, '~/a.db');
    expect(sqlite.displayName(null), 'SQLite on a deleted host');
  });

  test('DbChanges writes each dialect\'s own statements', () {
    final rows = <List<String?>>[
      ['1', 'a'],
      ['2', 'b'],
    ];
    final changes = DbChanges()
      ..deleted.add(1)
      ..set(rows, 0, 1, "it's")
      ..added.add({1: 'x'})
      ..added.add({});
    const table = DbTable(name: '`d`.`t`', columns: ['`id`', '`n`'], key: [0]);
    expect(changes.statements(table, rows, dialect: SqlDialect.mysql), [
      'DELETE FROM `d`.`t` WHERE `id` = \'2\';',
      "UPDATE `d`.`t` SET `n` = 'it''s' WHERE `id` = '1';",
      "INSERT INTO `d`.`t` (`n`) VALUES ('x');",
      'INSERT INTO `d`.`t` () VALUES ();',
    ]);
    expect(
      changes.statements(table, rows, dialect: SqlDialect.sqlite).last,
      'INSERT INTO `d`.`t` DEFAULT VALUES;',
    );
    expect(
      changes.statements(table, rows).first,
      "DELETE FROM `d`.`t` WHERE `id` = E'2';",
    );
    expect(
      changes.sql(table, rows, dialect: SqlDialect.mysql).split('\n').length,
      4,
    );
  });

  group('SQLite session', () {
    test('lists, taps, edits a table and saves', () async {
      if ((await Process.run('sh', ['-c', 'command -v sqlite3'])).exitCode !=
          0) {
        return markTestSkipped('no sqlite3');
      }
      final dir = await Directory.systemTemp.createTemp('dbeng-session');
      addTearDown(() => dir.delete(recursive: true));
      final file = '${dir.path}/a.db';
      final db = DbConnection(
        id: 's',
        kind: DbKind.sqlite,
        hostId: 'h',
        port: 0,
        database: file,
        createIfMissing: true,
      );
      final w = await DbSession.overSqlite(_localExec, db, readOnly: false);
      addTearDown(w.close);
      expect(w.sql, isNotNull);
      await w.run(
        'CREATE TABLE "Pe ople" (id INTEGER PRIMARY KEY, name TEXT); '
        "INSERT INTO \"Pe ople\" VALUES (1, 'ann'), (2, NULL); CREATE VIEW v AS SELECT * FROM \"Pe ople\"; "
        'CREATE TABLE nokey (a, b)',
      );

      const view = (name: 'v', type: 'VIEW');
      expect(await w.objects(''), {
        'main': [
          (name: 'Pe ople', type: 'BASE TABLE'),
          (name: 'nokey', type: 'BASE TABLE'),
          view,
        ],
      });
      expect(await w.objects('', type: 'VIEW'), {
        'main': [view],
      });
      expect(await w.objects('main.pe'), {
        'main': [(name: 'Pe ople', type: 'BASE TABLE')],
      });

      final query = await w.queryFor('main', 'Pe ople');
      expect(query, 'SELECT * FROM "Pe ople" LIMIT 100');
      final shown = await w.run(query);
      expect(shown.columns, ['id', 'name']);
      expect(shown.rows, [
        ['1', 'ann'],
        ['2', null],
      ]);
      expect(shown.note, 'SELECT 2');
      expect(shown.edit, isNotNull);

      final changes = DbChanges()
        ..set(shown.rows, 0, 1, 'zed')
        ..deleted.add(1)
        ..added.add({1: 'new'});
      expect(await shown.edit!.save(changes), isNull);
      expect((await w.run(query)).rows, [
        ['1', 'zed'],
        ['2', 'new'],
      ]);

      // A table with no primary key is read-only, and so is a typed query.
      expect((await w.run(await w.queryFor('main', 'nokey'))).edit, isNull);
      expect((await w.run('SELECT * FROM "Pe ople"')).edit, isNull);

      // Open read-only, a save is refused.
      final r = await DbSession.overSqlite(_localExec, db);
      addTearDown(r.close);
      final ro = await r.run(await r.queryFor('main', 'Pe ople'));
      await expectLater(
        ro.edit!.save(DbChanges()..set(ro.rows, 0, 1, 'no')),
        throwsA(isA<Exception>()),
      );
      expect((await w.run(query)).rows.first, ['1', 'zed']);

      // "Allow writing" on the tab reaches the file: the same session,
      // writable from the next call, and read-only again when switched back.
      r.setReadOnly(false);
      final rw = await r.run(await r.queryFor('main', 'Pe ople'));
      await rw.edit!.save(DbChanges()..set(rw.rows, 0, 1, 'yes'));
      expect((await w.run(query)).rows.first, ['1', 'yes']);
      r.setReadOnly(true);
      final again = await r.run(query);
      await expectLater(
        again.edit!.save(DbChanges()..set(again.rows, 0, 1, 'no')),
        throwsA(isA<Exception>()),
      );
      expect((await w.run(query)).rows.first, ['1', 'yes']);
    });
  });

  test('MySQL session: tree by database, tap, edit and save', () async {
    final port =
        int.tryParse(Platform.environment['JEANSH_MYSQL_PORT'] ?? '') ?? 53307;
    final tunnel = await _dial(port);
    if (tunnel == null) return markTestSkipped('no server on $port');
    final session = await DbSession.over(
      tunnel,
      DbConnection(id: 'my', kind: DbKind.mysql, hostId: 'h', port: port),
      'mysecret',
    );
    addTearDown(session.close);
    await session.run(
      'DROP DATABASE IF EXISTS dbeng_s; CREATE DATABASE dbeng_s; '
      'CREATE TABLE dbeng_s.`Pe ople` (id int PRIMARY KEY AUTO_INCREMENT, name varchar(20)); '
      "INSERT INTO dbeng_s.`Pe ople` VALUES (1, 'ann'), (2, NULL); CREATE VIEW dbeng_s.v AS SELECT 1 AS x",
    );
    addTearDown(() => session.run('DROP DATABASE IF EXISTS dbeng_s'));

    expect(await session.objects('dbeng_s.'), {
      'dbeng_s': [
        (name: 'Pe ople', type: 'BASE TABLE'),
        (name: 'v', type: 'VIEW'),
      ],
    });
    final query = await session.queryFor('dbeng_s', 'Pe ople');
    expect(query, 'SELECT * FROM `dbeng_s`.`Pe ople` LIMIT 100');
    final shown = await session.run(query);
    expect(shown.rows, [
      ['1', 'ann'],
      ['2', null],
    ]);
    final changes = DbChanges()
      ..set(shown.rows, 0, 1, "o'neil\\")
      ..deleted.add(1)
      ..added.add({1: 'new'});
    expect(await shown.edit!.save(changes), isNull);
    expect((await session.run(query)).rows, [
      ['1', "o'neil\\"],
      ['3', 'new'],
    ]);
    final multi = await session.run(
      'SELECT 1; UPDATE dbeng_s.`Pe ople` SET name = \'x\'',
    );
    expect(
      multi.note,
      'SELECT 1 · OK, 2 rows affected Rows matched: 2  Changed: 2  Warnings: 0',
    );
  });
}
