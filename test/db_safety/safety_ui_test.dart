import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/security/app_lock.dart' show BiometricResult;
import 'package:sshbox/src/ui/db_editor_page.dart';
import 'package:sshbox/src/ui/db_safety_ui.dart';
import 'package:sshbox/src/ui/termul/components.dart';

import 'fakes.dart';

const host = HostProfile(
  id: 'h',
  label: 'box',
  host: 'box.local',
  username: 'u',
);

Future<void> openEditor(WidgetTester t, {DbConnection? existing}) async {
  await t.binding.setSurfaceSize(const Size(900, 2600));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (c) => Scaffold(
          body: TextButton(
            onPressed: () => editDatabase(
              c,
              hosts: const [host],
              secrets: InMemorySecretStore(),
              existing: existing,
            ),
            child: const Text('go'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('go'));
  await t.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('DbSafetyForm', () {
    testWidgets(
      'tagging Production sets read-only and level 3; changeable after',
      (t) async {
        var s = DbSafety.legacy;
        late StateSetter set;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (c, setState) {
                  set = setState;
                  return SingleChildScrollView(
                    child: DbSafetyForm(
                      safety: s,
                      onChanged: (n) => set(() => s = n),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await t.tap(find.text('PRODUCTION'));
        await t.pumpAndSettle();
        expect(s.env, DbEnvironment.production);
        expect((s.readOnly, s.level), (true, 3));
        await t.tap(
          find.descendant(
            of: find.byType(TuiSwitch),
            matching: find.byType(AnimatedContainer),
          ),
        );
        await t.pumpAndSettle();
        expect(s.readOnly, isFalse);
        expect(s.level, 3);
      },
    );

    testWidgets('trusted-for-good entries are listed and revocable', (t) async {
      var s = const DbSafety(
        env: DbEnvironment.staging,
        level: 3,
        alwaysTrusted: {TrustKind.data, TrustKind.ddl},
      );
      late StateSetter set;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (c, setState) {
                set = setState;
                return SingleChildScrollView(
                  child: DbSafetyForm(
                    safety: s,
                    onChanged: (n) => set(() => s = n),
                  ),
                );
              },
            ),
          ),
        ),
      );
      expect(find.text('Trusted: data changes'), findsOneWidget);
      expect(find.text('Trusted: structure changes'), findsOneWidget);
      await t.tap(find.widgetWithText(TuiButton, 'REVOKE').first);
      await t.pumpAndSettle();
      expect(s.alwaysTrusted, {TrustKind.ddl});
      expect(find.text('Trusted: data changes'), findsNothing);
    });

    testWidgets('Production shows no always-trust list', (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DbSafetyForm(
              safety: const DbSafety(
                env: DbEnvironment.production,
                alwaysTrusted: {TrustKind.data},
              ),
              onChanged: (_) {},
            ),
          ),
        ),
      );
      expect(find.textContaining('Trusted:'), findsNothing);
      expect(find.textContaining('session only'), findsOneWidget);
    });
  });

  group('the connection editor', () {
    testWidgets(
      'saves the environment, read-only and level with the connection',
      (t) async {
        await openEditor(t);
        await t.tap(find.text('PRODUCTION'));
        await t.pumpAndSettle();
        await t.tap(find.text('SAVE'));
        await t.pumpAndSettle();
        final saved = (await loadDatabases()).single;
        expect(saved.safety.env, DbEnvironment.production);
        expect(saved.safety.readOnly, isTrue);
        expect(saved.safety.level, 3);
      },
    );

    testWidgets(
      'an existing connection with no safety opens writable at level 1',
      (t) async {
        final old = DbConnection.fromJson({
          'id': 'x',
          'kind': 'postgres',
          'hostId': 'h',
          'port': 5432,
        });
        await openEditor(t, existing: old);
        expect(find.text('Trusted for good'), findsOneWidget);
        expect(t.widget<TuiSwitch>(find.byType(TuiSwitch).last).value, isFalse);
        await t.tap(find.text('SAVE'));
        await t.pumpAndSettle();
        final saved = (await loadDatabases()).single;
        expect(saved.safety, DbSafety.legacy);
      },
    );
  });

  group('DbEnvBar', () {
    DbSafetyGate gateFor(DbSafety s) => SafetyGate(
      connection: connectionWith(s),
      label: 'prod',
      prompter: ScriptedPrompter()..liftReadOnly = true,
      biometrics: FakeBiometrics(),
      biometricsEnabled: () async => true,
    );

    testWidgets(
      'shows the environment, read-only and level, in the env colour',
      (t) async {
        final gate = gateFor(DbSafety.defaultsFor(DbEnvironment.production));
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(body: DbEnvBar(gate: gate)),
          ),
        );
        expect(find.text('PRODUCTION'), findsOneWidget);
        expect(find.text('READ-ONLY'), findsOneWidget);
        expect(find.text('SAFE 3'), findsOneWidget);
        expect(find.text('TRUSTED'), findsNothing);
        final bar = t.widget<Container>(
          find.byKey(const ValueKey('db-env-bar')),
        );
        expect(bar.color, DbEnvironment.production.color);
      },
    );

    testWidgets('no tag: no label and no colour', (t) async {
      final gate = gateFor(DbSafety.legacy);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DbEnvBar(gate: gate)),
        ),
      );
      expect(find.text('WRITABLE'), findsOneWidget);
      expect(find.text('PRODUCTION'), findsNothing);
      expect(
        t.widget<Container>(find.byKey(const ValueKey('db-env-bar'))).color,
        isNot(DbEnvironment.production.color),
      );
    });

    testWidgets(
      'the read-only chip lifts it through the gate, then puts it back',
      (t) async {
        final gate = gateFor(DbSafety.defaultsFor(DbEnvironment.production));
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(body: DbEnvBar(gate: gate)),
          ),
        );
        await t.tap(find.byKey(const ValueKey('db-readonly-toggle')));
        await t.pumpAndSettle();
        expect(gate.readOnly, isFalse);
        expect(find.text('WRITABLE'), findsOneWidget);
        await t.tap(find.byKey(const ValueKey('db-readonly-toggle')));
        await t.pumpAndSettle();
        expect(gate.readOnly, isTrue);
      },
    );

    testWidgets('a refused device check leaves it read-only', (t) async {
      final bio = FakeBiometrics(result: BiometricResult.failed);
      final gate = SafetyGate(
        connection: connectionWith(
          DbSafety.defaultsFor(DbEnvironment.production),
        ),
        label: 'prod',
        prompter: ScriptedPrompter(),
        biometrics: bio,
        biometricsEnabled: () async => true,
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DbEnvBar(gate: gate)),
        ),
      );
      await t.tap(find.byKey(const ValueKey('db-readonly-toggle')));
      await t.pumpAndSettle();
      expect(gate.readOnly, isTrue);
      expect(find.text('READ-ONLY'), findsOneWidget);
    });

    testWidgets('the level chip opens a menu that changes the tab\'s level', (
      t,
    ) async {
      final gate = gateFor(DbSafety.defaultsFor(DbEnvironment.production));
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DbEnvBar(gate: gate)),
        ),
      );
      await t.tap(find.byKey(const ValueKey('db-level-chip')));
      await t.pumpAndSettle();
      await t.tap(find.text(levelLabel(2).toUpperCase()));
      await t.pumpAndSettle();
      expect(gate.level, 2);
      expect(find.text('SAFE 2'), findsOneWidget);
    });

    testWidgets('the TRUSTED chip opens a list where each trust is revoked', (
      t,
    ) async {
      final gate = gateFor(
        const DbSafety(
          env: DbEnvironment.staging,
          level: 3,
          alwaysTrusted: {TrustKind.data, TrustKind.ddl},
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DbEnvBar(gate: gate)),
        ),
      );
      await t.tap(find.byKey(const ValueKey('db-trusted-chip')));
      await t.pumpAndSettle();
      expect(find.text('data changes'), findsOneWidget);
      await t.tap(find.widgetWithText(TuiButton, 'REVOKE DATA CHANGES'));
      await t.pumpAndSettle();
      expect(gate.trusted, {TrustKind.ddl});
      expect(find.text('data changes'), findsNothing);
      await t.tap(find.widgetWithText(TuiButton, 'REVOKE STRUCTURE CHANGES'));
      await t.pumpAndSettle();
      expect(gate.trusted, isEmpty);
      expect(
        find.text('Nothing is trusted now.'),
        findsOneWidget,
      );
    });

    testWidgets('a trusted tab wears the badge, until the trust is revoked', (
      t,
    ) async {
      final gate = gateFor(
        const DbSafety(
          env: DbEnvironment.staging,
          level: 3,
          alwaysTrusted: {TrustKind.data},
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DbEnvBar(gate: gate)),
        ),
      );
      expect(find.text('TRUSTED'), findsOneWidget);
      gate.revoke(TrustKind.data);
      await t.pump();
      expect(find.text('TRUSTED'), findsNothing);
    });
  });
}
