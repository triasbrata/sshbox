/// Reading what the SQL editor holds: where one statement ends and the next
/// begins, which one the cursor is in, and where an error points. Pure text,
/// for every relational engine.
library;

/// One statement of a script: [start, end) in the text, without its closing
/// `;`, and [text] trimmed.
typedef SqlStatement = ({int start, int end, String text});

/// Splits [script] at each `;` that is not inside a string, a quoted name, a
/// comment or a `$tag$` quoted body. Empty statements are left out.
List<SqlStatement> splitStatements(String script) {
  final out = <SqlStatement>[];
  var start = 0;
  var i = 0;
  // A trigger's body is BEGIN … END with its own `;`s and CASE … END inside:
  // the statement is not over until that END.
  var depth = 0;
  var trigger = false;
  var wordStart = -1;
  void word(String w) {
    final up = w.toUpperCase();
    if (up == 'TRIGGER') {
      trigger = true;
    } else if (trigger && (up == 'BEGIN' || up == 'CASE')) {
      depth++;
    } else if (trigger && up == 'END' && depth > 0) {
      depth--;
    }
  }

  void endWord(int at) {
    if (wordStart >= 0) {
      word(script.substring(wordStart, at));
      wordStart = -1;
    }
  }

  void cut(int end) {
    final raw = script.substring(start, end);
    final text = raw.trim();
    if (text.isNotEmpty && !_onlyComments(text)) {
      final lead = raw.length - raw.trimLeft().length;
      out.add((
        start: start + lead,
        end: start + lead + text.length,
        text: text,
      ));
    }
  }

  while (i < script.length) {
    final c = script[i];
    final next = i + 1 < script.length ? script[i + 1] : '';
    if (RegExp('[A-Za-z_]').hasMatch(c) ||
        (wordStart >= 0 && RegExp(r'[0-9$]').hasMatch(c))) {
      if (wordStart < 0) wordStart = i;
      i++;
      continue;
    }
    endWord(i);
    if (c == "'" || c == '"' || c == '`') {
      i = _skipQuoted(script, i, c);
    } else if (c == '-' && next == '-') {
      final nl = script.indexOf('\n', i);
      i = nl < 0 ? script.length : nl + 1;
    } else if (c == '/' && next == '*') {
      final close = script.indexOf('*/', i + 2);
      i = close < 0 ? script.length : close + 2;
    } else if (c == r'$') {
      final tag = RegExp(r'\$[A-Za-z_]*\$').matchAsPrefix(script, i)?.group(0);
      if (tag == null) {
        i++;
      } else {
        final close = script.indexOf(tag, i + tag.length);
        i = close < 0 ? script.length : close + tag.length;
      }
    } else if (c == ';' && depth == 0) {
      cut(i);
      start = i + 1;
      trigger = false;
      i++;
    } else {
      i++;
    }
  }
  endWord(script.length);
  cut(script.length);
  return out;
}

/// The index after the quoted run that opens at [from] with [quote]; a
/// doubled quote stays inside, and a backslash does too in an `E'…'` or
/// MySQL string, which is read generously: a `\` escapes the next character.
int _skipQuoted(String s, int from, String quote) {
  var i = from + 1;
  while (i < s.length) {
    if (s[i] == r'\' && quote == "'" && _backslashes(s, from)) {
      i += 2;
      continue;
    }
    if (s[i] == quote) {
      if (i + 1 < s.length && s[i + 1] == quote) {
        i += 2;
        continue;
      }
      return i + 1;
    }
    i++;
  }
  return s.length;
}

/// Whether the string opening at [quoteAt] reads backslashes as escapes:
/// PostgreSQL's `E'…'`. (MySQL does too, but a stray `\` before the closing
/// quote there is rare enough to leave to the server's own error.)
bool _backslashes(String s, int quoteAt) =>
    quoteAt > 0 && (s[quoteAt - 1] == 'E' || s[quoteAt - 1] == 'e');

bool _onlyComments(String text) {
  var t = text;
  while (true) {
    t = t.trimLeft();
    if (t.startsWith('--')) {
      final nl = t.indexOf('\n');
      if (nl < 0) return true;
      t = t.substring(nl + 1);
    } else if (t.startsWith('/*')) {
      final close = t.indexOf('*/');
      if (close < 0) return true;
      t = t.substring(close + 2);
    } else {
      return t.isEmpty;
    }
  }
}

/// The statement [offset] is in or touches. Between two statements, the one
/// before (what was just typed); before the first, the first. Null for a
/// script with none.
SqlStatement? statementAt(String script, int offset) {
  final all = splitStatements(script);
  if (all.isEmpty) return null;
  SqlStatement? before;
  for (final s in all) {
    if (offset >= s.start && offset <= s.end) return s;
    // The `;` that closes it still counts as it.
    if (offset == s.end + 1 && offset <= script.length) before = s;
    if (offset > s.end) before = s;
  }
  if (offset < all.first.start) return all.first;
  return before ?? all.first;
}

/// What the editor runs: the selection, or the statement at the cursor, or
/// everything.
List<SqlStatement> toRun(
  String script, {
  required int selStart,
  required int selEnd,
  bool all = false,
}) {
  if (all) return splitStatements(script);
  if (selStart != selEnd) {
    final text = script.substring(selStart, selEnd).trim();
    return text.isEmpty
        ? const []
        : splitStatements(script.substring(selStart, selEnd))
              .map(
                (s) => (
                  start: s.start + selStart,
                  end: s.end + selStart,
                  text: s.text,
                ),
              )
              .toList();
  }
  final one = statementAt(script, selStart);
  return one == null ? const [] : [one];
}

/// Where in [statement] an error points, as a range: the token the server
/// names (`syntax error at or near "FORM"`, MySQL's `near 'FORM' at line 1`)
/// or, where it gives a 1-based `Position: n`, that character. Null where
/// the message points at nothing in particular.
({int start, int end})? errorRange(String message, String statement) {
  final pos = RegExp(r'Position: (\d+)').firstMatch(message);
  if (pos != null) {
    final at = int.parse(pos.group(1)!) - 1;
    if (at >= 0 && at < statement.length) {
      final m = RegExp(r'\S+').matchAsPrefix(statement, at);
      return (start: at, end: m?.end ?? at + 1);
    }
  }
  final near =
      RegExp('at or near "([^"]+)"').firstMatch(message) ??
      RegExp("near '([^']+)'").firstMatch(message);
  final token = near?.group(1);
  if (token == null || token.isEmpty) return null;
  // The token PostgreSQL names is the one that broke it, which is the
  // last place it appears that the statement reaches.
  final at = statement.indexOf(token);
  return at < 0 ? null : (start: at, end: at + token.length);
}

/// The one table a plain `SELECT … FROM [schema.]table [WHERE|ORDER|GROUP|
/// LIMIT…]` reads, as written with its quotes taken off (`public.users`);
/// null for a join, a comma list, a subquery, a CTE or anything else whose
/// rows are not one table's.
String? singleTableOf(String statement) {
  final m = RegExp(
    r'^\s*select\s[\s\S]+?\sfrom\s+((?:[`"\[]?[\w$ ]+[`"\]]?\.)*[`"\[]?[\w$]+[`"\]]?)'
    r'(?:\s+(?:as\s+)?\w+)?\s*(?:$|;|\s(?:where|order|group|limit|offset|having|fetch|for)\b)',
    caseSensitive: false,
  ).firstMatch(statement);
  if (m == null) return null;
  // Anything the match could not see past: a join or a comma in the FROM.
  final rest = statement.substring(m.start, m.end).toLowerCase();
  if (RegExp(r'\b(join|union|intersect|except)\b').hasMatch(rest) ||
      RegExp(
        r'^\s*select\s+[\s\S]*\(\s*select\b',
        caseSensitive: false,
      ).hasMatch(statement) ||
      RegExp(
        r'\sfrom\s+[^\s,]+\s*,',
        caseSensitive: false,
      ).hasMatch(statement) ||
      statement.toLowerCase().contains(' union ')) {
    return null;
  }
  return m.group(1)!.replaceAll(RegExp(r'[`"\[\]]'), '');
}
