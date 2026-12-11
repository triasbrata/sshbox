import '../session/terminal_session.dart' show Tunnel;
import 'mysql.dart';
import 'sql_engine.dart';
import 'wire.dart';

/// [SqlEngine] over [MysqlClient], for MySQL and for MariaDB: which one is
/// read from the server's own greeting. [redial] and [credentials] let a
/// cancel open a second connection to send `KILL QUERY` on.
class MysqlEngine implements SqlEngine {
  MysqlEngine(this._client, {this.redial, this.credentials});

  final MysqlClient _client;
  final Future<Tunnel> Function()? redial;
  final ({String user, String password, String database})? credentials;

  @override
  SqlDialect get dialect =>
      _client.isMariadb ? SqlDialect.mariadb : SqlDialect.mysql;

  @override
  Future<String> serverVersion() async => _client.serverVersion;

  static const _system =
      "('mysql', 'information_schema', 'performance_schema', 'sys')";

  SqlDialect get _d => dialect;

  SqlResultSet _set(MysqlResult r, int maxRows) => SqlResultSet(
    columns: r.columns,
    columnTypes: r.types,
    rows: r.rows.length > maxRows ? r.rows.sublist(0, maxRows) : r.rows,
    affected: r.isResultSet ? null : r.affected,
    note: r.isResultSet
        ? 'SELECT ${r.rows.length > maxRows ? maxRows : r.rows.length}'
        : 'OK, ${r.affected} row${r.affected == 1 ? '' : 's'} affected'
              '${r.info.isEmpty ? '' : ' ${r.info}'}',
    truncated: r.truncated || r.rows.length > maxRows,
    insertId: r.isResultSet || r.insertId == 0 ? null : r.insertId,
  );

  Future<List<List<String?>>> _rows(String sql) async =>
      (await _client.query(sql)).single.rows;

  @override
  Future<List<String>> schemas() async => [
    for (final [name] in await _rows(
      'SELECT schema_name FROM information_schema.schemata '
      'WHERE schema_name NOT IN $_system ORDER BY 1',
    ))
      name!,
  ];

  @override
  Future<List<SqlRelation>> relations({String? schema}) async {
    final rows = await _rows(
      'SELECT table_schema, table_name, table_type, table_rows '
      'FROM information_schema.tables WHERE table_schema NOT IN $_system'
      '${schema == null ? '' : ' AND table_schema = ${_d.literal(schema)}'} '
      'ORDER BY 1, 2',
    );
    return [
      for (final [s, name, type, count] in rows)
        SqlRelation(
          schema: s!,
          name: name!,
          kind: switch (type) {
            'VIEW' || 'SYSTEM VIEW' => SqlRelationKind.view,
            'SEQUENCE' => SqlRelationKind.sequence,
            'LOCAL TEMPORARY' => SqlRelationKind.temporary,
            _ => SqlRelationKind.table,
          },
          rowEstimate: int.tryParse(count ?? ''),
        ),
    ];
  }

  @override
  Future<SqlTableInfo> describe(String schema, String table) async {
    final target =
        'table_schema = ${_d.literal(schema)} AND table_name = ${_d.literal(table)}';
    final columns = await _rows(
      'SELECT column_name, column_type, is_nullable, column_default, '
      'column_key, extra FROM information_schema.columns WHERE $target '
      'ORDER BY ordinal_position',
    );
    final indexRows = await _rows(
      'SELECT index_name, non_unique, column_name, index_type '
      'FROM information_schema.statistics WHERE $target '
      'ORDER BY index_name, seq_in_index',
    );
    final foreignRows = await _rows(
      'SELECT k.constraint_name, k.referenced_table_schema, '
      'k.referenced_table_name, k.column_name, k.referenced_column_name, '
      'r.delete_rule, r.update_rule '
      'FROM information_schema.key_column_usage k '
      'JOIN information_schema.referential_constraints r '
      'ON r.constraint_schema = k.constraint_schema '
      'AND r.constraint_name = k.constraint_name AND r.table_name = k.table_name '
      'WHERE k.table_schema = ${_d.literal(schema)} '
      'AND k.table_name = ${_d.literal(table)} '
      'AND k.referenced_table_name IS NOT NULL '
      'ORDER BY k.constraint_name, k.ordinal_position',
    );

    final indexes =
        <String, ({bool unique, String method, List<String> cols})>{};
    for (final [name, nonUnique, column, method] in indexRows) {
      final entry = indexes.putIfAbsent(
        name!,
        () => (
          unique: nonUnique == '0',
          method: (method ?? '').toLowerCase(),
          cols: <String>[],
        ),
      );
      entry.cols.add(column ?? '');
    }
    final foreign = <String, List<List<String?>>>{};
    for (final row in foreignRows) {
      (foreign[row[0]!] ??= []).add(row);
    }
    return SqlTableInfo(
      schema: schema,
      name: table,
      columns: [
        for (final [name, type, nullable, fallback, key, extra] in columns)
          SqlColumnInfo(
            name: name!,
            type: type!,
            nullable: nullable == 'YES',
            defaultValue: _default(fallback, extra ?? '', nullable == 'YES'),
            primaryKey: key == 'PRI',
          ),
      ],
      // The primary key leads, as the Structure view lists it.
      indexes: [
        for (final MapEntry(:key, :value) in [
          ...indexes.entries.where((e) => e.key == 'PRIMARY'),
          ...indexes.entries.where((e) => e.key != 'PRIMARY'),
        ])
          SqlIndexInfo(
            name: key,
            columns: value.cols,
            unique: value.unique,
            primary: key == 'PRIMARY',
            method: value.method,
          ),
      ],
      foreignKeys: [
        for (final MapEntry(:key, :value) in foreign.entries)
          SqlForeignKey(
            name: key,
            columns: [for (final r in value) r[3]!],
            refSchema: value.first[1]!,
            refTable: value.first[2]!,
            refColumns: [for (final r in value) r[4]!],
            onDelete: value.first[5] ?? '',
            onUpdate: value.first[6] ?? '',
          ),
      ],
    );
  }

  /// A default as SQL. MySQL keeps the bare value, which is an expression
  /// only where the column says it is generated; MariaDB keeps SQL, with
  /// the word NULL for none.
  String? _default(String? value, String extra, bool nullable) {
    if (value == null) return null;
    if (_d == SqlDialect.mariadb) {
      return value == 'NULL' && nullable ? null : value;
    }
    return extra.toUpperCase().contains('DEFAULT_GENERATED')
        ? value
        : _d.literal(value);
  }

  @override
  Future<List<SqlResultSet>> run(String sql, {int maxRows = 1000}) async => [
    for (final r in await _client.query(sql)) _set(r, maxRows),
  ];

  @override
  Future<void> runInTransaction(List<String> statements) async {
    if (statements.isEmpty) return;
    await _client.query('START TRANSACTION');
    try {
      for (final statement in statements) {
        await _client.query(statement);
      }
      await _client.query('COMMIT');
    } catch (_) {
      await _client.query('ROLLBACK').catchError((_) => const <MysqlResult>[]);
      rethrow;
    }
  }

  @override
  Future<String> explain(String sql, {bool analyze = false}) async {
    final result = (await _client.query(
      _d.explainStatement(sql, analyze: analyze),
    )).single;
    if (result.columns.length == 1) {
      return [for (final row in result.rows) row.first ?? ''].join('\n');
    }
    return [
      result.columns.join('\t'),
      for (final row in result.rows) row.map((v) => v ?? 'NULL').join('\t'),
    ].join('\n');
  }

  @override
  bool get canCancel => redial != null && credentials != null;

  @override
  Future<void> cancel() async {
    final dial = redial;
    final login = credentials;
    if (dial == null || login == null) return;
    final other = await MysqlClient.connect(
      await dial(),
      user: login.user,
      password: login.password,
    );
    try {
      await other.query('KILL QUERY ${_client.connectionId}');
    } on DbException {
      // The statement may have ended by itself in the meantime.
    } finally {
      await other.close();
    }
  }

  @override
  Future<void> close() => _client.close();
}
