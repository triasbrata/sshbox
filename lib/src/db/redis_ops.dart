import 'dart:async';
import 'dart:convert';

import 'redis.dart';
import 'wire.dart';

/// One page of a SCAN-family read.
typedef RedisPage<T> = ({String cursor, List<T> items});

/// What the key header shows.
typedef RedisKeyInfo = ({
  String type,

  /// Milliseconds left, null when the key never expires.
  int? ttlMs,

  /// MEMORY USAGE in bytes, null where the server does not say.
  int? bytes,

  /// Characters, fields, elements or members, by type; null for a type with
  /// no length (a stream is counted, a module type is not).
  int? length,
});

/// The commands Redis browsing is made of, over one [RedisClient]. No UI and
/// no safety: whoever calls a method that writes has asked the gate first.
class RedisOps {
  RedisOps(this.client);

  final RedisClient client;

  /// The pattern text the scan reads, as the user typed it: a bare word is
  /// matched anywhere in a key.
  static String pattern(String filter) => redisPattern(filter);

  /// One SCAN step: up to about [count] keys examined, those matching
  /// [match] (and of [type], on Redis 6 and later) returned.
  Future<RedisPage<String>> scan({
    String cursor = '0',
    String match = '*',
    String? type,
    int count = 500,
  }) async {
    final keysAll = await client.command(['KEYS', match]);
    if (keysAll is List) return (cursor: '0', items: keysAll.cast<String>());
    final reply = await client.command([
      'SCAN',
      cursor,
      'MATCH',
      match,
      'COUNT',
      '$count',
      if (type != null && type.isNotEmpty) ...['TYPE', type],
    ]);
    if (reply case [final String next, final List batch]) {
      return (cursor: next, items: batch.cast<String>());
    }
    throw const DbException('Redis answered SCAN with something unexpected.');
  }

  /// The type of each of [keys], in one round trip. A key gone since is
  /// `none`.
  Future<List<String>> types(List<String> keys) async {
    if (keys.isEmpty) return const [];
    final replies = await client.pipeline([
      for (final key in keys) ['TYPE', key],
    ]);
    return [for (final r in replies) r is String ? r : ''];
  }

  Future<int> dbSize() async => (await client.command(['DBSIZE'])) as int;

  /// Everything the key header shows. Memory and length are best effort: a
  /// server or a type that cannot say leaves them null.
  Future<RedisKeyInfo> info(String key) async {
    final replies = await client.pipeline([
      ['TYPE', key],
      ['PTTL', key],
      ['MEMORY', 'USAGE', key],
    ]);
    final type = replies[0] is String ? replies[0] as String : 'none';
    final ttl = replies[1] is int ? replies[1] as int : -1;
    final bytes = replies[2] is int ? replies[2] as int : null;
    final lengthCommand = switch (type) {
      'string' => 'STRLEN',
      'hash' => 'HLEN',
      'list' => 'LLEN',
      'set' => 'SCARD',
      'zset' => 'ZCARD',
      'stream' => 'XLEN',
      _ => null,
    };
    int? length;
    if (lengthCommand != null) {
      final reply = await client.command([lengthCommand, key]);
      length = reply is int ? reply : null;
    }
    return (
      type: type,
      ttlMs: ttl >= 0 ? ttl : null,
      bytes: bytes,
      length: length,
    );
  }

  Future<String?> getString(String key) async =>
      (await client.command(['GET', key])) as String?;

  /// A page of a hash by HSCAN.
  Future<RedisPage<(String, String)>> hashPage(
    String key, {
    String cursor = '0',
    String match = '*',
    int count = 100,
  }) async {
    final reply = await client.command([
      'HSCAN',
      key,
      cursor,
      'MATCH',
      match,
      'COUNT',
      '$count',
    ]);
    if (reply case [final String next, final List flat]) {
      return (
        cursor: next,
        items: [
          for (var i = 0; i + 1 < flat.length; i += 2)
            ('${flat[i]}', '${flat[i + 1]}'),
        ],
      );
    }
    throw const DbException('Redis answered HSCAN with something unexpected.');
  }

  /// [count] elements of a list from index [start].
  Future<List<String>> listRange(String key, int start, int count) async {
    final reply = await client.command([
      'LRANGE',
      key,
      '$start',
      '${start + count - 1}',
    ]);
    return [for (final v in (reply as List? ?? const [])) '$v'];
  }

  Future<RedisPage<String>> setPage(
    String key, {
    String cursor = '0',
    String match = '*',
    int count = 100,
  }) async {
    final reply = await client.command([
      'SSCAN',
      key,
      cursor,
      'MATCH',
      match,
      'COUNT',
      '$count',
    ]);
    if (reply case [final String next, final List batch]) {
      return (cursor: next, items: [for (final m in batch) '$m']);
    }
    throw const DbException('Redis answered SSCAN with something unexpected.');
  }

  /// [count] members of a sorted set from rank [start], lowest score first,
  /// with their scores.
  Future<List<(String, String)>> zsetRange(
    String key,
    int start,
    int count,
  ) async {
    final reply = await client.command([
      'ZRANGE',
      key,
      '$start',
      '${start + count - 1}',
      'WITHSCORES',
    ]);
    final flat = reply as List? ?? const [];
    return [
      for (var i = 0; i + 1 < flat.length; i += 2)
        ('${flat[i]}', '${flat[i + 1]}'),
    ];
  }

  /// Runs [commands] as one MULTI … EXEC. Each is already split into
  /// arguments.
  Future<List<Object?>> exec(List<List<String>> commands) =>
      client.transaction(commands);

  /// One command line the way redis-cli takes it, answered as redis-cli
  /// prints it.
  Future<String> cli(String line) async {
    final args = redisArgs(line);
    if (args.isEmpty) throw const DbException('Type a command, like GET key.');
    try {
      return formatRedisReply(await client.command(args));
    } on DbException catch (e) {
      return '(error) ${e.message}';
    }
  }

  /// Command names for Tab completion, lower case.
  Future<List<String>> commandNames() async {
    final reply = await client.command(['COMMAND', 'LIST']);
    return [for (final n in (reply as List? ?? const [])) '$n']..sort();
  }

  /// How many keys [match] names, found by scanning the whole keyspace in
  /// steps (never KEYS). [onProgress] gets the keys counted so far, and
  /// [cancelled] is asked between steps.
  Future<List<String>> keysMatching(
    String match, {
    String? type,
    int limit = 1 << 30,
    bool Function()? cancelled,
    void Function(int found)? onProgress,
  }) async {
    final found = <String>{};
    var cursor = '0';
    do {
      if (cancelled?.call() ?? false) break;
      final page = await scan(cursor: cursor, match: match, type: type);
      cursor = page.cursor;
      found.addAll(page.items);
      onProgress?.call(found.length);
    } while (cursor != '0' && found.length < limit);
    return found.toList()..sort();
  }

  /// UNLINKs [keys] in batches of [batch], asking [cancelled] between them.
  /// Returns how many it sent. The gate has been asked before this.
  Future<int> unlink(
    List<String> keys, {
    int batch = 100,
    bool Function()? cancelled,
    void Function(int done)? onProgress,
  }) async {
    var done = 0;
    for (var i = 0; i < keys.length; i += batch) {
      if (cancelled?.call() ?? false) break;
      final chunk = keys.sublist(i, (i + batch).clamp(0, keys.length));
      await client.command(['UNLINK', ...chunk]);
      done += chunk.length;
      onProgress?.call(done);
    }
    return done;
  }
}

/// A command argument as redisArgs reads it back.
String redisQuote(String arg) => RegExp(r'''^[^\s"'\\]+$''').hasMatch(arg)
    ? arg
    : '"${arg.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n').replaceAll('\r', r'\r').replaceAll('\t', r'\t')}"';

/// [args] as one line, for the preview and for the gate.
String redisLine(List<String> args) => args.map(redisQuote).join(' ');

/// A reply as redis-cli prints it: `"text"`, `(integer) 3`, `(nil)`, and
/// numbered lines for an array.
String formatRedisReply(Object? reply, [int depth = 0]) {
  final pad = '   ' * depth;
  switch (reply) {
    case null:
      return '(nil)';
    case int n:
      return '(integer) $n';
    case RedisError e:
      return '(error) ${e.message}';
    case String s:
      return RegExp(r'^(OK|PONG|QUEUED)$').hasMatch(s)
          ? s
          : jsonEncode(s);
    case List l:
      if (l.isEmpty) return '(empty array)';
      final width = '${l.length}'.length;
      return [
        for (final (i, v) in l.indexed)
          '${i == 0 && depth == 0 ? '' : pad}${'${i + 1}'.padLeft(width)}) '
              '${formatRedisReply(v, depth + 1)}',
      ].join('\n');
  }
  return '$reply';
}
