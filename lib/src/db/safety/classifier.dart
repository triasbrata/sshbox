import 'mongo_classifier.dart';
import 'redis_classifier.dart';
import 'risk.dart';
import 'sql_classifier.dart';

export 'mongo_classifier.dart' show classifyMongo, classifyMongoCommand;
export 'redis_classifier.dart' show classifyRedis, redisBulkDeleteThreshold;
export 'risk.dart';
export 'sql_classifier.dart' show classifySql;

/// Classifies [c] by its language. [redisWriteFlags] are the names `COMMAND
/// INFO` flags as `write`, when the connection has asked.
CommandClass classifyCommand(PlannedCommand c, {Set<String>? redisWriteFlags}) {
  final base = switch (c.language) {
    CommandLanguage.sql => classifySql(c.text, c.dialect),
    CommandLanguage.mongo => classifyMongo(c.text),
    CommandLanguage.redis => classifyRedis(
      c.text,
      bulkCount: c.bulkCount,
      writeFlags: redisWriteFlags,
    ),
  };
  return base;
}
