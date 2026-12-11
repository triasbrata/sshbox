import 'dart:convert';

import 'wire.dart' show DbException;

/// Runs a database command on [db] and returns the reply, or throws a
/// [DbException]: [MongoClient.command]'s shape, so a test brings a fake.
typedef MongoRun = Future<Map<String, Object?>> Function(
  String db,
  Map<String, Object?> command,
);

/// A collection as the tree lists it.
class MongoCollection {
  const MongoCollection(this.name, [this.type = '']);

  final String name;

  /// `collection`, `view` or `timeseries`, or blank when the server did not
  /// say.
  final String type;

  bool get isView => type == 'view';
}

/// What a read of one collection asks: the query bar's fields, parsed.
class MongoQuery {
  const MongoQuery({
    required this.db,
    required this.collection,
    this.filter = const {},
    this.projection,
    this.sort,
    this.size = 25,
    this.skip = 0,
  });

  final String db;
  final String collection;
  final Map<String, Object?> filter;
  final Map<String, Object?>? projection;
  final Map<String, Object?>? sort;

  /// Documents to a page.
  final int size;
  final int skip;

  MongoQuery at(int skip) => MongoQuery(
    db: db,
    collection: collection,
    filter: filter,
    projection: projection,
    sort: sort,
    size: size,
    skip: skip,
  );

  MongoQuery withSize(int size) => MongoQuery(
    db: db,
    collection: collection,
    filter: filter,
    projection: projection,
    sort: sort,
    size: size,
    skip: 0,
  );
}

/// One page of documents.
class MongoPage {
  const MongoPage({
    required this.documents,
    required this.hasMore,
    required this.skip,
    this.total,
    this.totalIsExact = true,
    this.ms = 0,
  });

  final List<Map<String, Object?>> documents;

  /// The server has a document after this page.
  final bool hasMore;
  final int skip;

  /// How many match, or null when that was not asked or could not be had.
  final int? total;

  /// False when [total] is the collection's estimate, which ignores the
  /// filter.
  final bool totalIsExact;
  final int ms;
}

/// An index as the Indexes tab lists it.
class MongoIndex {
  const MongoIndex({
    required this.name,
    required this.key,
    this.unique = false,
    this.sparse = false,
    this.ttlSeconds,
    this.partial = false,
    this.bytes,
    this.ops,
    this.since,
  });

  final String name;

  /// Field to direction (1, -1, `text`, `2dsphere`, …), in order.
  final Map<String, Object?> key;
  final bool unique;
  final bool sparse;
  final int? ttlSeconds;
  final bool partial;
  final int? bytes;

  /// Times the index served a query since [since].
  final int? ops;
  final String? since;

  bool get isId => name == '_id_';

  String get keyText =>
      key.entries.map((e) => '${e.key}: ${e.value}').join(', ');
}

/// What a write command did.
class MongoWriteResult {
  const MongoWriteResult({this.n = 0, this.modified = 0});

  /// Documents matched, deleted or inserted.
  final int n;
  final int modified;
}

/// What a command typed into the Aggregate or Command tab gave back.
class MongoCommandResult {
  const MongoCommandResult({
    required this.documents,
    required this.note,
    this.ms = 0,
  });

  /// The documents of the reply's cursor, or the reply itself.
  final List<Map<String, Object?>> documents;

  /// `3 documents`, `3 documents, more on the server`, or `OK`.
  final String note;
  final int ms;
}

String idKey(Object? id) => jsonEncode(id);

/// MongoDB's reads and its write commands, over any [MongoRun]. The writes
/// are built as plain command maps, so the safety gate and the preview see the
/// exact command before it is sent.
class MongoEngine {
  MongoEngine(this._run, {required this.authSource});

  final MongoRun _run;

  /// Where commands without a database of their own run, and the database
  /// listed when the user may not list them all.
  final String authSource;

  /// Databases to their collections, each in name order.
  Future<Map<String, List<MongoCollection>>> tree() async {
    var databases = [authSource];
    try {
      final reply = await _run('admin', {
        'listDatabases': 1,
        'nameOnly': true,
        'authorizedDatabases': true,
      });
      databases = [
        for (final item in reply['databases'] as List? ?? const [])
          if (item case {'name': final String name}) name,
      ];
    } on DbException {
      // Not allowed to: the one signed in to.
    }
    databases.sort();
    final out = <String, List<MongoCollection>>{};
    for (final db in databases) {
      final reply = await _run(db, {
        'listCollections': 1,
        'nameOnly': true,
        'authorizedCollections': true,
      });
      final list = <MongoCollection>[];
      if (reply['cursor'] case {'firstBatch': final List batch}) {
        for (final item in batch) {
          if (item case {'name': final String name}) {
            if (name.startsWith('system.')) continue;
            final kind = item['type'];
            list.add(MongoCollection(name, kind is String ? kind : ''));
          }
        }
      }
      list.sort((a, b) => a.name.compareTo(b.name));
      out[db] = list;
    }
    return out;
  }

  /// The collection's own count, kept in its metadata: cheap, and ignores
  /// any filter. Null when the server will not say (a view, a permission).
  Future<int?> estimatedCount(String db, String collection) async {
    try {
      final reply = await _run(db, {'count': collection});
      final n = reply['n'];
      return n is num ? n.toInt() : null;
    } on DbException {
      return null;
    }
  }

  /// One page of [q]. [count] also asks how many documents match.
  Future<MongoPage> find(MongoQuery q, {bool count = true}) async {
    final watch = Stopwatch()..start();
    final reply = await _run(q.db, {
      'find': q.collection,
      'filter': q.filter,
      if (q.projection case final p? when p.isNotEmpty) 'projection': p,
      if (q.sort case final s? when s.isNotEmpty) 'sort': s,
      'skip': q.skip,
      // One more than the page: that is how "next" knows there is one.
      'limit': q.size + 1,
      'singleBatch': true,
      'maxTimeMS': 20000,
    });
    final batch = (reply['cursor'] as Map?)?['firstBatch'] as List? ?? const [];
    final all = [
      for (final d in batch)
        if (d is Map<String, Object?>) d,
    ];
    final hasMore = all.length > q.size;
    final docs = hasMore ? all.sublist(0, q.size) : all;
    watch.stop();
    int? total;
    var exact = true;
    if (!hasMore) {
      // This page reached the end: the count is known without asking.
      total = q.skip + docs.length;
    } else if (count) {
      if (q.filter.isEmpty) {
        total = await estimatedCount(q.db, q.collection);
        exact = false;
      } else {
        try {
          final c = await _run(q.db, {
            'count': q.collection,
            'query': q.filter,
            'maxTimeMS': 5000,
          });
          final n = c['n'];
          total = n is num ? n.toInt() : null;
        } on DbException {
          total = null;
        }
      }
    }
    return MongoPage(
      documents: docs,
      hasMore: hasMore,
      skip: q.skip,
      total: total,
      totalIsExact: exact,
      ms: watch.elapsedMilliseconds,
    );
  }

  /// The collection's indexes, with sizes and use where the server says.
  Future<List<MongoIndex>> indexes(String db, String collection) async {
    final reply = await _run(db, {'listIndexes': collection});
    final batch = (reply['cursor'] as Map?)?['firstBatch'] as List? ?? const [];
    final sizes = <String, int>{};
    try {
      final stats = await _run(db, {'collStats': collection});
      if (stats['indexSizes'] case final Map m) {
        m.forEach((k, v) {
          if (v is num) sizes['$k'] = v.toInt();
        });
      }
    } on DbException {
      // collStats is not allowed everywhere: sizes stay blank.
    }
    final ops = <String, (int, String?)>{};
    try {
      final stats = await _run(db, {
        'aggregate': collection,
        'pipeline': [
          {r'$indexStats': <String, Object?>{}},
        ],
        'cursor': <String, Object?>{},
      });
      for (final item
          in ((stats['cursor'] as Map?)?['firstBatch'] as List? ?? const [])) {
        if (item case {'name': final String name, 'accesses': final Map acc}) {
          final since = acc['since'];
          final n = acc['ops'];
          ops[name] = (
            n is num ? n.toInt() : 0,
            since is Map ? '${since[r'$date']}' : null,
          );
        }
      }
    } on DbException {
      // Not for a view or a user without the right.
    }
    return [
      for (final item in batch)
        if (item case {'name': final String name, 'key': final Map key})
          MongoIndex(
            name: name,
            key: {for (final e in key.entries) '${e.key}': e.value},
            unique: item['unique'] == true,
            sparse: item['sparse'] == true,
            partial: item['partialFilterExpression'] != null,
            ttlSeconds: item['expireAfterSeconds'] is num
                ? (item['expireAfterSeconds'] as num).toInt()
                : null,
            bytes: sizes[name],
            ops: ops[name]?.$1,
            since: ops[name]?.$2,
          ),
    ];
  }

  /// Sends a write [command] to [db]. A write the server refuses still comes
  /// back ok, with why in `writeErrors`; that is thrown as a [DbException].
  Future<MongoWriteResult> write(
    String db,
    Map<String, Object?> command,
  ) async {
    final reply = await _run(db, command);
    if (reply['writeErrors'] case [{'errmsg': final String message}, ...]) {
      throw DbException(message);
    }
    final n = reply['n'];
    final modified = reply['nModified'];
    return MongoWriteResult(
      n: n is num ? n.toInt() : 0,
      modified: modified is num ? modified.toInt() : 0,
    );
  }

  /// Runs a command typed by the user and reads its reply the way the old
  /// Command tab did: a cursor's first batch, or the reply as one document.
  Future<MongoCommandResult> runCommand(
    String db,
    Map<String, Object?> command,
  ) async {
    final watch = Stopwatch()..start();
    final reply = await _run(db, command);
    watch.stop();
    final List<Object?> found;
    final String note;
    if (reply['cursor'] case {'id': final id} && final Map cursor) {
      found = (cursor['firstBatch'] ?? cursor['nextBatch']) as List? ?? [];
      note =
          '${found.length} document${found.length == 1 ? '' : 's'}'
          '${id == 0 ? '' : ', more on the server'}';
    } else {
      found = [reply];
      note = 'OK';
    }
    return MongoCommandResult(
      documents: [
        for (final d in found)
          if (d is Map<String, Object?>) d,
      ],
      note: note,
      ms: watch.elapsedMilliseconds,
    );
  }

  /// Any other command, as the Indexes tab's create and drop send.
  Future<Map<String, Object?>> command(
    String db,
    Map<String, Object?> command,
  ) => _run(db, command);
}

/// `createIndexes` for [key] with the options given.
Map<String, Object?> createIndexCommand(
  String db,
  String collection,
  Map<String, Object?> key, {
  String? name,
  bool unique = false,
  bool sparse = false,
  int? ttlSeconds,
}) => {
  'createIndexes': collection,
  'indexes': [
    {
      'key': key,
      'name': name == null || name.trim().isEmpty
          ? defaultIndexName(key)
          : name.trim(),
      if (unique) 'unique': true,
      if (sparse) 'sparse': true,
      'expireAfterSeconds': ?ttlSeconds,
    },
  ],
  r'$db': db,
};

Map<String, Object?> dropIndexCommand(
  String db,
  String collection,
  String name,
) => {'dropIndexes': collection, 'index': name, r'$db': db};

/// MongoDB's own naming: `a_1_b_-1`.
String defaultIndexName(Map<String, Object?> key) =>
    key.entries.map((e) => '${e.key}_${e.value}').join('_');
