import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart';
import 'package:sshbox/src/security/app_lock.dart';

import 'fakes.dart';

const read = PlannedCommand.sql('SELECT 1');
const write = PlannedCommand.sql("UPDATE t SET a = 1 WHERE id = 1");
const ddl = PlannedCommand.sql('CREATE TABLE x (a int)');
const drop = PlannedCommand.sql('DROP TABLE public.users');

({
  SafetyGate gate,
  ScriptedPrompter prompter,
  FakeBiometrics bio,
  InMemoryDbAuditLog audit,
  List<DbSafety> saved,
})
make(DbSafety safety, {bool biometricsOn = true}) {
  final prompter = ScriptedPrompter();
  final bio = FakeBiometrics();
  final audit = InMemoryDbAuditLog();
  final saved = <DbSafety>[];
  final gate = SafetyGate(
    connection: connectionWith(safety),
    label: 'shop db',
    prompter: prompter,
    biometrics: bio,
    audit: audit,
    biometricsEnabled: () async => biometricsOn,
    onSafetyChanged: saved.add,
    now: () => DateTime.utc(2026, 12, 11, 9),
  );
  return (gate: gate, prompter: prompter, bio: bio, audit: audit, saved: saved);
}

DbSafety lvl(
  int l, {
  DbEnvironment env = DbEnvironment.development,
  bool ro = false,
  Set<TrustKind> always = const {},
}) => DbSafety(env: env, level: l, readOnly: ro, alwaysTrusted: always);

void main() {
  group('levels', () {
    test('1 asks nothing for anything but destructive', () async {
      final t = make(lvl(1));
      for (final c in [read, write, ddl]) {
        expect((await t.gate.check([c])).allowed, isTrue);
      }
      expect(t.prompter.requests, isEmpty);
      expect(t.bio.asked, isEmpty);
    });

    test('2 confirms every command, reads too', () async {
      final t = make(lvl(2));
      await t.gate.check([read]);
      await t.gate.check([write]);
      expect(t.prompter.requests, hasLength(2));
      expect(t.prompter.requests.first.risk, CommandRisk.read);
      expect(t.bio.asked, isEmpty);
    });

    test('3 confirms only what changes data', () async {
      final t = make(lvl(3));
      await t.gate.check([read]);
      expect(t.prompter.requests, isEmpty);
      await t.gate.check([write]);
      expect(t.prompter.requests, hasLength(1));
      expect(t.bio.asked, isEmpty);
    });

    test('4 asks the device before every command', () async {
      final t = make(lvl(4));
      expect((await t.gate.check([read])).allowed, isTrue);
      expect(t.prompter.requests, hasLength(1));
      expect(t.bio.asked, hasLength(1));
    });

    test('5 asks the device only before data-changing commands', () async {
      final t = make(lvl(5));
      await t.gate.check([read]);
      expect(t.prompter.requests, isEmpty);
      expect(t.bio.asked, isEmpty);
      await t.gate.check([write]);
      expect(t.bio.asked, hasLength(1));
    });

    test('a refused biometric stops the command', () async {
      final t = make(lvl(5));
      t.bio.result = BiometricResult.failed;
      final r = await t.gate.check([write]);
      expect(r.outcome, GateOutcome.authFailed);
      expect(await t.audit.entries(), isEmpty);
    });

    test('cancelling the dialog stops it', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = (_) => GateAnswer.cancel;
      expect((await t.gate.check([write])).outcome, GateOutcome.cancelled);
      expect(await t.audit.entries(), isEmpty);
    });

    test(
      'one dialog for a batch, carrying every command and the worst risk',
      () async {
        final t = make(lvl(3));
        await t.gate.check(const [read, write, ddl], affectedRows: 12);
        expect(t.prompter.requests, hasLength(1));
        final r = t.prompter.requests.single;
        expect(r.commands.map((c) => c.command.text), [
          read.text,
          write.text,
          ddl.text,
        ]);
        expect(r.risk, CommandRisk.ddl);
        expect(r.affectedRows, 12);
      },
    );

    test(
      'the rows count is the sum of what the commands carry, or unknown',
      () async {
        final t = make(lvl(3));
        await t.gate.check(const [
          PlannedCommand.sql('DELETE FROM t WHERE a = 1', affectedRows: 2),
          PlannedCommand.sql('DELETE FROM t WHERE a = 2', affectedRows: 3),
        ]);
        expect(t.prompter.requests.last.affectedRows, 5);
        await t.gate.check(const [write]);
        expect(t.prompter.requests.last.affectedRows, isNull);
      },
    );
  });

  group('read-only', () {
    test('refuses a write at any level, before any dialog', () async {
      for (final level in [1, 2, 3, 4, 5]) {
        final t = make(lvl(level, ro: true));
        final r = await t.gate.check([write]);
        expect(r.outcome, GateOutcome.blockedReadOnly, reason: 'level $level');
        expect(t.prompter.requests, isEmpty);
        expect(await t.audit.entries(), isEmpty);
      }
    });

    test('lets reads through', () async {
      final t = make(lvl(1, ro: true));
      expect((await t.gate.check([read])).allowed, isTrue);
      expect(t.prompter.blocks, isEmpty);
    });

    test('unclassifiable commands are writes, so refused', () async {
      final t = make(lvl(1, ro: true));
      expect(
        (await t.gate.check(const [PlannedCommand.sql('FROBNICATE')])).allowed,
        isFalse,
      );
    });

    test('trust never lifts it', () async {
      final t = make(lvl(3, ro: true, always: {TrustKind.data}));
      expect(
        (await t.gate.check([write])).outcome,
        GateOutcome.blockedReadOnly,
      );
    });

    test(
      'offering to allow writes, and the user declining, keeps it',
      () async {
        final t = make(lvl(1, ro: true));
        await t.gate.check([write]);
        expect(t.prompter.blocks, hasLength(1));
        expect(t.gate.readOnly, isTrue);
      },
    );

    test(
      'allowing writes needs the device, then lasts until the tab closes',
      () async {
        final t = make(lvl(1, ro: true));
        t.prompter.liftReadOnly = true;
        expect((await t.gate.check([write])).allowed, isTrue);
        expect(t.bio.asked, hasLength(1));
        expect(t.gate.readOnly, isFalse);
        // the next write is not blocked and asks nothing more
        expect((await t.gate.check([write])).allowed, isTrue);
        expect(t.bio.asked, hasLength(1));
        t.gate.enableReadOnly();
        expect(t.gate.readOnly, isTrue);
      },
    );

    test('a refused biometric leaves it read-only', () async {
      final t = make(lvl(1, ro: true));
      t.prompter.liftReadOnly = true;
      t.bio.result = BiometricResult.failed;
      expect((await t.gate.check([write])).outcome, GateOutcome.authFailed);
      expect(t.gate.readOnly, isTrue);
    });

    test(
      'with the biometric switched off, a typed confirmation lifts it',
      () async {
        final t = make(lvl(1, ro: true), biometricsOn: false);
        t.prompter.liftReadOnly = true;
        expect((await t.gate.check([write])).allowed, isTrue);
        expect(t.bio.asked, isEmpty);
        expect(t.prompter.typedAsked, ['shop db']);
      },
    );

    test('with no biometric on the device, the same', () async {
      final t = make(lvl(1, ro: true));
      t.bio.isAvailable = false;
      t.prompter.typedOk = false;
      expect(await t.gate.disableReadOnly(), isFalse);
      expect(t.prompter.typedAsked, ['shop db']);
      expect(t.gate.readOnly, isTrue);
    });

    test('a biometric that reports unavailable falls back to typing', () async {
      final t = make(lvl(1, ro: true));
      t.bio.result = BiometricResult.unavailable;
      expect(await t.gate.disableReadOnly(), isTrue);
      expect(t.prompter.typedAsked, ['shop db']);
    });
  });

  group('destructive', () {
    test(
      'level 1 and 2: a plain confirmation naming the object, no typing',
      () async {
        for (final level in [1, 2]) {
          final t = make(lvl(level));
          final r = await t.gate.check([drop]);
          expect(r.allowed, isTrue);
          final q = t.prompter.requests.single;
          expect(q.destructive, isTrue);
          expect(q.typedTargets, isEmpty);
          expect(q.destructiveTargets.single.name, 'public.users');
          expect(q.auth, isFalse);
        }
      },
    );

    test('level 3 asks for the name typed', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['users']);
      expect((await t.gate.check([drop])).allowed, isTrue);
      expect(
        t.prompter.requests.single.typedTargets.single.name,
        'public.users',
      );
    });

    test('Production asks for the name typed even at level 1', () async {
      final t = make(lvl(1, env: DbEnvironment.production));
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['users']);
      await t.gate.check([drop]);
      expect(t.prompter.requests.single.typedTargets, hasLength(1));
    });

    test('a wrong name stops it', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['orders']);
      final r = await t.gate.check([drop]);
      expect(r.outcome, GateOutcome.nameMismatch);
      expect(await t.audit.entries(), isEmpty);
    });

    test('no name typed at all stops it', () async {
      final t = make(lvl(3));
      expect((await t.gate.check([drop])).outcome, GateOutcome.nameMismatch);
    });

    test('every object of a batch must be typed', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['a']);
      final r = await t.gate.check(const [
        PlannedCommand.sql('DROP TABLE a, b'),
      ]);
      expect(r.outcome, GateOutcome.nameMismatch);
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['a', 'b']);
      expect(
        (await t.gate.check(const [PlannedCommand.sql('DROP TABLE a, b')]))
            .allowed,
        isTrue,
      );
    });

    test('trust never skips the confirmation or the typed name', () async {
      final t = make(lvl(3, always: {TrustKind.data, TrustKind.ddl}));
      // data trusted: the write passes unasked ...
      await t.gate.check([write]);
      expect(t.prompter.requests, isEmpty);
      // ... but the delete-everything still asks, and wants the name
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['x']);
      final r = await t.gate.check(const [PlannedCommand.sql('DELETE FROM t')]);
      expect(r.outcome, GateOutcome.nameMismatch);
      expect(t.prompter.requests, hasLength(1));
      expect(t.prompter.requests.single.trustKinds, isEmpty);
    });

    test(
      'a trusted write in the same batch does not carry a drop through',
      () async {
        final t = make(lvl(3, always: {TrustKind.data}));
        t.prompter.onConfirm = (r) =>
            const GateAnswer(confirmed: true, typed: ['wrong']);
        final r = await t.gate.check(const [write, drop]);
        expect(r.outcome, GateOutcome.nameMismatch);
        expect(t.prompter.requests.single.typedTargets, hasLength(1));
        expect(await t.audit.entries(), isEmpty);
      },
    );

    test('a session trust does not skip it either', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = (r) => GateAnswer(
        confirmed: true,
        trust: r.trustKinds.isEmpty ? null : TrustScope.session,
      );
      await t.gate.check([write]);
      expect(t.gate.trusted, {TrustKind.data});
      t.prompter.requests.clear();
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['users']);
      await t.gate.check([drop]);
      expect(t.prompter.requests, hasLength(1));
    });

    test('levels 4 and 5 ask the device again even when trusted', () async {
      for (final level in [4, 5]) {
        final t = make(lvl(level, always: {TrustKind.data}));
        t.prompter.onConfirm = (r) =>
            const GateAnswer(confirmed: true, typed: ['users']);
        await t.gate.check([write]);
        expect(t.bio.asked, isEmpty, reason: 'trusted write, level $level');
        await t.gate.check([drop]);
        expect(t.bio.asked, hasLength(1), reason: 'destructive, level $level');
      }
    });

    test('level 3 asks no biometric for a destructive command', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = (r) =>
          const GateAnswer(confirmed: true, typed: ['users']);
      await t.gate.check([drop]);
      expect(t.bio.asked, isEmpty);
    });

    test(
      'with no biometric, the typed name stands for the confirmation',
      () async {
        final t = make(lvl(5));
        t.bio.isAvailable = false;
        t.prompter.onConfirm = (r) =>
            const GateAnswer(confirmed: true, typed: ['users']);
        expect((await t.gate.check([drop])).allowed, isTrue);
        expect(t.prompter.typedAsked, isEmpty);
      },
    );

    test(
      'with no biometric, a write at level 5 asks a typed confirmation',
      () async {
        final t = make(lvl(5));
        t.bio.isAvailable = false;
        t.prompter.typedOk = false;
        expect((await t.gate.check([write])).outcome, GateOutcome.authFailed);
        expect(t.prompter.typedAsked, ['shop db']);
      },
    );
  });

  group('trust', () {
    GateAnswer Function(GateRequest) trusting(TrustScope scope) =>
        (r) => GateAnswer(confirmed: true, trust: scope);

    test(
      'for the session: the next command of that kind passes unasked',
      () async {
        final t = make(lvl(3));
        t.prompter.onConfirm = trusting(TrustScope.session);
        await t.gate.check([write]);
        expect(t.prompter.requests, hasLength(1));
        await t.gate.check([write]);
        expect(t.prompter.requests, hasLength(1));
        expect(t.gate.trusted, {TrustKind.data});
        expect(t.saved, isEmpty);
      },
    );

    test(
      'is per kind: trusted data does not trust structure changes',
      () async {
        final t = make(lvl(3));
        t.prompter.onConfirm = trusting(TrustScope.session);
        await t.gate.check([write]);
        await t.gate.check([ddl]);
        expect(t.prompter.requests, hasLength(2));
        expect(t.prompter.requests.last.trustKinds, {TrustKind.ddl});
      },
    );

    test('a batch of both kinds passes only when both are trusted', () async {
      final t = make(lvl(3, always: {TrustKind.data}));
      await t.gate.check(const [write, ddl]);
      expect(t.prompter.requests, hasLength(1));
    });

    test('always: saved with the connection, and kept after the tab', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = trusting(TrustScope.always);
      await t.gate.check([write]);
      expect(t.saved.single.alwaysTrusted, {TrustKind.data});
      // a new tab opens with the saved trust
      final next = make(t.saved.single);
      await next.gate.check([write]);
      expect(next.prompter.requests, isEmpty);
      expect(next.gate.trusted, {TrustKind.data});
    });

    test('Production offers the session only and refuses "always"', () async {
      final t = make(lvl(3, env: DbEnvironment.production));
      t.prompter.onConfirm = trusting(TrustScope.always);
      await t.gate.check([write]);
      expect(t.prompter.requests.single.trustScopes, {TrustScope.session});
      expect(t.saved, isEmpty);
      expect(t.gate.trusted, isEmpty);
    });

    test(
      'an always-trust saved on a Production connection is ignored',
      () async {
        final t = make(
          lvl(3, env: DbEnvironment.production, always: {TrustKind.data}),
        );
        await t.gate.check([write]);
        expect(t.prompter.requests, hasLength(1));
        expect(t.gate.trusted, isEmpty);
      },
    );

    test('is not offered at level 1, nor for reads', () async {
      final t = make(lvl(2));
      await t.gate.check([read]);
      expect(t.prompter.requests.single.trustKinds, isEmpty);
    });

    test('revoke takes back the session and the saved trust', () async {
      final t = make(lvl(3, always: {TrustKind.data}));
      t.prompter.onConfirm = trusting(TrustScope.session);
      await t.gate.check([ddl]);
      expect(t.gate.trusted, {TrustKind.data, TrustKind.ddl});
      t.gate.revoke(TrustKind.data);
      t.gate.revoke(TrustKind.ddl);
      expect(t.gate.trusted, isEmpty);
      expect(t.saved.single.alwaysTrusted, isEmpty);
      t.prompter.requests.clear();
      await t.gate.check([write]);
      expect(t.prompter.requests, hasLength(1));
    });

    test('closing the tab drops the session trust', () async {
      final t = make(lvl(3));
      t.prompter.onConfirm = trusting(TrustScope.session);
      await t.gate.check([write]);
      t.gate.dispose();
      expect(t.gate.trusted, isEmpty);
    });

    test(
      'a trusted write still leaves its audit entry, marked trusted',
      () async {
        final t = make(lvl(3, always: {TrustKind.data}));
        await t.gate.check([write]);
        final e = (await t.audit.entries()).single;
        expect(e.trusted, isTrue);
      },
    );
  });

  group('audit', () {
    test(
      'every write leaves an entry with the exact command, none for reads',
      () async {
        final t = make(lvl(1));
        await t.gate.check(const [read, write, drop]);
        final entries = await t.audit.entries();
        expect(entries.map((e) => e.command), [drop.text, write.text]);
        expect(entries.map((e) => e.risk), [
          CommandRisk.destructive,
          CommandRisk.data,
        ]);
        expect(entries.first.at, DateTime.utc(2026, 12, 11, 9));
        expect(entries.first.connectionId, 'c1');
        expect(entries.first.connectionName, 'shop db');
        expect(entries.first.env, DbEnvironment.development);
      },
    );

    test('a refused command leaves nothing', () async {
      final t = make(lvl(3, ro: true));
      await t.gate.check([write]);
      expect(await t.audit.entries(), isEmpty);
    });

    test('the entry holds no result data: only the fields it declares', () {
      final e = AuditEntry(
        at: DateTime.utc(2026),
        connectionId: 'c',
        connectionName: 'n',
        env: DbEnvironment.none,
        risk: CommandRisk.data,
        command: 'x',
      );
      expect(e.toJson().keys.toSet(), {
        'at',
        'connectionId',
        'connectionName',
        'env',
        'risk',
        'command',
        'trusted',
      });
    });

    test(
      'the prefs log keeps the newest entries and cuts a huge command',
      () async {
        SharedPreferences.setMockInitialValues({});
        final log = PrefsDbAuditLog(cap: 3);
        for (var i = 0; i < 5; i++) {
          await log.add(
            AuditEntry(
              at: DateTime.utc(2026, 1, 1, i),
              connectionId: i.isEven ? 'a' : 'b',
              connectionName: 'n',
              env: DbEnvironment.staging,
              risk: CommandRisk.ddl,
              command: i == 4 ? 'x' * 20000 : 'c$i',
            ),
          );
        }
        final all = await log.entries();
        expect(all.map((e) => e.at.hour), [4, 3, 2]);
        expect(all.first.command.length, PrefsDbAuditLog.maxCommand + 1);
        expect((await log.entries(connectionId: 'b')).map((e) => e.at.hour), [
          3,
        ]);
      },
    );
  });

  group('settings and the connection', () {
    test('Production defaults: read-only, level 3', () {
      final s = DbSafety.defaultsFor(DbEnvironment.production);
      expect((s.readOnly, s.level), (true, 3));
      final d = DbSafety.defaultsFor(DbEnvironment.development);
      expect((d.readOnly, d.level), (false, 1));
    });

    test('a connection saved before safe mode opens writable at level 1', () {
      final c = DbConnection.fromJson({
        'id': 'x',
        'kind': 'postgres',
        'hostId': 'h',
        'port': 5432,
      });
      expect(c.safety, DbSafety.legacy);
      expect(c.safety.readOnly, isFalse);
      expect(c.safety.level, 1);
      expect(c.safety.env, DbEnvironment.none);
    });

    test('the settings round-trip through the connection', () {
      final c = connectionWith(
        const DbSafety(
          env: DbEnvironment.staging,
          readOnly: true,
          level: 4,
          alwaysTrusted: {TrustKind.ddl},
        ),
      );
      final back = DbConnection.fromJson(c.toJson());
      expect(back.safety, c.safety);
    });

    test('damaged values fall back, Production keeps no always-trust', () {
      expect(
        DbSafety.fromJson({
          'level': 9,
          'env': 'moon',
          'trust': ['nope'],
        }),
        DbSafety.legacy,
      );
      expect(DbSafety.fromJson('x'), DbSafety.legacy);
      final p = DbSafety.fromJson({
        'env': 'production',
        'level': 3,
        'trust': ['data'],
      });
      expect(p.alwaysTrusted, isEmpty);
      expect(
        const DbSafety(
          env: DbEnvironment.production,
          alwaysTrusted: {TrustKind.data},
        ).toJson()['trust'],
        isEmpty,
      );
    });
  });

  group('level in the tab', () {
    test('raising it is free and takes effect at once', () async {
      final t = make(lvl(1));
      expect(await t.gate.setLevel(3), isTrue);
      expect(t.gate.level, 3);
      await t.gate.check([write]);
      expect(t.prompter.requests, hasLength(1));
      // the saved level is the connection's own
      expect(t.gate.safety.level, 1);
    });

    test('lowering from 4 or 5 asks the device', () async {
      final t = make(lvl(5));
      t.bio.result = BiometricResult.failed;
      expect(await t.gate.setLevel(1), isFalse);
      expect(t.gate.level, 5);
      t.bio.result = BiometricResult.success;
      expect(await t.gate.setLevel(3), isTrue);
      expect(t.gate.level, 3);
      expect(t.bio.asked, hasLength(2));
    });

    test('lowering from 3 asks nothing', () async {
      final t = make(lvl(3));
      expect(await t.gate.setLevel(1), isTrue);
      expect(t.bio.asked, isEmpty);
    });
  });

  group('the fake', () {
    test('records what it was asked and answers as told', () async {
      final f = FakeSafetyGate(connection: connectionWith(DbSafety.legacy));
      expect((await f.check([write])).allowed, isTrue);
      f.result = const GateResult(GateOutcome.blockedReadOnly);
      expect((await f.check([drop])).allowed, isFalse);
      f.results.add(GateResult.ok);
      expect((await f.check([read])).allowed, isTrue);
      expect(f.checked.map((c) => c.single.text), [
        write.text,
        drop.text,
        read.text,
      ]);
    });
  });
}
