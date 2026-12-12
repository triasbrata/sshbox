import 'dart:convert';

import 'package:sshbox/src/db/wire.dart' show DbException;

/// A small in-memory MongoDB for tests: databases of collections of
/// documents (Extended JSON maps), answering the commands the browser sends.
/// Filters understand equality, `$gt/$gte/$lt/$lte/$ne/$in/$exists`.
class FakeMongo {
  FakeMongo(this.data);

  /// db → collection → documents.
  final Map<String, Map<String, List<Map<String, Object?>>>> data;

  /// db → collection → indexes (listIndexes items).
  final Map<String, Map<String, List<Map<String, Object?>>>> indexes = {};

  /// Every command received, newest last, as `db`, command.
  final List<(String, Map<String, Object?>)> log = [];

  bool failIndexStats = false;
  bool denyListDatabases = false;

  Future<Map<String, Object?>> run(String db, Map<String, Object?> cmd) async {
    log.add((db, cmd));
    final name = cmd.keys.first;
    final coll = cmd[name];
    List<Map<String, Object?>> docs() =>
        (data[db] ??= {})[coll as String] ??= [];
    switch (name) {
      case 'ping':
        return {'ok': 1};
      case 'listDatabases':
        if (denyListDatabases) throw const DbException('not authorized');
        return {
          'databases': [
            for (final d in data.keys) {'name': d},
          ],
          'ok': 1,
        };
      case 'listCollections':
        return {
          'cursor': {
            'firstBatch': [
              for (final c in (data[db] ?? {}).keys)
                {'name': c, 'type': 'collection'},
              if (db == 'shop') {'name': 'system.views', 'type': 'collection'},
            ],
            'id': 0,
          },
          'ok': 1,
        };
      case 'count':
        final q = (cmd['query'] as Map?)?.cast<String, Object?>() ?? {};
        return {'n': docs().where((d) => matches(d, q)).length, 'ok': 1};
      case 'find':
        final f = (cmd['filter'] as Map).cast<String, Object?>();
        var out = docs().where((d) => matches(d, f)).toList();
        final sort = cmd['sort'] as Map?;
        if (sort != null) {
          for (final e in sort.entries.toList().reversed) {
            out.sort((a, b) {
              final c = _cmp(a[e.key], b[e.key]);
              return (e.value as num) < 0 ? -c : c;
            });
          }
        }
        out = out.skip(cmd['skip'] as int? ?? 0).toList();
        final limit = cmd['limit'] as int? ?? 0;
        if (limit > 0) out = out.take(limit).toList();
        final proj = cmd['projection'] as Map?;
        if (proj != null && proj.isNotEmpty) {
          out = [
            for (final d in out)
              {
                for (final e in d.entries)
                  if (e.key == '_id' || proj.containsKey(e.key)) e.key: e.value,
              },
          ];
        }
        return {
          'cursor': {'firstBatch': out.map(_copy).toList(), 'id': 0},
          'ok': 1,
        };
      case 'insert':
        final list = docs();
        var i = 0;
        for (final d
            in (cmd['documents'] as List).cast<Map<String, Object?>>()) {
          final doc = _copy(d);
          doc.putIfAbsent(
            '_id',
            () => {r'$oid': '5' * 23 + '${list.length + i}'},
          );
          if (list.any((x) => jsonEncode(x['_id']) == jsonEncode(doc['_id']))) {
            return {
              'n': i,
              'writeErrors': [
                {'index': i, 'errmsg': 'E11000 duplicate key error'},
              ],
              'ok': 1,
            };
          }
          list.add(doc);
          i++;
        }
        return {'n': i, 'ok': 1};
      case 'update':
        var n = 0;
        var mod = 0;
        for (final u in (cmd['updates'] as List).cast<Map>()) {
          final q = (u['q'] as Map).cast<String, Object?>();
          for (final d in docs().where((d) => matches(d, q))) {
            n++;
            final up = u['u'] as Map;
            (up[r'$set'] as Map?)?.forEach((k, v) => d['$k'] = _copyV(v));
            (up[r'$unset'] as Map?)?.forEach((k, _) => d.remove(k));
            mod++;
            if (u['multi'] != true) break;
          }
        }
        return {'n': n, 'nModified': mod, 'ok': 1};
      case 'delete':
        var n = 0;
        for (final de in (cmd['deletes'] as List).cast<Map>()) {
          final q = (de['q'] as Map).cast<String, Object?>();
          final list = docs();
          final hit = list.where((d) => matches(d, q)).toList();
          final take = (de['limit'] == 1 && hit.isNotEmpty) ? [hit.first] : hit;
          list.removeWhere(take.contains);
          n += take.length;
        }
        return {'n': n, 'ok': 1};
      case 'listIndexes':
        final list = _indexes(db, coll as String);
        return {
          'cursor': {'firstBatch': list.map(_copy).toList(), 'id': 0},
          'ok': 1,
        };
      case 'collStats':
        final list = _indexes(db, coll as String);
        return {
          'indexSizes': {
            for (final i in list)
              '${i['name']}': i['name'] == '_id_' ? 4096 : 8192,
          },
          'ok': 1,
        };
      case 'drop':
        if (!(data[db] ?? {}).containsKey(coll)) {
          throw const DbException('ns not found');
        }
        data[db]!.remove(coll);
        return {'ok': 1};
      case 'aggregate':
        final pipeline = (cmd['pipeline'] as List).cast<Map>();
        if (pipeline.isNotEmpty &&
            !pipeline.first.containsKey(r'$indexStats')) {
          var rows = docs().map(_copy).toList();
          for (final stage in pipeline) {
            final op = stage.keys.first;
            final arg = stage[op];
            switch (op) {
              case r'$match':
                rows = rows
                    .where(
                      (d) => matches(d, (arg as Map).cast<String, Object?>()),
                    )
                    .toList();
              case r'$limit':
                rows = rows.take(arg as int).toList();
              case r'$count':
                rows = [
                  {arg as String: rows.length},
                ];
              case r'$out':
                (data[db] ??= {})[arg as String] = rows;
                rows = [];
              default:
                throw DbException('FakeMongo: no stage $op');
            }
          }
          return {
            'cursor': {'firstBatch': rows, 'id': 0},
            'ok': 1,
          };
        }
        if (failIndexStats) throw const DbException('not allowed');
        final list = _indexes(db, coll as String);
        return {
          'cursor': {
            'firstBatch': [
              for (final i in list)
                {
                  'name': i['name'],
                  'accesses': {
                    'ops': 7,
                    'since': {r'$date': '2026-12-01T00:00:00.000Z'},
                  },
                },
            ],
            'id': 0,
          },
          'ok': 1,
        };
      case 'createIndexes':
        final list = _indexes(db, coll as String);
        for (final i in (cmd['indexes'] as List).cast<Map<String, Object?>>()) {
          if (list.any((x) => x['name'] == i['name'])) {
            throw const DbException('Index already exists');
          }
          list.add(_copy(i));
        }
        return {'ok': 1};
      case 'dropIndexes':
        final list = _indexes(db, coll as String);
        final n = cmd['index'];
        if (n == '_id_') throw const DbException('cannot drop _id index');
        final before = list.length;
        list.removeWhere((x) => x['name'] == n);
        if (list.length == before) {
          throw DbException('index not found with name [$n]');
        }
        return {'ok': 1};
    }
    throw DbException('FakeMongo does not know $name');
  }

  List<Map<String, Object?>> _indexes(String db, String coll) =>
      (indexes[db] ??= {})[coll] ??= [
        {
          'v': 2,
          'key': {'_id': 1},
          'name': '_id_',
        },
      ];

  static const _wrappers = {
    r'$oid',
    r'$date',
    r'$numberLong',
    r'$numberInt',
    r'$numberDouble',
    r'$numberDecimal',
    r'$regularExpression',
    r'$binary',
    r'$timestamp',
  };

  static Map<String, Object?> _copy(Map<String, Object?> m) =>
      (jsonDecode(jsonEncode(m)) as Map).cast<String, Object?>();
  static Object? _copyV(Object? v) => jsonDecode(jsonEncode(v));

  static int _cmp(Object? a, Object? b) {
    if (a is num && b is num) return a.compareTo(b);
    return jsonEncode(a).compareTo(jsonEncode(b));
  }

  static bool matches(Map<String, Object?> doc, Map<String, Object?> q) {
    for (final e in q.entries) {
      final v = doc[e.key];
      final c = e.value;
      if (c is Map &&
          c.isNotEmpty &&
          c.keys.every((k) => '$k'.startsWith(r'$')) &&
          !c.keys.any(_wrappers.contains)) {
        for (final op in c.entries) {
          final x = op.value;
          final ok = switch (op.key) {
            r'$gt' => v != null && _cmp(v, x) > 0,
            r'$gte' => v != null && _cmp(v, x) >= 0,
            r'$lt' => v != null && _cmp(v, x) < 0,
            r'$lte' => v != null && _cmp(v, x) <= 0,
            r'$ne' => jsonEncode(v) != jsonEncode(x),
            r'$in' => (x as List).any((y) => jsonEncode(y) == jsonEncode(v)),
            r'$exists' => doc.containsKey(e.key) == (x == true),
            _ => throw DbException('FakeMongo: no ${op.key}'),
          };
          if (!ok) return false;
        }
      } else if (c == null) {
        if (v != null) return false;
      } else if (jsonEncode(v) != jsonEncode(c)) {
        return false;
      }
    }
    return true;
  }
}
