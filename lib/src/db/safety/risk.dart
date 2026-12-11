/// What a command does to the database, engine-neutral. The safety gate asks
/// the classifier for this before anything is sent.
library;

/// The language a command is written in. MariaDB uses [sql] with the
/// [SqlDialect.mysql] dialect.
enum CommandLanguage { sql, mongo, redis }

enum SqlDialect { postgres, mysql, sqlite }

/// How far a command reaches, ordered: a later value is worse.
enum CommandRisk {
  /// Reads only; nothing on the server changes.
  read,

  /// Changes rows, documents or keys.
  data,

  /// Changes structure, indexes, users or server settings.
  ddl,

  /// Drops or empties something, or changes every row with no filter.
  destructive;

  bool get isWrite => this != read;

  static CommandRisk max(CommandRisk a, CommandRisk b) =>
      a.index >= b.index ? a : b;
}

/// What a destructive command takes away: the name a user types to confirm.
class DestructiveTarget {
  const DestructiveTarget(this.name, this.what);

  /// `public.users`, a collection, a key, `FLUSHALL`. Quotes removed.
  final String name;

  /// `DROP TABLE`, `DELETE without WHERE`, `dropDatabase`.
  final String what;

  /// Whether [typed] names this target: the whole name, or the part after the
  /// last dot (`users` for `public.users`). Case counts.
  bool matches(String typed) {
    final t = typed.trim();
    if (t.isEmpty) return false;
    if (t == name) return true;
    final dot = name.lastIndexOf('.');
    return dot >= 0 && dot < name.length - 1 && t == name.substring(dot + 1);
  }

  @override
  String toString() => '$what $name';

  @override
  bool operator ==(Object other) =>
      other is DestructiveTarget && other.name == name && other.what == what;

  @override
  int get hashCode => Object.hash(name, what);
}

/// A command the app is about to send, with what the caller knows about it.
class PlannedCommand {
  const PlannedCommand(
    this.language,
    this.text, {
    this.dialect = SqlDialect.postgres,
    this.affectedRows,
    this.bulkCount,
  });

  const PlannedCommand.sql(
    String text, {
    SqlDialect dialect = SqlDialect.postgres,
    int? affectedRows,
  }) : this(
         CommandLanguage.sql,
         text,
         dialect: dialect,
         affectedRows: affectedRows,
       );

  const PlannedCommand.mongo(String text, {int? affectedRows})
    : this(CommandLanguage.mongo, text, affectedRows: affectedRows);

  const PlannedCommand.redis(String text, {int? bulkCount})
    : this(CommandLanguage.redis, text, bulkCount: bulkCount);

  final CommandLanguage language;

  /// SQL text (possibly several statements), a MongoDB command as JSON, or a
  /// Redis command line.
  final String text;
  final SqlDialect dialect;

  /// Rows or documents it will touch, when the caller knows.
  final int? affectedRows;

  /// How many keys a bulk Redis delete names, when the UI built the command
  /// from a pattern or a selection and the text names fewer.
  final int? bulkCount;
}

/// The verdict on one [PlannedCommand].
class CommandClass {
  const CommandClass(
    this.risk, {
    this.targets = const [],
    this.unclassified = false,
    this.statements = 1,
  });

  final CommandRisk risk;

  /// What a destructive command takes away; empty unless [risk] is
  /// [CommandRisk.destructive].
  final List<DestructiveTarget> targets;

  /// Nothing recognised it, so it counts as data-changing.
  final bool unclassified;

  /// SQL statements, Redis lines.
  final int statements;

  static const read = CommandClass(CommandRisk.read, statements: 0);
}
