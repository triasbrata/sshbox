import 'dart:convert';

import 'sql_engine.dart';
import 'wire.dart';

/// A command running on the host: what it wrote, and a way to stop it.
typedef SqliteProcess = ({Future<String> output, void Function() cancel});

/// Starts [command] on the host through `sh`, as an SSH exec channel does.
typedef SqliteExec = Future<SqliteProcess> Function(String command);

/// One value of a `.mode quote` row: null for NULL, otherwise its text.
/// A BLOB is its `X'..'` literal, hex in lower case.
typedef _Cell = String?;

/// SQLite through the `sqlite3` command-line shell on the host, which
/// [exec] reaches over SSH: no tunnel, no port, the database is a file.
///
/// Every call is one `sqlite3` process fed a script. Output is read in the
/// shell's `quote` mode, which keeps each value's type (a string is quoted,
/// a number is not, a BLOB is `x'..'`) and every column of a result even
/// where two share a name.
class SqliteEngine implements SqlEngine {
  SqliteEngine(
    this._exec,
    this.path, {
    this.readOnly = true,
    this.busyTimeout = const Duration(seconds: 5),
    String? tag,
  }) : tag =
           tag ??
           DateTime.now().microsecondsSinceEpoch.toRadixString(36) +
               identityHashCode(Object()).toRadixString(36);

  final SqliteExec _exec;

  /// The database file on the host. `~/` is the login's home.
  final String path;

  /// Opens the file read-only, which refuses every write. Each call is its
  /// own process, so flipping this takes effect at the next one: it is how
  /// a tab's "allow writing" reaches the file.
  bool readOnly;

  /// How long a locked database is waited for.
  final Duration busyTimeout;

  /// Names this connection's processes on the host, so [cancel] can find
  /// them.
  final String tag;

  /// The script's largest size: it goes to the host on the command line,
  /// which Linux limits to 128 KB an argument, in base64.
  static const maxScript = 80 * 1024;

  SqliteProcess? _running;

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  static const _d = SqlDialect.sqlite;

  /// Finds `sqlite3` on the host and opens the file once, so a missing
  /// binary, a missing file or a file that is no database is said at
  /// connect and not at the first query. Throws a [DbException].
  static Future<SqliteEngine> connect(
    SqliteExec exec,
    String path, {
    bool readOnly = true,
    bool create = false,
  }) async {
    if (path.trim().isEmpty) {
      throw const DbException('Pick the SQLite file on the host.');
    }
    final probe = await (await exec(
      "sh -c 'command -v sqlite3 >/dev/null 2>&1 && echo found || echo missing'",
    )).output;
    if (probe.trim() != 'found') {
      throw const DbException(
        'sqlite3 is not installed on the host. Install it there, as '
        '`sudo apt install sqlite3`, `sudo dnf install sqlite`, '
        '`sudo apk add sqlite` or `brew install sqlite`. Jeansh installs '
        'nothing on a host by itself.',
      );
    }
    // A writable sqlite3 makes a file that is not there, and a typo would
    // leave an empty database for a result: refuse it, unless asked to create.
    if (!create) {
      final there = await (await exec(
        "sh -c 'case \"\$1\" in \"~/\"*) f=\"\$HOME/\${1#\\~/}\";; "
        "*) f=\"\$1\";; esac; [ -f \"\$f\" ] && echo yes || echo no' sh "
        '${_sh(path.trim())}',
      )).output;
      if (there.trim() != 'yes') {
        throw DbException('File not found: ${path.trim()}');
      }
    }
    final engine = SqliteEngine(exec, path.trim(), readOnly: readOnly);
    // A shell older than 3.33 has no sqlite_schema, and one older than
    // 3.16 no table-valued pragmas.
    final version = await engine.serverVersion();
    final parts = version.split('.').map(int.tryParse).toList();
    if (parts.length < 2 ||
        parts[0] == null ||
        parts[1] == null ||
        parts[0]! < 3 ||
        (parts[0] == 3 && parts[1]! < 16)) {
      throw DbException(
        'sqlite3 $version on the host is too old: this needs 3.16 or newer.',
      );
    }
    // Some sqlite3 builds open a file only when the first statement reads it:
    // read the schema once, so a file that is no database, or one that is
    // not there, is refused here and not at the first table.
    await engine.run('SELECT count(*) FROM sqlite_master');
    return engine;
  }

  // --- running a script ---

  static String _sh(String s) => "'${s.replaceAll("'", "'\\''")}'";

  /// The command that runs [script] against the file, writing what the
  /// shell printed, then a marker with its exit status, then what it said
  /// on stderr.
  String _command(String script) {
    final bytes = utf8.encode(script);
    if (bytes.length > maxScript) {
      throw DbException(
        'That is too much SQL to send to sqlite3 at once '
        '(${bytes.length ~/ 1024} KB, up to ${maxScript ~/ 1024} KB). '
        'Run it in parts.',
      );
    }
    const body = r'''
d=$(mktemp -d) || exit 97
trap 'rm -rf "$d"' EXIT
case "$2" in "~/"*) db="$HOME/${2#\~/}";; *) db="$2";; esac
printf %s "$1" | base64 -d > "$d/s" || exit 98
sqlite3 $3 -bail "$db" < "$d/s" 2> "$d/e"
rc=$?
printf '\n\036RC:%s\036\n' "$rc"
cat "$d/e"
''';
    return 'sh -c ${_sh(body)} jeansh-sqlite-$tag '
        '${_sh(base64.encode(bytes))} ${_sh(path)} '
        '${_sh(readOnly ? '-readonly' : '')}';
  }

  /// [script] run in one `sqlite3` process: what it printed. Throws the
  /// shell's own error when it stopped.
  Future<String> _execute(String script) async {
    final process = await _exec(_command(script));
    _running = process;
    final String out;
    try {
      out = await process.output;
    } finally {
      if (identical(_running, process)) _running = null;
    }
    final mark = out.lastIndexOf('\u001e');
    final start = mark < 1 ? -1 : out.lastIndexOf('\u001eRC:', mark - 1);
    if (start < 0) {
      throw DbException(
        out.trim().isEmpty
            ? 'sqlite3 gave no answer.'
            : 'sqlite3 answered oddly: ${out.trim()}',
      );
    }
    final rc = int.tryParse(out.substring(start + 4, mark)) ?? 1;
    if (rc != 0) {
      final error = out.substring(mark + 1).trim();
      throw DbException(
        error.isEmpty ? 'sqlite3 stopped with status $rc.' : _clean(error),
      );
    }
    return out.substring(0, start);
  }

  /// [statements] run in one `sqlite3` process: for each, what it printed.
  Future<List<_Segment>> _run(List<String> statements) async {
    final script = StringBuffer()
      ..writeln('.timeout ${busyTimeout.inMilliseconds}')
      ..writeln('PRAGMA foreign_keys = ON;')
      ..writeln('.headers on')
      ..writeln('.mode quote');
    for (final (i, statement) in statements.indexed) {
      script
        ..writeln('.print @@S$i')
        ..writeln(statement)
        ..writeln(';')
        ..writeln('.print @@C')
        ..writeln('SELECT changes() AS c, last_insert_rowid() AS r;');
    }
    return _parse(await _execute(script.toString()));
  }

  /// The shell's own messages name a line of a script the user never saw.
  static String _clean(String error) => error
      .replaceAll(RegExp(r' near line \d+'), '')
      .replaceAllMapped(
        RegExp(r'^(Parse|Runtime) error:? ?', multiLine: true),
        (m) => 'Error: ',
      );

  // --- reading `.mode quote` ---

  /// Rows of a `.mode quote` output, cut at the `@@` marker lines.
  static List<_Segment> _parse(String out) {
    final segments = <_Segment>[];
    _Segment? at;
    var inChanges = false;
    var i = 0;
    while (i < out.length) {
      if (out.startsWith('@@', i)) {
        final end = out.indexOf('\n', i);
        final line = out.substring(i, end < 0 ? out.length : end);
        i = end < 0 ? out.length : end + 1;
        if (line == '@@C') {
          inChanges = true;
        } else if (line.startsWith('@@S')) {
          at = _Segment();
          segments.add(at);
          inChanges = false;
        }
        continue;
      }
      if (out[i] == '\n') {
        i++;
        continue;
      }
      final row = <_Cell>[];
      var finished = false;
      while (!finished && i < out.length) {
        final (cell, next) = _cell(out, i);
        row.add(cell);
        i = next;
        if (i >= out.length) break;
        if (out[i] == ',') {
          i++;
        } else if (out[i] == '\n') {
          i++;
          finished = true;
        } else {
          // Anything else is not a value: the rest of the line is skipped.
          final end = out.indexOf('\n', i);
          i = end < 0 ? out.length : end + 1;
          finished = true;
        }
      }
      if (at == null) continue;
      if (inChanges) {
        // The header, then one row.
        if (at.changes == null && at.changeHeader) {
          at.changes = [for (final c in row) c];
        }
        at.changeHeader = true;
      } else {
        if (at.header == null) {
          at.header = [for (final c in row) c ?? ''];
        } else {
          at.rows.add(row);
        }
      }
    }
    return segments;
  }

  /// The value at [i]: its cell and where it ends.
  static (_Cell, int) _cell(String s, int i) {
    if (s.startsWith("'", i)) return _quoted(s, i);
    if (s.startsWith("unistr('", i)) {
      final (text, end) = _quoted(s, i + 7);
      // Past the closing parenthesis.
      return (_unescape(text ?? ''), end + 1);
    }
    if ((s.startsWith("x'", i) || s.startsWith("X'", i))) {
      final end = s.indexOf("'", i + 2);
      final stop = end < 0 ? s.length : end + 1;
      // One spelling whatever the CLI's version: SQLite's own X'..', its hex
      // in lower case.
      final lit = s.substring(i, stop);
      return ("X'${lit.substring(2, lit.length - 1).toLowerCase()}'", stop);
    }
    var j = i;
    while (j < s.length && s[j] != ',' && s[j] != '\n') {
      j++;
    }
    final token = s.substring(i, j);
    return (token == 'NULL' ? null : token, j);
  }

  static (_Cell, int) _quoted(String s, int i) {
    final b = StringBuffer();
    var j = i + 1;
    while (j < s.length) {
      if (s[j] == "'") {
        if (j + 1 < s.length && s[j + 1] == "'") {
          b.write("'");
          j += 2;
          continue;
        }
        return (b.toString(), j + 1);
      }
      b.write(s[j]);
      j++;
    }
    return (b.toString(), j);
  }

  /// What `unistr()` reads: `\\`, `\uXXXX`, `\UXXXXXXXX` and `\XXXX`.
  static String _unescape(String s) {
    final b = StringBuffer();
    var i = 0;
    while (i < s.length) {
      if (s[i] != r'\' || i + 1 >= s.length) {
        b.write(s[i++]);
        continue;
      }
      final n = s[i + 1];
      int? code;
      var width = 0;
      if (n == r'\') {
        b.write(r'\');
        i += 2;
        continue;
      } else if (n == 'u') {
        width = 4;
        code = int.tryParse(
          s.substring(i + 2, _min(i + 6, s.length)),
          radix: 16,
        );
        i += 2;
      } else if (n == 'U') {
        width = 8;
        code = int.tryParse(
          s.substring(i + 2, _min(i + 10, s.length)),
          radix: 16,
        );
        i += 2;
      } else {
        width = 4;
        code = int.tryParse(
          s.substring(i + 1, _min(i + 5, s.length)),
          radix: 16,
        );
        i += 1;
      }
      if (code == null) {
        b.write(r'\');
        continue;
      }
      b.writeCharCode(code);
      i += width;
    }
    return b.toString();
  }

  static int _min(int a, int b) => a < b ? a : b;

  /// A value for the grid: a string as itself, a number as written.
  static String? _show(_Cell c) => c;

  // --- the interface ---

  @override
  Future<String> serverVersion() async =>
      (await _run(['SELECT sqlite_version()'])).single.rows.single.single ?? '';

  @override
  Future<List<String>> schemas() async => ['main'];

  @override
  Future<List<SqlRelation>> relations({String? schema}) async {
    if (schema != null && schema != 'main') return [];
    final seg = (await _run([
      'SELECT name, type FROM sqlite_master WHERE type IN (\'table\', \'view\') '
          'ORDER BY name',
    ])).single;
    final names = [for (final [name, type] in seg.rows) (name!, type!)];
    // sqlite_stat1 exists once ANALYZE has run. Its stat starts with the
    // table's row count.
    final estimates = <String, int>{};
    if (names.any((n) => n.$1 == 'sqlite_stat1')) {
      for (final [table, stat] in (await _run([
        'SELECT tbl, stat FROM sqlite_stat1',
      ])).single.rows) {
        final count = int.tryParse((stat ?? '').split(' ').first);
        if (count != null && table != null) {
          final old = estimates[table];
          if (old == null || count > old) estimates[table] = count;
        }
      }
    }
    return [
      for (final (name, type) in names)
        if (!name.startsWith('sqlite_'))
          SqlRelation(
            schema: 'main',
            name: name,
            kind: type == 'view' ? SqlRelationKind.view : SqlRelationKind.table,
            rowEstimate: estimates[name],
          ),
    ];
  }

  @override
  Future<SqlTableInfo> describe(String schema, String table) async {
    final t = _d.literal(table);
    final [
      columns,
      indexes,
      foreign,
    ] = await _run([
      'SELECT name, type, "notnull", dflt_value, pk '
          'FROM pragma_table_info($t) ORDER BY cid',
      'SELECT il.name, il."unique", il.origin, ii.name '
          'FROM pragma_index_list($t) il '
          'LEFT JOIN pragma_index_info(il.name) ii '
          'ORDER BY il.seq, ii.seqno',
      'SELECT id, "table", "from", "to", on_update, on_delete '
          'FROM pragma_foreign_key_list($t) ORDER BY id, seq',
    ]).then(
      (s) =>
          s.length == 3 ? s : throw const DbException('Structure unreadable.'),
    );

    final byIndex =
        <String, ({bool unique, bool primary, List<String> cols})>{};
    for (final [name, unique, origin, column] in indexes.rows) {
      final entry = byIndex.putIfAbsent(
        name!,
        () => (
          unique: unique == '1',
          primary: origin == "'pk'" || origin == 'pk',
          cols: <String>[],
        ),
      );
      if (column != null) entry.cols.add(column);
    }
    final byForeign = <String, List<List<_Cell>>>{};
    for (final row in foreign.rows) {
      (byForeign[row[0]!] ??= []).add(row);
    }
    // A key with no named column refers to the other table's primary key.
    final targets = <String, List<String>>{};
    for (final rows in byForeign.values) {
      final ref = rows.first[1]!;
      if (rows.any((r) => r[3] == null) && !targets.containsKey(ref)) {
        final info = (await _run([
          'SELECT name FROM pragma_table_info(${_d.literal(ref)}) '
              'WHERE pk > 0 ORDER BY pk',
        ])).single;
        targets[ref] = [for (final r in info.rows) r[0]!];
      }
    }
    return SqlTableInfo(
      schema: 'main',
      name: table,
      columns: [
        for (final [name, type, notNull, fallback, pk] in columns.rows)
          SqlColumnInfo(
            name: name!,
            type: type ?? '',
            nullable: notNull != '1',
            defaultValue: fallback,
            primaryKey: (int.tryParse(pk ?? '') ?? 0) > 0,
          ),
      ],
      indexes: [
        for (final MapEntry(:key, :value) in byIndex.entries)
          SqlIndexInfo(
            name: key,
            columns: value.cols,
            unique: value.unique,
            primary: value.primary,
          ),
      ],
      foreignKeys: [
        for (final MapEntry(:value) in byForeign.entries)
          SqlForeignKey(
            name: 'fk_${table}_${value.first[0]}',
            columns: [for (final r in value) r[2]!],
            refSchema: 'main',
            refTable: value.first[1]!,
            refColumns: value.any((r) => r[3] == null)
                ? targets[value.first[1]!] ?? const []
                : [for (final r in value) r[3]!],
            onUpdate: value.first[4] ?? '',
            onDelete: value.first[5] ?? '',
          ),
      ],
    );
  }

  /// Whether [statement] hands rows back: its first word says so.
  static bool _reads(String statement) => RegExp(
    r'^\s*(?:(?:--[^\n]*\n|/\*[\s\S]*?\*/|\s)*)(select|with|values|pragma|explain)\b',
    caseSensitive: false,
  ).hasMatch(statement);

  @override
  Future<List<SqlResultSet>> run(String sql, {int maxRows = 1000}) async {
    final statements = splitSqlStatements(sql);
    if (statements.isEmpty) {
      return const [SqlResultSet(note: 'Nothing to run.')];
    }
    final segments = await _run(statements);
    final results = <SqlResultSet>[];
    for (final (i, seg) in segments.indexed) {
      var header = seg.header;
      if (header == null && _reads(statements[i])) {
        // A shell prints no header for a result with no rows: ask a
        // temporary view of the statement for its columns.
        header = await _columnsOf(statements[i]);
      }
      if (header != null) {
        final truncated = seg.rows.length > maxRows;
        results.add(
          SqlResultSet(
            columns: header,
            rows: [
              for (final row in seg.rows.take(maxRows))
                [for (final c in row) _show(c)],
            ],
            note: 'SELECT ${truncated ? maxRows : seg.rows.length}',
            truncated: truncated,
          ),
        );
      } else {
        final changed = int.tryParse(seg.changes?.firstOrNull ?? '') ?? 0;
        final rowId = int.tryParse(seg.changes?.lastOrNull ?? '');
        final write = RegExp(
          r'^\s*(insert|replace|update|delete)\b',
          caseSensitive: false,
        ).hasMatch(statements[i]);
        results.add(
          SqlResultSet(
            affected: write ? changed : 0,
            note: write
                ? 'OK, $changed row${changed == 1 ? '' : 's'} affected'
                : 'OK',
            insertId:
                write &&
                    RegExp(
                      r'^\s*(insert|replace)\b',
                      caseSensitive: false,
                    ).hasMatch(statements[i])
                ? rowId
                : null,
          ),
        );
      }
    }
    return results;
  }

  Future<List<String>?> _columnsOf(String statement) async {
    try {
      final name = '_jeansh_cols_$tag';
      final seg = (await _run([
        'CREATE TEMP VIEW "$name" AS $statement',
        'SELECT name FROM pragma_table_info(\'$name\') ORDER BY cid',
        'DROP VIEW "$name"',
      ]))[1];
      return [for (final r in seg.rows) r[0] ?? ''];
    } on DbException {
      return null;
    }
  }

  @override
  Future<void> runInTransaction(List<String> statements) async {
    if (statements.isEmpty) return;
    // -bail stops at the first refusal and the process ends, which rolls
    // the open transaction back. The statements go as given, not split.
    final script = StringBuffer()
      ..writeln('.timeout ${busyTimeout.inMilliseconds}')
      ..writeln('PRAGMA foreign_keys = ON;');
    for (final statement in ['BEGIN', ...statements, 'COMMIT']) {
      script.writeln(
        statement.trimRight().endsWith(';') ? statement : '$statement\n;',
      );
    }
    await _execute(script.toString());
  }

  @override
  Future<String> explain(String sql, {bool analyze = false}) async {
    // The shell draws a query plan as a tree of its own, which is the text
    // to show.
    final statement = splitSqlStatements(sql).firstOrNull ?? sql;
    final out = await _execute(
      '.timeout ${busyTimeout.inMilliseconds}\n'
      '${_d.explainStatement(statement)}\n;\n',
    );
    return out.trim();
  }

  @override
  bool get canCancel => true;

  @override
  Future<void> cancel() async {
    final process = _running;
    if (process == null) return;
    process.cancel();
    // Closing the channel does not stop a process that is not writing;
    // best effort: the shell's own children are asked to end.
    try {
      await (await _exec(
        'for p in \$(pgrep -u "\$(id -u)" -f \'[j]eansh-sqlite-$tag\'); do '
        'pkill -P "\$p" 2>/dev/null; kill "\$p" 2>/dev/null; done; true',
      )).output;
    } catch (_) {}
  }

  @override
  Future<void> close() async {}
}

class _Segment {
  List<String>? header;
  final rows = <List<_Cell>>[];
  List<_Cell>? changes;
  bool changeHeader = false;
}
