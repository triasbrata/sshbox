import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/mongo_engine.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart';
import 'package:sshbox/src/ui/db_safety_dialogs.dart';
import 'package:sshbox/src/ui/mongo/mongo_workspace.dart';
import 'package:sshbox/src/ui/termul/components.dart';

import 'db_safety/fakes.dart';
import 'support/fake_mongo.dart';

Finder btn(String l) => find.widgetWithText(TuiButton, l.toUpperCase());
Finder commandBox() => find.descendant(
  of: find.byWidgetPredicate(
    (w) => w is TuiField && w.label.toLowerCase() == 'command on shop',
  ),
  matching: find.byType(TextField),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('after a refused {drop} on a read-only tab (the real dialogs), the '
      'Command box can be edited and a Find runs', (t) async {
    await t.binding.setSurfaceSize(const Size(1200, 1100));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final fake = FakeMongo({
      'shop': {
        'orders': [
          for (var i = 1; i <= 3; i++) {'_id': i, 'n': i},
        ],
        'users': [
          {'_id': 1},
        ],
      },
    });
    late BuildContext ctx;
    final gate = SafetyGate(
      connection: connectionWith(
        DbSafety.defaultsFor(DbEnvironment.production),
        kind: DbKind.mongo,
      ),
      label: 'prod',
      prompter: DialogGatePrompter(() => ctx),
      biometrics: FakeBiometrics(),
      biometricsEnabled: () async => true,
    );
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) {
            ctx = c;
            return Scaffold(
              body: MongoWorkspace(
                engine: MongoEngine(fake.run, authSource: 'admin'),
                gate: gate,
              ),
            );
          },
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('mongo-coll-shop.orders')));
    await t.pumpAndSettle();
    await t.tap(btn('Command'));
    await t.pumpAndSettle();

    await t.enterText(commandBox(), '{drop: "users"}');
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('mongo-run-command')));
    await t.pumpAndSettle();
    expect(btn('keep read-only'), findsOneWidget);
    await t.tap(btn('keep read-only'));
    await t.pumpAndSettle();
    expect(btn('keep read-only'), findsNothing);
    expect(fake.data['shop']!.containsKey('users'), isTrue);

    // The user edits the box: with the harness's enterText ...
    await t.enterText(commandBox(), '{find: "orders", filter: {}, limit: 2}');
    await t.pumpAndSettle();
    expect(t.widget<TextField>(commandBox()).controller!.text, '{find: "orders", filter: {}, limit: 2}');

    // ... and with the keyboard: select all, then type.
    await t.tap(commandBox());
    await t.pump();
    t.testTextInput.enterText('{find: "orders", filter: {}, limit: 1}');
    await t.pumpAndSettle();
    expect(t.widget<TextField>(commandBox()).controller!.text, '{find: "orders", filter: {}, limit: 1}');

    await t.tap(find.byKey(const ValueKey('mongo-run-command')));
    await t.pumpAndSettle();
    expect(btn('keep read-only'), findsNothing);
    expect(find.byKey(const ValueKey('mongo-result-note')), findsOneWidget);
    expect(find.textContaining('1 document'), findsWidgets);
  });
}
