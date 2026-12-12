/// What the SQL browser asks of a database: the page of a table, in its
/// order and under its filters, and the statements a set of pending changes
/// makes. Pure text in and out over [SqlDialect], so every query is proved
/// without a database, and the same for every relational engine.
library;

import 'db_session.dart' show DbChanges;
import 'sql_engine.dart';
import 'wire.dart' show DbException;

/// What a condition in the filter bar asks. [sql] is the operator where the
/// condition is `<column> <sql> <value>`, and empty where it is built
/// another way.
enum SqlOp {
  eq('=', '='),
  ne('≠', '<>'),
  gt('>', '>'),
  lt('<', '<'),
  ge('≥', '>='),
  le('≤', '<='),
  contains('contains', ''),
  notContains('not contains', ''),
  startsWith('starts with', ''),
  endsWith('ends with', ''),
  inList('in', ''),
  notInList('not in', ''),
  isNull('is null', 'IS NULL'),
  isNotNull('is not null', 'IS NOT NULL');

  const SqlOp(this.label, this.sql);

  final String label;
  final String sql;

  bool get needsValue => this != isNull && this != isNotNull;
}

/// One row of the filter bar: its tick, the column, what it asks, the value.
typedef SqlFilter = ({bool on, String column, SqlOp op, String value});

/// A column's order: [desc] false is ascending.
typedef SqlSort = ({String column, bool desc});

/// What a tap on [column]'s header makes of the order [current]: ascending,
/// then descending, then none. A tap on another column starts that one
/// ascending.
SqlSort? nextSort(SqlSort? current, String column) {
  if (current == null || current.column != column) {
    return (column: column, desc: false);
  }
  return current.desc ? null : (column: column, desc: true);
}

/// Which page of a table is shown, [size] rows to a page.
typedef SqlPage = ({int size, int index});

/// The page sizes the status bar offers.
const sqlPageSizes = [50, 100, 300, 500, 1000];

const sqlDefaultPageSize = 100;

/// A filter row that asks nothing: ticked off, or nothing filled in.
bool _idle(SqlFilter f) =>
    !f.on || (f.column.isEmpty && f.value.isEmpty && f.op.needsValue);

/// Where in the table, in what order and under which conditions.
class SqlTableView {
  const SqlTableView({
    required this.dialect,
    required this.schema,
    required this.table,
    this.filters = const [],
    this.any = false,
    this.sort,
    this.key = const [],
  });

  final SqlDialect dialect;
  final String schema;
  final String table;
  final List<SqlFilter> filters;

  /// Whether the filters are joined by OR rather than AND.
  final bool any;
  final SqlSort? sort;

  /// The primary key's columns: with no sort chosen the rows are read in
  /// this order, so a page boundary and a saved row stay where they were.
  final List<String> key;

  /// Whether a read with no sort has no order to stand on: no key, and no
  /// rowid to fall back on.
  bool get unordered =>
      sort == null && key.isEmpty && dialect != SqlDialect.sqlite;

  /// Whether any ticked, filled-in row narrows what is read: the estimate
  /// of the whole table is no longer the size of this view.
  bool get filtered => filters.any((f) => !_idle(f));

  SqlTableView copyWith({
    List<SqlFilter>? filters,
    bool? any,
    SqlSort? Function()? sort,
    List<String>? key,
  }) => SqlTableView(
    dialect: dialect,
    schema: schema,
    table: table,
    filters: filters ?? this.filters,
    any: any ?? this.any,
    sort: sort == null ? this.sort : sort(),
    key: key ?? this.key,
  );

  String get qualified => dialect.qualified(schema, table);

  String get _where {
    final where = [
      for (final (i, f) in filters.indexed)
        if (!_idle(f)) sqlCondition(dialect, i + 1, f),
    ];
    return where.isEmpty ? '' : ' WHERE ${where.join(any ? ' OR ' : ' AND ')}';
  }

  /// The rows of [page], one more than a page holds: that extra row is how
  /// the next page is known to be there without counting.
  String pageQuery(SqlPage page) {
    if (table.isEmpty) {
      throw const DbException('Tap a table in the list to read it.');
    }
    final order = sort != null
        ? ' ORDER BY ${dialect.quote(sort!.column)} '
              '${sort!.desc ? 'DESC' : 'ASC'}'
        : key.isNotEmpty
        ? ' ORDER BY ${key.map(dialect.quote).join(', ')}'
        : dialect == SqlDialect.sqlite
        ? ' ORDER BY rowid'
        : '';
    return dialect.page(
      'SELECT * FROM $qualified$_where$order',
      limit: page.size + 1,
      offset: page.size * page.index,
    );
  }

  /// The exact number of rows under the conditions.
  String get countQuery => 'SELECT count(*) FROM $qualified$_where';
}

/// Filter row [row] (counting from 1) as a condition. Throws a
/// [DbException] naming a row that is half filled in.
String sqlCondition(SqlDialect d, int row, SqlFilter f) {
  if (f.column.isEmpty) {
    throw DbException('Condition $row has no column picked.');
  }
  final column = d.quote(f.column);
  if (!f.op.needsValue) return '$column ${f.op.sql}';
  if (f.value.isEmpty) {
    throw DbException('Condition $row (${f.op.label}) has no value.');
  }
  // LIKE takes the value as itself: its own %, _ and the escape are
  // escaped with !, which every engine reads the same, and the column is
  // read as text so a number can be searched too.
  String text(String x) => d.isMysqlFamily
      ? 'CAST($x AS CHAR)'
      : d == SqlDialect.sqlite
      ? 'CAST($x AS TEXT)'
      : '$x::text';
  String like(String pattern, {bool not = false}) =>
      "${text(column)} ${not ? 'NOT ' : ''}LIKE ${d.literal(pattern)} ESCAPE '!'";
  final escaped = f.value
      .replaceAll('!', '!!')
      .replaceAll('%', '!%')
      .replaceAll('_', '!_');
  String list() =>
      '(${[for (final item in f.value.split(',')) d.literal(item.trim())].join(', ')})';
  return switch (f.op) {
    SqlOp.contains => like('%$escaped%'),
    SqlOp.notContains => like('%$escaped%', not: true),
    SqlOp.startsWith => like('$escaped%'),
    SqlOp.endsWith => like('%$escaped'),
    // ponytail: a comma separates the items, so an item cannot hold one.
    SqlOp.inList => '$column IN ${list()}',
    SqlOp.notInList => '$column NOT IN ${list()}',
    _ => '$column ${f.op.sql} ${d.literal(f.value)}',
  };
}

/// How many rows a view holds, as far as is known.
class SqlTotal {
  const SqlTotal(this.rows, {this.exact = false});

  const SqlTotal.unknown() : rows = null, exact = false;

  final int? rows;
  final bool exact;

  int? pages(int size) => rows == null ? null : (rows! + size - 1) ~/ size;
}

/// The paging text of the status bar: `1 / 1.240`, `≈ 1 / 1.240` when the
/// total is an estimate, or just the page where it is not known.
String pageLabel(int index, int size, SqlTotal total) {
  final pages = total.pages(size);
  if (pages == null) return '${index + 1}';
  final shown = pages < index + 1 ? index + 1 : pages;
  return '${total.exact ? '' : '≈ '}${index + 1} / $shown';
}

/// A table the browser edits, as the catalog describes it: its columns
/// (the result's columns are the table's, name for name) and which of them
/// make the primary key.
typedef SqlEditTarget = ({
  SqlDialect dialect,
  String schema,
  String table,
  List<String> columns,
  List<int> key,
});

/// The statements that make [changes] to [rows] of [t], in the order they
/// run: deletes, updates, then inserts, each row found by its primary key as
/// it was read. This text is what the preview shows and what is sent.
List<String> sqlStatements(
  SqlEditTarget t,
  DbChanges changes,
  List<List<String?>> rows,
) {
  final d = t.dialect;
  final name = d.qualified(t.schema, t.table);
  String col(int c) => d.quote(t.columns[c]);
  String where(int r) => [
    for (final c in t.key)
      rows[r][c] == null
          ? '${col(c)} IS NULL'
          : '${col(c)} = ${d.literal(rows[r][c])}',
  ].join(' AND ');
  return [
    for (final r in changes.deleted.toList()..sort())
      'DELETE FROM $name WHERE ${where(r)};',
    for (final r in changes.updated.toList()..sort())
      'UPDATE $name SET ${[for (final MapEntry(key: c, :value) in changes.edits[r]!.entries) '${col(c)} = ${d.literal(value)}'].join(', ')} WHERE ${where(r)};',
    for (final cells in changes.added)
      cells.isEmpty
          ? (d.isMysqlFamily
                ? 'INSERT INTO $name () VALUES ();'
                : 'INSERT INTO $name DEFAULT VALUES;')
          : 'INSERT INTO $name '
                '(${[for (final c in cells.keys) col(c)].join(', ')}) '
                'VALUES (${[for (final v in cells.values) d.literal(v)].join(', ')});',
  ];
}

/// A copy of row [r] for Duplicate: every column but the primary key, which
/// the database makes.
Map<int, String?> duplicateOf(
  List<List<String?>> rows,
  int r,
  Iterable<int> key,
) => {
  for (var c = 0; c < rows[r].length; c++)
    if (!key.contains(c)) c: rows[r][c],
};

/// The single-column foreign key that [column] of [info] is part of, if any:
/// what a jump from a cell follows. A key over several columns has no one
/// cell to jump from.
SqlForeignKey? foreignKeyOf(SqlTableInfo info, String column) {
  for (final fk in info.foreignKeys) {
    if (fk.columns.length == 1 && fk.columns.single == column) return fk;
  }
  return null;
}

/// A `CREATE TABLE` (and its indexes) for [info], as text to read and copy:
/// the columns with their types, nullability and defaults, the primary key,
/// the foreign keys, then one `CREATE INDEX` for each index that is not the
/// primary key's. It is rebuilt from the catalog, not the server's own DDL,
/// so it says what the Structure view shows.
String sqlDdl(SqlDialect d, SqlTableInfo info) {
  final name = d.qualified(
    d == SqlDialect.postgres ? info.schema : null,
    info.name,
  );
  final lines = [
    for (final c in info.columns)
      '  ${d.quote(c.name)} ${c.type}${c.nullable ? '' : ' NOT NULL'}'
          '${c.defaultValue == null ? '' : ' DEFAULT ${c.defaultValue}'}',
    if (info.primaryKey.isNotEmpty)
      '  PRIMARY KEY (${info.primaryKey.map(d.quote).join(', ')})',
    for (final fk in info.foreignKeys)
      '  CONSTRAINT ${d.quote(fk.name)} FOREIGN KEY '
          '(${fk.columns.map(d.quote).join(', ')}) REFERENCES '
          '${d.qualified(d == SqlDialect.postgres ? fk.refSchema : null, fk.refTable)} '
          '(${fk.refColumns.map(d.quote).join(', ')})'
          '${fk.onDelete.isEmpty ? '' : ' ON DELETE ${fk.onDelete}'}'
          '${fk.onUpdate.isEmpty ? '' : ' ON UPDATE ${fk.onUpdate}'}',
  ];
  final indexes = [
    for (final i in info.indexes)
      if (!i.primary)
        'CREATE ${i.unique ? 'UNIQUE ' : ''}INDEX ${d.quote(i.name)} ON $name '
            '(${i.columns.map(d.quote).join(', ')});',
  ];
  return [
    'CREATE TABLE $name (\n${lines.join(',\n')}\n);',
    ...indexes,
  ].join('\n');
}
