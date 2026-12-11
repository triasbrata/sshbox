import 'dart:convert';

/// One result row as pretty JSON, `{column: value}`, a NULL as null: what
/// Copy JSON puts on the clipboard.
String rowJson(List<String> columns, List<Object?> row) =>
    const JsonEncoder.withIndent('  ').convert({
      for (var c = 0; c < columns.length; c++) columns[c]: row[c],
    });
