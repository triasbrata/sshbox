/// Where JSON typed into the query bar went wrong, for the message under the
/// field and the mark in it.
class JsonProblem implements Exception {
  const JsonProblem(this.message, this.offset, this.line, this.column);

  final String message;

  /// Zero-based place in the text.
  final int offset;

  /// One-based.
  final int line;
  final int column;

  @override
  String toString() => '$message (line $line, column $column)';
}

/// Reads what a MongoDB shell user types for a filter: JSON, and also keys
/// without quotes, single-quoted strings, trailing commas, comments and the
/// shell's constructors (`ObjectId("…")`, `ISODate("…")`, `NumberLong(5)`,
/// `NumberInt`, `NumberDecimal`, `new Date(…)`, `/re/i`). The result is plain
/// JSON values with Extended JSON wrappers, as the wire layer reads them.
///
/// Throws a [JsonProblem] that points at the character the reading stopped at.
Object? parseRelaxedJson(String text) {
  final p = _Parser(text);
  p.ws();
  if (p.done) p.fail('Nothing to read');
  final value = p.value();
  p.ws();
  if (!p.done) p.fail('Unexpected "${p.peek}" after the value');
  return value;
}

/// [text] as a JSON object: empty text is `{}`. A value that is not an object
/// is a [JsonProblem] at its start.
Map<String, Object?> parseJsonObject(String text) {
  if (text.trim().isEmpty) return <String, Object?>{};
  final p = _Parser(text)..ws();
  final start = p.i;
  final value = parseRelaxedJson(text);
  if (value is! Map<String, Object?>) {
    p.i = start;
    p.fail('Expected an object like { "field": value }');
  }
  return value;
}

class _Parser {
  _Parser(this.s);
  final String s;
  int i = 0;

  bool get done => i >= s.length;
  String get peek => done ? 'end of text' : s[i];

  Never fail(String message) {
    var line = 1;
    var col = 1;
    for (var k = 0; k < i && k < s.length; k++) {
      if (s[k] == '\n') {
        line++;
        col = 1;
      } else {
        col++;
      }
    }
    throw JsonProblem(message, i, line, col);
  }

  void ws() {
    while (!done) {
      final c = s[i];
      if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
        i++;
      } else if (s.startsWith('//', i)) {
        while (!done && s[i] != '\n') {
          i++;
        }
      } else if (s.startsWith('/*', i)) {
        final end = s.indexOf('*/', i + 2);
        if (end < 0) fail('This comment never ends');
        i = end + 2;
      } else {
        break;
      }
    }
  }

  void expect(String c) {
    ws();
    if (done || s[i] != c) fail('Expected "$c" but found $peek');
    i++;
  }

  Object? value() {
    ws();
    if (done) fail('The text ends where a value should be');
    final c = s[i];
    if (c == '{') return object();
    if (c == '[') return array();
    if (c == '"' || c == "'") return string();
    if (c == '/') return regex();
    if (c == '-' || (c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57)) {
      return number();
    }
    if (_identStart(c)) return word();
    fail('Unexpected "$c"');
  }

  static bool _identStart(String c) {
    final u = c.codeUnitAt(0);
    return (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95 || u == 36;
  }

  static bool _identChar(String c) =>
      _identStart(c) || (c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57);

  String ident() {
    final start = i;
    while (!done && _identChar(s[i])) {
      i++;
    }
    return s.substring(start, i);
  }

  Map<String, Object?> object() {
    i++; // {
    final out = <String, Object?>{};
    ws();
    if (!done && s[i] == '}') {
      i++;
      return out;
    }
    while (true) {
      ws();
      if (done) fail('This object is never closed: expected "}"');
      if (s[i] == '}') {
        i++; // trailing comma
        return out;
      }
      final String key;
      final keyAt = i;
      if (s[i] == '"' || s[i] == "'") {
        key = string();
      } else if (_identStart(s[i])) {
        key = ident();
      } else if (s[i].codeUnitAt(0) >= 48 && s[i].codeUnitAt(0) <= 57) {
        key = ident().isEmpty ? number().toString() : '';
        if (key.isEmpty) {
          i = keyAt;
          fail('A key is a name or a string');
        }
      } else {
        fail('A key is a name or a string, found "${s[i]}"');
      }
      ws();
      if (done || s[i] != ':') fail('Expected ":" after the key "$key"');
      i++;
      out[key] = value();
      ws();
      if (done) fail('This object is never closed: expected "}"');
      if (s[i] == ',') {
        i++;
        continue;
      }
      if (s[i] == '}') {
        i++;
        return out;
      }
      fail('Expected "," or "}" but found "${s[i]}"');
    }
  }

  List<Object?> array() {
    i++; // [
    final out = <Object?>[];
    while (true) {
      ws();
      if (done) fail('This array is never closed: expected "]"');
      if (s[i] == ']') {
        i++;
        return out;
      }
      out.add(value());
      ws();
      if (done) fail('This array is never closed: expected "]"');
      if (s[i] == ',') {
        i++;
        continue;
      }
      if (s[i] == ']') {
        i++;
        return out;
      }
      fail('Expected "," or "]" but found "${s[i]}"');
    }
  }

  String string() {
    final quote = s[i];
    final startAt = i;
    i++;
    final b = StringBuffer();
    while (true) {
      if (done) {
        i = startAt;
        fail('This string never ends');
      }
      final c = s[i];
      if (c == quote) {
        i++;
        return b.toString();
      }
      if (c == '\n') {
        i = startAt;
        fail('This string never ends');
      }
      if (c == r'\') {
        i++;
        if (done) fail('The text ends inside an escape');
        final e = s[i];
        switch (e) {
          case 'n':
            b.write('\n');
          case 't':
            b.write('\t');
          case 'r':
            b.write('\r');
          case 'b':
            b.write('\b');
          case 'f':
            b.write('\f');
          case 'u':
            final hex = i + 5 <= s.length ? s.substring(i + 1, i + 5) : '';
            final code = int.tryParse(hex, radix: 16);
            if (code == null) fail(r'\u needs four hex digits');
            b.writeCharCode(code);
            i += 4;
          default:
            b.write(e);
        }
        i++;
        continue;
      }
      b.write(c);
      i++;
    }
  }

  Object number() {
    final start = i;
    if (s[i] == '-') i++;
    while (!done && RegExp(r'[0-9]').hasMatch(s[i])) {
      i++;
    }
    var isDouble = false;
    if (!done && s[i] == '.') {
      isDouble = true;
      i++;
      while (!done && RegExp(r'[0-9]').hasMatch(s[i])) {
        i++;
      }
    }
    if (!done && (s[i] == 'e' || s[i] == 'E')) {
      isDouble = true;
      i++;
      if (!done && (s[i] == '+' || s[i] == '-')) i++;
      while (!done && RegExp(r'[0-9]').hasMatch(s[i])) {
        i++;
      }
    }
    final text = s.substring(start, i);
    final n = isDouble ? double.tryParse(text) : int.tryParse(text);
    if (n == null) {
      i = start;
      fail('"$text" is not a number');
    }
    return n;
  }

  Object? regex() {
    final start = i;
    i++;
    final b = StringBuffer();
    while (!done && s[i] != '/') {
      if (s[i] == r'\' && i + 1 < s.length) {
        b.write(s[i]);
        i++;
      }
      if (s[i] == '\n') break;
      b.write(s[i]);
      i++;
    }
    if (done || s[i] != '/') {
      i = start;
      fail('This regular expression never ends');
    }
    i++;
    final f = i;
    while (!done && RegExp(r'[a-z]').hasMatch(s[i])) {
      i++;
    }
    return {
      r'$regularExpression': {
        'pattern': b.toString(),
        'options': s.substring(f, i),
      },
    };
  }

  Object? word() {
    final start = i;
    var name = ident();
    if (name == 'new') {
      ws();
      name = ident();
    }
    switch (name) {
      case 'true':
        return true;
      case 'false':
        return false;
      case 'null':
        return null;
      case 'undefined':
        return null;
      case 'NaN':
        return {r'$numberDouble': 'NaN'};
      case 'Infinity':
        return {r'$numberDouble': 'Infinity'};
    }
    ws();
    if (done || s[i] != '(') {
      i = start;
      fail(
        '"$name" is not a value: put text in quotes, or use true, false, null',
      );
    }
    i++;
    final args = <Object?>[];
    while (true) {
      ws();
      if (done) fail('This call is never closed: expected ")"');
      if (s[i] == ')') {
        i++;
        break;
      }
      args.add(value());
      ws();
      if (!done && s[i] == ',') i++;
    }
    final a = args.isEmpty ? null : args.first;
    switch (name) {
      case 'ObjectId':
        if (a is! String || !RegExp(r'^[0-9a-fA-F]{24}$').hasMatch(a)) {
          i = start;
          fail('ObjectId takes 24 hex digits');
        }
        return {r'$oid': a.toLowerCase()};
      case 'ISODate' || 'Date':
        if (a == null) {
          return {r'$date': DateTime.now().toUtc().toIso8601String()};
        }
        if (a is int) return {r'$date': a};
        final d = a is String ? DateTime.tryParse(a) : null;
        if (d == null) {
          i = start;
          fail('$name takes an ISO date like "2026-12-11T08:40:12Z"');
        }
        return {r'$date': d.toUtc().toIso8601String()};
      case 'NumberLong':
        return {r'$numberLong': '$a'};
      case 'NumberInt':
        final n = int.tryParse('$a');
        if (n == null) {
          i = start;
          fail('NumberInt takes a whole number');
        }
        return n;
      case 'NumberDecimal':
        return {r'$numberDecimal': '$a'};
      case 'Double' || 'NumberDouble':
        return a is num ? a.toDouble() : double.tryParse('$a') ?? 0.0;
    }
    i = start;
    fail('Unknown function "$name"');
  }
}
