import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/history/query_history.dart';
import 'package:sshbox/src/db/safety/audit_log.dart';
import 'package:sshbox/src/db/safety/risk.dart' hide SqlDialect;
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/db/sql_engine.dart';
import 'package:sshbox/src/db/sql_export.dart';

void main() {
  const cols = ['id', 'note'];
  final rows = <List<String?>>[
    ['1', 'a,b'],
    ['2', 'say "hi"\nthere'],
    ['3', null],
    ['4', '=SUM(A1)'],
    ['5', '-5'],
  ];

  test('CSV quotes what must be, leaves NULL empty, defuses formulas', () {
    expect(
      exportCsv(cols, rows),
      'id,note\r\n1,"a,b"\r\n2,"say ""hi""\nthere"\r\n3,\r\n4,\'=SUM(A1)\r\n5,-5',
    );
  });

  test('JSON is an array of objects with real nulls', () {
    expect(
      exportJson(cols, rows.sublist(2, 3)),
      '[\n  {\n    "id": "3",\n    "note": null\n  }\n]',
    );
  });

  test('INSERTs are written for the dialect', () {
    expect(
      exportInserts(SqlDialect.postgres, '"public"."t"', cols, [
        ['1', "o'b"],
        ['2', null],
      ]),
      '''INSERT INTO "public"."t" ("id", "note") VALUES (E'1', E'o''b');
INSERT INTO "public"."t" ("id", "note") VALUES (E'2', NULL);''',
    );
    expect(
      exportInserts(SqlDialect.mysql, '`t`', cols, [
        ['1', 'x'],
      ]),
      startsWith('INSERT INTO `t` (`id`, `note`) VALUES ('),
    );
    expect(
      export(
        SqlExportFormat.csv,
        SqlDialect.postgres,
        't',
        const SqlResultSet(
          columns: cols,
          rows: [
            ['1', 'x'],
          ],
        ),
      ),
      'id,note\r\n1,x',
    );
  });

  group('history', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    HistoryEntry e(String id, String cmd, {bool ok = true, int ms = 5}) =>
        HistoryEntry(
          at: DateTime.utc(2026, 1, 1),
          connectionId: id,
          connectionName: id,
          command: cmd,
          ms: ms,
          ok: ok,
          error: ok ? '' : 'ERROR: boom\ndetail',
        );

    test(
      'keeps time, command, outcome; newest first; no result data',
      () async {
        final h = PrefsQueryHistory();
        await h.add(e('a', 'SELECT 1'));
        await h.add(e('a', 'SELEC 2', ok: false, ms: 9));
        await h.add(e('b', 'SELECT 3'));
        final all = await h.entries(connectionId: 'a');
        expect([for (final x in all) x.command], ['SELEC 2', 'SELECT 1']);
        expect(all.first.ok, isFalse);
        expect(all.first.error, 'ERROR: boom');
        expect(all.first.ms, 9);
        expect((await h.entries()).first.connectionId, 'b');
      },
    );

    test('is the audit log too: an audit entry reads back as a run', () async {
      final h = PrefsQueryHistory();
      final DbAuditLog audit = h;
      await audit.add(
        AuditEntry(
          at: DateTime.utc(2026),
          connectionId: 'a',
          connectionName: 'A',
          env: DbEnvironment.none,
          risk: CommandRisk.data,
          command: 'DELETE FROM t',
        ),
      );
      final got = (await h.entries()).single;
      expect(got.ok, isTrue);
      expect(got.risk, CommandRisk.data);
    });

    test('capped, cut and clearable', () async {
      final h = PrefsQueryHistory(cap: 2);
      for (final c in ['1', '2', '3']) {
        await h.add(e('a', c));
      }
      expect([for (final x in await h.entries()) x.command], ['3', '2']);
      await h.add(e('b', 'x' * 9000));
      expect((await h.entries(connectionId: 'b')).single.command.length, 8001);
      await h.clear(connectionId: 'a');
      expect(await h.entries(connectionId: 'a'), isEmpty);
      expect(await h.entries(), hasLength(1));
      await h.clear();
      expect(await h.entries(), isEmpty);
    });

    test('in memory behaves alike', () async {
      final h = InMemoryQueryHistory();
      await h.add(e('a', '1'));
      await h.add(e('b', '2'));
      expect((await h.entries(connectionId: 'a')).single.command, '1');
      await h.clear(connectionId: 'a');
      expect(await h.entries(), hasLength(1));
    });
  });
}
