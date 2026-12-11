/// What the SQL browser asks of a database: the page of a table, in its
/// order and under its filters, how many rows there are, and how a column
/// header's taps sort. Pure text in and out, so every query is proved
/// without a database.
///
/// PostgreSQL's dialect first; the engines that follow bring their own
/// quoting through [SqlDialect].
library;

import 'db_session.dart';
import 'wire.dart' show DbException;

/// How an engine writes what the browser needs: names, values, and the
/// two questions a page asks.
abstract class SqlDialect {
  const SqlDialect();

  String identifier(String name);

  String literal(String? value);

  /// `schema.table`, each part quoted where it must be.
  String table(String schema, String table) => schema.isEmpty
      ? identifier(table)
      : '${identifier(schema)}.${identifier(table)}';

  /// The conditions a filter bar's ticked rows make.
  List<String> conditions(List<PgFilter> filters);

  /// What the engine believes the table's row count is, in one cheap
  /// query, or null where it keeps no such number.
  String? estimateQuery(String schema, String table);
}

class PostgresDialect extends SqlDialect {
  const PostgresDialect();

  @override
  String identifier(String name) => pgIdentifier(name);

  @override
  String literal(String? value) => pgLiteral(value);

  @override
  List<String> conditions(List<PgFilter> filters) => pgConditions(filters);

  @override
  String estimateQuery(String schema, String table) =>
      'SELECT reltuples::bigint FROM pg_class '
      'WHERE oid = to_regclass(${pgLiteral(this.table(schema, table))})';
}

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

/// Where in the table, in what order and under which conditions.
class SqlTableView {
  const SqlTableView({
    required this.schema,
    required this.table,
    this.filters = const [],
    this.any = false,
    this.sort,
  });

  final String schema;
  final String table;
  final List<PgFilter> filters;

  /// Whether the filters are joined by OR rather than AND.
  final bool any;
  final SqlSort? sort;

  /// Whether any ticked, filled-in row narrows what is read: a count of
  /// the whole table is no longer the count of this view.
  bool get filtered => filters.any(
    (f) => f.on && !(f.column.isEmpty && f.value.isEmpty),
  );

  SqlTableView copyWith({
    List<PgFilter>? filters,
    bool? any,
    SqlSort? Function()? sort,
  }) => SqlTableView(
    schema: schema,
    table: table,
    filters: filters ?? this.filters,
    any: any ?? this.any,
    sort: sort == null ? this.sort : sort(),
  );

  String _where(SqlDialect dialect) {
    final where = dialect.conditions(filters);
    return where.isEmpty ? '' : ' WHERE ${where.join(any ? ' OR ' : ' AND ')}';
  }

  /// The rows of [page], one more than a page holds: that extra row is how
  /// the next page is known to be there without counting.
  String pageQuery(SqlPage page, [SqlDialect dialect = const PostgresDialect()]) {
    if (table.isEmpty) {
      throw const DbException('Tap a table in the list to read it.');
    }
    final order = sort == null
        ? ''
        : ' ORDER BY ${dialect.identifier(sort!.column)} '
              '${sort!.desc ? 'DESC' : 'ASC'}';
    return 'SELECT * FROM ${dialect.table(schema, table)}'
        '${_where(dialect)}$order'
        ' LIMIT ${page.size + 1} OFFSET ${page.size * page.index};';
  }

  /// The exact number of rows under the conditions.
  String countQuery([SqlDialect dialect = const PostgresDialect()]) =>
      'SELECT count(*) FROM ${dialect.table(schema, table)}${_where(dialect)};';
}

/// How many rows a view holds, as far as is known.
class SqlTotal {
  const SqlTotal(this.rows, {this.exact = false});

  const SqlTotal.unknown() : rows = null, exact = false;

  final int? rows;
  final bool exact;

  int? pages(int size) => rows == null ? null : (rows! + size - 1) ~/ size;
}

/// The count a one-cell result holds, or null where it holds none that
/// reads: PostgreSQL's reltuples is -1 for a table never analysed.
int? readCount(DbResult result) {
  final cell = result.rows.firstOrNull?.firstOrNull;
  final n = cell == null ? null : int.tryParse(cell);
  return n == null || n < 0 ? null : n;
}

/// The paging text of the status bar: `1 / 1.240`, `≈ 1 / 1.240` when the
/// total is an estimate, or just the page where it is not known.
String pageLabel(int index, int size, SqlTotal total) {
  final pages = total.pages(size);
  if (pages == null) return '${index + 1}';
  final shown = pages < index + 1 ? index + 1 : pages;
  return '${total.exact ? '' : '≈ '}${index + 1} / $shown';
}
