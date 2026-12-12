import 'risk.dart';

enum _T { word, ident, str, num, punct }

class _Tok {
  const _Tok(this.type, this.text, [this.spelling]);
  final _T type;

  /// A word as written, for names shown to the user.
  final String? spelling;

  /// Words are upper-cased; identifiers and strings keep their text.
  final String text;

  bool isWord(String w) => type == _T.word && text == w;
  bool get isOpen => type == _T.punct && text == '(';
  bool get isClose => type == _T.punct && text == ')';
}

class _Lexed {
  _Lexed(this.statements, this.incomplete);
  final List<List<_Tok>> statements;

  /// A string, comment or quoted name never ended.
  final bool incomplete;
}

bool _wordStart(int c) =>
    (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c > 127;
bool _wordChar(int c) => _wordStart(c) || (c >= 48 && c <= 57) || c == 36;
bool _digit(int c) => c >= 48 && c <= 57;
bool _space(int c) => c == 32 || (c >= 9 && c <= 13);

/// Splits [sql] into statements of tokens, dropping comments and string
/// bodies, the way the server reads them. MySQL's `/*! ... */` is code.
_Lexed _lex(String sql, SqlDialect d) {
  final statements = <List<_Tok>>[];
  var current = <_Tok>[];
  var incomplete = false;

  void run(String s) {
    var i = 0;
    final n = s.length;
    void add(_Tok t) => current.add(t);
    while (i < n) {
      final c = s.codeUnitAt(i);
      if (_space(c)) {
        i++;
        continue;
      }
      // -- comments. MySQL wants a space after the dashes.
      if (c == 45 && i + 1 < n && s.codeUnitAt(i + 1) == 45) {
        final ok =
            d != SqlDialect.mysql ||
            i + 2 >= n ||
            _space(s.codeUnitAt(i + 2)) ||
            s.codeUnitAt(i + 2) < 32;
        if (ok) {
          while (i < n && s.codeUnitAt(i) != 10) {
            i++;
          }
          continue;
        }
      }
      if (c == 35 && d == SqlDialect.mysql) {
        while (i < n && s.codeUnitAt(i) != 10) {
          i++;
        }
        continue;
      }
      if (c == 47 && i + 1 < n && s.codeUnitAt(i + 1) == 42) {
        // MySQL and MariaDB run the body of /*! ... */ and /*M! ... */.
        final executable =
            d == SqlDialect.mysql &&
            i + 2 < n &&
            (s[i + 2] == '!' ||
                (s[i + 2] == 'M' && i + 3 < n && s[i + 3] == '!'));
        if (d == SqlDialect.postgres) {
          var depth = 1;
          i += 2;
          while (i < n && depth > 0) {
            if (s.startsWith('/*', i)) {
              depth++;
              i += 2;
            } else if (s.startsWith('*/', i)) {
              depth--;
              i += 2;
            } else {
              i++;
            }
          }
          if (depth > 0) incomplete = true;
          continue;
        }
        final end = s.indexOf('*/', i + 2);
        if (end < 0) {
          incomplete = true;
          i = n;
          continue;
        }
        if (executable) {
          var start = i + (s[i + 2] == 'M' ? 4 : 3);
          while (start < end && _digit(s.codeUnitAt(start))) {
            start++;
          }
          run(s.substring(start, end));
        }
        i = end + 2;
        continue;
      }
      if (c == 59) {
        if (current.isNotEmpty) statements.add(current);
        current = <_Tok>[];
        i++;
        continue;
      }
      if (c == 39) {
        // Single quotes. Backslash escapes in MySQL and in PostgreSQL E''.
        final prev = i > 0 ? s.codeUnitAt(i - 1) : 0;
        final before = i > 1 ? s.codeUnitAt(i - 2) : 0;
        final eString =
            d == SqlDialect.postgres &&
            (prev == 69 || prev == 101) &&
            !_wordChar(before);
        final backslash = d == SqlDialect.mysql || eString;
        i++;
        var closed = false;
        while (i < n) {
          final x = s.codeUnitAt(i);
          if (backslash && x == 92) {
            i += 2;
            continue;
          }
          if (x == 39) {
            if (i + 1 < n && s.codeUnitAt(i + 1) == 39) {
              i += 2;
              continue;
            }
            closed = true;
            i++;
            break;
          }
          i++;
        }
        if (!closed) incomplete = true;
        add(const _Tok(_T.str, ''));
        continue;
      }
      if (c == 34 || c == 96) {
        // "x" is a name in PostgreSQL and SQLite, a string in MySQL.
        final q = c;
        final isString = q == 34 && d == SqlDialect.mysql;
        final buf = StringBuffer();
        i++;
        var closed = false;
        while (i < n) {
          final x = s.codeUnitAt(i);
          if (isString && x == 92) {
            i += 2;
            continue;
          }
          if (x == q) {
            if (i + 1 < n && s.codeUnitAt(i + 1) == q) {
              buf.writeCharCode(q);
              i += 2;
              continue;
            }
            closed = true;
            i++;
            break;
          }
          buf.writeCharCode(x);
          i++;
        }
        if (!closed) incomplete = true;
        add(_Tok(isString ? _T.str : _T.ident, isString ? '' : '$buf'));
        continue;
      }
      if (c == 91 && d == SqlDialect.sqlite) {
        final p = current.isEmpty ? null : current.last;
        final afterValue =
            p != null &&
            ((p.type == _T.word && !_beforeName.contains(p.text)) ||
                p.type == _T.ident ||
                p.type == _T.str ||
                p.isClose ||
                p.text == ']');
        if (!afterValue) {
          final end = s.indexOf(']', i + 1);
          if (end < 0) {
            incomplete = true;
            i = n;
            continue;
          }
          add(_Tok(_T.ident, s.substring(i + 1, end)));
          i = end + 1;
          continue;
        }
      }
      if (c == 36 && d == SqlDialect.postgres) {
        // $tag$ ... $tag$
        final prev = i > 0 ? s.codeUnitAt(i - 1) : 0;
        if (!_wordChar(prev)) {
          var j = i + 1;
          while (j < n && _wordChar(s.codeUnitAt(j)) && s[j] != r'$') {
            j++;
          }
          if (j < n &&
              s[j] == r'$' &&
              (j == i + 1 || !_digit(s.codeUnitAt(i + 1)))) {
            final tag = s.substring(i, j + 1);
            final end = s.indexOf(tag, j + 1);
            if (end < 0) {
              incomplete = true;
              i = n;
            } else {
              i = end + tag.length;
            }
            add(const _Tok(_T.str, ''));
            continue;
          }
        }
      }
      if (_wordStart(c)) {
        var j = i + 1;
        while (j < n && _wordChar(s.codeUnitAt(j))) {
          j++;
        }
        add(_Tok(_T.word, s.substring(i, j).toUpperCase(), s.substring(i, j)));
        i = j;
        continue;
      }
      if (_digit(c)) {
        var j = i + 1;
        while (j < n && (_wordChar(s.codeUnitAt(j)) || s[j] == '.')) {
          j++;
        }
        add(_Tok(_T.num, s.substring(i, j)));
        i = j;
        continue;
      }
      add(_Tok(_T.punct, s[i]));
      i++;
    }
  }

  run(sql);
  if (current.isNotEmpty) statements.add(current);
  return _Lexed(statements, incomplete);
}

String _spell(_Tok t) => t.spelling ?? t.text;

const _sideEffectFunctions = {
  'NEXTVAL',
  'SETVAL',
  'PG_TERMINATE_BACKEND',
  'PG_CANCEL_BACKEND',
  'PG_RELOAD_CONF',
  'PG_ROTATE_LOGFILE',
  'SET_CONFIG',
  'LO_IMPORT',
  'LO_EXPORT',
  'LO_UNLINK',
  'LO_CREATE',
  'DBLINK_EXEC',
  'PG_DROP_REPLICATION_SLOT',
  'PG_CREATE_RESTORE_POINT',
  'PG_SWITCH_WAL',
  'PG_ADVISORY_UNLOCK_ALL',
  'LOAD_EXTENSION',
  'GET_LOCK',
  'RELEASE_LOCK',
  'SLEEP_AND_WRITE',
};

/// Words after which `[x]` is a quoted name in SQLite, not a subscript.
const _beforeName = {
  'SELECT',
  'FROM',
  'WHERE',
  'BY',
  'AND',
  'OR',
  'ON',
  'JOIN',
  'SET',
  'INTO',
  'TABLE',
  'AS',
  'DISTINCT',
  'UPDATE',
  'HAVING',
  'THEN',
  'ELSE',
  'WHEN',
  'CASE',
  'NOT',
  'IN',
  'INDEX',
  'VIEW',
};

const _readPragmas = {
  'TABLE_INFO',
  'TABLE_XINFO',
  'TABLE_LIST',
  'INDEX_LIST',
  'INDEX_INFO',
  'INDEX_XINFO',
  'FOREIGN_KEY_LIST',
  'DATABASE_LIST',
  'COLLATION_LIST',
  'FUNCTION_LIST',
  'PRAGMA_LIST',
  'MODULE_LIST',
  'COMPILE_OPTIONS',
  'INTEGRITY_CHECK',
  'QUICK_CHECK',
  'FOREIGN_KEY_CHECK',
  'DATA_VERSION',
};

const _dropTypeSkips = {
  'TEMPORARY',
  'TEMP',
  'MATERIALIZED',
  'FOREIGN',
  'UNIQUE',
  'PUBLIC',
  'PRIVATE',
  'AGGREGATE',
  'UNLOGGED',
};

/// Reads `a`, `a.b` or `"a"."b"` at [i]; returns the dotted name and the
/// index after it, or null when no name is there.
(String, int)? _readName(List<_Tok> t, int i) {
  if (i >= t.length) return null;
  final parts = <String>[];
  var j = i;
  while (j < t.length && (t[j].type == _T.word || t[j].type == _T.ident)) {
    parts.add(_spell(t[j]));
    j++;
    if (j + 1 < t.length && t[j].text == '.' && t[j].type == _T.punct) {
      j++;
      continue;
    }
    break;
  }
  if (parts.isEmpty) return null;
  return (parts.join('.'), j);
}

List<String> _readNames(List<_Tok> t, int i) {
  final out = <String>[];
  var j = i;
  while (true) {
    final r = _readName(t, j);
    if (r == null) break;
    out.add(r.$1);
    j = r.$2;
    // skip a signature such as f(int, text)
    if (j < t.length && t[j].isOpen) {
      var depth = 0;
      while (j < t.length) {
        if (t[j].isOpen) depth++;
        if (t[j].isClose) {
          depth--;
          if (depth == 0) {
            j++;
            break;
          }
        }
        j++;
      }
    }
    if (j < t.length && t[j].type == _T.punct && t[j].text == ',') {
      j++;
      continue;
    }
    break;
  }
  return out;
}

/// What one statement is, and what it destroys.
class _Stmt {
  _Stmt(this.risk, {this.targets = const [], this.unclassified = false});
  final CommandRisk risk;
  final List<DestructiveTarget> targets;
  final bool unclassified;
}

_Stmt _read() => _Stmt(CommandRisk.read);
_Stmt _data() => _Stmt(CommandRisk.data);
_Stmt _ddl() => _Stmt(CommandRisk.ddl);
_Stmt _unknown() => _Stmt(CommandRisk.data, unclassified: true);

bool _isDmlAt(List<_Tok> t, int i) {
  final w = t[i];
  if (w.type != _T.word) return false;
  final next = i + 1 < t.length ? t[i + 1] : null;
  final prev = i > 0 ? t[i - 1] : null;
  switch (w.text) {
    case 'INSERT':
      return next != null && next.isWord('INTO');
    case 'DELETE':
      return next != null && next.isWord('FROM');
    case 'MERGE':
      return next != null && next.isWord('INTO');
    case 'UPDATE':
      if (prev != null && (prev.isWord('FOR') || prev.isWord('KEY'))) {
        return false;
      }
      return next != null &&
          !next.isOpen &&
          (next.type == _T.word || next.type == _T.ident);
    case 'TRUNCATE':
      return next != null && !next.isOpen;
  }
  return false;
}

/// Where the clause part of a statement that starts at [start] ends: the
/// close paren of a CTE, or the end of the statement.
int _scopeEnd(List<_Tok> t, int start) {
  var depth = 0;
  for (var i = start; i < t.length; i++) {
    if (t[i].isOpen) depth++;
    if (t[i].isClose) {
      if (depth == 0) return i;
      depth--;
    }
  }
  return t.length;
}

bool _tautology(List<_Tok> t, int from, int end) {
  // WHERE TRUE / WHERE 1 = 1 / WHERE '1' = '1', then nothing but the tail.
  final body = <_Tok>[];
  for (var i = from; i < end; i++) {
    if (t[i].isWord('RETURNING') ||
        t[i].isWord('ORDER') ||
        t[i].isWord('LIMIT')) {
      break;
    }
    body.add(t[i]);
  }
  if (body.length == 1 && body[0].isWord('TRUE')) return true;
  if (body.length == 1 && body[0].type == _T.num && body[0].text == '1') {
    return true;
  }
  if (body.length == 3 &&
      body[1].text == '=' &&
      body[0].type == body[2].type &&
      body[0].text == body[2].text &&
      (body[0].type == _T.num || body[0].type == _T.str)) {
    return true;
  }
  return false;
}

_Stmt _dmlAt(List<_Tok> t, int i) {
  final verb = t[i].text;
  final end = _scopeEnd(t, i);
  if (verb == 'TRUNCATE') {
    var j = i + 1;
    while (j < t.length && (t[j].isWord('TABLE') || t[j].isWord('ONLY'))) {
      j++;
    }
    final names = _readNames(t, j);
    return _Stmt(
      CommandRisk.destructive,
      targets: [
        for (final n in names.isEmpty ? ['table'] : names)
          DestructiveTarget(n, 'TRUNCATE'),
      ],
    );
  }
  if (verb != 'UPDATE' && verb != 'DELETE') return _data();
  var depth = 0;
  var whereAt = -1;
  for (var j = i + 1; j < end; j++) {
    if (t[j].isOpen) depth++;
    if (t[j].isClose) depth--;
    if (depth == 0 && t[j].isWord('WHERE')) {
      whereAt = j;
      break;
    }
    // A second statement keyword at depth 0 ends this one's clauses.
    if (depth == 0 &&
        j > i + 1 &&
        t[j].type == _T.word &&
        (t[j].text == 'RETURNING')) {
      break;
    }
  }
  if (whereAt >= 0 && !_tautology(t, whereAt + 1, end)) return _data();
  // The table: after UPDATE [ONLY|LOW_PRIORITY|IGNORE|OR x], after DELETE FROM [ONLY].
  var j = i + 1;
  if (verb == 'DELETE') j++; // FROM
  while (j < t.length &&
      t[j].type == _T.word &&
      const {'ONLY', 'LOW_PRIORITY', 'IGNORE', 'QUICK'}.contains(t[j].text)) {
    j++;
  }
  if (j < t.length && t[j].isWord('OR') && verb == 'UPDATE') j += 2;
  final name = _readName(t, j)?.$1 ?? 'table';
  return _Stmt(
    CommandRisk.destructive,
    targets: [
      DestructiveTarget(
        name,
        whereAt >= 0
            ? '$verb with a WHERE that matches everything'
            : '$verb without WHERE',
      ),
    ],
  );
}

_Stmt _worse(_Stmt a, _Stmt b) {
  final risk = CommandRisk.max(a.risk, b.risk);
  return _Stmt(
    risk,
    targets: [...a.targets, ...b.targets],
    unclassified: a.unclassified || b.unclassified,
  );
}

/// A SELECT-shaped statement, or a WITH: read, unless a data-changing
/// statement hides in a CTE, or the SELECT writes.
_Stmt _selectLike(List<_Tok> t, SqlDialect d) {
  var out = _read();
  for (var i = 0; i < t.length; i++) {
    final w = t[i];
    if (w.type != _T.word) continue;
    if (_isDmlAt(t, i)) {
      out = _worse(out, _dmlAt(t, i));
    } else if (w.text == 'INTO' && i > 0) {
      // SELECT ... INTO: a table in PostgreSQL, a file or variable in MySQL.
      final next = i + 1 < t.length ? t[i + 1] : null;
      final hasInsertBefore = t.take(i).any((x) => x.isWord('INSERT'));
      if (!hasInsertBefore && next != null) {
        if (d == SqlDialect.mysql) {
          if (next.isWord('OUTFILE') || next.isWord('DUMPFILE')) {
            out = _worse(out, _data());
          }
        } else if (d == SqlDialect.postgres) {
          out = _worse(out, _ddl());
        }
      }
    } else if (_sideEffectFunctions.contains(w.text) &&
        i + 1 < t.length &&
        t[i + 1].isOpen) {
      out = _worse(out, _data());
    }
  }
  return out;
}

_Stmt _explain(List<_Tok> t, SqlDialect d) {
  var i = 1;
  var analyze = false;
  if (i < t.length && t[i].isOpen) {
    var depth = 0;
    while (i < t.length) {
      if (t[i].isOpen) depth++;
      if (t[i].isWord('ANALYZE') || t[i].isWord('ANALYSE')) analyze = true;
      if (t[i].isClose) {
        depth--;
        if (depth == 0) {
          i++;
          break;
        }
      }
      i++;
    }
  } else {
    while (i < t.length &&
        t[i].type == _T.word &&
        const {
          'ANALYZE',
          'ANALYSE',
          'VERBOSE',
          'EXTENDED',
          'PARTITIONS',
          'FORMAT',
          'QUERY',
          'PLAN',
        }.contains(t[i].text)) {
      if (t[i].text == 'ANALYZE' || t[i].text == 'ANALYSE') analyze = true;
      if (t[i].text == 'FORMAT') i++; // FORMAT = x / FORMAT x
      i++;
      if (i < t.length && t[i].text == '=') i += 2;
    }
  }
  if (!analyze) return _read();
  if (i >= t.length) return _read();
  return _stmt(t.sublist(i), d);
}

_Stmt _stmt(List<_Tok> t, SqlDialect d) {
  var s = t;
  // (SELECT ...) UNION ...
  while (s.isNotEmpty && s.first.isOpen) {
    s = s.sublist(1);
  }
  if (s.isEmpty) return _read();
  final first = s.first;
  if (first.type != _T.word) return _unknown();
  switch (first.text) {
    case 'SELECT':
    case 'VALUES':
    case 'TABLE':
    case 'WITH':
      return _selectLike(s, d);
    case 'SHOW':
    case 'DESCRIBE':
    case 'DESC':
    case 'HELP':
      return _read();
    case 'EXPLAIN':
      return _explain(s, d);
    case 'PRAGMA':
      if (d != SqlDialect.sqlite) return _unknown();
      final name = s.length > 1 ? (_readName(s, 1)?.$1 ?? '') : '';
      final bare = name.contains('.') ? name.split('.').last : name;
      final hasAssign = s.any((x) => x.text == '=');
      final hasCall =
          s.length > 2 && s[s.length > 3 && s[2].text == '.' ? 3 : 2].isOpen;
      if (hasAssign) return _data();
      if (!hasCall) return _read();
      return _readPragmas.contains(bare.toUpperCase()) ? _read() : _data();
    case 'BEGIN':
    case 'START':
    case 'COMMIT':
    case 'END':
    case 'ROLLBACK':
    case 'ABORT':
    case 'SAVEPOINT':
    case 'RELEASE':
    case 'USE':
    case 'RESET':
    case 'DEALLOCATE':
    case 'LISTEN':
    case 'UNLISTEN':
    case 'CLOSE':
    case 'FETCH':
    case 'DECLARE':
    case 'UNLOCK':
      return _read();
    case 'SET':
      var risk = CommandRisk.read;
      for (var i = 1; i < s.length; i++) {
        final w = s[i];
        if (w.type != _T.word) continue;
        if (w.text.contains('READ_ONLY') ||
            w.text == 'ROLE' ||
            w.text == 'AUTHORIZATION' ||
            w.text == 'SESSION_REPLICATION_ROLE' ||
            w.text == 'SQL_LOG_BIN' ||
            (w.text == 'READ' &&
                i + 1 < s.length &&
                s[i + 1].isWord('WRITE'))) {
          risk = CommandRisk.max(risk, CommandRisk.data);
        }
        if ((w.text == 'GLOBAL' || w.text == 'PERSIST') && i == 1) {
          risk = CommandRisk.max(risk, CommandRisk.ddl);
        }
      }
      return _Stmt(risk);
    case 'INSERT':
    case 'REPLACE':
    case 'UPSERT':
    case 'MERGE':
    case 'LOAD':
    case 'COPY':
    case 'CALL':
    case 'DO':
    case 'EXEC':
    case 'EXECUTE':
    case 'PREPARE':
    case 'LOCK':
    case 'IMPORT':
      if (first.text == 'MERGE' || first.text == 'INSERT') {
        // INSERT ... or MERGE: no destructive reading, but a CTE-less
        // statement may hold a SELECT-side effect.
        return _data();
      }
      return _data();
    case 'UPDATE':
    case 'DELETE':
    case 'TRUNCATE':
      return _dmlAt(s, 0);
    case 'DROP':
      return _drop(s);
    case 'ALTER':
      return _alter(s);
    case 'CREATE':
    case 'RENAME':
    case 'GRANT':
    case 'REVOKE':
    case 'COMMENT':
    case 'REINDEX':
    case 'CLUSTER':
    case 'VACUUM':
    case 'ANALYZE':
    case 'REFRESH':
    case 'ATTACH':
    case 'DETACH':
    case 'OPTIMIZE':
    case 'REPAIR':
    case 'SECURITY':
    case 'DISCARD':
      return _ddl();
  }
  return _unknown();
}

_Stmt _drop(List<_Tok> t) {
  var i = 1;
  while (i < t.length &&
      t[i].type == _T.word &&
      _dropTypeSkips.contains(t[i].text)) {
    i++;
  }
  final type = i < t.length && t[i].type == _T.word ? t[i].text : 'OBJECT';
  i++;
  while (i < t.length &&
      (t[i].isWord('IF') ||
          t[i].isWord('EXISTS') ||
          t[i].isWord('CONCURRENTLY'))) {
    i++;
  }
  final names = _readNames(t, i);
  return _Stmt(
    CommandRisk.destructive,
    targets: [
      for (final n in names.isEmpty ? [type.toLowerCase()] : names)
        DestructiveTarget(n, 'DROP $type'),
    ],
  );
}

_Stmt _alter(List<_Tok> t) {
  var depth = 0;
  for (var i = 1; i < t.length; i++) {
    if (t[i].isOpen) depth++;
    if (t[i].isClose) depth--;
    if (depth == 0 && t[i].isWord('DROP')) {
      final next = i + 1 < t.length ? t[i + 1] : null;
      if (next != null &&
          next.type == _T.word &&
          const {
            'DEFAULT',
            'NOT',
            'IDENTITY',
            'EXPRESSION',
            'GENERATED',
          }.contains(next.text)) {
        continue;
      }
      var j = i + 1;
      var what = 'ALTER TABLE ... DROP';
      if (j < t.length &&
          t[j].type == _T.word &&
          const {
            'COLUMN',
            'CONSTRAINT',
            'INDEX',
            'KEY',
            'PRIMARY',
            'FOREIGN',
            'CHECK',
            'PARTITION',
          }.contains(t[j].text)) {
        what = 'ALTER TABLE ... DROP ${t[j].text}';
        j++;
      }
      while (j < t.length && (t[j].isWord('IF') || t[j].isWord('EXISTS'))) {
        j++;
      }
      var name = _readName(t, j)?.$1;
      if (name == null) {
        // the table
        var k = 1;
        while (k < t.length &&
            t[k].type == _T.word &&
            const {'TABLE', 'ONLY', 'IF', 'EXISTS'}.contains(t[k].text)) {
          k++;
        }
        name = _readName(t, k)?.$1 ?? 'table';
      }
      return _Stmt(
        CommandRisk.destructive,
        targets: [DestructiveTarget(name, what)],
      );
    }
  }
  return _ddl();
}

/// Classifies SQL text for [d]. Several statements give the worst of them.
CommandClass classifySql(String sql, SqlDialect d) {
  final lexed = _lex(sql, d);
  var out = _Stmt(CommandRisk.read);
  var count = 0;
  for (final s in lexed.statements) {
    if (s.isEmpty) continue;
    count++;
    out = _worse(out, _stmt(s, d));
  }
  if (lexed.incomplete) {
    // Cannot tell where it ends: assume the worst plain write.
    out = _worse(out, _unknown());
  }
  return CommandClass(
    out.risk,
    targets: out.risk == CommandRisk.destructive ? out.targets : const [],
    unclassified: out.unclassified,
    statements: count,
  );
}
