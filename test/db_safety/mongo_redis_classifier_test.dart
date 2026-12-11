import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/safety/classifier.dart';

CommandRisk mg(String s) => classifyMongo(s).risk;
CommandRisk rd(String s, {int? bulk}) => classifyRedis(s, bulkCount: bulk).risk;

void main() {
  group('mongo', () {
    test('reads', () {
      for (final s in [
        '{"find": "users", "filter": {}}',
        '{"aggregate": "users", "pipeline": [{"\$match": {}}], "cursor": {}}',
        '{"count": "users"}',
        '{"distinct": "users", "key": "a"}',
        '{"listCollections": 1}',
        '{"listIndexes": "users"}',
        '{"ping": 1}',
        '{"explain": {"find": "users"}}',
        '{"dbStats": 1}',
      ]) {
        expect(mg(s), CommandRisk.read, reason: s);
      }
    });

    test('aggregate with \$out or \$merge writes, even in a sub-pipeline', () {
      expect(
        mg('{"aggregate": "a", "pipeline": [{"\$match": {}}, {"\$out": "b"}]}'),
        CommandRisk.data,
      );
      expect(
        mg('{"aggregate": "a", "pipeline": [{"\$merge": {"into": "b"}}]}'),
        CommandRisk.data,
      );
      expect(
        mg(
          '{"aggregate": "a", "pipeline": [{"\$facet": {"x": [{"\$out": "b"}]}}]}',
        ),
        CommandRisk.data,
      );
    });

    test('data changes', () {
      for (final s in [
        '{"insert": "users", "documents": [{"a": 1}]}',
        '{"update": "users", "updates": [{"q": {"a": 1}, "u": {"\$set": {"b": 2}}}]}',
        '{"delete": "users", "deletes": [{"q": {"a": 1}, "limit": 1}]}',
        '{"findAndModify": "users", "query": {}, "remove": true}',
      ]) {
        expect(mg(s), CommandRisk.data, reason: s);
      }
    });

    test('structure changes', () {
      expect(mg('{"createIndexes": "users", "indexes": []}'), CommandRisk.ddl);
      expect(mg('{"create": "logs"}'), CommandRisk.ddl);
      expect(mg('{"renameCollection": "a.b", "to": "a.c"}'), CommandRisk.ddl);
    });

    test('destructive', () {
      final d = classifyMongo('{"drop": "users", "\$db": "shop"}');
      expect(d.risk, CommandRisk.destructive);
      expect(d.targets.single.name, 'shop.users');
      expect(d.targets.single.matches('users'), isTrue);
      expect(d.targets.single.matches('shop.users'), isTrue);
      expect(d.targets.single.matches('shop'), isFalse);
      final db = classifyMongo('{"dropDatabase": 1, "\$db": "shop"}');
      expect(db.targets.single.name, 'shop');
      expect(
        mg('{"dropIndexes": "users", "index": "*"}'),
        CommandRisk.destructive,
      );
      expect(
        mg('{"delete": "users", "deletes": [{"q": {}, "limit": 0}]}'),
        CommandRisk.destructive,
      );
      expect(
        mg(
          '{"update": "users", "updates": [{"q": {}, "u": {"\$set": {"a": 1}}, "multi": true}]}',
        ),
        CommandRisk.destructive,
      );
      // one document updated with an empty filter is a data change
      expect(
        mg(
          '{"update": "users", "updates": [{"q": {}, "u": {"\$set": {"a": 1}}}]}',
        ),
        CommandRisk.data,
      );
    });

    test('what cannot be read is data-changing', () {
      for (final s in ['not json', '[]', '{}', '{"somethingNew": 1}']) {
        final c = classifyMongo(s);
        expect(c.risk, CommandRisk.data, reason: s);
        expect(c.unclassified, isTrue, reason: s);
      }
    });

    test('command names are compared without case', () {
      expect(mg('{"DROP": "users"}'), CommandRisk.destructive);
      expect(mg('{"Find": "users"}'), CommandRisk.read);
    });
  });

  group('redis', () {
    test('reads', () {
      for (final s in [
        'GET a',
        'hgetall user:1',
        'SCAN 0 MATCH a* COUNT 100',
        'TTL a',
        'CONFIG GET maxmemory',
        'MEMORY USAGE a',
        'OBJECT ENCODING a',
        'SORT mylist',
        'INFO',
        'SELECT 2',
        'CLIENT LIST',
      ]) {
        expect(rd(s), CommandRisk.read, reason: s);
      }
    });

    test('writes', () {
      for (final s in [
        'SET a 1',
        'DEL a',
        'HSET h f v',
        'LPUSH l x',
        'EXPIRE a 10',
        'SORT l STORE out',
        'RENAME a b',
        'PUBLISH ch hi',
        'EVAL "return 1" 0',
        'FOOBAR x',
      ]) {
        expect(rd(s), CommandRisk.data, reason: s);
      }
    });

    test('settings are structure changes', () {
      expect(rd('CONFIG SET maxmemory 1gb'), CommandRisk.ddl);
      expect(rd('ACL SETUSER bob on'), CommandRisk.ddl);
      expect(rd('CLIENT KILL ID 3'), CommandRisk.ddl);
    });

    test('destructive', () {
      final f = classifyRedis('FLUSHALL');
      expect(f.risk, CommandRisk.destructive);
      expect(f.targets.single.name, 'FLUSHALL');
      expect(rd('flushdb async'), CommandRisk.destructive);
      expect(rd('SHUTDOWN NOSAVE'), CommandRisk.destructive);
    });

    test('a bulk delete past the threshold is destructive', () {
      final keys = List.generate(
        redisBulkDeleteThreshold + 1,
        (i) => 'k$i',
      ).join(' ');
      expect(rd('DEL $keys'), CommandRisk.destructive);
      expect(rd('UNLINK $keys'), CommandRisk.destructive);
      expect(rd('DEL a b c'), CommandRisk.data);
      // the UI built it from a pattern and the text names fewer
      expect(rd('DEL a', bulk: 500), CommandRisk.destructive);
      expect(
        classifyRedis('DEL a', bulkCount: 500).targets.single.name,
        '500 keys',
      );
    });

    test('quotes group an argument, a line is a command, the worst wins', () {
      expect(rd('GET "a b"'), CommandRisk.read);
      expect(rd('GET a\nFLUSHDB'), CommandRisk.destructive);
      expect(rd('GET "unterminated'), CommandRisk.data);
      expect(classifyRedis('').risk, CommandRisk.read);
    });

    test('flags from COMMAND INFO beat the static table', () {
      expect(
        classifyRedis('NEWCMD x', writeFlags: {'NEWCMD'}).risk,
        CommandRisk.data,
      );
      expect(
        classifyRedis('NEWCMD x', writeFlags: const {}).risk,
        CommandRisk.read,
      );
      // admin and destructive commands are not downgraded by the flags
      expect(
        classifyRedis('FLUSHALL', writeFlags: const {}).risk,
        CommandRisk.destructive,
      );
    });
  });

  test('classifyCommand dispatches by language', () {
    expect(
      classifyCommand(const PlannedCommand.sql('DROP TABLE t')).risk,
      CommandRisk.destructive,
    );
    expect(
      classifyCommand(const PlannedCommand.mongo('{"find": "a"}')).risk,
      CommandRisk.read,
    );
    expect(
      classifyCommand(const PlannedCommand.redis('SET a 1')).risk,
      CommandRisk.data,
    );
  });
}
