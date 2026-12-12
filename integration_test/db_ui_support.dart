// Shared by integration_test/db_ui*_test.dart. The database UI (#498) as a real app, on a Linux desktop: PostgreSQL,
// MySQL, MariaDB, Redis and a SQLite file reached through the job's own sshd
// (tools/e2e_sshd.sh, tools/e2e_db_services.sh), real clicks on the real
// widgets. Each test is a 2x2: what shows, and what must not.
//
//   tools/e2e_desktop.sh linux --name 'db ui:'   with E2E_TESTS=this file
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/ui/tui.dart' show TuiDialog;

const dbStep = Duration(milliseconds: 100);

final dbSkip = !Platform.isLinux
    ? 'the job\'s own sshd and databases are the Linux job\'s'
    : (Platform.environment['SSH_USER'] ?? '').isEmpty ||
          (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
    ? 'needs the job\'s sshd and databases'
    : null;

void dbTest(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets('db ui: $name', body, skip: dbSkip != null);

Future<void> dbUntil(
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
    await Future<void>.delayed(dbStep);
    await tester.pump();
  }
}

/// Text reading [text] in any case, in a Text or a RichText.
Finder dbHas(String text, {bool exact = false}) => find.byWidgetPredicate((w) {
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

Finder dbIconButton(String tip) =>
    find.byWidgetPredicate((w) => w is IconButton && w.tooltip == tip);

bool dbOn(Finder f) => f.evaluate().isNotEmpty;

Future<void> dbTap(WidgetTester tester, Finder f, [String? what]) async {
  await dbUntil(tester, () => dbOn(f), what ?? 'a control to tap');
  await tester.tap(f.first);
  await tester.pump(const Duration(milliseconds: 300));
}

/// A TuiButton by its label, in any case.
Finder dbButton(String label) => find.byWidgetPredicate(
  (w) =>
      w.runtimeType.toString() == 'TuiButton' &&
      ((w as dynamic).label as String).toLowerCase() == label.toLowerCase(),
);

final dbPass = Platform.environment['SSH_PASSWORD'] ?? '';
const dbHostId = 'e2e-db-host';
const dbPgPort = 55432;
const dbMysqlPort = 53307;
const dbMariaPort = 53308;
const dbRedisPort = 56379;

/// Saves the host and [dbs] (with their passwords), launches the app and
/// opens [open] from Home, trusting the host key on the first connection.
Future<void> dbLaunchWith(
  WidgetTester tester,
  List<(DbConnection, String)> dbs,
  String open, {
  bool openCard = true,
}) async {
  tester.view.physicalSize = const Size(1400, 1300);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({});
  final secrets = KeystoreSecretStore();
  final hosts = HostRepository(secrets);
  await secrets
      .write(SecretKeys.password(dbHostId), dbPass)
      .timeout(
        const Duration(seconds: 30),
        onTimeout: () => fail('the credential store never took the password'),
      );
  await hosts.upsert(
    HostProfile(
      id: dbHostId,
      label: 'e2e db host',
      host: '127.0.0.1',
      username: Platform.environment['SSH_USER']!,
    ),
  );
  addTearDown(() => hosts.delete(dbHostId));
  await saveDatabases([for (final (db, _) in dbs) db]);
  for (final (db, password) in dbs) {
    await secrets.write(DbConnection.passwordKey(db.id), password);
  }
  addTearDown(() => saveDatabases(const []));

  await app.main();
  final skip = dbHas('Skip', exact: true);
  await dbUntil(
    tester,
    () => dbOn(skip) || dbOn(find.byTooltip('Settings')),
    'Home, or the first-run slides',
  );
  if (dbOn(skip)) await tester.tap(skip.first);
  await tester.pumpAndSettle(dbStep);
  if (!openCard) return;
  await dbTap(tester, dbHas(open), 'the card $open');
  // The first connection of a run asks to trust the host key.
  await dbUntil(tester, () async {
    final trust = dbHas('Trust', exact: true);
    if (dbOn(trust)) {
      // The dialog slides in: tapped mid-way it is below the window.
      await tester.pump(const Duration(milliseconds: 600));
      if (dbOn(trust)) await tester.tap(trust.first);
      return false;
    }
    return dbOn(find.text('Connecting…')) == false;
  }, 'the connection');
}

DbConnection dbConn(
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
  hostId: dbHostId,
  name: name.isEmpty ? id : name,
  address: address,
  port: port,
  user: user,
  database: database,
  safety: safety,
);

Future<String> dbPsql(String sql) async {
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

Future<void> dbOpenPeople(
  WidgetTester tester, {
  DbSafety safety = const DbSafety(),
  String name = 'PG e2e',
}) async {
  await dbLaunchWith(tester, [
    (
      dbConn(
        'p',
        DbKind.postgres,
        dbPgPort,
        user: 'postgres',
        database: 'jeansh',
        name: name,
        safety: safety,
      ),
      'pgsecret',
    ),
  ], name);
  await dbUntil(tester, () => dbOn(dbHas('people', exact: true)), 'the tables');
  await tester.tap(dbHas('people', exact: true).first);
  await dbUntil(tester, () => dbOn(dbHas('person1', exact: true)), 'the rows');
}

/// Edits the cell showing [from] to [to] through the cell dialog.
Future<void> dbEditCell(WidgetTester tester, String from, String to) async {
  await tester.tap(dbHas(from, exact: true).first);
  await tester.pumpAndSettle(dbStep);
  await tester.enterText(
    find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(TextField),
    ),
    to,
  );
  await tester.tap(find.bySemanticsLabel('OK'));
  await tester.pumpAndSettle(dbStep);
}
