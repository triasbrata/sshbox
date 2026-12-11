import 'dart:convert';

/// A value as the List view writes it, in the shell's own spelling:
/// `ObjectId("…")`, `ISODate("…")`, strings in quotes, a nested object or
/// array cut to [max] characters.
String mongoValueText(Object? v, {int max = 80}) {
  final text = switch (v) {
    null => 'null',
    String s => jsonEncode(s),
    bool _ || num _ => '$v',
    {r'$oid': final String hex} => 'ObjectId("$hex")',
    {r'$date': final String iso} => 'ISODate("$iso")',
    {r'$date': final num ms} =>
      'ISODate("${DateTime.fromMillisecondsSinceEpoch(ms.toInt(), isUtc: true).toIso8601String()}")',
    {r'$numberLong': final String n} => 'NumberLong("$n")',
    {r'$numberInt': final String n} => 'NumberInt($n)',
    {r'$numberDouble': final String n} => n,
    {r'$numberDecimal': final String n} => 'NumberDecimal("$n")',
    {
      r'$regularExpression': {
        'pattern': final String p,
        'options': final String o,
      },
    } =>
      '/$p/$o',
    List l => 'Array(${l.length})',
    Map m => _object(m, max),
    _ => '$v',
  };
  return text.length > max ? '${text.substring(0, max - 1)}…' : text;
}

String _object(Map m, int max) {
  final parts = <String>[];
  var len = 4;
  for (final e in m.entries) {
    final part = '${e.key}: ${mongoValueText(e.value, max: 24)}';
    len += part.length + 2;
    if (len > max && parts.isNotEmpty) {
      parts.add('…');
      break;
    }
    parts.add(part);
  }
  return parts.isEmpty ? '{}' : '{ ${parts.join(', ')} }';
}

/// A table cell: a string as itself, the rest as [mongoValueText].
String? mongoCellText(Object? v) => switch (v) {
  null => null,
  String s => s,
  _ => mongoValueText(v, max: 120),
};

const _pretty = JsonEncoder.withIndent('  ');

/// The document as Extended JSON text, indented.
String mongoJsonText(Object? doc) => _pretty.convert(doc);

/// The columns a table of [docs] shows: the fields in the order they first
/// appear, `_id` first, at most [limit].
List<String> mongoColumns(List<Map<String, Object?>> docs, {int limit = 12}) {
  final seen = <String>{};
  for (final d in docs) {
    seen.addAll(d.keys);
  }
  final cols = <String>[if (seen.remove('_id')) '_id', ...seen];
  return cols.take(limit).toList();
}
