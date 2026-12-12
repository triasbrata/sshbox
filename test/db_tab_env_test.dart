import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String? value) async {}
  @override
  Future<void> purgeHost(String hostId) async {}
}

void main() {
  Future<void> open(WidgetTester tester, DbSafety safety) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final manager = SessionManager();
    addTearDown(manager.closeAll);
    await tester.pumpWidget(
      MaterialApp(
        home: TabsShell(
          repository: HostRepository(_NoSecrets()),
          secrets: _NoSecrets(),
          sessions: manager,
          onOpenHost: (_) async {},
          openDatabase: (db, {required confirmHostKey, required onSignIn}) =>
              Future.error(StateError('no database here')),
        ),
      ),
    );
    manager.openDb(
      DbConnection(
        id: 'db',
        kind: DbKind.redis,
        hostId: 'box',
        port: 6379,
        safety: safety,
      ),
      'The DB',
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a production tab wears its environment colour', (tester) async {
    await open(tester, DbSafety.defaultsFor(DbEnvironment.production));
    final mark = tester.widget<DecoratedBox>(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey &&
            '${(w.key! as ValueKey).value}'.startsWith('tab-env-'),
      ),
    );
    expect(
      ((mark.decoration as BoxDecoration).border! as Border).bottom.color,
      DbEnvironment.production.color,
    );
  });

  testWidgets('a connection with no environment is left as it was', (
    tester,
  ) async {
    await open(tester, const DbSafety());
    expect(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey &&
            '${(w.key! as ValueKey).value}'.startsWith('tab-env-'),
      ),
      findsNothing,
    );
  });
}
