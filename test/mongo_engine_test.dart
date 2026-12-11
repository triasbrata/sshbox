import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mongo_engine.dart';
import 'package:sshbox/src/db/mongo_pending.dart';
import 'package:sshbox/src/db/wire.dart' show DbException;

import 'support/fake_mongo.dart';

Map<String, Object?> order(int i, {String status = 'pending'}) => {
  '_id': {r'$oid': i.toRadixString(16).padLeft(24, '0')},
  'status': status,
  'total': i * 1000,
};

FakeMongo seeded({int orders = 60}) => FakeMongo({
  'shop': {
    'orders': [
      for (var i = 1; i <= orders; i++)
        order(i, status: i.isEven ? 'done' : 'pending'),
    ],
    'users': [
      {'_id': 1, 'name': 'Sari'},
    ],
  },
  'admin': {},
});

void main() {
  group('the tree', () {
    test(
      'lists databases and collections in order, hiding system ones',
      () async {
        final e = MongoEngine(seeded().run, authSource: 'admin');
        final t = await e.tree();
        expect(t.keys, ['admin', 'shop']);
        expect(t['shop']!.map((c) => c.name), ['orders', 'users']);
        expect(t['admin'], isEmpty);
      },
    );

    test(
      'a user who may not list databases sees the one signed in to',
      () async {
        final fake = seeded()..denyListDatabases = true;
        final e = MongoEngine(fake.run, authSource: 'shop');
        expect((await e.tree()).keys, ['shop']);
      },
    );

    test("the estimated count comes from the collection's metadata", () async {
      final fake = seeded();
      final e = MongoEngine(fake.run, authSource: 'admin');
      expect(await e.estimatedCount('shop', 'orders'), 60);
      expect(fake.log.last.$2, {'count': 'orders'});
    });
  });

  group('paging', () {
    test(
      '25 a page by default, one more asked for to know there is a next',
      () async {
        final fake = seeded();
        final e = MongoEngine(fake.run, authSource: 'admin');
        final p = await e.find(
          const MongoQuery(db: 'shop', collection: 'orders'),
        );
        expect(p.documents, hasLength(25));
        expect(p.hasMore, isTrue);
        expect(p.total, 60);
        expect(p.totalIsExact, isFalse); // the estimate, not the filter's count
        final find = fake.log.firstWhere((l) => l.$2.containsKey('find')).$2;
        expect(find['limit'], 26);
        expect(find['skip'], 0);
      },
    );

    test('the last page knows its total without asking', () async {
      final fake = seeded();
      final e = MongoEngine(fake.run, authSource: 'admin');
      final p = await e.find(
        const MongoQuery(db: 'shop', collection: 'orders', skip: 50),
      );
      expect(p.documents, hasLength(10));
      expect(p.hasMore, isFalse);
      expect(p.total, 60);
      expect(p.totalIsExact, isTrue);
      expect(fake.log.where((l) => l.$2.containsKey('count')), isEmpty);
    });

    test('a filter asks the server how many match, exactly', () async {
      final fake = seeded();
      final e = MongoEngine(fake.run, authSource: 'admin');
      final p = await e.find(
        const MongoQuery(
          db: 'shop',
          collection: 'orders',
          filter: {'status': 'done'},
        ),
      );
      expect(p.documents, hasLength(25));
      expect(p.total, 30);
      expect(p.totalIsExact, isTrue);
    });

    test('a page size of 10 and a skip', () async {
      final e = MongoEngine(seeded().run, authSource: 'admin');
      final p = await e.find(
        const MongoQuery(db: 'shop', collection: 'orders', size: 10, skip: 10),
      );
      expect(p.documents.first['total'], 11000);
      expect(p.documents, hasLength(10));
    });

    test('sort and projection go to the server', () async {
      final e = MongoEngine(seeded().run, authSource: 'admin');
      final p = await e.find(
        const MongoQuery(
          db: 'shop',
          collection: 'orders',
          sort: {'total': -1},
          projection: {'status': 1},
          size: 3,
        ),
      );
      expect(p.documents.first.keys, containsAll(['_id', 'status']));
      expect(p.documents.first.containsKey('total'), isFalse);
      final sorted = await e.find(
        const MongoQuery(
          db: 'shop',
          collection: 'orders',
          sort: {'total': -1},
          size: 2,
        ),
      );
      expect(sorted.documents.map((d) => d['total']), [60000, 59000]);
    });
  });

  group('pending changes', () {
    test('nothing pending sends nothing', () {
      expect(MongoPending().commands('shop', 'orders'), isEmpty);
    });

    test('an edit is one update that matches the id and the old values', () {
      final p = MongoPending();
      final doc = order(1);
      p.edit(doc, {...doc, 'status': 'done'});
      final cmds = p.commands('shop', 'orders');
      expect(cmds, hasLength(1));
      final u = (cmds.single.command['updates'] as List).single as Map;
      expect(u['q'], {'_id': doc['_id'], 'status': 'pending'});
      expect(u['u'], {
        r'$set': {'status': 'done'},
      });
      expect(cmds.single.command[r'$db'], 'shop');
    });

    test(
      'a removed field is an unset, an added one is guarded by exists:false',
      () {
        final p = MongoPending();
        final doc = order(1);
        p.edit(doc, {'_id': doc['_id'], 'status': 'pending', 'note': 'hi'});
        final u =
            (p.commands('s', 'c').single.command['updates'] as List).single
                as Map;
        expect(u['u'], {
          r'$set': {'note': 'hi'},
          r'$unset': {'total': ''},
        });
        expect((u['q'] as Map)['note'], {r'$exists': false});
        expect((u['q'] as Map)['total'], 1000);
      },
    );

    test('editing back to the original forgets the change', () {
      final p = MongoPending();
      final doc = order(1);
      p.edit(doc, {...doc, 'status': 'done'});
      p.edit(doc, {...doc, 'status': 'pending'});
      expect(p.isEmpty, isTrue);
    });

    test('a second edit still guards on the first loaded values', () {
      final p = MongoPending();
      final doc = order(1);
      p.edit(doc, {...doc, 'status': 'a'});
      p.edit({...doc, 'status': 'a'}, {...doc, 'status': 'b'});
      final u =
          (p.commands('s', 'c').single.command['updates'] as List).single
              as Map;
      expect((u['q'] as Map)['status'], 'pending');
    });

    test('commands run updates, deletes, then inserts, each one command', () {
      final p = MongoPending()
        ..edit(order(1), {...order(1), 'status': 'x'})
        ..flagDelete(order(2))
        ..flagDelete(order(3))
        ..inserts.add({'status': 'new'});
      final cmds = p.commands('shop', 'orders');
      expect(cmds.map((c) => c.kind), ['update', 'delete', 'insert']);
      expect(cmds.map((c) => c.count), [1, 2, 1]);
      expect(p.count, 4);
      final d = (cmds[1].command['deletes'] as List).cast<Map>();
      expect(d.every((x) => x['limit'] == 1), isTrue);
      expect(cmds[0].text, contains('"update": "orders"'));
      expect(cmds[0].line, isNot(contains('\n')));
    });

    test('flagging a deletion drops the edit, an edit drops the flag', () {
      final p = MongoPending();
      final doc = order(1);
      p.edit(doc, {...doc, 'status': 'x'});
      p.flagDelete(doc);
      expect(p.edits, isEmpty);
      p.edit(doc, {...doc, 'status': 'y'});
      expect(p.deletes, isEmpty);
      p.flagDelete(doc);
      p.unflagDelete(doc);
      expect(p.isEmpty, isTrue);
    });
  });

  group('saving through the engine', () {
    test('an edit lands, a delete lands, an insert lands', () async {
      final fake = seeded(orders: 3);
      final e = MongoEngine(fake.run, authSource: 'admin');
      final p = MongoPending()
        ..edit(order(1), {...order(1), 'status': 'done'})
        ..flagDelete(order(2))
        ..inserts.add({'status': 'fresh', 'total': 5});
      for (final w in p.commands('shop', 'orders')) {
        final r = await e.write('shop', w.command);
        expect(r.n, w.count, reason: w.kind);
      }
      final docs = fake.data['shop']!['orders']!;
      expect(docs, hasLength(3));
      expect(docs.firstWhere((d) => d['total'] == 1000)['status'], 'done');
      expect(docs.any((d) => d['total'] == 2000), isFalse);
      expect(docs.any((d) => d['status'] == 'fresh'), isTrue);
    });

    test(
      'a document changed on the server since it was loaded is not overwritten',
      () async {
        final fake = seeded(orders: 3);
        final e = MongoEngine(fake.run, authSource: 'admin');
        final loaded = order(1);
        final p = MongoPending()..edit(loaded, {...loaded, 'status': 'done'});
        // someone else got there first
        fake.data['shop']!['orders']!.first['status'] = 'cancelled';
        final r = await e.write(
          'shop',
          p.commands('shop', 'orders').single.command,
        );
        expect(r.n, 0); // nothing matched: the caller says "document changed"
        expect(fake.data['shop']!['orders']!.first['status'], 'cancelled');
      },
    );

    test('a refused write throws what the server said', () async {
      final fake = seeded(orders: 1);
      final e = MongoEngine(fake.run, authSource: 'admin');
      await expectLater(
        e.write('shop', {
          'insert': 'orders',
          'documents': [order(1)],
        }),
        throwsA(
          isA<DbException>().having(
            (x) => x.message,
            'message',
            contains('duplicate key'),
          ),
        ),
      );
    });
  });

  group('indexes', () {
    test('listed with size and use; _id is marked', () async {
      final fake = seeded();
      fake.indexes['shop'] = {
        'orders': [
          {
            'key': {'_id': 1},
            'name': '_id_',
          },
          {
            'key': {'status': 1, 'total': -1},
            'name': 'status_1_total_-1',
            'unique': true,
          },
          {
            'key': {'at': 1},
            'name': 'ttl',
            'expireAfterSeconds': 3600,
          },
        ],
      };
      final e = MongoEngine(fake.run, authSource: 'admin');
      final list = await e.indexes('shop', 'orders');
      expect(list.map((i) => i.name), ['_id_', 'status_1_total_-1', 'ttl']);
      expect(list.first.isId, isTrue);
      expect(list[1].unique, isTrue);
      expect(list[1].keyText, 'status: 1, total: -1');
      expect(list[2].ttlSeconds, 3600);
      expect(list[1].bytes, 8192);
      expect(list[1].ops, 7);
    });

    test(
      'without the right to see sizes or use, the list still comes',
      () async {
        final fake = seeded()..failIndexStats = true;
        final e = MongoEngine(fake.run, authSource: 'admin');
        final list = await e.indexes('shop', 'orders');
        expect(list.single.name, '_id_');
        expect(list.single.ops, isNull);
      },
    );

    test('create and drop commands, exact', () async {
      final c = createIndexCommand(
        'shop',
        'orders',
        {'a': 1, 'b': -1},
        unique: true,
        ttlSeconds: 60,
      );
      expect(c['createIndexes'], 'orders');
      expect((c['indexes'] as List).single, {
        'key': {'a': 1, 'b': -1},
        'name': 'a_1_b_-1',
        'unique': true,
        'expireAfterSeconds': 60,
      });
      expect(c[r'$db'], 'shop');
      expect(dropIndexCommand('shop', 'orders', 'a_1'), {
        'dropIndexes': 'orders',
        'index': 'a_1',
        r'$db': 'shop',
      });
      final fake = seeded();
      final e = MongoEngine(fake.run, authSource: 'admin');
      await e.command('shop', c);
      expect((await e.indexes('shop', 'orders')).map((i) => i.name), [
        '_id_',
        'a_1_b_-1',
      ]);
      await e.command('shop', dropIndexCommand('shop', 'orders', 'a_1_b_-1'));
      expect((await e.indexes('shop', 'orders')).map((i) => i.name), ['_id_']);
    });
  });

  group('field editing keeps the type', () {
    test('type labels', () {
      expect(mongoTypeName({r'$oid': 'x'}), 'ObjectId');
      expect(mongoTypeName({r'$date': 'x'}), 'Date');
      expect(mongoTypeName('a'), 'String');
      expect(mongoTypeName(1), 'Int32');
      expect(mongoTypeName(1 << 40), 'Int64');
      expect(mongoTypeName(1.5), 'Double');
      expect(mongoTypeName(true), 'Boolean');
      expect(mongoTypeName(null), 'Null');
      expect(mongoTypeName([1]), 'Array');
      expect(mongoTypeName({'a': 1}), 'Object');
      expect(mongoTypeName({r'$numberDecimal': '1'}), 'Decimal128');
    });

    test('a string stays a string whatever it looks like', () {
      expect(parseFieldText('a', '42'), '42');
      expect(parseFieldText('a', '{"x":1}'), '{"x":1}');
    });

    test('an Int64 stays an Int64, small or big, when edited', () {
      expect(parseFieldText({r'$numberLong': '7'}, '9'), {r'$numberLong': '9'});
      expect(parseFieldText(9007199254740993, '5'), {r'$numberLong': '5'});
      expect(parseFieldText(9007199254740993, '9007199254740995'), 9007199254740995);
      expect(parseFieldText(7, '9'), 9); // an Int32 stays one
      expect(() => parseFieldText({r'$numberLong': '7'}, 'x'), throwsFormatException);
    });

    test('numbers stay numbers, and refuse text', () {
      expect(parseFieldText(5, '7'), 7);
      expect(parseFieldText(1.5, '2'), 2.0);
      expect(parseFieldText(1.5, '2'), isA<double>());
      expect(() => parseFieldText(5, 'x'), throwsFormatException);
    });

    test('an ObjectId and a date keep their wrapper and are checked', () {
      expect(parseFieldText({r'$oid': 'a'}, '6571F0C2E4B0A1D2C3F4A5B1'), {
        r'$oid': '6571f0c2e4b0a1d2c3f4a5b1',
      });
      expect(
        () => parseFieldText({r'$oid': 'a'}, 'nope'),
        throwsFormatException,
      );
      expect(parseFieldText({r'$date': 'a'}, '2026-12-11T08:40:12Z'), {
        r'$date': '2026-12-11T08:40:12.000Z',
      });
      expect(
        () => parseFieldText({r'$date': 'a'}, 'tomorrow'),
        throwsFormatException,
      );
    });

    test(
      'objects, arrays and null are read as JSON, so a type can change there',
      () {
        expect(parseFieldText({'a': 1}, '{"a": 2}'), {'a': 2});
        expect(parseFieldText(null, '5'), 5);
        expect(parseFieldText(null, '"x"'), 'x');
        expect(parseFieldText([1], "['a']"), ['a']);
        expect(() => parseFieldText({'a': 1}, '{oops'), throwsFormatException);
      },
    );

    test('field text shows the inner value', () {
      expect(fieldText({r'$oid': 'abc'}), 'abc');
      expect(
        fieldText({r'$date': '2026-01-01T00:00:00Z'}),
        '2026-01-01T00:00:00Z',
      );
      expect(fieldText('x'), 'x');
      expect(fieldText(3), '3');
      expect(fieldText({'a': 1}), contains('"a": 1'));
    });
  });
}
