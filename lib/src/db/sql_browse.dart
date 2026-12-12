/// What the SQL browser asks of a database: the page of a table, in its
/// order and under its filters, and the statements a set of pending changes
/// makes. Pure text in and out over [SqlDialect], so every query is proved
/// without a database, and the same for every relational engine.
library;

import 'db_session.dart' show DbChanges;
import 'sql_engine.dart';
import 'sql_script.dart' show errorRange;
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
  between('between', ''),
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
    this.raw = '',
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

  /// A WHERE expression typed as it is (the Raw filter): it stands in for
  /// the builder's conditions, and is checked by [sqlRawCondition].
  final String raw;

  /// Whether a read with no sort has no order to stand on: no key, and no
  /// rowid to fall back on.
  bool get unordered =>
      sort == null && key.isEmpty && dialect != SqlDialect.sqlite;

  /// Whether any ticked, filled-in row narrows what is read: the estimate
  /// of the whole table is no longer the size of this view.
  bool get filtered => raw.trim().isNotEmpty || filters.any((f) => !_idle(f));

  SqlTableView copyWith({
    List<SqlFilter>? filters,
    bool? any,
    SqlSort? Function()? sort,
    List<String>? key,
    String? raw,
  }) => SqlTableView(
    dialect: dialect,
    schema: schema,
    table: table,
    filters: filters ?? this.filters,
    any: any ?? this.any,
    sort: sort == null ? this.sort : sort(),
    key: key ?? this.key,
    raw: raw ?? this.raw,
  );

  String get qualified => dialect.qualified(schema, table);

  /// Where the raw expression starts in a page query: `WHERE (` is what
  /// leads up to it.
  static const _rawLead = ' WHERE (';

  String get _where {
    if (raw.trim().isNotEmpty) {
      return '$_rawLead${sqlRawCondition(dialect, raw)})';
    }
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

/// The Raw filter's text, trimmed, if it is one expression and nothing
/// more: no `;`, no comment (it would swallow what follows), no dollar
/// quote, quotes closed and brackets balanced. A semicolon or quote inside
/// a string or a quoted name is part of it. Throws a [DbException] saying
/// why not. A filter is only ever read, so it is no gate's business, but it
/// still may not carry a second statement.
String sqlRawCondition(SqlDialect d, String text) {
  final t = text.trim();
  var depth = 0;
  var i = 0;
  DbException no(String why) => DbException('Raw filter: $why');
  while (i < t.length) {
    final c = t[i];
    if (c == "'" || c == '"' || c == '`') {
      // A quoted run: a doubled quote stays inside; MySQL's backslash
      // escapes the next character.
      final slash = d.isMysqlFamily && c != '`';
      var j = i + 1;
      var closed = false;
      while (j < t.length) {
        if (slash && t[j] == r'\') {
          j += 2;
          continue;
        }
        if (t[j] == c) {
          if (j + 1 < t.length && t[j + 1] == c) {
            j += 2;
            continue;
          }
          closed = true;
          break;
        }
        j++;
      }
      if (!closed) throw no('a quote is not closed.');
      i = j + 1;
      continue;
    }
    if (c == ';') throw no('one expression only, no ";".');
    if (c == '-' && i + 1 < t.length && t[i + 1] == '-') {
      throw no('no comments.');
    }
    if (c == '/' && i + 1 < t.length && t[i + 1] == '*') {
      throw no('no comments.');
    }
    if (c == '#' && d.isMysqlFamily) throw no('no comments.');
    if (c == r'$' && RegExp(r'^\$\w*\$').hasMatch(t.substring(i))) {
      throw no('no dollar quoting.');
    }
    if (c == '(') depth++;
    if (c == ')' && --depth < 0) throw no('a ")" has no "(".');
    i++;
  }
  if (depth != 0) throw no('a "(" is not closed.');
  return t;
}

/// Where a database error falls in the Raw filter's [raw] text: `Error at
/// line L, column C` followed by [message], or just [message] where it
/// points at nothing inside the expression. [query] is what was sent.
String rawErrorNote(String message, String query, String raw) {
  final range = errorRange(message, query);
  final start = query.indexOf(SqlTableView._rawLead);
  if (range == null || start < 0) return message;
  final at = range.start - (start + SqlTableView._rawLead.length);
  final text = raw.trim();
  if (at < 0 || at >= text.length) return message;
  final before = text.substring(0, at).split('\n');
  return 'Error at line ${before.length}, column ${before.last.length + 1}\n'
      '$message';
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
  String two() {
    final parts = f.value.split(',').map((x) => x.trim()).toList();
    if (parts.length != 2 || parts.any((x) => x.isEmpty)) {
      throw DbException(
        'Condition $row (between) takes two values: low, high.',
      );
    }
    return '${d.literal(parts[0])} AND ${d.literal(parts[1])}';
  }

  String list() =>
      '(${[for (final item in f.value.split(',')) d.literal(item.trim())].join(', ')})';
  return switch (f.op) {
    SqlOp.contains => like('%$escaped%'),
    SqlOp.notContains => like('%$escaped%', not: true),
    SqlOp.startsWith => like('$escaped%'),
    SqlOp.endsWith => like('%$escaped'),
    // ponytail: a comma separates the items, so an item cannot hold one.
    SqlOp.between => '$column BETWEEN ${two()}',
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
