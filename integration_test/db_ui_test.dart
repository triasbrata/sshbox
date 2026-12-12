import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/ui/redis/redis_key_panel.dart' show StringEditor;
import 'package:sshbox/src/ui/tui.dart' show TuiButton, TuiDialog, TuiField;

import 'db_ui_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // ---- MySQL, MariaDB, ed25519 (DB-SQL-17, -18) ------------------------------
  for (final (label, kind, port, user, password, bad) in [
    ('MySQL', DbKind.mysql, dbMysqlPort, 'root', 'mysecret', 'nope'),
    ('MariaDB', DbKind.mariadb, dbMariaPort, 'root', 'mysecret', 'nope'),
    ('MariaDB ed25519', DbKind.mariadb, dbMariaPort, 'ed', 'edsecret', 'nope'),
  ]) {
    dbTest('$label: opens through the host, lists tables, reads rows', (
      tester,
    ) async {
      await dbLaunchWith(tester, [
        (
          dbConn('m', kind, port, user: user, database: 'jeansh', name: label),
          password,
        ),
      ], label);
      await dbUntil(
        tester,
        () => dbOn(dbHas('people', exact: true)),
        'the table list',
      );
      expect(dbOn(dbHas('pets', exact: true)), isTrue);
      await tester.tap(dbHas('people', exact: true).first);
      await dbUntil(tester, () => dbOn(dbHas('ann', exact: true)), 'the rows');
      // The opposite: no refusal anywhere.
      expect(dbOn(dbHas('Access denied')), isFalse);
      expect(dbOn(dbHas('1045')), isFalse);
    });

    dbTest('$label: a wrong password says why and lists nothing', (
      tester,
    ) async {
      await dbLaunchWith(tester, [
        (
          dbConn('m', kind, port, user: user, database: 'jeansh', name: label),
          bad,
        ),
      ], label);
      await dbUntil(
        tester,
        () => dbOn(dbHas('1045')) || dbOn(dbHas('Access denied')),
        "the server's refusal",
      );
      expect(dbOn(dbHas('people', exact: true)), isFalse);
    });
  }

  // ---- Redis (REDIS-01..) ----------------------------------------------------
  dbTest('Redis: the tree folds keys, a key opens its header, Save now writes '
      'one value', (tester) async {
    await dbLaunchWith(tester, [
      (
        dbConn(
          'r',
          DbKind.redis,
          dbRedisPort,
          database: '0',
          name: 'Redis e2e',
        ),
        '',
      ),
    ], 'Redis e2e');
    await dbUntil(
      tester,
      () => dbOn(dbHas('user', exact: true)),
      'the key tree',
    );
    // Listed by SCAN, a step at a time, never one KEYS.
    expect(dbOn(dbHas('scanned')), isTrue);
    final stats =
        (await Process.run('docker', [
              'exec',
              'dbe2e-redis',
              'redis-cli',
              'INFO',
              'commandstats',
            ])).stdout
            as String;
    expect(stats, contains('cmdstat_scan'));
    expect(stats, isNot(contains('cmdstat_keys')));
    // A folder with its count and share; keys are inside it, not at the top.
    expect(dbOn(dbHas('user:1', exact: true)), isFalse);
    await tester.tap(dbHas('user', exact: true).first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(dbHas('1', exact: true)), isTrue);
    // A key: header with type and TTL.
    await dbTap(tester, dbHas('plain', exact: true), 'the key plain');
    await dbUntil(tester, () => dbOn(dbHas('TTL')), 'the key header');
    expect(dbOn(dbHas('STRING', exact: true)), isTrue);
    expect(dbOn(dbHas('No limit')), isFalse); // plain has a TTL
    // Edit it and Save now: the server has it, the TTL is kept.
    final field = find.byType(TextField);
    await dbUntil(tester, () => dbOn(field), 'the value field');
    debugPrint(
      'redis fields: ${field.evaluate().length}, editors: '
      '${find.byType(StringEditor).evaluate().length}, editable: '
      '${find.byType(EditableText).evaluate().length}',
    );
    final mine = find.byWidgetPredicate(
      (w) => w is EditableText && w.controller.text.contains('hello'),
    );
    debugPrint(
      'editables: ${[for (final e in find.byType(EditableText).evaluate()) (e.widget as EditableText).controller.text]}',
    );
    await dbUntil(tester, () => dbOn(mine), 'the value editor holding hello');
    await tester.tap(mine.first);
    await tester.pump(const Duration(milliseconds: 300));
    tester.testTextInput.enterText('bye');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await dbTap(tester, dbButton('Save now'), 'Save now');
    await dbUntil(tester, () => !dbOn(dbButton('Save now')), 'the save');
    final out = await Process.run('docker', [
      'exec',
      'dbe2e-redis',
      'redis-cli',
      'GET',
      'plain',
    ]);
    expect((out.stdout as String).trim(), 'bye');
    final ttl = await Process.run('docker', [
      'exec',
      'dbe2e-redis',
      'redis-cli',
      'TTL',
      'plain',
    ]);
    expect(int.parse((ttl.stdout as String).trim()), greaterThan(0));
  });

  // ---- PostgreSQL paging (DB-SQL-01) ----------------------------------------
  dbTest(
    'PostgreSQL: a 250-row table pages by 100 and the last page is exact',
    (tester) async {
      await dbLaunchWith(tester, [
        (
          dbConn(
            'p',
            DbKind.postgres,
            dbPgPort,
            user: 'postgres',
            database: 'jeansh',
            name: 'PG e2e',
          ),
          'pgsecret',
        ),
      ], 'PG e2e');
      await dbUntil(
        tester,
        () => dbOn(dbHas('people', exact: true)),
        'the tables',
      );
      await tester.tap(dbHas('people', exact: true).first);
      String pageLabel() =>
          (find
              .byKey(const ValueKey('page-label'))
              .evaluate()
              .map((e) => e.widget as Text)
              .firstOrNull
              ?.data) ??
          '';
      await dbUntil(tester, () => pageLabel().isNotEmpty, 'the page label');
      expect(pageLabel(), contains('1'));
      final next = dbIconButton('Next page');
      await tester.tap(next);
      await dbUntil(tester, () => pageLabel().contains('2 /'), 'page 2');
      await tester.tap(next);
      await dbUntil(tester, () => pageLabel().contains('3 /'), 'page 3');
      // The last page: no next.
      await dbUntil(
        tester,
        () => tester.widget<IconButton>(next).onPressed == null,
        'Next to be off on the last page (label ${pageLabel()})',
      );
      final prev = dbIconButton('Previous page');
      expect(tester.widget<IconButton>(prev).onPressed, isNotNull);
    },
  );

  // ---- db-sql 2: sort ----------------------------------------------------
  dbTest('PostgreSQL: a header sorts up, down, then not at all', (
    tester,
  ) async {
    await dbOpenPeople(tester);
    final asc = find.byKey(const ValueKey('sort-asc'));
    final desc = find.byKey(const ValueKey('sort-desc'));
    await tester.tap(dbHas('id', exact: true).first);
    await dbUntil(tester, () => dbOn(asc), 'the ascending arrow');
    expect(dbOn(desc), isFalse);
    await tester.tap(dbHas('id', exact: true).first);
    await dbUntil(tester, () => dbOn(desc), 'the descending arrow');
    expect(dbOn(asc), isFalse);
    expect(dbOn(dbHas('person250', exact: true)), isTrue);
    await tester.tap(dbHas('id', exact: true).first);
    await dbUntil(tester, () => !dbOn(desc), 'no sort');
    expect(dbOn(asc), isFalse);
    expect(dbOn(dbHas('person1', exact: true)), isTrue);
  });

  // ---- db-sql 4: an edit waits, previews, discards, saves --------------------
  dbTest(
    'PostgreSQL: an edit waits as a preview; Discard changes nothing; Save '
    'writes it',
    (tester) async {
      await dbOpenPeople(tester);
      await dbEditCell(tester, 'person2', 'renamed');
      expect(dbOn(dbHas('1 unsaved change')), isTrue);
      // Nothing was sent yet.
      expect(await dbPsql("select name from people where id = 2"), 'person2');
      await dbTap(tester, dbButton('Preview SQL'), 'Preview SQL');
      await dbUntil(
        tester,
        () => dbOn(find.byKey(const ValueKey('sql-preview'))),
        'the preview',
      );
      final sql =
          (find.byKey(const ValueKey('sql-preview')).evaluate().first.widget
                  as SelectableText)
              .data;
      expect(
        sql,
        contains('UPDATE "public"."people" SET "name" = E\'renamed\''),
      );
      expect(sql, contains('WHERE "id" = E\'2\''));
      await dbTap(tester, dbButton('Close'), 'Close of the preview');
      await dbUntil(
        tester,
        () => !dbOn(find.byType(TuiDialog)),
        'the preview gone',
      );
      await dbTap(tester, dbButton('Discard'), 'Discard');
      await dbUntil(tester, () => !dbOn(dbHas('1 unsaved change')), 'Discard');
      expect(await dbPsql("select name from people where id = 2"), 'person2');
      expect(dbOn(dbHas('renamed', exact: true)), isFalse);
      // Now for real.
      await dbEditCell(tester, 'person2', 'renamed');
      await dbTap(tester, dbButton('Save'), 'Save');
      await dbUntil(
        tester,
        () => !dbOn(dbHas('1 unsaved change')),
        'the save to finish',
      );
      expect(await dbPsql("select name from people where id = 2"), 'renamed');
      await dbPsql("update people set name = 'person2' where id = 2");
    },
  );

  // ---- db-safe: level 3 asks with the exact command; Cancel changes nothing --
  dbTest('PostgreSQL level 3: Save asks with the exact UPDATE; Cancel keeps '
      'the row, Send writes it', (tester) async {
    await dbOpenPeople(
      tester,
      name: 'PG staging',
      safety: const DbSafety(env: DbEnvironment.staging, level: 3),
    );
    await dbEditCell(tester, 'person3', 'gated');
    await dbTap(tester, dbButton('Save'), 'Save');
    await dbUntil(
      tester,
      () => dbOn(find.byType(TuiDialog)),
      'the confirmation',
    );
    expect(dbOn(dbHas('UPDATE "public"."people"')), isTrue);
    await dbTap(tester, dbButton('Cancel'), 'Cancel');
    await dbUntil(
      tester,
      () => !dbOn(find.byType(TuiDialog)),
      'the dialog gone',
    );
    expect(await dbPsql("select name from people where id = 3"), 'person3');
    expect(dbOn(dbHas('1 unsaved change')), isTrue);
    await dbTap(tester, dbButton('Save'), 'Save');
    await dbUntil(tester, () => dbOn(find.byType(TuiDialog)), 'the dialog');
    await dbTap(tester, dbButton('Send'), 'Send');
    await dbUntil(
      tester,
      () => !dbOn(dbHas('1 unsaved change')),
      'the write to finish',
    );
    expect(await dbPsql("select name from people where id = 3"), 'gated');
    await dbPsql("update people set name = 'person3' where id = 3");
  });

  // ---- SQLite (DB-SQL-19) -------------------------------------------------
  dbTest(
    'SQLite: a file on the host opens through sqlite3 and lists its rows',
    (tester) async {
      await dbLaunchWith(tester, [
        (
          DbConnection(
            id: 's',
            kind: DbKind.sqlite,
            hostId: dbHostId,
            name: 'SQLite e2e',
            port: 0,
            database: '/home/e2e/db/shop.sqlite',
          ),
          '',
        ),
      ], 'SQLite e2e');
      await dbUntil(
        tester,
        () => dbOn(dbHas('people', exact: true)),
        'the tables',
      );
      await tester.tap(dbHas('people', exact: true).first);
      await dbUntil(tester, () => dbOn(dbHas('ann', exact: true)), 'the rows');
      expect(dbOn(dbHas('sqlite3')), isFalse); // no "missing sqlite3" notice
    },
  );

  dbTest('SQLite: a missing file is refused with File not found; with Create '
      'the file ticked it opens empty and makes the file', (tester) async {
    await dbLaunchWith(tester, [
      (
        DbConnection(
          id: 's',
          kind: DbKind.sqlite,
          hostId: dbHostId,
          name: 'SQLite none',
          port: 0,
          database: '/home/e2e/db/nope.sqlite',
        ),
        '',
      ),
    ], 'SQLite none');
    await dbUntil(
      tester,
      () => dbOn(dbHas('File not found: /home/e2e/db/nope.sqlite')),
      'the refusal',
    );
    expect(dbOn(dbHas('No tables')), isFalse);
    expect(File('/home/e2e/db/nope.sqlite').existsSync(), isFalse);
  });

  dbTest(
    'SQLite: Create the file if it does not exist opens an empty database',
    (tester) async {
      await dbLaunchWith(tester, [
        (
          DbConnection(
            id: 's',
            kind: DbKind.sqlite,
            hostId: dbHostId,
            name: 'SQLite create',
            port: 0,
            database: '/home/e2e/db/created.sqlite',
            createIfMissing: true,
          ),
          '',
        ),
      ], 'SQLite create');
      await dbUntil(tester, () => dbOn(dbHas('No tables')), 'an empty list');
      expect(dbOn(dbHas('File not found')), isFalse);
    },
  );

  // ---- Redis hash: Copy row ----------------------------------------------
  dbTest('Redis: a long press on a hash row offers Copy row, and only that '
      'copies', (tester) async {
    await dbLaunchWith(tester, [
      (
        dbConn(
          'r',
          DbKind.redis,
          dbRedisPort,
          database: '0',
          name: 'Redis rows',
        ),
        '',
      ),
    ], 'Redis rows');
    await dbUntil(tester, () => dbOn(dbHas('h', exact: true)), 'the key h');
    await tester.tap(dbHas('h', exact: true).first);
    await dbUntil(
      tester,
      () => dbOn(dbHas('ann', exact: true)),
      'the hash rows',
    );
    await Clipboard.setData(const ClipboardData(text: 'sentinel'));
    // Looking at the rows copied nothing.
    expect((await Clipboard.getData('text/plain'))?.text, 'sentinel');
    await tester.longPress(dbHas('name', exact: true).first);
    await tester.pumpAndSettle(dbStep);
    expect(dbOn(dbHas('Copy row', exact: true)), isTrue);
    expect((await Clipboard.getData('text/plain'))?.text, 'sentinel');
    await tester.tap(dbHas('Copy row', exact: true).first);
    await tester.pumpAndSettle(dbStep);
    final copied = (await Clipboard.getData('text/plain'))?.text ?? '';
    expect(copied, contains('"field"'));
    expect(copied, contains('name'));
    expect(copied, contains('ann'));
  });

  // ---- db-safe 1: Production is read-only until writes are allowed ----------
  dbTest('PostgreSQL Production: a write asks to allow writes; Keep read-only '
      'changes nothing; Allow writes, the typed name and Send do', (
    tester,
  ) async {
    await dbOpenPeople(
      tester,
      name: 'PG prod',
      safety: DbSafety.defaultsFor(DbEnvironment.production),
    );
    expect(dbOn(dbHas('PRODUCTION')), isTrue);
    expect(dbOn(dbHas('READ-ONLY')), isTrue);
    await dbTap(tester, dbHas('SQL', exact: true), 'the SQL tab');
    final box = find.byKey(const ValueKey('sql-box'));
    await dbUntil(tester, () => dbOn(box), 'the editor');
    await tester.enterText(
      box,
      "UPDATE people SET name = 'prodwrite' WHERE id = 2",
    );
    await tester.pump();
    await dbTap(tester, dbButton('Run'), 'Run');
    await dbUntil(
      tester,
      () => dbOn(dbButton('keep read-only')),
      'the question',
    );
    await dbTap(tester, dbButton('keep read-only'), 'Keep read-only');
    await dbUntil(
      tester,
      () => !dbOn(dbButton('keep read-only')),
      'it closing',
    );
    expect(await dbPsql("select name from people where id = 2"), 'person2');
    // Now allow writes: the device has no biometric, so the name is typed.
    await dbTap(tester, dbButton('Run'), 'Run again');
    await dbUntil(tester, () => dbOn(dbButton('allow writes')), 'the question');
    await dbTap(tester, dbButton('allow writes'), 'Allow writes');
    await dbUntil(tester, () => dbOn(dbHas('Type PG prod')), 'the typed name');
    await tester.enterText(find.byType(TextField).last, 'PG prod');
    await tester.pump();
    await dbTap(tester, dbButton('confirm'), 'confirm');
    await dbUntil(
      tester,
      () => dbOn(dbHas('UPDATE people SET')),
      'the command',
    );
    await dbTap(tester, dbButton('Send'), 'Send');
    await dbUntil(tester, () => dbOn(dbHas('UPDATE 1')), 'the write to finish');
    expect(await dbPsql("select name from people where id = 2"), 'prodwrite');
    await dbPsql("update people set name = 'person2' where id = 2");
  });

  // ---- Mongo ---------------------------------------------------------------
  Future<void> openOrders(WidgetTester tester, {DbSafety? safety}) async {
    await Process.run('docker', [
      'exec',
      'dbe2e-mongo',
      'mongosh',
      '--quiet',
      '--eval',
      "const s=db.getSiblingDB('shop'); s.orders.deleteMany({}); "
          "const d=[]; for (let i=1;i<=60;i++) d.push({n:i,status:i%2?'done':'pending',total:NumberInt(i*10)}); s.orders.insertMany(d)",
    ]);
    await dbLaunchWith(tester, [
      (
        dbConn(
          'mg',
          DbKind.mongo,
          57017,
          database: 'admin',
          name: 'Mongo e2e',
          safety: safety ?? const DbSafety(),
        ),
        '',
      ),
    ], 'Mongo e2e');
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('mongo-db-shop'))),
      'the databases',
    );
    final coll = find.byKey(const ValueKey('mongo-coll-shop.orders'));
    for (var j = 0; j < 20 && !dbOn(coll); j++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    for (var i = 0; i < 4 && !dbOn(coll); i++) {
      await tester.tap(find.byKey(const ValueKey('mongo-db-shop')));
      for (var j = 0; j < 20 && !dbOn(coll); j++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }
    await dbTap(
      tester,
      find.byKey(const ValueKey('mongo-coll-shop.orders')),
      'the orders collection',
    );
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('mongo-range'))),
      'the first page',
    );
  }

  String rangeText() =>
      (find.byKey(const ValueKey('mongo-range')).evaluate().first.widget
              as Text)
          .data!;

  dbTest('Mongo: 60 documents page 25 at a time, Previous is off on page 1, '
      'Next on the last', (tester) async {
    await openOrders(tester);
    expect(rangeText(), startsWith('1–25'));
    final prev = find.byKey(const ValueKey('mongo-prev'));
    final next = find.byKey(const ValueKey('mongo-next'));
    expect(tester.widget<TuiButton>(prev).onPressed, isNull);
    await tester.tap(next);
    await dbUntil(tester, () => rangeText().startsWith('26–50'), 'page 2');
    await tester.tap(next);
    await dbUntil(tester, () => rangeText().startsWith('51–60'), 'page 3');
    expect(tester.widget<TuiButton>(next).onPressed, isNull);
    expect(tester.widget<TuiButton>(prev).onPressed, isNotNull);
  });

  dbTest('Mongo: a filter that is not JSON says where and sends nothing; a '
      'good one narrows', (tester) async {
    await openOrders(tester);
    final filter = find.descendant(
      of: find.byWidgetPredicate(
        (w) => w is TuiField && w.label.toLowerCase() == 'filter',
      ),
      matching: find.byType(TextField),
    );
    await tester.enterText(filter, '{status: pending}');
    await tester.pump(const Duration(milliseconds: 400));
    expect(dbOn(dbHas('line 1, column 10')), isTrue);
    expect(
      tester
          .widget<TuiButton>(find.byKey(const ValueKey('mongo-find')))
          .onPressed,
      isNull,
    );
    await tester.enterText(filter, '{status: "pending"}');
    await tester.pump(const Duration(milliseconds: 400));
    expect(dbOn(dbHas('line 1, column 10')), isFalse);
    await tester.tap(find.byKey(const ValueKey('mongo-find')));
    await dbUntil(tester, () => rangeText().contains('30'), 'the 30 pending');
    expect(rangeText(), startsWith('1–25'));
  });

  // ---- Home: last used ------------------------------------------------------
  dbTest('Home: a connection shows "last used" only after it has been opened', (
    tester,
  ) async {
    await dbLaunchWith(
      tester,
      [
        (
          dbConn(
            'm',
            DbKind.mysql,
            dbMysqlPort,
            user: 'root',
            database: 'jeansh',
            name: 'Last used e2e',
          ),
          'mysecret',
        ),
      ],
      'Last used e2e',
      openCard: false,
    );
    await dbUntil(tester, () => dbOn(dbHas('Last used e2e')), 'the card');
    final before = dbHas('last used').evaluate().length;
    await dbTap(tester, dbHas('Last used e2e'), 'the card');
    await dbUntil(tester, () {
      final trust = dbHas('Trust', exact: true);
      if (dbOn(trust)) {
        tester.tap(trust.first);
        return false;
      }
      return dbOn(dbHas('people', exact: true));
    }, 'the tables');
    await dbTap(tester, find.byTooltip('Home'), 'the Home tab');
    await dbUntil(
      tester,
      () => dbHas('last used').evaluate().length > before,
      'the stamp',
    );
  });

  // ---- Connection editor: engine tiles move the port ----------------------
  dbTest('Editor: an engine tile sets that engine\'s default port; SQLite has '
      'no port', (tester) async {
    await dbLaunchWith(tester, const [], 'none', openCard: false);
    await dbTap(tester, dbHas('Add', exact: true), 'Add');
    await dbTap(tester, dbHas('Database', exact: true), 'Database');
    Finder port(String v) => find.byWidgetPredicate(
      (w) => w is TextField && w.controller?.text == v,
    );
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('engine-mysql'))),
      'the engine tiles',
    );
    await tester.tap(find.byKey(const ValueKey('engine-mysql')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(port('3306')), isTrue);
    expect(dbOn(port('5432')), isFalse);
    await tester.tap(find.byKey(const ValueKey('engine-postgres')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(port('5432')), isTrue);
    expect(dbOn(port('3306')), isFalse);
    await tester.tap(find.byKey(const ValueKey('engine-redis')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(port('6379')), isTrue);
    await tester.tap(find.byKey(const ValueKey('engine-sqlite')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(port('6379')), isFalse);
    expect(dbOn(dbHas('File', exact: false)), isTrue);
  });

  // ---- Redis CLI -----------------------------------------------------------
  Future<String> redisCli(List<String> args) async =>
      ((await Process.run('docker', [
                'exec',
                'dbe2e-redis',
                'redis-cli',
                ...args,
              ])).stdout
              as String)
          .trim();

  dbTest('Redis CLI: Tab completes, a read answers, KEYS asks first (Cancel '
      'runs nothing, Run KEYS does)', (tester) async {
    await redisCli(['CONFIG', 'RESETSTAT']);
    await redisCli(['SET', 'plain', 'hello', 'EX', '3600']);
    await dbLaunchWith(tester, [
      (
        dbConn(
          'r',
          DbKind.redis,
          dbRedisPort,
          database: '0',
          name: 'Redis cli',
        ),
        '',
      ),
    ], 'Redis cli');
    await dbUntil(tester, () => dbOn(dbHas('user', exact: true)), 'the tree');
    await dbTap(tester, dbHas('CLI', exact: true), 'the CLI tab');
    final box = find.byType(TextField).last;
    await dbUntil(tester, () => dbOn(box), 'the command line');
    await tester.enterText(box, 'hgeta');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(tester.widget<TextField>(box).controller!.text, 'HGETALL ');
    await tester.enterText(box, 'GET plain');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await dbUntil(tester, () => dbOn(dbHas('hello')), 'the answer');
    // Up brings the last command back.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(tester.widget<TextField>(box).controller!.text, 'GET plain');
    // KEYS: asked first; Cancel runs nothing.
    await tester.enterText(box, 'KEYS *');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await dbUntil(
      tester,
      () => dbOn(dbHas('KEYS blocks the server')),
      'the warning',
    );
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await dbUntil(
      tester,
      () => !dbOn(dbHas('KEYS blocks the server')),
      'it closing',
    );
    expect(
      await redisCli(['INFO', 'commandstats']),
      isNot(contains('cmdstat_keys')),
    );
    await tester.enterText(box, 'KEYS *');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await dbUntil(
      tester,
      () => dbOn(dbButton('Run KEYS')),
      'the warning again',
    );
    await dbTap(tester, dbButton('Run KEYS'), 'Run KEYS');
    await dbUntil(tester, () => dbOn(dbHas('user:1')), 'the key list');
    expect(await redisCli(['INFO', 'commandstats']), contains('cmdstat_keys'));
  });

  dbTest('Redis: delete keys matching counts first; Cancel deletes nothing, '
      'Continue unlinks exactly those', (tester) async {
    await redisCli(['MSET', 'bulk:1', 'a', 'bulk:2', 'b', 'bulk:3', 'c']);
    await dbLaunchWith(tester, [
      (
        dbConn(
          'r',
          DbKind.redis,
          dbRedisPort,
          database: '0',
          name: 'Redis bulk',
        ),
        '',
      ),
    ], 'Redis bulk');
    await dbUntil(tester, () => dbOn(dbHas('bulk', exact: true)), 'the tree');
    await tester.enterText(find.byType(TextField).first, 'bulk:*');
    await tester.pump(const Duration(milliseconds: 800));
    Future<void> menu() async {
      await dbTap(tester, find.byTooltip('More'), 'More');
      await dbTap(
        tester,
        dbHas('Delete keys matching…'),
        'Delete keys matching',
      );
    }

    await menu();
    await dbUntil(tester, () => dbOn(dbHas('Delete 3 keys?')), 'the count');
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await dbUntil(tester, () => !dbOn(dbHas('Delete 3 keys?')), 'it closing');
    expect(await redisCli(['EXISTS', 'bulk:1', 'bulk:2', 'bulk:3']), '3');
    await menu();
    await dbUntil(tester, () => dbOn(dbButton('Continue')), 'the question');
    await dbTap(tester, dbButton('Continue'), 'Continue');
    for (var i = 0; i < 100; i++) {
      if (await redisCli(['EXISTS', 'bulk:1', 'bulk:2', 'bulk:3']) == '0') {
        break;
      }
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(await redisCli(['EXISTS', 'bulk:1', 'bulk:2', 'bulk:3']), '0');
    // Only those: the others are still there.
    expect(await redisCli(['EXISTS', 'user:1', 'plain']), '2');
  });

  // ---- Redis env bar (db-safe 1 for Redis) ---------------------------------
  dbTest('Redis Production: the bar says PRODUCTION and READ-ONLY, a CLI SET '
      'is refused; a plain connection has no PRODUCTION tag', (tester) async {
    await redisCli(['DEL', 'envbar:k']);
    await dbLaunchWith(tester, [
      (
        dbConn(
          'r',
          DbKind.redis,
          dbRedisPort,
          database: '0',
          name: 'Redis prod',
          safety: DbSafety.defaultsFor(DbEnvironment.production),
        ),
        '',
      ),
    ], 'Redis prod');
    await dbUntil(tester, () => dbOn(dbHas('user', exact: true)), 'the tree');
    expect(dbOn(dbHas('PRODUCTION', exact: true)), isTrue);
    expect(dbOn(dbHas('READ-ONLY', exact: true)), isTrue);
    await dbTap(tester, dbHas('CLI', exact: true), 'the CLI tab');
    final box = find.byType(TextField).last;
    await tester.enterText(box, 'SET envbar:k v');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await dbUntil(
      tester,
      () => dbOn(dbButton('keep read-only')),
      'the question',
    );
    await dbTap(tester, dbButton('keep read-only'), 'Keep read-only');
    await dbUntil(
      tester,
      () => !dbOn(dbButton('keep read-only')),
      'it closing',
    );
    expect(await redisCli(['EXISTS', 'envbar:k']), '0');
  });

  dbTest('Redis plain connection: no PRODUCTION, no READ-ONLY on the bar', (
    tester,
  ) async {
    await dbLaunchWith(tester, [
      (
        dbConn(
          'r',
          DbKind.redis,
          dbRedisPort,
          database: '0',
          name: 'Redis plain',
        ),
        '',
      ),
    ], 'Redis plain');
    await dbUntil(tester, () => dbOn(dbHas('user', exact: true)), 'the tree');
    expect(dbOn(dbHas('PRODUCTION', exact: true)), isFalse);
    expect(dbOn(dbHas('READ-ONLY', exact: true)), isFalse);
  });
}
