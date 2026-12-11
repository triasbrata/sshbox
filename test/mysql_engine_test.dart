import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mysql.dart';
import 'package:sshbox/src/db/mysql_engine.dart';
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

int _port(String env, int fallback) =>
    int.tryParse(Platform.environment[env] ?? '') ?? fallback;

void _live(String label, int port, SqlDialect expected) {
  test(
    '$label engine: sign-in, metadata, run, transaction, explain, cancel',
    () async {
      final tunnel = await _dial(port);
      if (tunnel == null) {
        markTestSkipped('no server on $port');
        return;
      }
      final client = await MysqlClient.connect(
        tunnel,
        user: 'root',
        password: 'mysecret',
      );
      final engine = MysqlEngine(
        client,
        redial: () async => (await _dial(port))!,
        credentials: (user: 'root', password: 'mysecret', database: ''),
      );
      addTearDown(engine.close);
      expect(engine.dialect, expected);
      expect((await engine.serverVersion()), isNotEmpty);

      await engine.run(
        'DROP DATABASE IF EXISTS dbeng; CREATE DATABASE dbeng; '
        'CREATE TABLE dbeng.owner (id int PRIMARY KEY, name varchar(40) NOT NULL); '
        'CREATE TABLE dbeng.pet (id int AUTO_INCREMENT PRIMARY KEY, owner_id int NOT NULL, '
        "nick varchar(20) DEFAULT 'rex', CONSTRAINT pet_owner FOREIGN KEY (owner_id) "
        'REFERENCES dbeng.owner(id) ON DELETE CASCADE ON UPDATE RESTRICT, '
        'KEY pet_nick (nick, owner_id)); '
        'CREATE VIEW dbeng.pet_v AS SELECT * FROM dbeng.pet',
      );
      addTearDown(() => engine.run('DROP DATABASE IF EXISTS dbeng'));

      expect(await engine.schemas(), contains('dbeng'));
      expect(await engine.schemas(), isNot(contains('mysql')));
      final relations = await engine.relations(schema: 'dbeng');
      expect(
        [for (final r in relations) (r.name, r.kind)],
        [
          ('owner', SqlRelationKind.table),
          ('pet', SqlRelationKind.table),
          ('pet_v', SqlRelationKind.view),
        ],
      );

      final info = await engine.describe('dbeng', 'pet');
      expect(
        [for (final c in info.columns) c.name],
        ['id', 'owner_id', 'nick'],
      );
      expect(info.columns[0].primaryKey, isTrue);
      expect(info.columns[1].nullable, isFalse);
      expect(info.columns[2].defaultValue, "'rex'");
      expect(info.primaryKey, ['id']);
      expect(
        [
          for (final i in info.indexes)
            '${i.name}:${i.columns.join(',')}:${i.unique}:${i.primary}',
        ],
        [
          'PRIMARY:id:true:true',
          'pet_nick:nick,owner_id:false:false',
          'pet_owner:owner_id:false:false',
        ],
      );
      expect(info.foreignKeys.single.refTable, 'owner');
      expect(info.foreignKeys.single.columns, ['owner_id']);
      expect(info.foreignKeys.single.onDelete, 'CASCADE');
      expect(info.foreignKeys.single.onUpdate, 'RESTRICT');

      final inserted = await engine
          .run("INSERT INTO dbeng.owner VALUES (1, 'ann'), (2, NULL + 'x')")
          .catchError((_) => <SqlResultSet>[]);
      expect(inserted, isEmpty); // NOT NULL refused
      final ok = await engine.run(
        "INSERT INTO dbeng.owner VALUES (1, 'ann'), (2, 'héllo \\\\ \\'q')",
      );
      expect(ok.single.affected, 2);
      final rows = await engine.run('SELECT * FROM dbeng.owner ORDER BY id');
      expect(rows.single.columns, ['id', 'name']);
      expect(rows.single.columnTypes, ['int', 'varchar']);
      expect(rows.single.rows, [
        ['1', 'ann'],
        ['2', "héllo \\ 'q"],
      ]);
      // Several statements, and NULL.
      final many = await engine.run('SELECT 1; SELECT NULL AS n');
      expect(many.length, 2);
      expect(many.last.rows.single, [null]);
      // The literal helper round-trips.
      final lit = await engine.run(
        'SELECT ${engine.dialect.literal("a\\b'c")}',
      );
      expect(lit.single.rows.single, ["a\\b'c"]);

      await expectLater(
        engine.runInTransaction([
          "INSERT INTO dbeng.owner VALUES (3, 'cy');",
          "INSERT INTO dbeng.owner VALUES (1, 'dup');",
        ]),
        throwsA(
          isA<DbException>().having((e) => e.message, 'm', contains('1062')),
        ),
      );
      expect(
        (await engine.run('SELECT count(*) FROM dbeng.owner'))
            .single
            .rows
            .single,
        ['2'],
      );
      expect(await engine.explain('SELECT * FROM dbeng.owner'), isNotEmpty);

      expect(engine.canCancel, isTrue);
      final slow = engine.run('SELECT SLEEP(30)');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await engine.cancel();
      // MySQL's SLEEP returns 1 when interrupted; MariaDB raises error 1317.
      try {
        final done = await slow.timeout(const Duration(seconds: 10));
        expect(done.single.rows.single, ['1']);
      } on DbException catch (e) {
        expect(e.message, contains('interrupted'));
      }
    },
  );
}

void main() {
  _live('MySQL', _port('JEANSH_MYSQL_PORT', 53307), SqlDialect.mysql);
  _live('MariaDB', _port('JEANSH_MARIADB_PORT', 53308), SqlDialect.mariadb);

  test('MariaDB: signs in with ed25519', () async {
    final port = _port('JEANSH_MARIADB_PORT', 53308);
    final tunnel = await _dial(port);
    if (tunnel == null) {
      markTestSkipped('no server on $port');
      return;
    }
    final root = MysqlEngine(
      await MysqlClient.connect(tunnel, user: 'root', password: 'mysecret'),
    );
    addTearDown(root.close);
    try {
      await root.run("INSTALL SONAME 'auth_ed25519'");
    } on DbException catch (e) {
      if (!e.message.contains('already')) {
        markTestSkipped('no ed25519 plugin: ${e.message}');
        return;
      }
    }
    await root.run(
      "DROP USER IF EXISTS 'ed'@'%'; "
      "CREATE USER 'ed'@'%' IDENTIFIED VIA ed25519 USING PASSWORD('edsecret')",
    );
    addTearDown(() => root.run("DROP USER IF EXISTS 'ed'@'%'"));
    final ok = await MysqlClient.connect(
      (await _dial(port))!,
      user: 'ed',
      password: 'edsecret',
    );
    addTearDown(ok.close);
    expect(
      (await ok.query('SELECT CURRENT_USER()')).single.rows.single.single,
      startsWith('ed@'),
    );
    await expectLater(
      MysqlClient.connect((await _dial(port))!, user: 'ed', password: 'wrong'),
      throwsA(
        isA<DbException>().having((e) => e.message, 'm', contains('1045')),
      ),
    );
  });

  test('wrong password says why', () async {
    final port = _port('JEANSH_MYSQL_PORT', 53307);
    final tunnel = await _dial(port);
    if (tunnel == null) {
      markTestSkipped('no server on $port');
      return;
    }
    await expectLater(
      MysqlClient.connect(tunnel, user: 'root', password: 'nope'),
      throwsA(
        isA<DbException>().having((e) => e.message, 'm', contains('1045')),
      ),
    );
  });
}
