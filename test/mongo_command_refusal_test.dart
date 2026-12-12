import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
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

Finder fieldOf(String label) => find.descendant(
  of: find.byWidgetPredicate(
    (w) => w is TuiField && w.label.toLowerCase() == label.toLowerCase(),
  ),
  matching: find.byType(TextField),
);

Finder commandBox() => fieldOf('command on shop');

/// A test on a desktop: a tap outside a text field takes its focus, as in the
/// app, which is what makes a dialog's close leave the box unfocused.
void desktopTest(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await body(t);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

Future<(FakeMongo, SafetyGate)> openWorkspace(
  WidgetTester t,
  DbSafety safety,
) async {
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
    connection: connectionWith(safety, kind: DbKind.mongo),
    label: 'shop-mongo',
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
  return (fake, gate);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  desktopTest(
    'after a refused {drop} on a read-only tab (the real dialogs), the '
    'Command box can be edited and a Find runs',
    (t) async {
      final (fake, _) = await openWorkspace(
        t,
        DbSafety.defaultsFor(DbEnvironment.production),
      );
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

      // Typing goes straight into the box: no tap first.
      t.testTextInput.enterText('{find: "orders", filter: {}, limit: 1}');
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(commandBox()).controller!.text,
        '{find: "orders", filter: {}, limit: 1}',
      );
      await t.tap(find.byKey(const ValueKey('mongo-run-command')));
      await t.pumpAndSettle();
      expect(btn('keep read-only'), findsNothing);
      expect(find.byKey(const ValueKey('mongo-result-note')), findsOneWidget);
      expect(find.textContaining('1 document'), findsWidgets);
    },
  );

  desktopTest(
    'Command: after a gate dialog is answered, typing goes into the box with '
    'no tap (refused, then allowed)',
    (t) async {
      final (fake, _) = await openWorkspace(
        t,
        const DbSafety(env: DbEnvironment.staging, level: 3),
      );
      await t.tap(btn('Command'));
      await t.pumpAndSettle();
      await t.enterText(commandBox(), '{drop: "users"}');
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('mongo-run-command')));
      await t.pumpAndSettle();
      // The drop asks for the collection name typed; Cancel refuses.
      await t.tap(btn('cancel'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!.containsKey('users'), isTrue);
      t.testTextInput.enterText('{ping: 1}');
      await t.pumpAndSettle();
      expect(t.widget<TextField>(commandBox()).controller!.text, '{ping: 1}');
      // An allowed write: Send, and the box is typed into again.
      await t.enterText(
        commandBox(),
        '{insert: "orders", documents: [{n: 9}]}',
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('mongo-run-command')));
      await t.pumpAndSettle();
      await t.tap(btn('send'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!['orders']!, hasLength(4));
      t.testTextInput.enterText('{ping: 2}');
      await t.pumpAndSettle();
      expect(t.widget<TextField>(commandBox()).controller!.text, '{ping: 2}');
    },
  );

  desktopTest(
    'Aggregate: after the gate dialog, typing goes into the stage that was '
    'edited, with no tap',
    (t) async {
      final (fake, _) = await openWorkspace(
        t,
        const DbSafety(env: DbEnvironment.staging, level: 3),
      );
      await t.tap(btn('Aggregate'));
      await t.pumpAndSettle();
      Future<void> add(String label, String text) async {
        await t.tap(find.byKey(const ValueKey('mongo-add-stage')));
        await t.pumpAndSettle();
        await t.tap(find.text(r'$match').last);
        await t.pumpAndSettle();
        await t.enterText(fieldOf(label), text);
        await t.pumpAndSettle();
      }

      await add('Stage 1', r'{$match: {}}');
      await add('Stage 2', r'{$out: "copy"}');
      await t.tap(find.byKey(const ValueKey('mongo-run-pipeline')));
      await t.pumpAndSettle();
      await t.tap(btn('cancel'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!.containsKey('copy'), isFalse);
      t.testTextInput.enterText(r'{$out: "elsewhere"}');
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(fieldOf('Stage 2')).controller!.text,
        r'{$out: "elsewhere"}',
      );
      expect(
        t.widget<TextField>(fieldOf('Stage 1')).controller!.text,
        r'{$match: {}}',
      );
    },
  );
}
