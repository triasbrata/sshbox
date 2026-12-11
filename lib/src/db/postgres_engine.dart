import '../session/terminal_session.dart' show Tunnel;
import 'postgres.dart';
import 'sql_engine.dart';

/// [SqlEngine] over [PostgresClient]. [redial] opens a second connection to
/// the server, which a cancel needs; without one the engine cannot cancel.
class PostgresEngine implements SqlEngine {
  PostgresEngine(this._client, {this.redial});

  final PostgresClient _client;
  final Future<Tunnel> Function()? redial;

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  static const _d = SqlDialect.postgres;

  @override
  Future<String> serverVersion() async =>
      (await _client.query('SHOW server_version')).single.rows.single.single ??
      '';

  static const _system =
      "('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'";

  @override
  Future<List<String>> schemas() async => [
    for (final [name]
        in (await _client.query(
          'SELECT n.nspname::text FROM pg_namespace n '
          'WHERE n.nspname NOT IN $_system ORDER BY 1',
        )).single.rows)
      name!,
  ];

  @override
  Future<List<SqlRelation>> relations({String? schema}) async {
    final rows = (await _client.query(
      'SELECT n.nspname::text, c.relname::text, c.relkind::text, '
      'c.reltuples::bigint::text FROM pg_class c '
      'JOIN pg_namespace n ON n.oid = c.relnamespace '
      "WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') "
      'AND n.nspname NOT IN $_system'
      '${schema == null ? '' : ' AND n.nspname = ${_d.literal(schema)}'} '
      'ORDER BY 1, 2',
    )).single.rows;
    return [
      for (final [s, name, kind, tuples] in rows)
        SqlRelation(
          schema: s!,
          name: name!,
          kind: switch (kind) {
            'v' => SqlRelationKind.view,
            'm' => SqlRelationKind.materializedView,
            'f' => SqlRelationKind.foreignTable,
            _ => SqlRelationKind.table,
          },
          // -1 is "never analysed".
          rowEstimate: switch (int.tryParse(tuples ?? '')) {
            final n? when n >= 0 => n,
            _ => null,
          },
        ),
    ];
  }

  /// `c.relname = 'x' AND n.nspname = 'y'` for a table.
  String _target(String schema, String table) =>
      'n.nspname = ${_d.literal(schema)} AND c.relname = ${_d.literal(table)}';

  static const _from =
      'FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace';

  static List<String> _list(String? joined) =>
      joined == null || joined.isEmpty ? [] : joined.split('\u001f');

  static String _action(String? code) => switch (code) {
    'a' => 'NO ACTION',
    'r' => 'RESTRICT',
    'c' => 'CASCADE',
    'n' => 'SET NULL',
    'd' => 'SET DEFAULT',
    _ => '',
  };

  @override
  Future<SqlTableInfo> describe(String schema, String table) async {
    final [columns, indexes, foreign] = await _client.query(
      'SELECT a.attname::text, format_type(a.atttypid, a.atttypmod), '
      '(NOT a.attnotnull)::text, pg_get_expr(d.adbin, d.adrelid), '
      'COALESCE(a.attnum = ANY(i.indkey), false)::text $_from '
      'JOIN pg_attribute a ON a.attrelid = c.oid '
      'LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum '
      'LEFT JOIN pg_index i ON i.indrelid = a.attrelid AND i.indisprimary '
      'WHERE ${_target(schema, table)} AND a.attnum > 0 AND NOT a.attisdropped '
      'ORDER BY a.attnum; '
      // Indexes, their columns in key order (an expression has no column
      // and is left out of the list).
      'SELECT ic.relname::text, ix.indisunique::text, ix.indisprimary::text, '
      'am.amname::text, array_to_string(ARRAY(SELECT a.attname FROM '
      'unnest(ix.indkey) WITH ORDINALITY k(n, o) JOIN pg_attribute a '
      'ON a.attrelid = ix.indrelid AND a.attnum = k.n ORDER BY k.o), '
      'chr(31)) $_from JOIN pg_index ix ON ix.indrelid = c.oid '
      'JOIN pg_class ic ON ic.oid = ix.indexrelid '
      'JOIN pg_am am ON am.oid = ic.relam '
      'WHERE ${_target(schema, table)} ORDER BY ic.relname; '
      'SELECT con.conname::text, n2.nspname::text, c2.relname::text, '
      'array_to_string(ARRAY(SELECT a.attname FROM unnest(con.conkey) '
      'WITH ORDINALITY k(n, o) JOIN pg_attribute a ON a.attrelid = con.conrelid '
      'AND a.attnum = k.n ORDER BY k.o), chr(31)), '
      'array_to_string(ARRAY(SELECT a.attname FROM unnest(con.confkey) '
      'WITH ORDINALITY k(n, o) JOIN pg_attribute a ON a.attrelid = con.confrelid '
      'AND a.attnum = k.n ORDER BY k.o), chr(31)), '
      'con.confdeltype::text, con.confupdtype::text $_from '
      "JOIN pg_constraint con ON con.conrelid = c.oid AND con.contype = 'f' "
      'JOIN pg_class c2 ON c2.oid = con.confrelid '
      'JOIN pg_namespace n2 ON n2.oid = c2.relnamespace '
      'WHERE ${_target(schema, table)} ORDER BY con.conname',
    );
    return SqlTableInfo(
      schema: schema,
      name: table,
      columns: [
        for (final [name, type, nullable, fallback, primary] in columns.rows)
          SqlColumnInfo(
            name: name!,
            type: type!,
            nullable: nullable == 'true',
            defaultValue: fallback,
            primaryKey: primary == 'true',
          ),
      ],
      indexes: [
        for (final [name, unique, primary, method, cols] in indexes.rows)
          SqlIndexInfo(
            name: name!,
            columns: _list(cols),
            unique: unique == 'true',
            primary: primary == 'true',
            method: method ?? '',
          ),
      ],
      foreignKeys: [
        for (final [name, rs, rt, cols, rcols, del, upd] in foreign.rows)
          SqlForeignKey(
            name: name!,
            columns: _list(cols),
            refSchema: rs!,
            refTable: rt!,
            refColumns: _list(rcols),
            onDelete: _action(del),
            onUpdate: _action(upd),
          ),
      ],
    );
  }

  @override
  Future<List<SqlResultSet>> run(String sql, {int maxRows = 1000}) async {
    final results = await _client.query(sql);
    return [
      for (final result in results)
        SqlResultSet(
          columns: result.columns,
          rows: result.rows.length > maxRows
              ? result.rows.sublist(0, maxRows)
              : result.rows,
          affected: result.columns.isEmpty
              ? int.tryParse(result.tag.split(' ').last)
              : null,
          note: result.tag,
          truncated: result.truncated || result.rows.length > maxRows,
        ),
    ];
  }

  @override
  Future<void> runInTransaction(List<String> statements) async {
    if (statements.isEmpty) return;
    // One simple query, which PostgreSQL runs as one transaction.
    await _client.query(statements.join('\n'));
  }

  @override
  Future<String> explain(String sql, {bool analyze = false}) async {
    final result = (await _client.query(
      dialect.explainStatement(sql, analyze: analyze),
    )).single;
    return [for (final row in result.rows) row.first ?? ''].join('\n');
  }

  @override
  bool get canCancel => redial != null && _client.cancelKey != null;

  @override
  Future<void> cancel() async {
    final dial = redial;
    if (dial == null) return;
    await _client.cancel(await dial());
  }

  @override
  Future<void> close() => _client.close();
}
