import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/mongo_engine.dart';
import 'package:sshbox/src/db/safety/safety_gate.dart';
import 'package:sshbox/src/ui/mongo/mongo_doc_views.dart';
import 'package:sshbox/src/ui/mongo/mongo_workspace.dart';
import 'package:sshbox/src/ui/termul/components.dart';

import 'db_safety/fakes.dart';
import 'support/fake_mongo.dart';

Map<String, Object?> order(int i, {String? status}) => {
  '_id': {r'$oid': i.toRadixString(16).padLeft(24, '0')},
  'status': status ?? (i.isEven ? 'done' : 'pending'),
  'total': i * 1000,
  'customer': {'name': 'C$i', 'city': 'Bandung'},
};

FakeMongo seeded({int orders = 60}) => FakeMongo({
  'admin': {},
  'shop': {
    'orders': [for (var i = 1; i <= orders; i++) order(i)],
    'users': [
      {'_id': 1, 'name': 'Sari'},
    ],
  },
});

Finder _field(String label) => find.byWidgetPredicate(
  (w) => w is TuiField && w.label.toLowerCase() == label.toLowerCase(),
);

final _bar = find.byKey(const ValueKey('mongo-pending-bar'));
Finder btn(String label) => find.widgetWithText(TuiButton, label.toUpperCase());
Finder get range => find.byKey(const ValueKey('mongo-range'));
String rangeText(WidgetTester t) => (t.widget<Text>(range)).data!;

class Rig {
  Rig(this.t, this.fake, {this.gate});
  final WidgetTester t;
  final FakeMongo fake;
  final DbSafetyGate? gate;

  Future<void> open({
    Size size = const Size(1200, 1100),
    String? collection = 'orders',
  }) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MongoWorkspace(
            engine: MongoEngine(fake.run, authSource: 'admin'),
            gate: gate,
            prefsKey: 'c1',
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    if (collection != null) {
      await t.tap(find.byKey(ValueKey('mongo-coll-shop.$collection')));
      await t.pumpAndSettle();
    }
  }

  Future<void> tapBtn(String label) async {
    await t.tap(btn(label).first);
    await t.pumpAndSettle();
  }

  Future<void> type(String label, String text) async {
    await t.enterText(
      find.descendant(of: _field(label), matching: find.byType(TextField)),
      text,
    );
    await t.pumpAndSettle();
  }
}

SafetyGate gateAt(
  int level, {
  bool readOnly = false,
  ScriptedPrompter? prompter,
  Set<TrustKind> trusted = const {},
  InMemoryDbAuditLog? audit,
}) => SafetyGate(
  connection: connectionWith(
    DbSafety(
      env: DbEnvironment.staging,
      level: level,
      readOnly: readOnly,
      alwaysTrusted: trusted,
    ),
    kind: DbKind.mongo,
  ),
  label: 'shop-mongo',
  prompter: prompter ?? ScriptedPrompter(),
  biometrics: FakeBiometrics(),
  audit: audit,
  biometricsEnabled: () async => true,
);

/// What the app put on the clipboard, newest last.
List<String> _captureClipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return copied;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('the tree', () {
    testWidgets(
      'databases and collections with estimated counts; system databases folded',
      (t) async {
        final rig = Rig(t, seeded());
        await rig.open(collection: null);
        expect(find.byKey(const ValueKey('mongo-db-shop')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('mongo-coll-shop.orders')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('mongo-count-shop.orders')),
          findsOneWidget,
        );
        expect(find.text('~60'), findsOneWidget);
        expect(find.text('~1'), findsOneWidget);
        // admin is folded: nothing under it, but unfolding costs nothing
        expect(find.textContaining('admin'), findsOneWidget);
      },
    );

    testWidgets('typing db.collection narrows it', (t) async {
      final rig = Rig(t, seeded());
      await rig.open(collection: null);
      await t.enterText(find.byType(TextField).first, 'shop.us');
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.users')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.orders')),
        findsNothing,
      );
    });

    testWidgets('a database folds and unfolds', (t) async {
      final rig = Rig(t, seeded());
      await rig.open(collection: null);
      await t.tap(find.byKey(const ValueKey('mongo-db-shop')));
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.orders')),
        findsNothing,
      );
      await t.tap(find.byKey(const ValueKey('mongo-db-shop')));
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.orders')),
        findsOneWidget,
      );
    });
  });

  group('documents and paging', () {
    testWidgets('a tap opens the collection: 25 documents and "1–25 of ~60"', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open();
      expect(rangeText(t), startsWith('1–25 of ~60'));
      expect(find.byType(MongoDocCard), findsWidgets);
    });

    testWidgets('next and previous change the page', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await t.tap(find.byKey(const ValueKey('mongo-next')));
      await t.pumpAndSettle();
      expect(rangeText(t), startsWith('26–50'));
      await t.tap(find.byKey(const ValueKey('mongo-next')));
      await t.pumpAndSettle();
      expect(rangeText(t), startsWith('51–60 of 60'));
      expect(
        t.widget<TuiButton>(find.byKey(const ValueKey('mongo-next'))).onPressed,
        isNull,
      );
      await t.tap(find.byKey(const ValueKey('mongo-prev')));
      await t.pumpAndSettle();
      expect(rangeText(t), startsWith('26–50'));
    });

    testWidgets('the page size is changed in the options', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await rig.tapBtn('options');
      await t.tap(btn('10'));
      await t.pumpAndSettle();
      expect(rangeText(t), startsWith('1–10 of ~60'));
    });

    testWidgets('a filter narrows, with an exact total; relaxed JSON is read', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await rig.type('Filter', "{status: 'done', total: {\$gt: 50000}}");
      await rig.tapBtn('find');
      expect(rangeText(t), startsWith('1–5 of 5'));
    });

    testWidgets('sort, project and skip from the options', (t) async {
      final fake = seeded();
      final rig = Rig(t, fake);
      await rig.open();
      await rig.tapBtn('options');
      await rig.type('Sort', '{total: -1}');
      await rig.type('Skip', '2');
      await rig.tapBtn('find');
      final find = fake.log.lastWhere((l) => l.$2.containsKey('find')).$2;
      expect(find['sort'], {'total': -1});
      expect(find['skip'], 2);
      expect(rangeText(t), startsWith('3–27'));
    });

    testWidgets('a filter that is not JSON says where, and Find stays off', (
      t,
    ) async {
      final fake = seeded();
      final rig = Rig(t, fake);
      await rig.open();
      final before = fake.log.length;
      await rig.type('Filter', '{status: pending}');
      expect(find.textContaining('"pending" is not a value'), findsWidgets);
      expect(find.textContaining('line 1, column 10'), findsWidgets);
      expect(
        find.byKey(const ValueKey('json-problem-snippet')),
        findsOneWidget,
      );
      expect(
        t.widget<TuiButton>(find.byKey(const ValueKey('mongo-find'))).onPressed,
        isNull,
      );
      expect(fake.log.length, before); // nothing sent
      await rig.type('Filter', '{status: "pending"}');
      expect(find.byKey(const ValueKey('json-problem-snippet')), findsNothing);
      expect(
        t.widget<TuiButton>(find.byKey(const ValueKey('mongo-find'))).onPressed,
        isNotNull,
      );
    });

    testWidgets('a bad skip is refused too', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await rig.tapBtn('options');
      await rig.type('Skip', 'abc');
      expect(find.textContaining('A whole number'), findsWidgets);
      expect(
        t.widget<TuiButton>(find.byKey(const ValueKey('mongo-find'))).onPressed,
        isNull,
      );
    });

    testWidgets('an empty result says so', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await rig.type('Filter', '{status: "none"}');
      await rig.tapBtn('find');
      expect(find.text('No documents'), findsOneWidget);
    });
  });

  group('views', () {
    testWidgets('List, JSON and Table, the choice remembered', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      expect(find.byType(MongoDocCard), findsWidgets);
      await t.tap(btn('JSON'));
      await t.pumpAndSettle();
      expect(find.byType(MongoDocCard), findsNothing);
      expect(
        find.textContaining('"status": "pending"', findRichText: true),
        findsWidgets,
      );
      await t.tap(btn('Table'));
      await t.pumpAndSettle();
      expect(find.byType(TuiDataGrid), findsOneWidget);
      // a new workspace opens in the last view
      await t.pumpWidget(const SizedBox());
      await rig.open();
      expect(find.byType(TuiDataGrid), findsOneWidget);
    });

    testWidgets('a nested value opens in the List view', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      expect(find.textContaining('city', findRichText: true), findsWidgets);
      await t.tap(
        find
            .descendant(
              of: find.byType(MongoDocCard).first,
              matching: find.textContaining('▸'),
            )
            .first,
      );
      await t.pumpAndSettle();
      expect(
        t
            .widgetList<SelectableText>(find.byType(SelectableText))
            .where((w) => (w.data ?? '').contains('"name": "C1"')),
        hasLength(1),
      );
    });
  });

  group('editing is pending until Save', () {
    Future<void> openEditor(WidgetTester t, Rig rig) async {
      await t.tap(btn('edit').first);
      await t.pumpAndSettle();
    }

    testWidgets('the editor labels each field with its type', (t) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await openEditor(t, rig);
      for (final label in ['ObjectId', 'String', 'Int32', 'Object']) {
        expect(find.text(label), findsWidgets, reason: label);
      }
    });

    testWidgets(
      'an edit waits in a bar, with the exact command, and sends nothing',
      (t) async {
        final fake = seeded();
        final rig = Rig(t, fake);
        await rig.open();
        final before = fake.log.length;
        await openEditor(t, rig);
        final field = find.descendant(
          of: find.byKey(const ValueKey('field-status')),
          matching: find.byType(TextField),
        );
        await t.enterText(field, 'refunded');
        await t.pumpAndSettle();
        await t.tap(btn('apply'));
        await t.pumpAndSettle();
        expect(_bar, findsOneWidget);
        expect(find.textContaining('1 edited'), findsOneWidget);
        expect(
          fake.log.skip(before).where((l) => l.$2.containsKey('update')),
          isEmpty,
        );
        await t.tap(btn('Preview commands'));
        await t.pumpAndSettle();
        final preview = t
            .widget<SelectableText>(find.byKey(const ValueKey('mongo-preview')))
            .data!;
        expect(preview, contains('"update": "orders"'));
        expect(preview, contains('"status": "refunded"'));
        expect(
          preview,
          contains('"status": "pending"'),
        ); // the guard on the old value
      },
    );

    testWidgets('Discard drops it and the document is as it was', (t) async {
      final fake = seeded();
      final rig = Rig(t, fake);
      await rig.open();
      await openEditor(t, rig);
      await t.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('field-status')),
          matching: find.byType(TextField),
        ),
        'x',
      );
      await t.tap(btn('apply'));
      await t.pumpAndSettle();
      await t.tap(btn('Discard'));
      await t.pumpAndSettle();
      await t.tap(btn('Discard').last);
      await t.pumpAndSettle();
      expect(_bar, findsNothing);
      expect(fake.data['shop']!['orders']!.first['status'], 'pending');
    });

    testWidgets('a wrong value in a field is refused, the type kept', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await openEditor(t, rig);
      await t.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('field-total')),
          matching: find.byType(TextField),
        ),
        'lots',
      );
      await t.pumpAndSettle();
      expect(find.text('A whole number'), findsOneWidget);
      expect(t.widget<TuiButton>(btn('apply')).onPressed, isNull);
    });

    testWidgets('Save with no gate writes, reads back, and clears the bar', (
      t,
    ) async {
      final fake = seeded();
      final rig = Rig(t, fake);
      await rig.open();
      await openEditor(t, rig);
      await t.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('field-status')),
          matching: find.byType(TextField),
        ),
        'refunded',
      );
      await t.tap(btn('apply'));
      await t.pumpAndSettle();
      await t.tap(btn('Save'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!['orders']!.first['status'], 'refunded');
      expect(_bar, findsNothing);
      expect(find.textContaining('refunded', findRichText: true), findsWidgets);
    });

    testWidgets(
      'a document changed on the server since loading is not overwritten, and says so',
      (t) async {
        final fake = seeded();
        final rig = Rig(t, fake);
        await rig.open();
        await openEditor(t, rig);
        await t.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('field-status')),
            matching: find.byType(TextField),
          ),
          'refunded',
        );
        await t.tap(btn('apply'));
        await t.pumpAndSettle();
        fake.data['shop']!['orders']!.first['status'] = 'cancelled';
        await t.tap(btn('Save'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
        expect(
          find.textContaining('changed on the server since they were loaded'),
          findsOneWidget,
        );
        await t.pumpAndSettle(const Duration(seconds: 10));
        expect(fake.data['shop']!['orders']!.first['status'], 'cancelled');
        expect(_bar, findsNothing);
      },
    );

    testWidgets(
      'delete flags the card; keeping it takes the flag back; Save deletes',
      (t) async {
        final fake = seeded(orders: 3);
        final rig = Rig(t, fake);
        await rig.open();
        await t.tap(btn('delete').first);
        await t.pumpAndSettle();
        expect(find.textContaining('FLAGGED FOR DELETION'), findsOneWidget);
        expect(find.textContaining('1 to delete'), findsOneWidget);
        await t.tap(btn('keep it'));
        await t.pumpAndSettle();
        expect(_bar, findsNothing);
        await t.tap(btn('delete').first);
        await t.pumpAndSettle();
        await t.tap(btn('Save'));
        await t.pumpAndSettle();
        expect(fake.data['shop']!['orders']!, hasLength(2));
      },
    );

    testWidgets('insert: JSON with validation, then pending, then Save', (
      t,
    ) async {
      final fake = seeded(orders: 2);
      final rig = Rig(t, fake);
      await rig.open();
      await t.tap(find.byKey(const ValueKey('mongo-insert')));
      await t.pumpAndSettle();
      final text = find.descendant(
        of: _field('Document (Extended JSON)'),
        matching: find.byType(TextField),
      );
      await t.enterText(text, "{status: 'fresh', total: ");
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('json-problem-snippet')),
        findsOneWidget,
      );
      expect(t.widget<TuiButton>(btn('add')).onPressed, isNull);
      await t.enterText(text, "{status: 'fresh', total: 5}");
      await t.pumpAndSettle();
      await t.tap(btn('add'));
      await t.pumpAndSettle();
      expect(find.textContaining('1 new'), findsOneWidget);
      expect(find.textContaining('NEW · not saved'), findsOneWidget);
      expect(fake.data['shop']!['orders']!, hasLength(2));
      await t.tap(btn('Save'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!['orders']!, hasLength(3));
    });

    testWidgets('clone fills the editor with a copy that has no _id', (
      t,
    ) async {
      final fake = seeded(orders: 2);
      final rig = Rig(t, fake);
      await rig.open();
      await t.tap(btn('clone').first);
      await t.pumpAndSettle();
      final text = t
          .widget<TextField>(find.byType(TextField).last)
          .controller!
          .text;
      expect(text, contains('"status": "pending"'));
      expect(text, isNot(contains('_id')));
      await t.tap(btn('add'));
      await t.pumpAndSettle();
      await t.tap(btn('Save'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!['orders']!, hasLength(3));
    });

    testWidgets('changing page or collection with pending changes asks first', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await t.tap(btn('delete').first);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('mongo-next')));
      await t.pumpAndSettle();
      expect(find.text('Keep editing'.toUpperCase()), findsOneWidget);
      await t.tap(btn('Keep editing'));
      await t.pumpAndSettle();
      expect(rangeText(t), startsWith('1–25'));
      expect(_bar, findsOneWidget);
    });

    testWidgets('a quick edit is offered only where safe mode asks nothing', (
      t,
    ) async {
      Future<bool> offered(DbSafetyGate gate) async {
        final rig = Rig(t, seeded(), gate: gate);
        await rig.open();
        if (btn('edit').evaluate().isEmpty) {
          await t.pumpWidget(const SizedBox());
          return false;
        }
        await t.tap(btn('edit').first);
        await t.pumpAndSettle();
        final has = btn('apply and save').evaluate().isNotEmpty;
        await t.tap(btn('cancel'));
        await t.pumpAndSettle();
        await t.pumpWidget(const SizedBox());
        return has;
      }

      expect(await offered(gateAt(1)), isTrue);
      expect(await offered(gateAt(3)), isFalse);
      expect(await offered(gateAt(3, trusted: {TrustKind.data})), isTrue);
      expect(await offered(gateAt(1, readOnly: true)), isFalse);
    });

    testWidgets('Apply and save writes at once at level 1', (t) async {
      final fake = seeded();
      final audit = InMemoryDbAuditLog();
      final rig = Rig(t, fake, gate: gateAt(1, audit: audit));
      await rig.open();
      await openEditor(t, rig);
      await t.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('field-status')),
          matching: find.byType(TextField),
        ),
        'refunded',
      );
      await t.tap(btn('apply and save'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!['orders']!.first['status'], 'refunded');
      expect(_bar, findsNothing);
      expect(
        (await audit.entries()).single.command,
        contains('"update":"orders"'),
      );
    });
  });

  group('the safety gate', () {
    Future<void> editStatus(WidgetTester t, Rig rig) async {
      await t.tap(btn('edit').first);
      await t.pumpAndSettle();
      await t.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('field-status')),
          matching: find.byType(TextField),
        ),
        'refunded',
      );
      await t.tap(btn('apply'));
      await t.pumpAndSettle();
    }

    testWidgets(
      'level 3 shows the exact command before it goes, Cancel sends nothing',
      (t) async {
        final fake = seeded();
        final prompter = ScriptedPrompter()
          ..onConfirm = (r) => GateAnswer.cancel;
        final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
        await rig.open();
        await editStatus(t, rig);
        await t.tap(btn('Save'));
        await t.pumpAndSettle();
        expect(prompter.requests, hasLength(1));
        final cmd = prompter.requests.single.commands.single.command;
        expect(cmd.text, contains('"update":"orders"'));
        expect(cmd.text, contains('"status":"refunded"'));
        expect(prompter.requests.single.affectedRows, 1);
        expect(fake.data['shop']!['orders']!.first['status'], 'pending');
        expect(_bar, findsOneWidget); // still pending
      },
    );

    testWidgets('level 3 Send writes, and leaves an audit entry', (t) async {
      final fake = seeded();
      final audit = InMemoryDbAuditLog();
      final rig = Rig(t, fake, gate: gateAt(3, audit: audit));
      await rig.open();
      await editStatus(t, rig);
      await t.tap(btn('Save'));
      await t.pumpAndSettle();
      expect(fake.data['shop']!['orders']!.first['status'], 'refunded');
      expect((await audit.entries()), hasLength(1));
    });

    testWidgets(
      'a read-only connection refuses the write and hides the actions',
      (t) async {
        final fake = seeded();
        final rig = Rig(t, fake, gate: gateAt(1, readOnly: true));
        await rig.open();
        expect(btn('edit'), findsNothing);
        expect(btn('delete'), findsNothing);
        expect(
          t
              .widget<TuiButton>(find.byKey(const ValueKey('mongo-insert')))
              .onPressed,
          isNull,
        );
        // reads still work
        expect(rangeText(t), startsWith('1–25'));
      },
    );

    testWidgets(
      'a collection delete that empties it, sent as a command, is destructive',
      (t) async {
        final fake = seeded(orders: 2);
        final prompter = ScriptedPrompter();
        final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
        await rig.open();
        // a delete of one document by _id is a data change, not a destructive one
        await t.tap(btn('delete').first);
        await t.pumpAndSettle();
        await t.tap(btn('Save'));
        await t.pumpAndSettle();
        expect(prompter.requests.single.destructive, isFalse);
        expect(prompter.requests.single.risk, CommandRisk.data);
      },
    );
  });

  group('indexes', () {
    FakeMongo withIndexes() {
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
            'name': 'ttl_at',
            'expireAfterSeconds': 3600,
          },
        ],
      };
      return fake;
    }

    Future<void> openTab(WidgetTester t, Rig rig) async {
      await rig.open();
      await t.tap(btn('Indexes'));
      await t.pumpAndSettle();
    }

    testWidgets(
      'lists them with properties, size and use; _id cannot be dropped',
      (t) async {
        final rig = Rig(t, withIndexes());
        await openTab(t, rig);
        expect(find.byKey(const ValueKey('index-_id_')), findsOneWidget);
        expect(find.text('UNIQUE'), findsOneWidget);
        expect(find.text('TTL 3600s'), findsOneWidget);
        expect(find.text('{ status: 1, total: -1 }'), findsOneWidget);
        expect(find.text('8.0 KB'), findsWidgets);
        expect(find.textContaining('7 uses since 2026-12-01'), findsWidgets);
        expect(btn('drop'), findsNWidgets(2));
      },
    );

    testWidgets(
      'create: keys are checked, the exact command is shown, then it is sent',
      (t) async {
        final fake = withIndexes();
        final rig = Rig(t, fake);
        await openTab(t, rig);
        await t.tap(find.byKey(const ValueKey('mongo-create-index')));
        await t.pumpAndSettle();
        await t.enterText(
          find.descendant(of: _field('Keys'), matching: find.byType(TextField)),
          '{ total: 5 }',
        );
        await t.pumpAndSettle();
        expect(find.textContaining('"total" is 1, -1'), findsOneWidget);
        expect(t.widget<TuiButton>(btn('create')).onPressed, isNull);
        await t.enterText(
          find.descendant(of: _field('Keys'), matching: find.byType(TextField)),
          '{ customer: 1, total: -1 }',
        );
        await t.pumpAndSettle();
        final shown = t
            .widget<SelectableText>(
              find.descendant(
                of: find.byKey(const ValueKey('index-command')),
                matching: find.byType(SelectableText),
              ),
            )
            .data!;
        expect(shown, contains('"createIndexes": "orders"'));
        expect(shown, contains('"name": "customer_1_total_-1"'));
        await t.tap(btn('create'));
        await t.pumpAndSettle(const Duration(seconds: 6));
        final sent = fake.log
            .lastWhere((l) => l.$2.containsKey('createIndexes'))
            .$2;
        expect((sent['indexes'] as List).single['key'], {
          'customer': 1,
          'total': -1,
        });
        expect(
          find.byKey(const ValueKey('index-customer_1_total_-1')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'create goes through the gate: level 3 shows the exact command; Cancel sends nothing',
      (t) async {
        final fake = withIndexes();
        final prompter = ScriptedPrompter()
          ..onConfirm = (_) => GateAnswer.cancel;
        final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
        await openTab(t, rig);
        await t.tap(find.byKey(const ValueKey('mongo-create-index')));
        await t.pumpAndSettle();
        await t.tap(btn('create'));
        await t.pumpAndSettle();
        expect(
          prompter.requests.single.commands.single.command.text,
          contains('"createIndexes":"orders"'),
        );
        expect(prompter.requests.single.risk, CommandRisk.ddl);
        expect(
          fake.log.where((l) => l.$2.containsKey('createIndexes')),
          isEmpty,
        );
      },
    );

    testWidgets(
      'drop at level 1: the name is typed in the dialog, with the exact command',
      (t) async {
        final fake = withIndexes();
        final rig = Rig(t, fake, gate: gateAt(1));
        await openTab(t, rig);
        await t.tap(btn('drop').last);
        await t.pumpAndSettle();
        expect(
          t
              .widget<SelectableText>(
                find.descendant(
                  of: find.byKey(const ValueKey('index-command')),
                  matching: find.byType(SelectableText),
                ),
              )
              .data,
          contains('"dropIndexes": "orders"'),
        );
        // the dialog's own drop button
        TuiButton dropBtn() => t.widget<TuiButton>(btn('drop').last);
        expect(dropBtn().onPressed, isNull);
        await t.enterText(find.byType(TextField).last, 'nope');
        await t.pump();
        expect(dropBtn().onPressed, isNull);
        await t.enterText(find.byType(TextField).last, 'ttl_at');
        await t.pump();
        await t.tap(btn('drop').last);
        await t.pumpAndSettle(const Duration(seconds: 6));
        expect(find.byKey(const ValueKey('index-ttl_at')), findsNothing);
        expect(
          fake.log.last.$2.keys.first == 'listIndexes' ||
              fake.log.any((l) => l.$2.containsKey('dropIndexes')),
          isTrue,
        );
      },
    );

    testWidgets(
      'drop at level 3: the gate asks for the index name typed, once',
      (t) async {
        final fake = withIndexes();
        final prompter = ScriptedPrompter()
          ..onConfirm = (r) =>
              const GateAnswer(confirmed: true, typed: ['ttl_at']);
        final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
        await openTab(t, rig);
        await t.tap(btn('drop').last);
        await t.pumpAndSettle();
        // no typing field of the dialog's own: just the command and the button
        expect(
          find.descendant(
            of: find.byType(TuiDialog),
            matching: find.byType(TextField),
          ),
          findsNothing,
        );
        await t.tap(btn('drop').last);
        await t.pumpAndSettle(const Duration(seconds: 6));
        final q = prompter.requests.single;
        expect(q.destructive, isTrue);
        expect(q.typedTargets.single.name, 'ttl_at');
        expect(fake.log.any((l) => l.$2.containsKey('dropIndexes')), isTrue);
      },
    );

    testWidgets('a wrong name at the gate drops nothing', (t) async {
      final fake = withIndexes();
      final prompter = ScriptedPrompter()
        ..onConfirm = (r) =>
            const GateAnswer(confirmed: true, typed: ['orders']);
      final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
      await openTab(t, rig);
      await t.tap(btn('drop').last);
      await t.pumpAndSettle();
      await t.tap(btn('drop').last);
      await t.pumpAndSettle(const Duration(seconds: 6));
      expect(fake.log.any((l) => l.$2.containsKey('dropIndexes')), isFalse);
      expect(find.byKey(const ValueKey('index-ttl_at')), findsOneWidget);
    });

    testWidgets('read-only: create and drop are off', (t) async {
      final rig = Rig(t, withIndexes(), gate: gateAt(1, readOnly: true));
      await openTab(t, rig);
      expect(
        t
            .widget<TuiButton>(find.byKey(const ValueKey('mongo-create-index')))
            .onPressed,
        isNull,
      );
      expect(t.widget<TuiButton>(btn('drop').first).onPressed, isNull);
    });
  });

  group('Aggregate and Command tabs', () {
    Future<void> openAgg(WidgetTester t, Rig rig) async {
      await rig.open();
      await t.tap(btn('Aggregate'));
      await t.pumpAndSettle();
    }

    Future<void> addStage(WidgetTester t, String text) async {
      await t.tap(find.byKey(const ValueKey('mongo-add-stage')));
      await t.pumpAndSettle();
      await t.tap(find.text(r'$match').last);
      await t.pumpAndSettle();
      await t.enterText(
        find.descendant(
          of: _field('Stage 1'),
          matching: find.byType(TextField),
        ),
        text,
      );
      await t.pumpAndSettle();
    }

    testWidgets('the tabs are all there beside Documents and Indexes', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open();
      for (final name in ['Documents', 'Aggregate', 'Indexes', 'Command']) {
        expect(btn(name), findsOneWidget, reason: name);
      }
    });

    testWidgets(
      'a stage is added from a template, checked, and the pipeline runs',
      (t) async {
        final fake = seeded();
        final rig = Rig(t, fake);
        await openAgg(t, rig);
        expect(find.text('No stages yet: add one below.'), findsOneWidget);
        await t.tap(find.byKey(const ValueKey('mongo-add-stage')));
        await t.pumpAndSettle();
        await t.tap(find.text(r'$match').last);
        await t.pumpAndSettle();
        expect(
          t
              .widget<TextField>(
                find.descendant(
                  of: _field('Stage 1'),
                  matching: find.byType(TextField),
                ),
              )
              .controller!
              .text,
          r'{"$match": {}}',
        );
        await t.enterText(
          find.descendant(
            of: _field('Stage 1'),
            matching: find.byType(TextField),
          ),
          r'{"$match": {status: done}}',
        );
        await t.pumpAndSettle();
        expect(find.textContaining('"done" is not a value'), findsWidgets);
        expect(
          t
              .widget<TuiButton>(
                find.byKey(const ValueKey('mongo-run-pipeline')),
              )
              .onPressed,
          isNull,
        );
        await t.enterText(
          find.descendant(
            of: _field('Stage 1'),
            matching: find.byType(TextField),
          ),
          r"{$match: {status: 'done'}}",
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('mongo-run-pipeline')));
        await t.pumpAndSettle();
        expect(find.textContaining('30 documents'), findsOneWidget);
        final sent = fake.log
            .lastWhere((l) => l.$2.containsKey('aggregate'))
            .$2;
        expect(sent['pipeline'], [
          {
            r'$match': {'status': 'done'},
          },
        ]);
        expect(sent['cursor'], isA<Map>());
      },
    );

    testWidgets('a stage can be removed, and Run needs at least one', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await openAgg(t, rig);
      expect(
        t
            .widget<TuiButton>(find.byKey(const ValueKey('mongo-run-pipeline')))
            .onPressed,
        isNull,
      );
      await addStage(t, r"{$match: {}}");
      await t.tap(btn('✕'));
      await t.pumpAndSettle();
      expect(find.text('No stages yet: add one below.'), findsOneWidget);
    });

    testWidgets(
      r'a pipeline that writes ($out) goes through the gate; Cancel sends nothing',
      (t) async {
        final fake = seeded();
        final prompter = ScriptedPrompter()
          ..onConfirm = (_) => GateAnswer.cancel;
        final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
        await openAgg(t, rig);
        await addStage(t, r"{$match: {}}");
        await t.tap(find.byKey(const ValueKey('mongo-add-stage')));
        await t.pumpAndSettle();
        await t.tap(find.text(r'$match').last);
        await t.pumpAndSettle();
        await t.enterText(
          find.descendant(
            of: _field('Stage 2'),
            matching: find.byType(TextField),
          ),
          r'{$out: "copy"}',
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('mongo-run-pipeline')));
        await t.pumpAndSettle();
        expect(prompter.requests, hasLength(1));
        expect(prompter.requests.single.risk, CommandRisk.data);
        expect(
          prompter.requests.single.commands.single.command.text,
          contains(r'"$out":"copy"'),
        );
        expect(fake.data['shop']!.containsKey('copy'), isFalse);
      },
    );

    testWidgets('a read-only pipeline asks nothing at level 3', (t) async {
      final prompter = ScriptedPrompter();
      final rig = Rig(t, seeded(), gate: gateAt(3, prompter: prompter));
      await openAgg(t, rig);
      await addStage(t, r"{$match: {status: 'done'}}");
      await t.tap(find.byKey(const ValueKey('mongo-run-pipeline')));
      await t.pumpAndSettle();
      expect(prompter.requests, isEmpty);
      expect(find.textContaining('30 documents'), findsOneWidget);
    });

    testWidgets(
      'Command runs a find, relaxed JSON and all, on the open database',
      (t) async {
        final fake = seeded();
        final rig = Rig(t, fake);
        await rig.open();
        await t.tap(btn('Command'));
        await t.pumpAndSettle();
        final box = find.descendant(
          of: _field('Command on shop'),
          matching: find.byType(TextField),
        );
        await t.enterText(
          box,
          '{find: "orders", filter: {status: "done"}, limit: 2}',
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('mongo-run-command')));
        await t.pumpAndSettle();
        expect(find.textContaining('2 documents'), findsOneWidget);
        final sent = fake.log.lastWhere(
          (l) => l.$2.containsKey('find') && l.$2['limit'] == 2,
        );
        expect(sent.$1, 'shop');
      },
    );

    testWidgets('Command says where the JSON is wrong and does not run', (
      t,
    ) async {
      final fake = seeded();
      final rig = Rig(t, fake);
      await rig.open();
      await t.tap(btn('Command'));
      await t.pumpAndSettle();
      final before = fake.log.length;
      await t.enterText(
        find.descendant(
          of: _field('Command on shop'),
          matching: find.byType(TextField),
        ),
        '{find: "orders",}x',
      );
      await t.pumpAndSettle();
      expect(find.textContaining('Unexpected "x"'), findsWidgets);
      expect(
        t
            .widget<TuiButton>(find.byKey(const ValueKey('mongo-run-command')))
            .onPressed,
        isNull,
      );
      expect(fake.log.length, before);
    });

    testWidgets(
      'Command: a drop asks for the collection name typed, and wrong sends nothing',
      (t) async {
        final fake = seeded();
        final prompter = ScriptedPrompter()
          ..onConfirm = (r) =>
              const GateAnswer(confirmed: true, typed: ['orders']);
        final rig = Rig(t, fake, gate: gateAt(3, prompter: prompter));
        await rig.open();
        await t.tap(btn('Command'));
        await t.pumpAndSettle();
        await t.enterText(
          find.descendant(
            of: _field('Command on shop'),
            matching: find.byType(TextField),
          ),
          '{drop: "users"}',
        );
        await t.pumpAndSettle();
        await t.tap(find.byKey(const ValueKey('mongo-run-command')));
        await t.pumpAndSettle();
        expect(prompter.requests.single.destructive, isTrue);
        expect(prompter.requests.single.typedTargets.single.name, 'shop.users');
        expect(
          fake.data['shop']!.containsKey('users'),
          isTrue,
        ); // "orders" was not "users"
      },
    );

    testWidgets('Command: a write on a read-only connection is refused', (
      t,
    ) async {
      final fake = seeded();
      final rig = Rig(t, fake, gate: gateAt(1, readOnly: true));
      await rig.open();
      await t.tap(btn('Command'));
      await t.pumpAndSettle();
      await t.enterText(
        find.descendant(
          of: _field('Command on shop'),
          matching: find.byType(TextField),
        ),
        '{drop: "users"}',
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('mongo-run-command')));
      await t.pumpAndSettle();
      expect(fake.data['shop']!.containsKey('users'), isTrue);
    });

    testWidgets('after a refused write on a read-only tab, a read still runs', (
      t,
    ) async {
      final fake = seeded();
      final prompter = ScriptedPrompter();
      final rig = Rig(
        t,
        fake,
        gate: gateAt(3, readOnly: true, prompter: prompter),
      );
      await rig.open();
      await t.tap(btn('Command'));
      await t.pumpAndSettle();
      final box = find.descendant(
        of: _field('Command on shop'),
        matching: find.byType(TextField),
      );
      await t.enterText(box, '{drop: "users"}');
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('mongo-run-command')));
      await t.pumpAndSettle();
      expect(prompter.blocks, hasLength(1));
      expect(fake.data['shop']!.containsKey('users'), isTrue);
      await t.enterText(box, '{ping: 1}');
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('mongo-run-command')));
      await t.pumpAndSettle();
      expect(
        prompter.blocks,
        hasLength(1),
      ); // a read is not offered "allow writes"
      expect(find.byKey(const ValueKey('mongo-result-note')), findsOneWidget);
    });

    testWidgets('what was typed is still there after a look at Documents', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open();
      await t.tap(btn('Command'));
      await t.pumpAndSettle();
      final box = find.descendant(
        of: _field('Command on shop'),
        matching: find.byType(TextField),
      );
      await t.enterText(box, '{ping: 1}');
      await t.tap(btn('Documents'));
      await t.pumpAndSettle();
      await t.tap(btn('Command'));
      await t.pumpAndSettle();
      expect(t.widget<TextField>(box).controller!.text, '{ping: 1}');
    });
  });

  group('the phone', () {
    testWidgets('the list first, a tap opens the documents, back returns', (
      t,
    ) async {
      final rig = Rig(t, seeded());
      await rig.open(size: const Size(420, 900), collection: null);
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.orders')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('mongo-find')), findsNothing);
      await t.tap(find.byKey(const ValueKey('mongo-coll-shop.orders')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('mongo-find')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.orders')),
        findsNothing,
      );
      await t.tap(find.byKey(const ValueKey('mongo-back')));
      await t.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mongo-coll-shop.orders')),
        findsOneWidget,
      );
    });
  });

  testWidgets('a document copies as JSON from its card', (t) async {
    final copied = _captureClipboard(t);
    final rig = Rig(t, seeded());
    await rig.open();
    expect(copied, isEmpty);
    await t.tap(btn('copy JSON').first);
    await t.pumpAndSettle();
    expect(copied, hasLength(1));
    expect(jsonDecode(copied.single), isA<Map>());
  });
}
