import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mongo.dart';
import 'package:sshbox/src/db/mongo_engine.dart';
import 'package:sshbox/src/db/mongo_pending.dart';
import 'package:sshbox/src/session/terminal_session.dart';

/// MongoEngine over the real wire client, against a throwaway server with no
/// auth (`container run -d --name dbmongo-1 -p 127.0.0.1:57117:27017
/// docker.io/library/mongo:7`), skipping itself where none listens. The port
/// is 57117, or `JEANSH_MONGO_LIVE_PORT`.
final _port =
    int.tryParse(Platform.environment['JEANSH_MONGO_LIVE_PORT'] ?? '') ?? 57117;

Future<Tunnel?> _dial() async {
  try {
    final s = await Socket.connect(
      '127.0.0.1',
      _port,
      timeout: const Duration(seconds: 2),
    );
    return (output: s, input: s);
  } on SocketException {
    return null;
  }
}

const _db = 'jeansh_live_safe';

void main() {
  late MongoClient client;
  late MongoEngine engine;
  var up = false;

  setUpAll(() async {
    final tunnel = await _dial();
    if (tunnel == null) {
      printOnFailure('skipped: no MongoDB on $_port');
      return;
    }
    up = true;
    client = await MongoClient.connect(tunnel);
    engine = MongoEngine(
      (db, c) => client.command(db, c, typedLongs: true),
      authSource: 'admin',
    );
    await client.command(_db, {'dropDatabase': 1});
    // 60 orders, ids in the order made.
    await engine.write(_db, {
      'insert': 'orders',
      'documents': [
        for (var i = 1; i <= 60; i++)
          {
            'n': i,
            'status': i.isEven ? 'done' : 'pending',
            'total': i * 1000,
            'customer': {'name': 'C$i', 'city': 'Bandung'},
          },
      ],
    });
  });

  tearDownAll(() async {
    if (!up) return;
    await client.command(_db, {'dropDatabase': 1});
    await client.close();
  });

  test(
    'the tree lists the database and its collections, with a count',
    () async {
      if (!up) return;
      final tree = await engine.tree();
      expect(tree[_db]!.map((c) => c.name), contains('orders'));
      expect(await engine.estimatedCount(_db, 'orders'), 60);
    },
  );

  test('paging: 25 a page, the last page exact, a filter counted', () async {
    if (!up) return;
    final first = await engine.find(
      const MongoQuery(db: _db, collection: 'orders', sort: {'n': 1}),
    );
    expect(first.documents, hasLength(25));
    expect(first.hasMore, isTrue);
    expect(first.total, 60);
    expect(first.documents.first['n'], 1);
    final last = await engine.find(
      const MongoQuery(db: _db, collection: 'orders', sort: {'n': 1}, skip: 50),
    );
    expect(last.documents, hasLength(10));
    expect(last.hasMore, isFalse);
    expect(last.total, 60);
    expect(last.totalIsExact, isTrue);
    final done = await engine.find(
      const MongoQuery(
        db: _db,
        collection: 'orders',
        filter: {
          'status': 'done',
          'total': {r'$gt': 50000},
        },
      ),
    );
    expect(done.total, 5);
    final slice = await engine.find(
      const MongoQuery(
        db: _db,
        collection: 'orders',
        sort: {'total': -1},
        projection: {'total': 1},
        size: 3,
        skip: 1,
      ),
    );
    expect(slice.documents.map((d) => d['total']), [59000, 58000, 57000]);
    expect(slice.documents.first.containsKey('status'), isFalse);
  });

  test(
    'an edit with the old-value guard lands, and a real conflict does not',
    () async {
      if (!up) return;
      final page = await engine.find(
        const MongoQuery(db: _db, collection: 'orders', filter: {'n': 1}),
      );
      final loaded = page.documents.single;
      expect(loaded['_id'], isA<Map>()); // an ObjectId, as EJSON
      final p = MongoPending()..edit(loaded, {...loaded, 'status': 'refunded'});
      final w = p.commands(_db, 'orders').single;
      final ok = await engine.write(_db, w.command);
      expect(ok.n, 1);
      expect(ok.modified, 1);
      final after = (await engine.find(
        const MongoQuery(db: _db, collection: 'orders', filter: {'n': 1}),
      )).documents.single;
      expect(after['status'], 'refunded');

      // Now a second user changes it before this one saves.
      final p2 = MongoPending()..edit(after, {...after, 'status': 'cancelled'});
      await client.command(_db, {
        'update': 'orders',
        'updates': [
          {
            'q': {'n': 1},
            'u': {
              r'$set': {'status': 'shipped'},
            },
          },
        ],
      });
      final conflict = await engine.write(
        _db,
        p2.commands(_db, 'orders').single.command,
      );
      expect(
        conflict.n,
        0,
      ); // nothing matched: the app says "changed since loaded"
      final now = (await engine.find(
        const MongoQuery(db: _db, collection: 'orders', filter: {'n': 1}),
      )).documents.single;
      expect(now['status'], 'shipped'); // the other user's value stands
    },
  );

  test('insert, clone and delete', () async {
    if (!up) return;
    final src = (await engine.find(
      const MongoQuery(db: _db, collection: 'orders', filter: {'n': 2}),
    )).documents.single;
    final clone = {
      for (final e in src.entries)
        if (e.key != '_id') e.key: e.value,
    };
    final p = MongoPending()
      ..inserts.add({...clone, 'n': 1002})
      ..inserts.add({'n': 1003, 'status': 'fresh'});
    for (final w in p.commands(_db, 'orders')) {
      expect((await engine.write(_db, w.command)).n, 2);
    }
    final inserted = (await engine.find(
      const MongoQuery(db: _db, collection: 'orders', filter: {'n': 1002}),
    )).documents.single;
    expect(inserted['_id'], isNot(src['_id'])); // the server made a new one
    expect(inserted['customer'], src['customer']);
    // delete the two
    final d = MongoPending()
      ..flagDelete(inserted)
      ..flagDelete(
        (await engine.find(
          const MongoQuery(db: _db, collection: 'orders', filter: {'n': 1003}),
        )).documents.single,
      );
    final r = await engine.write(_db, d.commands(_db, 'orders').single.command);
    expect(r.n, 2);
    expect(await engine.estimatedCount(_db, 'orders'), 60);
  });

  test('BSON types survive a read, an edit and a write', () async {
    if (!up) return;
    final stamp = DateTime.utc(2026, 12, 11, 8, 40, 12);
    await engine.write(_db, {
      'insert': 'types',
      'documents': [
        {
          'k': 'one',
          'i32': 42,
          'i64': {r'$numberLong': '9007199254740993'},
          'dbl': 2.5,
          'dec': {r'$numberDecimal': '19.99'},
          'when': {r'$date': stamp.toIso8601String()},
          'ref': {r'$oid': '6571f0c2e4b0a1d2c3f4a5b1'},
          're': {
            r'$regularExpression': {'pattern': '^ab+c', 'options': 'i'},
          },
          'flag': true,
          'nothing': null,
          'tags': ['a', 'b'],
        },
      ],
    });
    Future<Map<String, Object?>> read() async => (await engine.find(
      const MongoQuery(db: _db, collection: 'types', filter: {'k': 'one'}),
    )).documents.single;
    final d = await read();
    expect(d['i32'], 42);
    expect(d['dbl'], 2.5);
    expect(d['dec'], {r'$numberDecimal': '19.99'});
    expect(d['when'], {r'$date': '2026-12-11T08:40:12.000Z'});
    expect(d['ref'], {r'$oid': '6571f0c2e4b0a1d2c3f4a5b1'});
    expect(d['re'], {
      r'$regularExpression': {'pattern': '^ab+c', 'options': 'i'},
    });
    expect(d['flag'], true);
    expect(d['nothing'], isNull);
    expect(d['tags'], ['a', 'b']);
    expect(d['i64'], 9007199254740993); // read as an int, past 2^53 intact

    // Edit the Decimal128, the date and the ObjectId through the editor's
    // parsing, and save: the types must stay what they were.
    final edited = {
      ...d,
      'dec': parseFieldText(d['dec'], '20.50'),
      'when': parseFieldText(d['when'], '2027-01-02T03:04:05Z'),
      'ref': parseFieldText(d['ref'], 'AAAAAAAAAAAAAAAAAAAAAAAA'),
    };
    final p = MongoPending()..edit(d, edited);
    final r = await engine.write(_db, p.commands(_db, 'types').single.command);
    expect(r.n, 1);
    final back = await read();
    expect(back['dec'], {r'$numberDecimal': '20.50'});
    expect(back['when'], {r'$date': '2027-01-02T03:04:05.000Z'});
    expect(back['ref'], {r'$oid': 'aaaaaaaaaaaaaaaaaaaaaaaa'});
    // what was not touched is untouched
    expect(back['re'], d['re']);
    expect(back['tags'], d['tags']);
    expect(back['dbl'], 2.5);
    // and a guard on a Decimal128 matches on the server
    final p2 = MongoPending()
      ..edit(back, {...back, 'dec': parseFieldText(back['dec'], '1')});
    expect(
      (await engine.write(_db, p2.commands(_db, 'types').single.command)).n,
      1,
    );
  });

  test('create and drop an index; listed with size and use', () async {
    if (!up) return;
    await engine.command(
      _db,
      createIndexCommand(_db, 'orders', {
        'status': 1,
        'total': -1,
      }, unique: false),
    );
    await engine.command(
      _db,
      createIndexCommand(
        _db,
        'orders',
        {'n': 1},
        unique: true,
        name: 'n_unique',
      ),
    );
    var list = await engine.indexes(_db, 'orders');
    expect(
      list.map((i) => i.name),
      containsAll(['_id_', 'status_1_total_-1', 'n_unique']),
    );
    final u = list.firstWhere((i) => i.name == 'n_unique');
    expect(u.unique, isTrue);
    expect(u.keyText, 'n: 1');
    expect(u.bytes, isNotNull);
    expect(list.first.isId, isTrue);
    // the unique index now refuses a duplicate n
    await expectLater(
      engine.write(_db, {
        'insert': 'orders',
        'documents': [
          {'n': 5},
        ],
      }),
      throwsA(isA<Object>()),
    );
    await engine.command(_db, dropIndexCommand(_db, 'orders', 'n_unique'));
    await engine.command(
      _db,
      dropIndexCommand(_db, 'orders', 'status_1_total_-1'),
    );
    list = await engine.indexes(_db, 'orders');
    expect(list.map((i) => i.name), ['_id_']);
  });

  test(
    'runCommand: a find, an aggregate with \$out, a drop, an error',
    () async {
      if (!up) return;
      final found = await engine.runCommand(_db, {
        'find': 'orders',
        'filter': {'status': 'done'},
        'limit': 2,
      });
      expect(found.documents, hasLength(2));
      expect(found.note, '2 documents');
      final counted = await engine.runCommand(_db, {
        'aggregate': 'orders',
        'pipeline': [
          {
            r'$match': {'status': 'done'},
          },
          {r'$count': 'n'},
        ],
        'cursor': <String, Object?>{},
      });
      expect(counted.documents.single['n'], 30);
      await engine.runCommand(_db, {
        'aggregate': 'orders',
        'pipeline': [
          {
            r'$match': {
              'n': {r'$lte': 3},
            },
          },
          {r'$out': 'small'},
        ],
        'cursor': <String, Object?>{},
      });
      expect(await engine.estimatedCount(_db, 'small'), 3);
      final ok = await engine.runCommand(_db, {'drop': 'small'});
      expect(ok.note, 'OK');
      expect(await engine.estimatedCount(_db, 'small'), anyOf(isNull, 0));
      await expectLater(
        engine.runCommand(_db, {'nosuchcommand': 1}),
        throwsA(isA<Object>()),
      );
    },
  );

  test('an edit never changes a number\'s BSON type (checked with \$type)', () async {
    if (!up) return;
    await engine.write(_db, {
      'insert': 'nums',
      'documents': [
        {
          'k': 'n',
          'small64': {r'$numberLong': '7'},
          'big64': {r'$numberLong': '9007199254740993'},
          'int32': 7,
          'dbl': 7.0,
          'other': 'x',
        },
      ],
    });
    Future<Map<String, Object?>> read() async => (await engine.find(
      const MongoQuery(db: _db, collection: 'nums', filter: {'k': 'n'}),
    )).documents.single;
    Future<bool> isType(String field, String type) async =>
        (await engine.find(
          MongoQuery(
            db: _db,
            collection: 'nums',
            filter: {
              'k': 'n',
              field: {r'$type': type},
            },
          ),
          count: false,
        )).documents.length ==
        1;

    for (final (f, t) in [
      ('small64', 'long'),
      ('big64', 'long'),
      ('int32', 'int'),
      ('dbl', 'double'),
    ]) {
      expect(await isType(f, t), isTrue, reason: 'before: $f is $t');
    }
    final d = await read();
    expect(mongoTypeName(d['small64']), 'Int64');
    expect(mongoTypeName(d['big64']), 'Int64');
    expect(mongoTypeName(d['int32']), 'Int32');
    expect(mongoTypeName(d['dbl']), 'Double');

    // Edit every one of them, to a small number, through the editor's parsing.
    final edited = {
      ...d,
      'small64': parseFieldText(d['small64'], '9'),
      'big64': parseFieldText(d['big64'], '3'),
      'int32': parseFieldText(d['int32'], '8'),
      'dbl': parseFieldText(d['dbl'], '8'),
    };
    final p = MongoPending()..edit(d, edited);
    // the old-value guard carries the typed Int64s and still matches
    expect(
      (await engine.write(_db, p.commands(_db, 'nums').single.command)).n,
      1,
    );
    for (final (f, t) in [
      ('small64', 'long'),
      ('big64', 'long'),
      ('int32', 'int'),
      ('dbl', 'double'),
    ]) {
      expect(await isType(f, t), isTrue, reason: 'after: $f is still $t');
    }
    final back = await read();
    expect(back['small64'], {r'$numberLong': '9'});
    expect(back['big64'], {r'$numberLong': '3'});
    expect(back['int32'], 8);
    expect(back['dbl'], 8.0);
    // and a second edit, guarded on the values just written, lands too
    final p2 = MongoPending()
      ..edit(back, {...back, 'small64': parseFieldText(back['small64'], '10')});
    expect(
      (await engine.write(_db, p2.commands(_db, 'nums').single.command)).n,
      1,
    );
    expect(await isType('small64', 'long'), isTrue);
  });
}
