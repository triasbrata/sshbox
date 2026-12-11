/// What the SQL editor offers while the user types: keywords, table names,
/// and the columns of the tables the statement reads, an alias (`u.` for
/// `FROM users u`) included. Pure text, no server.
library;

import 'sql_script.dart';

const sqlKeywords = [
  'SELECT',
  'FROM',
  'WHERE',
  'GROUP BY',
  'ORDER BY',
  'HAVING',
  'LIMIT',
  'OFFSET',
  'JOIN',
  'LEFT JOIN',
  'RIGHT JOIN',
  'INNER JOIN',
  'FULL JOIN',
  'CROSS JOIN',
  'ON',
  'AS',
  'AND',
  'OR',
  'NOT',
  'IN',
  'IS NULL',
  'IS NOT NULL',
  'LIKE',
  'BETWEEN',
  'EXISTS',
  'DISTINCT',
  'UNION',
  'UNION ALL',
  'CASE',
  'WHEN',
  'THEN',
  'ELSE',
  'END',
  'ASC',
  'DESC',
  'INSERT INTO',
  'VALUES',
  'UPDATE',
  'SET',
  'DELETE FROM',
  'RETURNING',
  'CREATE TABLE',
  'ALTER TABLE',
  'DROP TABLE',
  'WITH',
  'COUNT',
  'SUM',
  'AVG',
  'MIN',
  'MAX',
  'NULL',
  'TRUE',
  'FALSE',
  'EXPLAIN',
];

/// The word being typed at [offset], and where it starts.
({String word, int start, String? qualifier}) wordAt(String text, int offset) {
  var start = offset;
  while (start > 0 && RegExp(r'[\w$]').hasMatch(text[start - 1])) {
    start--;
  }
  String? qualifier;
  if (start > 0 && text[start - 1] == '.') {
    var q = start - 1;
    while (q > 0 && RegExp(r'[\w$]').hasMatch(text[q - 1])) {
      q--;
    }
    qualifier = text.substring(q, start - 1);
  }
  return (
    word: text.substring(start, offset),
    start: start,
    qualifier: qualifier,
  );
}

/// The tables a statement names, by the name each is known as: `FROM users
/// u` and `JOIN orders AS o` give `u → users` and `o → orders`, and a table
/// without an alias maps from its own name. Schema qualifiers are dropped
/// (`public.users` is `users`); quotes are too.
Map<String, String> aliasesIn(String statement) {
  final out = <String, String>{};
  final re = RegExp(
    r'\b(?:from|join|update|into)\s+((?:[`"\w$]+\.)*[`"\w$]+)'
    r'(?:\s+(?:as\s+)?([`"\w$]+))?',
    caseSensitive: false,
  );
  const stop = {
    'where',
    'on',
    'left',
    'right',
    'inner',
    'full',
    'cross',
    'join',
    'group',
    'order',
    'limit',
    'having',
    'union',
    'set',
    'values',
    'using',
    'returning',
    'select',
    'natural',
    'offset',
    'and',
    'or',
  };
  String bare(String s) => s.replaceAll(RegExp(r'[`"]'), '');
  for (final m in re.allMatches(statement)) {
    final table = bare(m.group(1)!.split('.').last);
    out[table] = table;
    final alias = m.group(2);
    if (alias != null && !stop.contains(alias.toLowerCase())) {
      out[bare(alias)] = table;
    }
  }
  return out;
}

/// What to offer for the word at [offset] in [script]: after `alias.` the
/// columns of that table; otherwise the columns of the statement's tables,
/// then the tables, then the keywords, each starting with what is typed
/// (case aside), at most [limit]. Nothing for an empty word, unless a dot
/// asks.
List<String> suggest(
  String script,
  int offset, {
  required List<String> tables,
  required List<String> Function(String table) columnsOf,
  int limit = 8,
}) {
  final w = wordAt(script, offset);
  final prefix = w.word.toLowerCase();
  final statement = statementAt(script, offset)?.text ?? '';
  final aliases = aliasesIn(statement);
  bool hit(String s) =>
      s.toLowerCase().startsWith(prefix) && s.toLowerCase() != prefix;
  if (w.qualifier != null) {
    final table =
        aliases[w.qualifier!] ??
        tables.where((t) => t == w.qualifier).firstOrNull;
    if (table == null) return const [];
    return [
      for (final c in columnsOf(table))
        if (prefix.isEmpty || hit(c)) c,
    ].take(limit).toList();
  }
  if (prefix.isEmpty) return const [];
  final seen = <String>{};
  final out = <String>[];
  void add(Iterable<String> from) {
    for (final s in from) {
      if (hit(s) && seen.add(s.toLowerCase())) out.add(s);
    }
  }

  for (final t in aliases.values.toSet()) {
    add(columnsOf(t));
  }
  add(tables);
  add(sqlKeywords);
  return out.take(limit).toList();
}
