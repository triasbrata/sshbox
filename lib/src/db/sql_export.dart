import 'dart:convert';

import 'sql_engine.dart';

/// How a result leaves the app.
enum SqlExportFormat {
  csv('CSV', 'csv'),
  json('JSON', 'json'),
  insert('SQL INSERT', 'sql');

  const SqlExportFormat(this.label, this.extension);
  final String label;
  final String extension;
}

/// RFC 4180: a field with a comma, quote or line break is quoted, a quote
/// doubled. NULL is an empty field. A leading `=`, `+`, `-` or `@` is
/// prefixed with `'` so a spreadsheet does not run it as a formula.
String exportCsv(List<String> columns, List<List<String?>> rows) {
  String field(String? v) {
    if (v == null) return '';
    var s = v;
    if (s.isNotEmpty && '=+-@'.contains(s[0]) && double.tryParse(s) == null) {
      s = "'$s";
    }
    return s.contains(RegExp('[",\r\n]')) ? '"${s.replaceAll('"', '""')}"' : s;
  }

  return [
    columns.map(field).join(','),
    for (final r in rows) r.map(field).join(','),
  ].join('\r\n');
}

/// A JSON array of objects, a NULL as null; values stay the text the server
/// gave, except that none are guessed into numbers.
String exportJson(List<String> columns, List<List<String?>> rows) =>
    const JsonEncoder.withIndent('  ').convert([
      for (final r in rows)
        {for (var c = 0; c < columns.length; c++) columns[c]: r[c]},
    ]);

/// One `INSERT` for each row into [table] (already qualified), written the
/// way [d] reads it.
String exportInserts(
  SqlDialect d,
  String table,
  List<String> columns,
  List<List<String?>> rows,
) {
  final cols = columns.map(d.quote).join(', ');
  return [
    for (final r in rows)
      'INSERT INTO $table ($cols) VALUES '
          '(${r.map((v) => v == null ? 'NULL' : d.literal(v)).join(', ')});',
  ].join('\n');
}

String export(
  SqlExportFormat f,
  SqlDialect d,
  String table,
  SqlResultSet set,
) => switch (f) {
  SqlExportFormat.csv => exportCsv(set.columns, set.rows),
  SqlExportFormat.json => exportJson(set.columns, set.rows),
  SqlExportFormat.insert => exportInserts(d, table, set.columns, set.rows),
};
