// The database UI (#498) as a real app, on a Linux desktop: PostgreSQL,
// MySQL, MariaDB, Redis and a SQLite file reached through the job's own sshd
// (tools/e2e_sshd.sh, tools/e2e_db_services.sh), real clicks on the real
// widgets. Each test is a 2x2: what shows, and what must not.
//
//   tools/e2e_desktop.sh linux --name 'db ui:'   with E2E_TESTS=this file
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/models/host_profile.dart';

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
    await tester.enterText(find.byType(TextField).last, 'bye');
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
}
