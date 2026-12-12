import 'risk.dart';

/// A bulk delete past this many keys is destructive.
const redisBulkDeleteThreshold = 10;

const _read = {
  'GET',
  'MGET',
  'GETRANGE',
  'SUBSTR',
  'STRLEN',
  'EXISTS',
  'TYPE',
  'TTL',
  'PTTL',
  'EXPIRETIME',
  'PEXPIRETIME',
  'KEYS',
  'SCAN',
  'SSCAN',
  'HSCAN',
  'ZSCAN',
  'RANDOMKEY',
  'DBSIZE',
  'HGET',
  'HGETALL',
  'HKEYS',
  'HVALS',
  'HLEN',
  'HEXISTS',
  'HMGET',
  'HSTRLEN',
  'HRANDFIELD',
  'LRANGE',
  'LLEN',
  'LINDEX',
  'LPOS',
  'SMEMBERS',
  'SCARD',
  'SISMEMBER',
  'SMISMEMBER',
  'SRANDMEMBER',
  'SINTER',
  'SUNION',
  'SDIFF',
  'SINTERCARD',
  'ZRANGE',
  'ZRANGEBYSCORE',
  'ZRANGEBYLEX',
  'ZREVRANGE',
  'ZREVRANGEBYSCORE',
  'ZREVRANGEBYLEX',
  'ZCARD',
  'ZSCORE',
  'ZMSCORE',
  'ZRANK',
  'ZREVRANK',
  'ZCOUNT',
  'ZLEXCOUNT',
  'ZRANDMEMBER',
  'ZINTER',
  'ZUNION',
  'ZDIFF',
  'ZINTERCARD',
  'XRANGE',
  'XREVRANGE',
  'XLEN',
  'XPENDING',
  'XREAD',
  'BITCOUNT',
  'BITPOS',
  'GETBIT',
  'BITFIELD_RO',
  'PFCOUNT',
  'GEODIST',
  'GEOPOS',
  'GEOHASH',
  'GEOSEARCH',
  'GEORADIUS_RO',
  'GEORADIUSBYMEMBER_RO',
  'DUMP',
  'INFO',
  'PING',
  'ECHO',
  'TIME',
  'LASTSAVE',
  'COMMAND',
  'SELECT',
  'AUTH',
  'HELLO',
  'SUBSCRIBE',
  'PSUBSCRIBE',
  'SSUBSCRIBE',
  'UNSUBSCRIBE',
  'PUNSUBSCRIBE',
  'PUBSUB',
  'MULTI',
  'EXEC',
  'DISCARD',
  'WATCH',
  'UNWATCH',
  'EVAL_RO',
  'EVALSHA_RO',
  'FCALL_RO',
  'SORT_RO',
  'LOLWUT',
  'LATENCY',
  'WAIT',
  'WAITAOF',
  'RESET',
  'READONLY',
  'READWRITE',
  'ASKING',
  'LCS',
  'TOUCH_RO',
  'JSON.GET',
  'JSON.MGET',
  'JSON.TYPE',
  'JSON.STRLEN',
  'JSON.ARRLEN',
  'JSON.OBJLEN',
  'JSON.OBJKEYS',
  'JSON.RESP',
  'JSON.ARRINDEX',
  'FT.SEARCH',
  'FT.AGGREGATE',
  'FT.INFO',
  'FT._LIST',
  'FT.EXPLAIN',
  'TS.GET',
  'TS.RANGE',
  'TS.REVRANGE',
  'TS.MGET',
  'TS.MRANGE',
  'TS.INFO',
  'TS.QUERYINDEX',
  'BF.EXISTS',
  'BF.MEXISTS',
  'BF.INFO',
  'CF.EXISTS',
  'CF.COUNT',
  'TOPK.QUERY',
  'TOPK.LIST',
  'CMS.QUERY',
  'TDIGEST.QUANTILE',
};

/// Commands with subcommands: the subcommand decides.
const _readSub = {
  'OBJECT': {'ENCODING', 'FREQ', 'IDLETIME', 'REFCOUNT', 'HELP'},
  'MEMORY': {'USAGE', 'STATS', 'DOCTOR', 'MALLOC-STATS', 'HELP'},
  'CLIENT': {
    'LIST',
    'INFO',
    'GETNAME',
    'ID',
    'TRACKINGINFO',
    'GETREDIR',
    'HELP',
  },
  'CONFIG': {'GET', 'HELP'},
  'SLOWLOG': {'GET', 'LEN', 'HELP'},
  'ACL': {
    'LIST',
    'WHOAMI',
    'GETUSER',
    'CAT',
    'LOG',
    'USERS',
    'GENPASS',
    'HELP',
  },
  'XINFO': {'STREAM', 'GROUPS', 'CONSUMERS', 'HELP'},
  'CLUSTER': {
    'INFO',
    'NODES',
    'SLOTS',
    'SHARDS',
    'KEYSLOT',
    'COUNTKEYSINSLOT',
    'GETKEYSINSLOT',
    'MYID',
    'LINKS',
    'HELP',
  },
  'MODULE': {'LIST', 'HELP'},
  'FUNCTION': {'LIST', 'STATS', 'DUMP', 'HELP'},
  'SCRIPT': {'EXISTS', 'HELP'},
  'PUBSUB': {'CHANNELS', 'NUMSUB', 'NUMPAT', 'SHARDCHANNELS', 'SHARDNUMSUB'},
};

/// Admin commands that change settings, users or the topology.
const _admin = {
  'CONFIG',
  'ACL',
  'MODULE',
  'REPLICAOF',
  'SLAVEOF',
  'FAILOVER',
  'BGSAVE',
  'BGREWRITEAOF',
  'SAVE',
  'DEBUG',
  'CLUSTER',
  'FUNCTION',
  'SCRIPT',
  'FT.CREATE',
  'FT.ALTER',
  'FT.ALIASADD',
  'FT.ALIASDEL',
  'FT.ALIASUPDATE',
  'SLOWLOG',
  'CLIENT',
  'MONITOR',
  'PSYNC',
  'SYNC',
  'OBJECT',
  'MEMORY',
};

const _destructive = {
  'FLUSHALL',
  'FLUSHDB',
  'SHUTDOWN',
  'FT.DROPINDEX',
  'FT.DROP',
};

List<String>? _split(String line) {
  final out = <String>[];
  final buf = StringBuffer();
  var inToken = false;
  var i = 0;
  while (i < line.length) {
    final c = line[i];
    if (c == '"' || c == "'") {
      inToken = true;
      i++;
      while (i < line.length && line[i] != c) {
        if (c == '"' && line[i] == r'\' && i + 1 < line.length) {
          i++;
          buf.write(switch (line[i]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            _ => line[i],
          });
        } else {
          buf.write(line[i]);
        }
        i++;
      }
      if (i >= line.length) return null; // unterminated
      i++;
      continue;
    }
    if (c == ' ' || c == '\t') {
      if (inToken) {
        out.add(buf.toString());
        buf.clear();
        inToken = false;
      }
      i++;
      continue;
    }
    inToken = true;
    buf.write(c);
    i++;
  }
  if (inToken) out.add(buf.toString());
  return out;
}

CommandClass _one(
  List<String> args, {
  int? bulkCount,
  Set<String>? writeFlags,
}) {
  final name = args.first.toUpperCase();
  final sub = args.length > 1 ? args[1].toUpperCase() : '';
  if (name == 'FLUSHALL' || name == 'FLUSHDB' || name == 'SHUTDOWN') {
    return CommandClass(
      CommandRisk.destructive,
      targets: [DestructiveTarget(name, name)],
    );
  }
  if (_destructive.contains(name)) {
    return CommandClass(
      CommandRisk.destructive,
      targets: [DestructiveTarget(args.length > 1 ? args[1] : name, name)],
    );
  }
  if (name == 'DEL' || name == 'UNLINK') {
    final keys = args.length - 1;
    final n = (bulkCount != null && bulkCount > keys) ? bulkCount : keys;
    if (n > redisBulkDeleteThreshold) {
      return CommandClass(
        CommandRisk.destructive,
        targets: [DestructiveTarget('$n keys', '$name of $n keys')],
      );
    }
    return const CommandClass(CommandRisk.data);
  }
  if (name == 'SORT') {
    return args.any((a) => a.toUpperCase() == 'STORE')
        ? const CommandClass(CommandRisk.data)
        : const CommandClass(CommandRisk.read);
  }
  if ((name == 'GEORADIUS' || name == 'GEORADIUSBYMEMBER')) {
    return args.any(
          (a) => a.toUpperCase() == 'STORE' || a.toUpperCase() == 'STOREDIST',
        )
        ? const CommandClass(CommandRisk.data)
        : const CommandClass(CommandRisk.read);
  }
  if (name == 'GEOSEARCHSTORE') return const CommandClass(CommandRisk.data);
  // COMMAND INFO flags, when the caller has them, beat the static tables.
  if (writeFlags != null && !_admin.contains(name)) {
    return writeFlags.contains(name)
        ? const CommandClass(CommandRisk.data)
        : const CommandClass(CommandRisk.read);
  }
  final subs = _readSub[name];
  if (subs != null) {
    return subs.contains(sub)
        ? const CommandClass(CommandRisk.read)
        : (_admin.contains(name)
              ? const CommandClass(CommandRisk.ddl)
              : const CommandClass(CommandRisk.data));
  }
  if (_admin.contains(name)) return const CommandClass(CommandRisk.ddl);
  if (_read.contains(name)) return const CommandClass(CommandRisk.read);
  if (name.startsWith('EVAL') || name.startsWith('FCALL')) {
    return const CommandClass(CommandRisk.data, unclassified: true);
  }
  // Anything else writes, or is not known to be a read.
  return CommandClass(
    CommandRisk.data,
    unclassified: !_knownWrite.contains(name),
  );
}

const _knownWrite = {
  'SET',
  'SETNX',
  'SETEX',
  'PSETEX',
  'MSET',
  'MSETNX',
  'APPEND',
  'INCR',
  'DECR',
  'INCRBY',
  'DECRBY',
  'INCRBYFLOAT',
  'SETRANGE',
  'SETBIT',
  'GETSET',
  'GETDEL',
  'GETEX',
  'EXPIRE',
  'PEXPIRE',
  'EXPIREAT',
  'PEXPIREAT',
  'PERSIST',
  'RENAME',
  'RENAMENX',
  'MOVE',
  'COPY',
  'TOUCH',
  'SWAPDB',
  'HSET',
  'HSETNX',
  'HMSET',
  'HDEL',
  'HINCRBY',
  'HINCRBYFLOAT',
  'LPUSH',
  'RPUSH',
  'LPUSHX',
  'RPUSHX',
  'LPOP',
  'RPOP',
  'LSET',
  'LINSERT',
  'LREM',
  'LTRIM',
  'LMOVE',
  'RPOPLPUSH',
  'BLPOP',
  'BRPOP',
  'LMPOP',
  'BLMOVE',
  'SADD',
  'SREM',
  'SPOP',
  'SMOVE',
  'SINTERSTORE',
  'SUNIONSTORE',
  'SDIFFSTORE',
  'ZADD',
  'ZREM',
  'ZINCRBY',
  'ZPOPMIN',
  'ZPOPMAX',
  'ZREMRANGEBYRANK',
  'ZREMRANGEBYSCORE',
  'ZREMRANGEBYLEX',
  'ZUNIONSTORE',
  'ZINTERSTORE',
  'ZDIFFSTORE',
  'ZRANGESTORE',
  'ZMPOP',
  'XADD',
  'XDEL',
  'XTRIM',
  'XGROUP',
  'XACK',
  'XCLAIM',
  'XAUTOCLAIM',
  'XSETID',
  'XREADGROUP',
  'PFADD',
  'PFMERGE',
  'GEOADD',
  'BITOP',
  'BITFIELD',
  'PUBLISH',
  'SPUBLISH',
  'JSON.SET',
  'JSON.DEL',
  'JSON.FORGET',
  'JSON.MSET',
  'JSON.MERGE',
  'JSON.ARRAPPEND',
  'JSON.ARRINSERT',
  'JSON.ARRPOP',
  'JSON.ARRTRIM',
  'JSON.NUMINCRBY',
  'JSON.NUMMULTBY',
  'JSON.STRAPPEND',
  'JSON.TOGGLE',
  'JSON.CLEAR',
  'TS.ADD',
  'TS.MADD',
  'TS.CREATE',
  'TS.DEL',
  'TS.INCRBY',
  'TS.DECRBY',
  'FT.ADD',
  'FT.DEL',
  'BF.ADD',
  'BF.MADD',
  'BF.RESERVE',
  'CF.ADD',
  'CF.DEL',
  'TOPK.ADD',
  'CMS.INCRBY',
  'MIGRATE',
  'RESTORE',
};

/// Classifies a Redis command line (one command per line). [writeFlags] is
/// the set of command names `COMMAND INFO` flags `write`, when the caller has
/// asked the server; without it the static tables decide.
CommandClass classifyRedis(
  String text, {
  int? bulkCount,
  Set<String>? writeFlags,
}) {
  var risk = CommandRisk.read;
  final targets = <DestructiveTarget>[];
  var unclassified = false;
  var count = 0;
  for (final line in text.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    count++;
    final args = _split(trimmed);
    if (args == null || args.isEmpty) {
      risk = CommandRisk.max(risk, CommandRisk.data);
      unclassified = true;
      continue;
    }
    final c = _one(args, bulkCount: bulkCount, writeFlags: writeFlags);
    risk = CommandRisk.max(risk, c.risk);
    targets.addAll(c.targets);
    unclassified = unclassified || c.unclassified;
  }
  return CommandClass(
    risk,
    targets: risk == CommandRisk.destructive ? targets : const [],
    unclassified: unclassified,
    statements: count,
  );
}
