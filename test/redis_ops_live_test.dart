import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/redis_ops.dart';
import 'package:sshbox/src/session/terminal_session.dart';

/// Against a throwaway Redis (JEANSH_REDIS_PORT, 56379 by default); skipped
/// where none answers.
Future<Tunnel?> _dial(int port) async {
  try {
    final s = await Socket.connect(
      '127.0.0.1',
      port,
      timeout: const Duration(seconds: 2),
    );
    return (output: s, input: s);
  } on SocketException {
    return null;
  }
}

void main() {
  final port =
      int.tryParse(Platform.environment['JEANSH_REDIS_PORT'] ?? '') ?? 56379;

  test('the key browser reads and writes through RedisOps', () async {
    final tunnel = await _dial(port);
    if (tunnel == null) return markTestSkipped('no Redis on $port');
    final session = await DbSession.over(
      tunnel,
      DbConnection(id: 'r', kind: DbKind.redis, hostId: 'h', port: port),
      '',
    );
    addTearDown(session.close);
    final ops = session.redis!;
    await ops
        .exec([
          ['FLUSHDB'],
        ])
        .catchError((_) => <Object?>[]);
    await ops.client.command(['FLUSHDB']);
    await ops.exec([
      for (var i = 0; i < 25; i++) ['SET', 'sess:$i', 'v$i'],
      ['HSET', 'user:1', 'name', 'ann', 'age', '3'],
      ['RPUSH', 'q', 'a', 'b', 'c'],
      ['SADD', 'tags', 'x', 'y'],
      ['ZADD', 'board', '1.5', 'p1', '2', 'p2'],
      ['SET', 'ttl:k', 'hello', 'EX', '100'],
    ]);

    // SCAN, never KEYS: a pattern and a type narrow it, a page at a time.
    final all = await ops.keysMatching('sess:*');
    expect(all, hasLength(25));
    expect(await ops.keysMatching('*', type: 'hash'), ['user:1']);
    final page = await ops.scan(match: 'sess:*', count: 5);
    expect(page.items.length, lessThanOrEqualTo(25));
    expect(await ops.types(['user:1', 'q', 'tags', 'board', 'gone']), [
      'hash',
      'list',
      'set',
      'zset',
      'none',
    ]);
    expect(await ops.dbSize(), 25 + 5);

    // The header.
    final info = await ops.info('ttl:k');
    expect(info.type, 'string');
    expect(info.length, 5);
    expect(info.ttlMs, inInclusiveRange(1, 100000));
    expect(info.bytes, isNotNull);
    expect((await ops.info('q')).ttlMs, isNull);
    expect((await ops.info('nope')).type, 'none');

    // Each type's pages.
    expect(await ops.getString('ttl:k'), 'hello');
    final hash = await ops.hashPage('user:1');
    expect(
      {for (final (f, v) in hash.items) f: v},
      {'name': 'ann', 'age': '3'},
    );
    expect(await ops.listRange('q', 1, 5), ['b', 'c']);
    expect((await ops.setPage('tags')).items.toSet(), {'x', 'y'});
    expect(await ops.zsetRange('board', 0, 10), [('p1', '1.5'), ('p2', '2')]);

    // CLI and completion.
    expect(await ops.cli('GET "ttl:k"'), '"hello"');
    expect(await ops.cli('LRANGE q 0 -1'), '1) "a"\n2) "b"\n3) "c"');
    expect(await ops.cli('NOPE'), startsWith('(error) ERR unknown command'));
    expect(await ops.commandNames(), containsAll(['get', 'hgetall']));

    // Bulk delete: counted first, then batches that can be stopped.
    var calls = 0;
    final done = await ops.unlink(
      all,
      batch: 10,
      cancelled: () => ++calls > 2,
    ); // two batches only
    expect(done, 20);
    expect(await ops.keysMatching('sess:*'), hasLength(5));
    expect(await ops.unlink(await ops.keysMatching('sess:*')), 5);
    expect(await ops.keysMatching('sess:*'), isEmpty);
  });
}
