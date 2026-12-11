import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart';
import 'package:sshbox/src/ui/db_safety_dialogs.dart';
import 'package:sshbox/src/ui/termul/components.dart';

import 'fakes.dart';

const read = PlannedCommand.sql('SELECT 1');
const write = PlannedCommand.sql(
  "UPDATE orders SET status = 'refunded' WHERE id = 48213",
);
const drop = PlannedCommand.sql('DROP TABLE public.orders');

class Rig {
  Rig(this.tester, DbSafety safety, {bool bioOn = true}) {
    bio = FakeBiometrics();
    audit = InMemoryDbAuditLog();
    gate = SafetyGate(
      connection: connectionWith(safety),
      label: 'prod',
      prompter: DialogGatePrompter(() => ctx),
      biometrics: bio,
      audit: audit,
      biometricsEnabled: () async => bioOn,
      onSafetyChanged: saved.add,
    );
  }
  final WidgetTester tester;
  late final FakeBiometrics bio;
  late final InMemoryDbAuditLog audit;
  late final SafetyGate gate;
  late BuildContext ctx;
  final List<DbSafety> saved = [];

  Future<void> pump() => tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (c) {
          ctx = c;
          return const Scaffold(body: Text('tab'));
        },
      ),
    ),
  );

  Future<GateResult> ask(List<PlannedCommand> cmds, {int? rows}) async {
    GateResult? out;
    final f = gate.check(cmds, affectedRows: rows).then((r) => out = r);
    await tester.pumpAndSettle();
    expect(out, isNull, reason: 'the dialog should be waiting');
    return Future.value(Future<GateResult>(() async => f.then((_) => out!)));
  }

  Future<void> tap(String label) async {
    final f = find.text(label).evaluate().isNotEmpty
        ? find.text(label)
        : find.text(label.toUpperCase());
    await tester.tap(f);
    await tester.pumpAndSettle();
  }
}

DbSafety safety(
  int level, {
  DbEnvironment env = DbEnvironment.production,
  bool ro = false,
}) => DbSafety(env: env, level: level, readOnly: ro);

void main() {
  testWidgets(
    'a data change shows the exact command and the rows, and Send lets it go',
    (t) async {
      final rig = Rig(t, safety(3));
      await rig.pump();
      final pending = rig.gate.check([write], affectedRows: 1);
      await t.pumpAndSettle();
      expect(find.text(write.text), findsOneWidget);
      expect(find.text('1 row affected'), findsOneWidget);
      expect(find.text('PRODUCTION'), findsOneWidget);
      await rig.tap('send');
      expect((await pending).allowed, isTrue);
      expect((await rig.audit.entries()).single.command, write.text);
    },
  );

  testWidgets('Cancel sends nothing and leaves no entry', (t) async {
    final rig = Rig(t, safety(3));
    await rig.pump();
    final pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    await rig.tap('cancel');
    expect((await pending).outcome, GateOutcome.cancelled);
    expect(await rig.audit.entries(), isEmpty);
  });

  testWidgets('a read at level 3 shows no dialog', (t) async {
    final rig = Rig(t, safety(3));
    await rig.pump();
    expect((await rig.gate.check([read])).allowed, isTrue);
    expect(find.byType(TuiDialog), findsNothing);
  });

  testWidgets('a destructive command wants the name typed before it can run', (
    t,
  ) async {
    final rig = Rig(t, safety(3));
    await rig.pump();
    final pending = rig.gate.check([drop]);
    await t.pumpAndSettle();
    expect(find.text('DROP TABLE: public.orders'), findsOneWidget);
    // no way to trust it
    expect(find.byType(TuiCheckbox), findsNothing);
    TuiButton run() =>
        t.widget<TuiButton>(find.widgetWithText(TuiButton, 'RUN IT'));
    expect(run().onPressed, isNull);
    await t.enterText(find.byType(TextField), 'customers');
    await t.pump();
    expect(run().onPressed, isNull);
    await t.enterText(find.byType(TextField), 'orders');
    await t.pump();
    expect(run().onPressed, isNotNull);
    await t.tap(find.widgetWithText(TuiButton, 'RUN IT'));
    await t.pumpAndSettle();
    expect((await pending).allowed, isTrue);
  });

  testWidgets(
    'at level 2 a destructive command is a plain confirmation naming the object',
    (t) async {
      final rig = Rig(t, safety(2, env: DbEnvironment.development));
      await rig.pump();
      final pending = rig.gate.check([drop]);
      await t.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text('DROP TABLE: public.orders'), findsOneWidget);
      expect(find.text('This cannot be undone.'), findsOneWidget);
      await rig.tap('run it');
      expect((await pending).allowed, isTrue);
    },
  );

  testWidgets('levels 4 and 5 say the device will ask, and it does', (t) async {
    final rig = Rig(t, safety(5, env: DbEnvironment.development));
    await rig.pump();
    final pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    expect(find.text('Your device will ask to confirm next.'), findsOneWidget);
    await rig.tap('send');
    expect((await pending).allowed, isTrue);
    expect(rig.bio.asked, hasLength(1));
  });

  testWidgets('Trust for the session: ticked, the next change asks nothing', (
    t,
  ) async {
    final rig = Rig(t, safety(3, env: DbEnvironment.staging));
    await rig.pump();
    var pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    await t.tap(find.byType(TuiCheckbox).first);
    await t.pumpAndSettle();
    // both scopes are offered off Production
    expect(find.text('for this session'), findsOneWidget);
    expect(find.text('always for this connection'), findsOneWidget);
    await rig.tap('send');
    await pending;
    expect(rig.gate.trusted, {TrustKind.data});
    expect(rig.saved, isEmpty);
    pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    expect(find.byType(TuiDialog), findsNothing);
    expect((await pending).allowed, isTrue);
  });

  testWidgets('Trust always is saved with the connection', (t) async {
    final rig = Rig(t, safety(3, env: DbEnvironment.staging));
    await rig.pump();
    final pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    await t.tap(find.byType(TuiCheckbox).first);
    await t.pumpAndSettle();
    await rig.tap('always for this connection');
    await rig.tap('send');
    await pending;
    expect(rig.saved.single.alwaysTrusted, {TrustKind.data});
  });

  testWidgets('Production offers the session only, and says why', (t) async {
    final rig = Rig(t, safety(3));
    await rig.pump();
    final pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    await t.tap(find.byType(TuiCheckbox).first);
    await t.pumpAndSettle();
    expect(find.text('for this session'), findsOneWidget);
    expect(find.text('always for this connection'), findsNothing);
    expect(find.textContaining('session only'), findsOneWidget);
    await rig.tap('cancel');
    await pending;
  });

  testWidgets(
    'read-only: the write is refused with an offer; keeping it blocks',
    (t) async {
      final rig = Rig(t, safety(1, ro: true));
      await rig.pump();
      final pending = rig.gate.check([write]);
      await t.pumpAndSettle();
      expect(
        find.textContaining('read-only, so this was not sent'),
        findsOneWidget,
      );
      expect(find.text(write.text), findsOneWidget);
      await rig.tap('keep read-only');
      expect((await pending).outcome, GateOutcome.blockedReadOnly);
      expect(rig.bio.asked, isEmpty);
    },
  );

  testWidgets(
    'read-only: allowing writes asks the device, then the change goes',
    (t) async {
      final rig = Rig(t, safety(1, ro: true, env: DbEnvironment.development));
      await rig.pump();
      final pending = rig.gate.check([write]);
      await t.pumpAndSettle();
      await rig.tap('allow writes');
      expect((await pending).allowed, isTrue);
      expect(rig.bio.asked, hasLength(1));
      expect(rig.gate.readOnly, isFalse);
    },
  );

  testWidgets(
    'with the biometric off, allowing writes asks the connection name typed',
    (t) async {
      final rig = Rig(t, safety(1, ro: true), bioOn: false);
      await rig.pump();
      final pending = rig.gate.check([write]);
      await t.pumpAndSettle();
      await rig.tap('allow writes');
      expect(
        find.textContaining(RegExp('type prod', caseSensitive: false)),
        findsOneWidget,
      );
      TuiButton confirm() =>
          t.widget<TuiButton>(find.widgetWithText(TuiButton, 'CONFIRM'));
      expect(confirm().onPressed, isNull);
      await t.enterText(find.byType(TextField), 'prod');
      await t.pump();
      await t.tap(find.widgetWithText(TuiButton, 'CONFIRM'));
      await t.pumpAndSettle();
      expect((await pending).allowed, isTrue);
      expect(rig.bio.asked, isEmpty);
    },
  );

  testWidgets('a cancelled typed confirmation leaves it read-only', (t) async {
    final rig = Rig(t, safety(1, ro: true), bioOn: false);
    await rig.pump();
    final pending = rig.gate.check([write]);
    await t.pumpAndSettle();
    await rig.tap('allow writes');
    await rig.tap('cancel');
    expect((await pending).outcome, GateOutcome.authFailed);
    expect(rig.gate.readOnly, isTrue);
  });

  testWidgets('on a phone the confirmation is a full screen, not a dialog', (
    t,
  ) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final rig = Rig(t, safety(3));
    await rig.pump();
    final pending = rig.gate.check([write], affectedRows: 1);
    await t.pumpAndSettle();
    expect(find.byType(TuiDialog), findsNothing);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text(write.text), findsOneWidget);
    await rig.tap('send');
    expect((await pending).allowed, isTrue);
    expect(find.text(write.text), findsNothing);
  });

  testWidgets('on a phone the destructive confirmation still wants the name', (
    t,
  ) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final rig = Rig(t, safety(3));
    await rig.pump();
    final pending = rig.gate.check([drop]);
    await t.pumpAndSettle();
    expect(
      t.widget<TuiButton>(find.widgetWithText(TuiButton, 'RUN IT')).onPressed,
      isNull,
    );
    await t.enterText(find.byType(TextField), 'public.orders');
    await t.pump();
    await t.tap(find.widgetWithText(TuiButton, 'RUN IT'));
    await t.pumpAndSettle();
    expect((await pending).allowed, isTrue);
  });

  testWidgets('every object of a drop gets a field', (t) async {
    final rig = Rig(t, safety(3));
    await rig.pump();
    final pending = rig.gate.check(const [
      PlannedCommand.sql('DROP TABLE a, b'),
    ]);
    await t.pumpAndSettle();
    expect(find.byType(TextField), findsNWidgets(2));
    await t.enterText(find.byType(TextField).first, 'a');
    await t.pump();
    expect(
      t.widget<TuiButton>(find.widgetWithText(TuiButton, 'RUN IT')).onPressed,
      isNull,
    );
    await t.enterText(find.byType(TextField).last, 'b');
    await t.pump();
    await t.tap(find.widgetWithText(TuiButton, 'RUN IT'));
    await t.pumpAndSettle();
    expect((await pending).allowed, isTrue);
  });

  testWidgets('a context that is gone cancels instead of throwing', (t) async {
    final rig = Rig(t, safety(3));
    await rig.pump();
    await t.pumpWidget(const SizedBox());
    expect((await rig.gate.check([write])).outcome, GateOutcome.cancelled);
  });
}
