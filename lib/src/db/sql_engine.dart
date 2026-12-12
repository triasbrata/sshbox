import 'wire.dart' show DbException;

/// The relational engines the SQL browser speaks to through one interface.
enum SqlDialect {
  postgres('PostgreSQL'),
  mysql('MySQL'),
  mariadb('MariaDB'),
  sqlite('SQLite');

  const SqlDialect(this.label);

  final String label;

  /// MySQL and MariaDB share one wire protocol and one metadata source.
  bool get isMysqlFamily => this == mysql || this == mariadb;

  /// Whether a schema is a level of its own, apart from the database. MySQL
  /// has none: its "schemas" are its databases. SQLite has one, `main`.
  bool get hasSchemas => this == postgres;

  /// Whether DDL runs inside a transaction and rolls back with it. MySQL
  /// and MariaDB commit implicitly at each DDL statement, which the SQL
  /// preview says.
  bool get transactionalDdl => !isMysqlFamily;

  /// [name] quoted so it reads back as that one identifier: double quotes
  /// for PostgreSQL and SQLite, backticks for MySQL and MariaDB.
  String quote(String name) => isMysqlFamily
      ? '`${name.replaceAll('`', '``')}`'
      : '"${name.replaceAll('"', '""')}"';

  /// `schema.table`, each part quoted, [schema] left out where blank.
  String qualified(String? schema, String table) =>
      schema == null || schema.isEmpty
      ? quote(table)
      : '${quote(schema)}.${quote(table)}';

  /// [value] as a literal this dialect reads back as itself; null is NULL.
  /// A NUL is refused: PostgreSQL ends a simple query at one, and the others
  /// would cut the string.
  String literal(String? value) {
    if (value == null) return 'NULL';
    if (value.contains('\u0000')) {
      throw const DbException('A value cannot hold a NUL character.');
    }
    return switch (this) {
      // An escape string reads backslashes as they are written, whatever
      // standard_conforming_strings says.
      postgres => "E'${value.replaceAll(r'\', r'\\').replaceAll("'", "''")}'",
      // Backslash is an escape in MySQL and MariaDB unless NO_BACKSLASH_ESCAPES.
      mysql ||
      mariadb => "'${value.replaceAll(r'\', r'\\').replaceAll("'", "''")}'",
      sqlite => "'${value.replaceAll("'", "''")}'",
    };
  }

  /// [select] with a page of it: every dialect here reads LIMIT n OFFSET m.
  String page(String select, {required int limit, int offset = 0}) {
    final base = select.trim().replaceFirst(RegExp(r';+\s*$'), '');
    return '$base LIMIT $limit${offset > 0 ? ' OFFSET $offset' : ''}';
  }

  /// What a tap on a table runs.
  String selectAll(String? schema, String table, {int limit = 100}) =>
      page('SELECT * FROM ${qualified(schema, table)}', limit: limit);

  /// [sql] asked to be explained: MySQL's tree format where the server has
  /// it, SQLite's query plan, PostgreSQL's plan.
  String explainStatement(String sql, {bool analyze = false}) {
    final base = sql.trim().replaceFirst(RegExp(r';+\s*$'), '');
    return switch (this) {
      postgres => 'EXPLAIN ${analyze ? '(ANALYZE, BUFFERS) ' : ''}$base',
      mysql => 'EXPLAIN ${analyze ? 'ANALYZE' : 'FORMAT=TREE'} $base',
      mariadb => '${analyze ? 'ANALYZE' : 'EXPLAIN'} $base',
      sqlite => 'EXPLAIN QUERY PLAN $base',
    };
  }
}

/// A table, view or other thing the schema tree lists.
enum SqlRelationKind {
  table,
  view,
  materializedView,
  foreignTable,
  temporary,
  sequence,
}

class SqlRelation {
  const SqlRelation({
    required this.schema,
    required this.name,
    this.kind = SqlRelationKind.table,
    this.rowEstimate,
  });

  /// The schema (PostgreSQL), the database (MySQL, MariaDB) or `main`
  /// (SQLite).
  final String schema;
  final String name;
  final SqlRelationKind kind;

  /// What the server's statistics say, never a count: null when unknown.
  final int? rowEstimate;

  @override
  bool operator ==(Object other) =>
      other is SqlRelation &&
      other.schema == schema &&
      other.name == name &&
      other.kind == kind &&
      other.rowEstimate == rowEstimate;

  @override
  int get hashCode => Object.hash(schema, name, kind, rowEstimate);

  @override
  String toString() => 'SqlRelation($schema.$name $kind ~$rowEstimate)';
}

class SqlColumnInfo {
  const SqlColumnInfo({
    required this.name,
    required this.type,
    this.nullable = true,
    this.defaultValue,
    this.primaryKey = false,
  });

  final String name;
  final String type;
  final bool nullable;

  /// The default as SQL, or null for none.
  final String? defaultValue;
  final bool primaryKey;

  @override
  bool operator ==(Object other) =>
      other is SqlColumnInfo &&
      other.name == name &&
      other.type == type &&
      other.nullable == nullable &&
      other.defaultValue == defaultValue &&
      other.primaryKey == primaryKey;

  @override
  int get hashCode =>
      Object.hash(name, type, nullable, defaultValue, primaryKey);

  @override
  String toString() =>
      'SqlColumnInfo($name $type${nullable ? '' : ' not null'}'
      '${defaultValue == null ? '' : ' default $defaultValue'}'
      '${primaryKey ? ' pk' : ''})';
}

class SqlIndexInfo {
  const SqlIndexInfo({
    required this.name,
    required this.columns,
    this.unique = false,
    this.primary = false,
    this.method = '',
  });

  final String name;
  final List<String> columns;
  final bool unique;
  final bool primary;

  /// `btree`, `hash`… where the engine says.
  final String method;

  @override
  bool operator ==(Object other) =>
      other is SqlIndexInfo &&
      other.name == name &&
      _same(other.columns, columns) &&
      other.unique == unique &&
      other.primary == primary &&
      other.method == method;

  @override
  int get hashCode => Object.hash(name, columns.join(','), unique, primary);

  @override
  String toString() =>
      'SqlIndexInfo($name ${columns.join(',')}${unique ? ' unique' : ''}'
      '${primary ? ' primary' : ''} $method)';
}

class SqlForeignKey {
  const SqlForeignKey({
    required this.name,
    required this.columns,
    required this.refSchema,
    required this.refTable,
    required this.refColumns,
    this.onDelete = '',
    this.onUpdate = '',
  });

  final String name;
  final List<String> columns;
  final String refSchema;
  final String refTable;
  final List<String> refColumns;

  /// `CASCADE`, `SET NULL`, `NO ACTION`… or blank where unknown.
  final String onDelete;
  final String onUpdate;

  @override
  bool operator ==(Object other) =>
      other is SqlForeignKey &&
      other.name == name &&
      _same(other.columns, columns) &&
      other.refSchema == refSchema &&
      other.refTable == refTable &&
      _same(other.refColumns, refColumns) &&
      other.onDelete == onDelete &&
      other.onUpdate == onUpdate;

  @override
  int get hashCode => Object.hash(name, refSchema, refTable, columns.join(','));

  @override
  String toString() =>
      'SqlForeignKey($name ${columns.join(',')} -> '
      '$refSchema.$refTable(${refColumns.join(',')}) '
      'del $onDelete upd $onUpdate)';
}

bool _same(List<String> a, List<String> b) =>
    a.length == b.length &&
    [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((e) => e);

/// What the Structure view shows for one table.
class SqlTableInfo {
  const SqlTableInfo({
    required this.schema,
    required this.name,
    required this.columns,
    this.indexes = const [],
    this.foreignKeys = const [],
  });

  final String schema;
  final String name;
  final List<SqlColumnInfo> columns;
  final List<SqlIndexInfo> indexes;
  final List<SqlForeignKey> foreignKeys;

  /// The primary key's column names, in the table's order.
  List<String> get primaryKey => [
    for (final c in columns)
      if (c.primaryKey) c.name,
  ];
}

/// One statement's answer: its column names, the type each is declared as
/// where the engine says (blank where it does not), the rows as text with
/// null for NULL, the rows a write changed, and how it went.
class SqlResultSet {
  const SqlResultSet({
    this.columns = const [],
    this.columnTypes = const [],
    this.rows = const [],
    this.affected,
    this.note = '',
    this.truncated = false,
    this.insertId,
  });

  final List<String> columns;
  final List<String> columnTypes;
  final List<List<String?>> rows;

  /// Rows a write changed; null for a statement that returns rows.
  final int? affected;

  /// `SELECT 3`, `INSERT 0 2`, `OK`.
  final String note;

  /// Whether rows past the engine's cap were read and dropped.
  final bool truncated;

  /// The id a MySQL or MariaDB insert made, or SQLite's last rowid.
  final int? insertId;

  bool get hasRows => columns.isNotEmpty;
}

/// A relational engine behind the SQL browser: PostgreSQL, MySQL, MariaDB
/// or SQLite. Everything the browser asks goes through it, so a screen
/// written for one works on the others.
abstract class SqlEngine {
  SqlDialect get dialect;

  /// The server's version as it says it: `16.2`, `8.4.3`, `11.4.2-MariaDB`,
  /// `3.45.1`.
  Future<String> serverVersion();

  /// Schemas (PostgreSQL), databases (MySQL, MariaDB) or `main` (SQLite)
  /// the signed-in user can see, system ones left out.
  Future<List<String>> schemas();

  /// Tables, views and the like in [schema], or everywhere, in name order,
  /// each with the server's row estimate where it keeps one.
  Future<List<SqlRelation>> relations({String? schema});

  /// Columns, indexes and foreign keys of [table].
  Future<SqlTableInfo> describe(String schema, String table);

  /// Runs [sql], which may be several statements: a result for each. Rows
  /// past [maxRows] are dropped and say so. Throws a [DbException] with the
  /// server's error.
  Future<List<SqlResultSet>> run(String sql, {int maxRows = 1000});

  /// Runs [statements] as one transaction: all or none, bar what the engine
  /// commits by itself ([SqlDialect.transactionalDdl]). Throws, with none
  /// made, when one is refused.
  Future<void> runInTransaction(List<String> statements);

  /// The plan for [sql] as text. [analyze] runs it for real.
  Future<String> explain(String sql, {bool analyze = false});

  /// Whether [cancel] can stop a running statement.
  bool get canCancel;

  /// Stops the statement running now, if any. The run that was stopped
  /// throws.
  Future<void> cancel();

  Future<void> close();
}

/// [sql] cut into its statements at each `;` that ends one: not one inside
/// a quoted string or identifier (`'…'`, `"…"`, `` `…` ``, `[…]`), a
/// comment (`-- …`, `/* … */`) or a trigger's body (`BEGIN … END`, with
/// the `CASE … END`s in it). A statement keeps its text as written, without
/// its `;`; blank ones are dropped.
List<String> splitSqlStatements(String sql) {
  final out = <String>[];
  final current = StringBuffer();
  var depth = 0;
  var trigger = false;
  var i = 0;
  var wordStart = -1;

  void word(String w) {
    final up = w.toUpperCase();
    if (up == 'TRIGGER') {
      trigger = true;
    } else if (trigger && (up == 'BEGIN' || up == 'CASE')) {
      depth++;
    } else if (trigger && up == 'END' && depth > 0) {
      depth--;
    }
  }

  void flush() {
    final text = current.toString().trim();
    if (text.isNotEmpty && !RegExp(r'^(--[^\n]*\n?|\s)*$').hasMatch(text)) {
      out.add(text);
    }
    current.clear();
    depth = 0;
    trigger = false;
  }

  void endWord(int at) {
    if (wordStart >= 0) {
      word(sql.substring(wordStart, at));
      wordStart = -1;
    }
  }

  while (i < sql.length) {
    final c = sql[i];
    final isWord =
        RegExp(r'[A-Za-z_]').hasMatch(c) ||
        (wordStart >= 0 && RegExp(r'[0-9$]').hasMatch(c));
    if (isWord) {
      if (wordStart < 0) wordStart = i;
      current.write(c);
      i++;
      continue;
    }
    endWord(i);
    if (c == "'" || c == '"' || c == '`' || c == '[') {
      final close = c == '[' ? ']' : c;
      var j = i + 1;
      while (j < sql.length) {
        if (sql[j] == close) {
          // A doubled quote is one inside the string.
          if (close != ']' && j + 1 < sql.length && sql[j + 1] == close) {
            j += 2;
            continue;
          }
          break;
        }
        j++;
      }
      final stop = j < sql.length ? j + 1 : sql.length;
      current.write(sql.substring(i, stop));
      i = stop;
    } else if (c == '-' && sql.startsWith('--', i)) {
      final end = sql.indexOf('\n', i);
      final stop = end < 0 ? sql.length : end + 1;
      current.write(sql.substring(i, stop));
      i = stop;
    } else if (c == '/' && sql.startsWith('/*', i)) {
      final end = sql.indexOf('*/', i + 2);
      final stop = end < 0 ? sql.length : end + 2;
      current.write(sql.substring(i, stop));
      i = stop;
    } else if (c == ';' && depth == 0) {
      flush();
      i++;
    } else {
      current.write(c);
      i++;
    }
  }
  endWord(sql.length);
  flush();
  return out;
}
