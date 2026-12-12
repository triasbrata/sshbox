import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/ui/db_editor_page.dart';
import 'package:sshbox/src/ui/termul/tui_checkbox.dart';

import 'fake_file_browser.dart';
import 'tui_finders.dart';

import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/session/terminal_session.dart'
    show FileBrowseCapable;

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
    for (final kind in ['postgres', 'mysql', 'mariadb', 'sqlite']) {
      expect(
        find.byKey(ValueKey('engine-$kind')),
        findsOneWidget,
        reason: kind,
      );
    }
    await tester.tap(find.byKey(const ValueKey('engine-sqlite')));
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
    // Off unless ticked: a typo in the path is not a new database.
    expect(saved.createIfMissing, isFalse);
    expect(saved.toJson().containsKey('createIfMissing'), isFalse);
  });

  testWidgets(
    '"Create the file if it doesn\'t exist" is off, only SQLite has it, '
    'and ticked it is saved',
    (tester) async {
      tester.view.physicalSize = const Size(900, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await open(tester, InMemorySecretStore());
      final box = find.byKey(const ValueKey('create-if-missing'));
      expect(box, findsNothing); // a server kind has no file
      await tester.tap(find.byKey(const ValueKey('engine-sqlite')));
      await tester.pumpAndSettle();
      expect(box, findsOneWidget);
      expect(tester.widget<TuiCheckboxRow>(box).value, isFalse);
      await tester.tap(find.byType(TuiCheckbox));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byWidgetPredicate(
          (w) =>
              w is TextField && w.decoration?.hintText == '~/data/app.sqlite',
        ),
        '~/new.sqlite',
      );
      await tester.tap(find.text('SAVE'));
      await tester.pumpAndSettle();
      final saved = (await loadDatabases()).single;
      expect(saved.createIfMissing, isTrue);
      expect(DbConnection.fromJson(saved.toJson()).createIfMissing, isTrue);
    },
  );

  testWidgets('a SQLite connection tagged Production saves read-only at 3, '
      'Development saves writable', (tester) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final (label, readOnly, level) in [
      ('Production', true, 3),
      ('Development', false, 1),
    ]) {
      SharedPreferences.setMockInitialValues({});
      await open(tester, InMemorySecretStore());
      await tester.tap(find.byKey(const ValueKey('engine-sqlite')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(findTuiButton(label));
      await tester.tap(findTuiButton(label));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byWidgetPredicate(
          (w) =>
              w is TextField && w.decoration?.hintText == '~/data/app.sqlite',
        ),
        '/x/a.db',
      );
      await tester.tap(find.text('SAVE'));
      await tester.pumpAndSettle();
      final saved = (await loadDatabases()).single;
      expect(
        (saved.safety.readOnly, saved.safety.level),
        (readOnly, level),
        reason: label,
      );
    }
  });

  testWidgets('MySQL keeps the server fields and its 3306', (tester) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester, InMemorySecretStore());
    await tester.tap(find.byKey(const ValueKey('engine-mysql')));
    await tester.pumpAndSettle();
    expect(_label('Address'), findsOneWidget);
    expect(_label('File on the host'), findsNothing);
    expect(_label('Database'), findsWidgets);
    await tester.tap(find.text('SAVE'));
    await tester.pumpAndSettle();
    final saved = (await loadDatabases()).single;
    expect((saved.kind, saved.port), (DbKind.mysql, 3306));
  });

  testWidgets('Browse picks a file from the host, .db kinds first', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final browser = _WithDb();
    var disposed = false;
    var connected = 0;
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
            onPressed: () => editDatabase(
              context,
              hosts: [host],
              secrets: InMemorySecretStore(),
              connect:
                  ({
                    required host,
                    required secrets,
                    required columns,
                    required rows,
                    required shell,
                  }) async {
                    connected++;
                    return _Host(browser, () => disposed = true);
                  },
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('engine-sqlite')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Browse the host'));
    await tester.pumpAndSettle();
    expect(connected, 1);

    // Only the kinds asked for, and folders to reach them.
    expect(find.text('app.sqlite'), findsOneWidget);
    expect(find.text('notes.txt'), findsNothing);
    // All files shows the rest.
    await tester.tap(
      findTuiSwitchTrack('All files (now *.db *.sqlite *.sqlite3 *.db3)'),
    );
    await tester.pumpAndSettle();
    expect(find.text('notes.txt'), findsOneWidget);
    // A tap on a file closes the picker with its path in the field.
    await tester.tap(find.text('app.sqlite'));
    await tester.pumpAndSettle();
    expect(disposed, isTrue);
    expect(find.text('/home/me/app.sqlite'), findsOneWidget);
  });
}

class _Host implements FileBrowseCapable {
  _Host(this.browser, this.onDispose);
  final FileBrowser browser;
  final void Function() onDispose;

  @override
  FileBrowser openFileBrowser() => browser;

  Future<void> dispose() async => onDispose();
}

class _WithDb extends FakeFileBrowser {
  @override
  Future<List<RemoteEntry>> list(String path) async => [
    ...await super.list(path),
    if (path == '/home/me')
      const RemoteEntry(
        name: 'app.sqlite',
        path: '/home/me/app.sqlite',
        kind: RemoteEntryKind.file,
        size: 10,
      ),
  ];
}
