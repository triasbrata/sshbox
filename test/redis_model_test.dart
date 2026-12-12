import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/redis_ops.dart';
import 'package:sshbox/src/ui/redis/redis_model.dart';

void main() {
  test('the tree folds at the first of several delimiters', () {
    final root = buildKeyTree(
      ['user:1', 'user:2', 'user:2:x', 'job/a', 'plain', 'a:', 'user'],
      [':', '/'],
    );
    expect(root.count, 7);
    expect(root.folders.keys.toSet(), {'user', 'job'});
    final user = root.folders['user']!;
    expect((user.count, user.path), (3, 'user:'));
    expect(user.folders['2']!.keys.single.path, 'user:2:x');
    // A trailing delimiter leaves the key whole; a bare word stays a key.
    expect(root.keys.map((k) => k.name).toSet(), {'plain', 'a:', 'user'});
    expect(root.folders['job']!.keys.single.path, 'job/a');
    // One delimiter only: the other is just a letter.
    final one = buildKeyTree(['job/a', 'x:y'], [':']);
    expect(one.folders.keys, ['x']);
    expect(childrenOf(one).first.name, 'x');
  });

  test('the share reads as count and percent', () {
    expect(folderShare(3, 7), '3 · 43%');
    expect(folderShare(1, 40), '1 · 2.5%');
    expect(folderShare(5, 0), '5');
  });

  test('formats show and go back', () {
    const json = '{"a":[1,2]}';
    expect(showValue(json, ValueFormat.json), contains('\n  "a"'));
    expect(
      hideValue(showValue(json, ValueFormat.json), ValueFormat.json),
      json,
    );
    expect(hideValue('{bad', ValueFormat.json), isNull);
    expect(isJson(json), isTrue);
    expect(isJson('hello'), isFalse);
    final hex = showValue(
      'héllo wörld, long enough for two rows',
      ValueFormat.hex,
    );
    expect(hex.split('\n'), hasLength(3));
    expect(
      hideValue(hex, ValueFormat.hex),
      'héllo wörld, long enough for two rows',
    );
    expect(showValue('hi', ValueFormat.base64), 'aGk=');
    expect(hideValue('aGk=', ValueFormat.base64), 'hi');
    expect(hideValue('!!', ValueFormat.base64), isNull);
  });

  test('ttl and sizes read plainly', () {
    expect(showTtl(null), 'No limit');
    expect(showTtl(90000), '1 min 30 s');
    expect(showTtl(90061000), '1 d 1 h');
    expect(showBytes(1500), '1.5 KB');
    expect(parseTtlSeconds('90'), 90);
    expect(parseTtlSeconds('5m'), 300);
    expect(parseTtlSeconds('2h'), 7200);
    expect(parseTtlSeconds('x'), isNull);
  });

  test('commands quote and print like redis-cli', () {
    expect(
      redisLine(['SET', 'a b', 'it\'s "x"']),
      r'''SET "a b" "it's \"x\""''',
    );
    expect(formatRedisReply(null), '(nil)');
    expect(formatRedisReply(3), '(integer) 3');
    expect(formatRedisReply('OK'), 'OK');
    expect(formatRedisReply('hi'), '"hi"');
    expect(
      formatRedisReply(['a', 2, []]),
      '1) "a"\n2) (integer) 2\n3) (empty array)',
    );
  });
}
