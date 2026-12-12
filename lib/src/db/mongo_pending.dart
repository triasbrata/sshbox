import 'dart:convert';

import 'mongo_engine.dart';
import 'mongo_json.dart';

/// The type label Compass-style editing shows beside a value.
String mongoTypeName(Object? v) => switch (v) {
  null => 'Null',
  bool _ => 'Boolean',
  String _ => 'String',
  double _ => 'Double',
  int i when i >= -0x80000000 && i <= 0x7FFFFFFF => 'Int32',
  int _ => 'Int64',
  List _ => 'Array',
  {r'$oid': _} => 'ObjectId',
  {r'$date': _} => 'Date',
  {r'$numberLong': _} => 'Int64',
  {r'$numberInt': _} => 'Int32',
  {r'$numberDouble': _} => 'Double',
  {r'$numberDecimal': _} => 'Decimal128',
  {r'$binary': _} => 'Binary',
  {r'$regularExpression': _} => 'Regex',
  {r'$timestamp': _} => 'Timestamp',
  {r'$minKey': _} => 'MinKey',
  {r'$maxKey': _} => 'MaxKey',
  Map _ => 'Object',
  _ => 'Unknown',
};

const _pretty = JsonEncoder.withIndent('  ');

/// A value as the text a field editor shows: a string as itself, an
/// ObjectId as its hex, a date as ISO, a container as JSON.
String fieldText(Object? v) => switch (v) {
  null => 'null',
  String s => s,
  bool _ || num _ => '$v',
  {r'$oid': final String hex} => hex,
  {r'$date': final String iso} => iso,
  {r'$date': final num ms} => DateTime.fromMillisecondsSinceEpoch(
    ms.toInt(),
    isUtc: true,
  ).toIso8601String(),
  {r'$numberLong': final String n} => n,
  {r'$numberInt': final String n} => n,
  {r'$numberDouble': final String n} => n,
  {r'$numberDecimal': final String n} => n,
  _ => _pretty.convert(v),
};

/// What [text] typed into a field that held [old] becomes, with the type
/// kept: a string stays a string, a number a number, an ObjectId an ObjectId.
/// Throws a [FormatException] saying what is wrong. A field that held null,
/// or a container, is read as JSON, so that is how a type is changed.
Object? parseFieldText(Object? old, String text) {
  Never bad(String m) => throw FormatException(m);
  switch (old) {
    case String _:
      return text;
    case bool _:
      final t = text.trim().toLowerCase();
      if (t == 'true' || t == 'false') return t == 'true';
      bad('A boolean is true or false');
    case int old:
      final n = int.tryParse(text.trim());
      if (n == null) bad('A whole number');
      // A number outside Int32 is an Int64 and stays one, whatever it is
      // changed to.
      if ((old < -0x80000000 || old > 0x7FFFFFFF) &&
          n >= -0x80000000 &&
          n <= 0x7FFFFFFF) {
        return {r'$numberLong': '$n'};
      }
      return n;
    case double _:
      final n = double.tryParse(text.trim());
      if (n == null) bad('A number');
      return n;
    case {r'$oid': _}:
      final t = text.trim();
      if (!RegExp(r'^[0-9a-fA-F]{24}$').hasMatch(t)) {
        bad('An ObjectId is 24 hex digits');
      }
      return {r'$oid': t.toLowerCase()};
    case {r'$date': _}:
      final d = DateTime.tryParse(text.trim());
      if (d == null) bad('A date like 2026-12-11T08:40:12Z');
      return {r'$date': d.toUtc().toIso8601String()};
    case {r'$numberLong': _}:
      if (int.tryParse(text.trim()) == null) bad('A whole number');
      return {r'$numberLong': text.trim()};
    case {r'$numberInt': _}:
      if (int.tryParse(text.trim()) == null) bad('A whole number');
      return {r'$numberInt': text.trim()};
    case {r'$numberDecimal': _}:
      if (double.tryParse(text.trim()) == null) bad('A decimal number');
      return {r'$numberDecimal': text.trim()};
    default:
      try {
        return parseRelaxedJson(text);
      } on JsonProblem catch (e) {
        bad(e.toString());
      }
  }
}

bool _same(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

/// A document's changes from [original] to [edited], top-level fields only:
/// what `$set` and `$unset` carry.
({Map<String, Object?> set, List<String> unset}) diffDocuments(
  Map<String, Object?> original,
  Map<String, Object?> edited,
) {
  final set = <String, Object?>{};
  for (final e in edited.entries) {
    if (e.key == '_id') continue;
    if (!original.containsKey(e.key) || !_same(original[e.key], e.value)) {
      set[e.key] = e.value;
    }
  }
  return (
    set: set,
    unset: [
      for (final k in original.keys)
        if (k != '_id' && !edited.containsKey(k)) k,
    ],
  );
}

/// One command to send, with how many documents it touches.
class MongoWrite {
  const MongoWrite(this.kind, this.command, this.count);

  /// `update`, `delete` or `insert`.
  final String kind;
  final Map<String, Object?> command;
  final int count;

  /// The exact command, as the confirmation and the preview show it.
  String get text => _pretty.convert(command);

  /// The same on one line, as the safety gate classifies it.
  String get line => jsonEncode(command);
}

/// What is waiting to be saved in one collection's documents: edited
/// documents, documents flagged for deletion, new ones. Nothing here is
/// sent until the user saves.
class MongoPending {
  /// Document id to the document as loaded and as edited.
  final Map<String, ({Map<String, Object?> was, Map<String, Object?> now})>
  edits = {};

  /// Document id to the document flagged for deletion.
  final Map<String, Map<String, Object?>> deletes = {};

  /// New documents.
  final List<Map<String, Object?>> inserts = [];

  bool get isEmpty => edits.isEmpty && deletes.isEmpty && inserts.isEmpty;

  int get count => edits.length + deletes.length + inserts.length;

  void clear() {
    edits.clear();
    deletes.clear();
    inserts.clear();
  }

  /// Records [edited] for [original]; the same as the original forgets it.
  void edit(Map<String, Object?> original, Map<String, Object?> edited) {
    final key = idKey(original['_id']);
    deletes.remove(key);
    final prior = edits[key];
    final was = prior?.was ?? original;
    if (_same(was, edited)) {
      edits.remove(key);
    } else {
      edits[key] = (was: was, now: edited);
    }
  }

  void flagDelete(Map<String, Object?> doc) {
    final key = idKey(doc['_id']);
    edits.remove(key);
    deletes[key] = doc;
  }

  void unflagDelete(Map<String, Object?> doc) =>
      deletes.remove(idKey(doc['_id']));

  /// The commands that save it all, in the order they run: updates, deletes,
  /// then inserts. Each update matches the document by its `_id` *and* by the
  /// old value of every field it changes, so a document that changed on the
  /// server since it was loaded is not overwritten.
  List<MongoWrite> commands(String db, String collection) => [
    if (edits.isNotEmpty)
      MongoWrite('update', {
        'update': collection,
        'updates': [for (final e in edits.values) _update(e.was, e.now)],
        r'$db': db,
      }, edits.length),
    if (deletes.isNotEmpty)
      MongoWrite('delete', {
        'delete': collection,
        'deletes': [
          for (final d in deletes.values)
            {
              'q': {'_id': d['_id']},
              'limit': 1,
            },
        ],
        r'$db': db,
      }, deletes.length),
    if (inserts.isNotEmpty)
      MongoWrite('insert', {
        'insert': collection,
        'documents': [...inserts],
        r'$db': db,
      }, inserts.length),
  ];

  Map<String, Object?> _update(
    Map<String, Object?> was,
    Map<String, Object?> now,
  ) {
    final d = diffDocuments(was, now);
    final q = <String, Object?>{'_id': was['_id']};
    for (final k in [...d.set.keys, ...d.unset]) {
      q[k] = was.containsKey(k) ? was[k] : <String, Object?>{r'$exists': false};
    }
    return {
      'q': q,
      'u': {
        if (d.set.isNotEmpty) r'$set': d.set,
        if (d.unset.isNotEmpty) r'$unset': {for (final k in d.unset) k: ''},
      },
    };
  }
}
