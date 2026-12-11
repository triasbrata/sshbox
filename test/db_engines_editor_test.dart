import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/ui/db_editor_page.dart';

import 'tui_finders.dart';

Finder _label(String text) => find.byWidgetPredicate(
  (w) => w is Text && w.data?.toLowerCase() == text.toLowerCase(),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> open(WidgetTester tester, InMemorySecretStore secrets) async {
    final host = HostProfile(
      id: 'h',
      label: 'box',
      host: 'box.example',
      username: 'u',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                editDatabase(context, hosts: [host], secrets: secrets),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('SQLite asks for a file, not an address, and saves port 0', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, InMemorySecretStore());

    // A server kind has address, port, user and password.
    expect(_label('Address'), findsOneWidget);
    expect(_label('Password'), findsOneWidget);
    expect(_label('File on the host'), findsNothing);

    // The picker offers the three new engines.
    for (final label in ['PostgreSQL', 'MySQL', 'MariaDB', 'SQLite']) {
      expect(findTuiButton(label), findsOneWidget, reason: label);
    }
    await tester.tap(findTuiButton('SQLite'));
    await tester.pumpAndSettle();
    expect(_label('File on the host'), findsOneWidget);
    expect(_label('Address'), findsNothing);
    expect(_label('Port'), findsNothing);
    expect(_label('User'), findsNothing);
    expect(_label('Password'), findsNothing);

    // No file named: refused. Then named, it saves with no port.
    await tester.tap(find.text('SAVE'));
    await tester.pumpAndSettle();
    expect(_label('Name the file on the host'), findsOneWidget);
    expect((await loadDatabases()), isEmpty);

    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '~/data/app.sqlite',
      ),
      '~/data/app.sqlite',
    );
    await tester.tap(find.text('SAVE'));
    await tester.pumpAndSettle();
    final saved = (await loadDatabases()).single;
    expect(
      (saved.kind, saved.port, saved.user, saved.database, saved.hostId),
      (DbKind.sqlite, 0, '', '~/data/app.sqlite', 'h'),
    );
  });

  testWidgets('MySQL keeps the server fields and its 3306', (tester) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, InMemorySecretStore());
    await tester.tap(findTuiButton('MySQL'));
    await tester.pumpAndSettle();
    expect(_label('Address'), findsOneWidget);
    expect(_label('File on the host'), findsNothing);
    expect(_label('Database'), findsWidgets);
    await tester.tap(find.text('SAVE'));
    await tester.pumpAndSettle();
    final saved = (await loadDatabases()).single;
    expect((saved.kind, saved.port), (DbKind.mysql, 3306));
  });
}
