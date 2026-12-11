// The database UI (#498) as a real app, on a Linux desktop: PostgreSQL,
// MySQL, MariaDB, Redis and a SQLite file reached through the job's own sshd
// (tools/e2e_sshd.sh, tools/e2e_db_services.sh), real clicks on the real
// widgets. Each test is a 2x2: what shows, and what must not.
//
//   tools/e2e_desktop.sh linux --name 'db ui:'   with E2E_TESTS=this file
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/ui/redis/redis_key_panel.dart' show StringEditor;
import 'package:sshbox/src/ui/tui.dart' show TuiButton, TuiDialog, TuiField;

const _step = Duration(milliseconds: 100);

final _skip = !Platform.isLinux
    ? 'the job\'s own sshd and databases are the Linux job\'s'
    : (Platform.environment['SSH_USER'] ?? '').isEmpty ||
          (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
    ? 'needs the job\'s sshd and databases'
    : null;

void _test(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets('db ui: $name', body, skip: _skip != null);

Future<void> _until(
  WidgetTester tester,
  FutureOr<bool> Function() done,
  String what, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await done()) {
    if (DateTime.now().isAfter(end)) {
      String words<T extends Widget>(String? Function(T) of) => find
          .byType(T)
          .evaluate()
          .map((e) => of(e.widget as T))
          .whereType<String>()
          .take(80)
          .join(' | ');
      debugPrint(
        'On screen: ${words<Text>((t) => t.data ?? t.textSpan?.toPlainText())}',
      );
      debugPrint('Buttons: ${words<Tooltip>((t) => t.message)}');
      fail('Gave up waiting for $what');
    }
    await Future<void>.delayed(_step);
    await tester.pump();
  }
}

/// Text reading [text] in any case, in a Text or a RichText.
Finder _has(String text, {bool exact = false}) => find.byWidgetPredicate((w) {
  final s = w is Text
      ? (w.data ?? w.textSpan?.toPlainText())
      : w is RichText
      ? w.text.toPlainText()
      : w is EditableText
      ? w.controller.text
      : null;
  if (s == null) return false;
  return exact
      ? s.toLowerCase() == text.toLowerCase()
      : s.toLowerCase().contains(text.toLowerCase());
});

Finder _iconButton(String tip) =>
    find.byWidgetPredicate((w) => w is IconButton && w.tooltip == tip);

bool _on(Finder f) => f.evaluate().isNotEmpty;

Future<void> _tap(WidgetTester tester, Finder f, [String? what]) async {
  await _until(tester, () => _on(f), what ?? 'a control to tap');
  await tester.tap(f.first);
  await tester.pump(const Duration(milliseconds: 300));
}

/// A TuiButton by its label, in any case.
Finder _button(String label) => find.byWidgetPredicate(
  (w) =>
      w.runtimeType.toString() == 'TuiButton' &&
      ((w as dynamic).label as String).toLowerCase() == label.toLowerCase(),
);

final _pass = Platform.environment['SSH_PASSWORD'] ?? '';
const _hostId = 'e2e-db-host';
const _pgPort = 55432;
const _mysqlPort = 53307;
const _mariaPort = 53308;
const _redisPort = 56379;

/// Saves the host and [dbs] (with their passwords), launches the app and
/// opens [open] from Home, trusting the host key on the first connection.
Future<void> _launchWith(
  WidgetTester tester,
  List<(DbConnection, String)> dbs,
  String open,
) async {
  tester.view.physicalSize = const Size(1400, 1300);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  final secrets = KeystoreSecretStore();
  final hosts = HostRepository(secrets);
  await secrets
      .write(SecretKeys.password(_hostId), _pass)
      .timeout(
        const Duration(seconds: 30),
        onTimeout: () => fail('the credential store never took the password'),
      );
  await hosts.upsert(
    HostProfile(
      id: _hostId,
      label: 'e2e db host',
      host: '127.0.0.1',
      username: Platform.environment['SSH_USER']!,
    ),
  );
  addTearDown(() => hosts.delete(_hostId));
  await saveDatabases([for (final (db, _) in dbs) db]);
  for (final (db, password) in dbs) {
    await secrets.write(DbConnection.passwordKey(db.id), password);
  }
  addTearDown(() => saveDatabases(const []));

  await app.main();
  final skip = _has('Skip', exact: true);
  await _until(
    tester,
    () => _on(skip) || _on(find.byTooltip('Settings')),
    'Home, or the first-run slides',
  );
  if (_on(skip)) await tester.tap(skip.first);
  await tester.pumpAndSettle(_step);
  await _tap(tester, _has(open), 'the card $open');
  // The first connection of a run asks to trust the host key.
  await _until(tester, () {
    final trust = _has('Trust', exact: true);
    if (_on(trust)) {
      tester.tap(trust.first);
      return false;
    }
    return _on(find.text('Connecting…')) == false;
  }, 'the connection');
}

DbConnection _db(
  String id,
  DbKind kind,
  int port, {
  String user = '',
  String database = '',
  String name = '',
  DbSafety safety = const DbSafety(),
  String address = 'localhost',
}) => DbConnection(
  id: id,
  kind: kind,
  hostId: _hostId,
  name: name.isEmpty ? id : name,
  address: address,
  port: port,
  user: user,
  database: database,
  safety: safety,
);

Future<String> _psql(String sql) async {
  final r = await Process.run('docker', [
    'exec',
    'dbe2e-pg',
    'psql',
    '-U',
    'postgres',
    '-d',
    'jeansh',
    '-At',
    '-c',
    sql,
  ]);
  return (r.stdout as String).trim();
}

Future<void> _openPeople(
  WidgetTester tester, {
  DbSafety safety = const DbSafety(),
  String name = 'PG e2e',
}) async {
  await _launchWith(tester, [
    (
      _db(
        'p',
        DbKind.postgres,
        _pgPort,
        user: 'postgres',
        database: 'jeansh',
        name: name,
        safety: safety,
      ),
      'pgsecret',
    ),
  ], name);
  await _until(tester, () => _on(_has('people', exact: true)), 'the tables');
  await tester.tap(_has('people', exact: true).first);
  await _until(tester, () => _on(_has('person1', exact: true)), 'the rows');
}

/// Edits the cell showing [from] to [to] through the cell dialog.
Future<void> _editCell(WidgetTester tester, String from, String to) async {
  await tester.tap(_has(from, exact: true).first);
  await tester.pumpAndSettle(_step);
  await tester.enterText(
    find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(TextField),
    ),
    to,
  );
  await tester.tap(find.bySemanticsLabel('OK'));
  await tester.pumpAndSettle(_step);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // ---- MySQL, MariaDB, ed25519 (DB-SQL-17, -18) ------------------------------
  for (final (label, kind, port, user, password, bad) in [
    ('MySQL', DbKind.mysql, _mysqlPort, 'root', 'mysecret', 'nope'),
    ('MariaDB', DbKind.mariadb, _mariaPort, 'root', 'mysecret', 'nope'),
    ('MariaDB ed25519', DbKind.mariadb, _mariaPort, 'ed', 'edsecret', 'nope'),
  ]) {
    _test('$label: opens through the host, lists tables, reads rows', (
      tester,
    ) async {
      await _launchWith(tester, [
        (
          _db('m', kind, port, user: user, database: 'jeansh', name: label),
          password,
        ),
      ], label);
      await _until(
        tester,
        () => _on(_has('people', exact: true)),
        'the table list',
      );
      expect(_on(_has('pets', exact: true)), isTrue);
      await tester.tap(_has('people', exact: true).first);
      await _until(tester, () => _on(_has('ann', exact: true)), 'the rows');
      // The opposite: no refusal anywhere.
      expect(_on(_has('Access denied')), isFalse);
      expect(_on(_has('1045')), isFalse);
    });

    _test('$label: a wrong password says why and lists nothing', (
      tester,
    ) async {
      await _launchWith(tester, [
        (
          _db('m', kind, port, user: user, database: 'jeansh', name: label),
          bad,
        ),
      ], label);
      await _until(
        tester,
        () => _on(_has('1045')) || _on(_has('Access denied')),
        "the server's refusal",
      );
      expect(_on(_has('people', exact: true)), isFalse);
    });
  }

  // ---- Redis (REDIS-01..) ----------------------------------------------------
  _test('Redis: the tree folds keys, a key opens its header, Save now writes '
      'one value', (tester) async {
    await _launchWith(tester, [
      (
        _db('r', DbKind.redis, _redisPort, database: '0', name: 'Redis e2e'),
        '',
      ),
    ], 'Redis e2e');
    await _until(tester, () => _on(_has('user', exact: true)), 'the key tree');
    // Listed by SCAN, a step at a time, never one KEYS.
    expect(_on(_has('scanned')), isTrue);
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
    expect(_on(_has('user:1', exact: true)), isFalse);
    await tester.tap(_has('user', exact: true).first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(_on(_has('1', exact: true)), isTrue);
    // A key: header with type and TTL.
    await _tap(tester, _has('plain', exact: true), 'the key plain');
    await _until(tester, () => _on(_has('TTL')), 'the key header');
    expect(_on(_has('STRING', exact: true)), isTrue);
    expect(_on(_has('No limit')), isFalse); // plain has a TTL
    // Edit it and Save now: the server has it, the TTL is kept.
    final field = find.byType(TextField);
    await _until(tester, () => _on(field), 'the value field');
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
    await _until(tester, () => _on(mine), 'the value editor holding hello');
    await tester.tap(mine.first);
    await tester.pump(const Duration(milliseconds: 300));
    tester.testTextInput.enterText('bye');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    await _tap(tester, _button('Save now'), 'Save now');
    await _until(tester, () => !_on(_button('Save now')), 'the save');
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
  _test('PostgreSQL: a 250-row table pages by 100 and the last page is exact', (
    tester,
  ) async {
    await _launchWith(tester, [
      (
        _db(
          'p',
          DbKind.postgres,
          _pgPort,
          user: 'postgres',
          database: 'jeansh',
          name: 'PG e2e',
        ),
        'pgsecret',
      ),
    ], 'PG e2e');
    await _until(tester, () => _on(_has('people', exact: true)), 'the tables');
    await tester.tap(_has('people', exact: true).first);
    String pageLabel() =>
        (find
            .byKey(const ValueKey('page-label'))
            .evaluate()
            .map((e) => e.widget as Text)
            .firstOrNull
            ?.data) ??
        '';
    await _until(tester, () => pageLabel().isNotEmpty, 'the page label');
    expect(pageLabel(), contains('1'));
    final next = _iconButton('Next page');
    await tester.tap(next);
    await _until(tester, () => pageLabel().contains('2 /'), 'page 2');
    await tester.tap(next);
    await _until(tester, () => pageLabel().contains('3 /'), 'page 3');
    // The last page: no next.
    await _until(
      tester,
      () => tester.widget<IconButton>(next).onPressed == null,
      'Next to be off on the last page (label ${pageLabel()})',
    );
    final prev = _iconButton('Previous page');
    expect(tester.widget<IconButton>(prev).onPressed, isNotNull);
  });

  // ---- db-sql 2: sort ----------------------------------------------------
  _test('PostgreSQL: a header sorts up, down, then not at all', (tester) async {
    await _openPeople(tester);
    final asc = find.byKey(const ValueKey('sort-asc'));
    final desc = find.byKey(const ValueKey('sort-desc'));
    await tester.tap(_has('id', exact: true).first);
    await _until(tester, () => _on(asc), 'the ascending arrow');
    expect(_on(desc), isFalse);
    await tester.tap(_has('id', exact: true).first);
    await _until(tester, () => _on(desc), 'the descending arrow');
    expect(_on(asc), isFalse);
    expect(_on(_has('person250', exact: true)), isTrue);
    await tester.tap(_has('id', exact: true).first);
    await _until(tester, () => !_on(desc), 'no sort');
    expect(_on(asc), isFalse);
    expect(_on(_has('person1', exact: true)), isTrue);
  });

  // ---- db-sql 4: an edit waits, previews, discards, saves --------------------
  _test('PostgreSQL: an edit waits as a preview; Discard changes nothing; Save '
      'writes it', (tester) async {
    await _openPeople(tester);
    await _editCell(tester, 'person2', 'renamed');
    expect(_on(_has('1 unsaved change')), isTrue);
    // Nothing was sent yet.
    expect(await _psql("select name from people where id = 2"), 'person2');
    await _tap(tester, _button('Preview SQL'), 'Preview SQL');
    await _until(
      tester,
      () => _on(find.byKey(const ValueKey('sql-preview'))),
      'the preview',
    );
    final sql =
        (find.byKey(const ValueKey('sql-preview')).evaluate().first.widget
                as SelectableText)
            .data;
    expect(sql, contains('UPDATE "public"."people" SET "name" = E\'renamed\''));
    expect(sql, contains('WHERE "id" = E\'2\''));
    await _tap(tester, _button('Close'), 'Close of the preview');
    await _until(
      tester,
      () => !_on(find.byType(TuiDialog)),
      'the preview gone',
    );
    await _tap(tester, _button('Discard'), 'Discard');
    await _until(tester, () => !_on(_has('1 unsaved change')), 'Discard');
    expect(await _psql("select name from people where id = 2"), 'person2');
    expect(_on(_has('renamed', exact: true)), isFalse);
    // Now for real.
    await _editCell(tester, 'person2', 'renamed');
    await _tap(tester, _button('Save'), 'Save');
    await _until(
      tester,
      () => !_on(_has('1 unsaved change')),
      'the save to finish',
    );
    expect(await _psql("select name from people where id = 2"), 'renamed');
    await _psql("update people set name = 'person2' where id = 2");
  });

  // ---- db-safe: level 3 asks with the exact command; Cancel changes nothing --
  _test('PostgreSQL level 3: Save asks with the exact UPDATE; Cancel keeps '
      'the row, Send writes it', (tester) async {
    await _openPeople(
      tester,
      name: 'PG staging',
      safety: const DbSafety(env: DbEnvironment.staging, level: 3),
    );
    await _editCell(tester, 'person3', 'gated');
    await _tap(tester, _button('Save'), 'Save');
    await _until(tester, () => _on(find.byType(TuiDialog)), 'the confirmation');
    expect(_on(_has('UPDATE "public"."people"')), isTrue);
    await _tap(tester, _button('Cancel'), 'Cancel');
    await _until(tester, () => !_on(find.byType(TuiDialog)), 'the dialog gone');
    expect(await _psql("select name from people where id = 3"), 'person3');
    expect(_on(_has('1 unsaved change')), isTrue);
    await _tap(tester, _button('Save'), 'Save');
    await _until(tester, () => _on(find.byType(TuiDialog)), 'the dialog');
    await _tap(tester, _button('Send'), 'Send');
    await _until(
      tester,
      () => !_on(_has('1 unsaved change')),
      'the write to finish',
    );
    expect(await _psql("select name from people where id = 3"), 'gated');
    await _psql("update people set name = 'person3' where id = 3");
  });

  // ---- SQLite (DB-SQL-19) -------------------------------------------------
  _test('SQLite: a file on the host opens through sqlite3 and lists its rows', (
    tester,
  ) async {
    await _launchWith(tester, [
      (
        DbConnection(
          id: 's',
          kind: DbKind.sqlite,
          hostId: _hostId,
          name: 'SQLite e2e',
          port: 0,
          database: '/home/e2e/db/shop.sqlite',
        ),
        '',
      ),
    ], 'SQLite e2e');
    await _until(tester, () => _on(_has('people', exact: true)), 'the tables');
    await tester.tap(_has('people', exact: true).first);
    await _until(tester, () => _on(_has('ann', exact: true)), 'the rows');
    expect(_on(_has('sqlite3')), isFalse); // no "missing sqlite3" notice
  });

  _test('SQLite: a missing file says so and lists nothing', (tester) async {
    await _launchWith(tester, [
      (
        DbConnection(
          id: 's',
          kind: DbKind.sqlite,
          hostId: _hostId,
          name: 'SQLite none',
          port: 0,
          database: '/home/e2e/db/nope.sqlite',
        ),
        '',
      ),
    ], 'SQLite none');
    await _until(tester, () => _on(_has('No tables')), 'an empty list');
    expect(_on(_has('people', exact: true)), isFalse);
  });

  // ---- Redis hash: Copy row ----------------------------------------------
  _test('Redis: a long press on a hash row offers Copy row, and only that '
      'copies', (tester) async {
    await _launchWith(tester, [
      (
        _db('r', DbKind.redis, _redisPort, database: '0', name: 'Redis rows'),
        '',
      ),
    ], 'Redis rows');
    await _until(tester, () => _on(_has('h', exact: true)), 'the key h');
    await tester.tap(_has('h', exact: true).first);
    await _until(tester, () => _on(_has('ann', exact: true)), 'the hash rows');
    await Clipboard.setData(const ClipboardData(text: 'sentinel'));
    // Looking at the rows copied nothing.
    expect((await Clipboard.getData('text/plain'))?.text, 'sentinel');
    await tester.longPress(_has('name', exact: true).first);
    await tester.pumpAndSettle(_step);
    expect(_on(_has('Copy row', exact: true)), isTrue);
    expect((await Clipboard.getData('text/plain'))?.text, 'sentinel');
    await tester.tap(_has('Copy row', exact: true).first);
    await tester.pumpAndSettle(_step);
    final copied = (await Clipboard.getData('text/plain'))?.text ?? '';
    expect(copied, contains('"field"'));
    expect(copied, contains('name'));
    expect(copied, contains('ann'));
  });

  // ---- db-safe 1: Production is read-only until writes are allowed ----------
  _test('PostgreSQL Production: a write asks to allow writes; Keep read-only '
      'changes nothing; Allow writes, the typed name and Send do', (
    tester,
  ) async {
    await _openPeople(
      tester,
      name: 'PG prod',
      safety: DbSafety.defaultsFor(DbEnvironment.production),
    );
    expect(_on(_has('PRODUCTION')), isTrue);
    expect(_on(_has('READ-ONLY')), isTrue);
    await _tap(tester, _has('SQL', exact: true), 'the SQL tab');
    final box = find.byKey(const ValueKey('sql-box'));
    await _until(tester, () => _on(box), 'the editor');
    await tester.enterText(
      box,
      "UPDATE people SET name = 'prodwrite' WHERE id = 2",
    );
    await tester.pump();
    await _tap(tester, _button('Run'), 'Run');
    await _until(tester, () => _on(_button('keep read-only')), 'the question');
    await _tap(tester, _button('keep read-only'), 'Keep read-only');
    await _until(tester, () => !_on(_button('keep read-only')), 'it closing');
    expect(await _psql("select name from people where id = 2"), 'person2');
    // Now allow writes: the device has no biometric, so the name is typed.
    await _tap(tester, _button('Run'), 'Run again');
    await _until(tester, () => _on(_button('allow writes')), 'the question');
    await _tap(tester, _button('allow writes'), 'Allow writes');
    await _until(tester, () => _on(_has('Type PG prod')), 'the typed name');
    await tester.enterText(find.byType(TextField).last, 'PG prod');
    await tester.pump();
    await _tap(tester, _button('confirm'), 'confirm');
    await _until(tester, () => _on(_has('UPDATE people SET')), 'the command');
    await _tap(tester, _button('Send'), 'Send');
    await _until(tester, () => _on(_has('UPDATE 1')), 'the write to finish');
    expect(await _psql("select name from people where id = 2"), 'prodwrite');
    await _psql("update people set name = 'person2' where id = 2");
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
    await _launchWith(tester, [
      (
        _db(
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
    await _until(
      tester,
      () => _on(find.byKey(const ValueKey('mongo-db-shop'))),
      'the databases',
    );
    final coll = find.byKey(const ValueKey('mongo-coll-shop.orders'));
    for (var j = 0; j < 20 && !_on(coll); j++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    for (var i = 0; i < 4 && !_on(coll); i++) {
      await tester.tap(find.byKey(const ValueKey('mongo-db-shop')));
      for (var j = 0; j < 20 && !_on(coll); j++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }
    await _tap(
      tester,
      find.byKey(const ValueKey('mongo-coll-shop.orders')),
      'the orders collection',
    );
    await _until(
      tester,
      () => _on(find.byKey(const ValueKey('mongo-range'))),
      'the first page',
    );
  }

  String rangeText() =>
      (find.byKey(const ValueKey('mongo-range')).evaluate().first.widget
              as Text)
          .data!;

  _test('Mongo: 60 documents page 25 at a time, Previous is off on page 1, '
      'Next on the last', (tester) async {
    await openOrders(tester);
    expect(rangeText(), startsWith('1–25'));
    final prev = find.byKey(const ValueKey('mongo-prev'));
    final next = find.byKey(const ValueKey('mongo-next'));
    expect(tester.widget<TuiButton>(prev).onPressed, isNull);
    await tester.tap(next);
    await _until(tester, () => rangeText().startsWith('26–50'), 'page 2');
    await tester.tap(next);
    await _until(tester, () => rangeText().startsWith('51–60'), 'page 3');
    expect(tester.widget<TuiButton>(next).onPressed, isNull);
    expect(tester.widget<TuiButton>(prev).onPressed, isNotNull);
  });

  _test('Mongo: a filter that is not JSON says where and sends nothing; a '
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
    expect(_on(_has('line 1, column 10')), isTrue);
    expect(
      tester
          .widget<TuiButton>(find.byKey(const ValueKey('mongo-find')))
          .onPressed,
      isNull,
    );
    await tester.enterText(filter, '{status: "pending"}');
    await tester.pump(const Duration(milliseconds: 400));
    expect(_on(_has('line 1, column 10')), isFalse);
    await tester.tap(find.byKey(const ValueKey('mongo-find')));
    await _until(tester, () => rangeText().contains('30'), 'the 30 pending');
    expect(rangeText(), startsWith('1–25'));
  });
}
