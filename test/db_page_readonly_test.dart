import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/ui/db_browser_page.dart';
import 'package:sshbox/src/ui/toast.dart';

class _Session extends DbSession {
  final told = <bool>[];

  @override
  String get hint => '';
  @override
  Future<Map<String, List<DbObject>>> objects(
    String filter, {
    String? type,
  }) async => {};
  @override
  Future<String> queryFor(String group, String name) async => '';
  @override
  Future<DbResult> run(String query) async => const DbResult();
  @override
  void setReadOnly(bool readOnly) => told.add(readOnly);
}

Future<_Session> _open(WidgetTester tester, DbSafety safety) async {
  final s = _Session();
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => ToastLayer(child: child!),
      home: DbBrowserPage(
        db: DbConnection(
          id: 'db',
          kind: DbKind.sqlite,
          hostId: 'box',
          port: 0,
          safety: safety,
        ),
        title: 'A file',
        open: (_, {required confirmHostKey, required onSignIn}) async => s,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return s;
}

void main() {
  testWidgets('a writable tab tells the session so, and re-locking too', (
    tester,
  ) async {
    final s = await _open(tester, const DbSafety());
    expect(s.told, [false]);
    await tester.tap(find.byKey(const ValueKey('db-readonly-toggle')));
    await tester.pumpAndSettle();
    expect(s.told, [false, true]);
  });

  testWidgets('a read-only tab opens the session read-only', (tester) async {
    final s = await _open(tester, const DbSafety(readOnly: true));
    expect(s.told, [true]);
  });
}
