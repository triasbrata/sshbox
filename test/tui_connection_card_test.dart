import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/ui/db_editor_page.dart';
import 'package:sshbox/src/ui/hosts_page.dart';
import 'package:sshbox/src/ui/termul/components.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String? value) async {}
  @override
  Future<void> purgeHost(String hostId) async {}
}

Widget _app(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

DbConnection _db(DbSafety safety) => DbConnection(
  id: 'db',
  kind: DbKind.postgres,
  hostId: 'h',
  port: 5432,
  name: 'prod-shop',
  safety: safety,
);

void main() {
  test('how long ago', () {
    final now = DateTime(2026, 1, 10, 12);
    expect(sinceLabel(now, now), 'just now');
    expect(
      sinceLabel(now, now.subtract(const Duration(minutes: 5))),
      '5 min ago',
    );
    expect(sinceLabel(now, now.subtract(const Duration(hours: 2))), '2 h ago');
    expect(sinceLabel(now, now.subtract(const Duration(days: 3))), '3 d ago');
  });

  testWidgets('a connection card shows its environment, bar and guard', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        const TuiConnectionCard(
          title: 'prod-shop',
          endpoint: 'PostgreSQL · shop',
          status: 'via bastion',
          envLabel: 'Production',
          envColor: Color(0xFFD64545),
          safety: 'safe mode 3 · read-only',
        ),
      ),
    );
    expect(find.text('PRODUCTION'), findsOneWidget);
    expect(find.byKey(const ValueKey('connection-bar')), findsOneWidget);
    expect(find.text('safe mode 3 · read-only'), findsOneWidget);
    expect(find.text('prod-shop'), findsOneWidget);
  });

  testWidgets('a plain connection has no bar, tag or guard line', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        const TuiConnectionCard(
          title: 'x',
          endpoint: 'PostgreSQL',
          status: 'via b',
        ),
      ),
    );
    expect(find.byKey(const ValueKey('connection-bar')), findsNothing);
    expect(find.byKey(const ValueKey('connection-env')), findsNothing);
    expect(find.byKey(const ValueKey('connection-safety')), findsNothing);
  });

  testWidgets('an engine tile names the engine and marks the chosen one', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      _app(
        TuiEngineTile(
          mark: const SizedBox(width: 20, height: 20),
          name: 'PostgreSQL',
          selected: true,
          onTap: () => taps++,
        ),
      ),
    );
    expect(find.text('PostgreSQL'), findsOneWidget);
    expect(find.text('via SSH host'), findsOneWidget);
    await tester.tap(find.text('PostgreSQL'));
    expect(taps, 1);
  });

  testWidgets('Home draws a production database as a connection card', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        HomeRow.database(
          db: _db(DbSafety.defaultsFor(DbEnvironment.production)),
          host: null,
          onOpen: () {},
          onEdit: () {},
          onDelete: () {},
          lastUsed: DateTime(2026, 1, 10, 10),
          now: DateTime(2026, 1, 10, 12),
        ),
      ),
    );
    expect(find.text('PRODUCTION'), findsOneWidget);
    expect(find.text('safe mode 3 · read-only'), findsOneWidget);
    expect(find.text('VIA A DELETED HOST · LAST USED 2 H AGO'), findsOneWidget);
  });

  testWidgets('a database with no environment keeps the plain row', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        HomeRow.database(
          db: _db(const DbSafety()),
          host: null,
          onOpen: () {},
          onEdit: () {},
          onDelete: () {},
        ),
      ),
    );
    expect(find.byKey(const ValueKey('connection-bar')), findsNothing);
    expect(find.byKey(const ValueKey('connection-safety')), findsNothing);
    expect(find.text('VIA A DELETED HOST'), findsOneWidget);
  });

  testWidgets('the connection editor picks an engine from tiles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const SizedBox();
          },
        ),
      ),
    );
    unawaited(editDatabase(ctx, hosts: const [], secrets: _NoSecrets()));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('engine-picker')), findsOneWidget);
    for (final k in DbKind.values) {
      expect(find.byKey(ValueKey('engine-${k.name}')), findsOneWidget);
    }
    // PostgreSQL is chosen to begin with; picking MySQL moves the port.
    Finder port() => find.widgetWithText(TextFormField, '5432');
    expect(port(), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('engine-mysql')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextFormField, '3306'), findsOneWidget);
    expect(port(), findsNothing);
  });
}
