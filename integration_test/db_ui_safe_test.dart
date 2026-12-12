import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/safety/safety_prefs.dart';
import 'package:sshbox/src/db/safety/safety_settings.dart';
import 'package:sshbox/src/ui/tui.dart'
    show TuiButton, TuiCheckbox, TuiDialog, TuiField;

import 'db_ui_support.dart';

/// The safety layer and the MongoDB browser of the database UI (#498) as a
/// real app on a Linux desktop, against the job's own databases (see
/// db_ui_support.dart). Each test is a 2x2: what the change does, and what
/// must not happen. Every test writes only to collections and tables of its
/// own and puts them back.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const staging3 = DbSafety(env: DbEnvironment.staging, level: 3);

  // ---- helpers -------------------------------------------------------------

  /// Runs [js] in mongosh on the job's MongoDB and gives what it printed.
  Future<String> mongosh(String js) async {
    final r = await Process.run('docker', [
      'exec',
      'dbe2e-mongo',
      'mongosh',
      '--quiet',
      '--eval',
      js,
    ]);
    if (r.exitCode != 0) fail('mongosh failed: ${r.stderr}\n${r.stdout}');
    return (r.stdout as String).trim();
  }

  const shop = "db.getSiblingDB('shop')";

  Future<void> seedMongo() => mongosh('''
const s = $shop;
s.docs_safe.drop();
const d = [];
for (let i = 1; i <= 10; i++) d.push({n: i, status: i % 2 ? 'done' : 'pending', label: 'L' + i});
s.docs_safe.insertMany(d);
s.users.drop();
s.users.insertOne({name: 'u1'});
s.types_safe.drop();
s.types_safe.insertOne({k: 't', small64: NumberLong(7), big64: NumberLong('9007199254740993'), i32: NumberInt(7), dbl: Double(7)});
s.docs_copy.drop();
''');

  Future<String> statusOfN1() =>
      mongosh("print($shop.docs_safe.findOne({n: 1}).status)");
  Future<String> countDocs() =>
      mongosh('print($shop.docs_safe.countDocuments({}))');
  Future<bool> hasCollection(String name) async =>
      (await mongosh("print($shop.getCollectionNames().includes('$name'))")) ==
      'true';

  /// Opens the Mongo connection and the collection [coll] of shop.
  Future<void> openMongo(
    WidgetTester tester,
    String coll, {
    DbSafety safety = const DbSafety(),
    String name = 'Mongo safe',
  }) async {
    await seedMongo();
    await dbLaunchWith(tester, [
      (
        dbConn(
          'mgs',
          DbKind.mongo,
          57017,
          database: 'admin',
          name: name,
          safety: safety,
        ),
        '',
      ),
    ], name);
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('mongo-db-shop'))),
      'the databases',
    );
    final item = find.byKey(ValueKey('mongo-coll-shop.$coll'));
    for (var j = 0; j < 20 && !dbOn(item); j++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    for (var i = 0; i < 4 && !dbOn(item); i++) {
      await tester.tap(find.byKey(const ValueKey('mongo-db-shop')));
      for (var j = 0; j < 20 && !dbOn(item); j++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }
    await dbTap(tester, item, 'the $coll collection');
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('mongo-range'))),
      'the first page',
    );
  }

  Finder field(String label) => find.descendant(
    of: find.byWidgetPredicate(
      (w) => w is TuiField && w.label.toLowerCase() == label.toLowerCase(),
    ),
    matching: find.byType(TextField),
  );

  Finder dialogField() => find.descendant(
    of: find.byType(TuiDialog),
    matching: find.byType(TextField),
  );

  Finder dialogCheckbox() => find.descendant(
    of: find.byType(TuiDialog),
    matching: find.byType(TuiCheckbox),
  );

  bool enabled(WidgetTester tester, Finder button) =>
      tester.widget<TuiButton>(button.first).onPressed != null;

  Future<void> tapLast(WidgetTester tester, Finder f, String what) async {
    await dbUntil(tester, () => dbOn(f), what);
    await tester.tap(f.last);
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> gone(WidgetTester tester, Finder f, String what) =>
      dbUntil(tester, () => !dbOn(f), what);

  // Opens the first card's editor, sets [name] to [value] and applies it.
  Future<void> editField(
    WidgetTester tester,
    String name,
    String value, {
    bool apply = true,
  }) async {
    await dbTap(tester, dbButton('edit'), 'a card\'s edit button');
    await dbUntil(
      tester,
      () => dbOn(find.byKey(ValueKey('field-$name'))),
      'the editor',
    );
    await tester.enterText(
      find.descendant(
        of: find.byKey(ValueKey('field-$name')),
        matching: find.byType(TextField),
      ),
      value,
    );
    await tester.pump(const Duration(milliseconds: 200));
    if (apply) await dbTap(tester, dbButton('apply'), 'Apply');
  }

  // ---- Mongo: editing is pending until Save --------------------------------

  dbTest('Mongo safe: an edit waits as "1 edited"; Discard drops it; Preview '
      'shows the exact update; only Save writes', (tester) async {
    await openMongo(tester, 'docs_safe');
    await editField(tester, 'status', 'refunded');
    await dbUntil(tester, () => dbOn(dbHas('1 edited')), 'the pending bar');
    // Nothing is written by an edit.
    expect(await statusOfN1(), 'done');
    // Discard drops it, and the row is as it was.
    await dbTap(tester, dbButton('Discard'), 'Discard');
    await tapLast(tester, dbButton('Discard'), 'the confirmation');
    await gone(tester, dbHas('1 edited'), 'the bar going');
    expect(await statusOfN1(), 'done');
    // Again, and look at the command.
    await editField(tester, 'status', 'refunded');
    await dbTap(tester, dbButton('Preview commands'), 'Preview commands');
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('mongo-preview'))),
      'the preview',
    );
    final preview = tester
        .widget<SelectableText>(find.byKey(const ValueKey('mongo-preview')))
        .data!;
    expect(preview, contains('"update": "docs_safe"'));
    expect(preview, contains('"status": "refunded"'));
    // The old value guards the write, so a changed document is not overwritten.
    expect(preview, contains('"status": "done"'));
    expect(await statusOfN1(), 'done');
    await dbTap(tester, dbButton('close'), 'close');
    await dbTap(tester, dbButton('Save'), 'Save');
    await gone(tester, dbHas('1 edited'), 'the save to finish');
    expect(await statusOfN1(), 'refunded');
    await seedMongo();
  });

  dbTest('Mongo safe: a document changed by a second client is kept, and the '
      'save says so', (tester) async {
    await openMongo(tester, 'docs_safe');
    await editField(tester, 'status', 'refunded');
    await dbUntil(tester, () => dbOn(dbHas('1 edited')), 'the pending bar');
    // The second client gets there first.
    await mongosh(
      "$shop.docs_safe.updateOne({n: 1}, {\$set: {status: 'cancelled'}})",
    );
    await dbTap(tester, dbButton('Save'), 'Save');
    var warned = false;
    await dbUntil(tester, () {
      if (dbOn(dbHas('changed on the server since they were loaded'))) {
        warned = true;
      }
      return !dbOn(dbHas('1 edited'));
    }, 'the save to finish');
    for (var i = 0; i < 10 && !warned; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      warned = dbOn(dbHas('changed on the server since they were loaded'));
    }
    expect(warned, isTrue, reason: 'the warning was shown');
    // The other client's value stands; ours was not written.
    expect(await statusOfN1(), 'cancelled');
    expect(await statusOfN1(), isNot('refunded'));
    await seedMongo();
  });

  dbTest('Mongo safe: delete flags a card, "keep it" takes it back, Save '
      'deletes', (tester) async {
    await openMongo(tester, 'docs_safe');
    await dbTap(tester, dbButton('delete'), 'a card\'s delete');
    await dbUntil(
      tester,
      () => dbOn(dbHas('FLAGGED FOR DELETION')),
      'the flagged card',
    );
    expect(dbOn(dbHas('1 to delete')), isTrue);
    expect(await countDocs(), '10'); // flagged, not deleted
    await dbTap(tester, dbButton('keep it'), 'keep it');
    await gone(tester, dbHas('1 to delete'), 'the flag going');
    expect(dbOn(dbHas('FLAGGED FOR DELETION')), isFalse);
    expect(await countDocs(), '10');
    await dbTap(tester, dbButton('delete'), 'delete again');
    await dbUntil(tester, () => dbOn(dbHas('1 to delete')), 'the bar');
    await dbTap(tester, dbButton('Save'), 'Save');
    await gone(tester, dbHas('1 to delete'), 'the save to finish');
    expect(await countDocs(), '9');
    expect(await mongosh('print($shop.docs_safe.countDocuments({n: 1}))'), '0');
    await seedMongo();
  });

  dbTest('Mongo safe: clone opens a copy without _id; Cancel adds nothing, '
      'Add and Save make a new document', (tester) async {
    await openMongo(tester, 'docs_safe');
    await dbTap(tester, dbButton('clone'), 'a card\'s clone');
    final doc = field('Document (Extended JSON)');
    await dbUntil(tester, () => dbOn(doc), 'the editor');
    final text = tester.widget<TextField>(doc.first).controller!.text;
    expect(text, contains('"label": "L1"'));
    expect(text, isNot(contains('_id')));
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, doc, 'the editor closing');
    expect(dbOn(dbHas('1 new')), isFalse);
    expect(await countDocs(), '10');
    await dbTap(tester, dbButton('clone'), 'clone again');
    await dbUntil(tester, () => dbOn(doc), 'the editor');
    await dbTap(tester, dbButton('add'), 'add');
    await dbUntil(tester, () => dbOn(dbHas('1 new')), 'the pending bar');
    expect(await countDocs(), '10');
    await dbTap(tester, dbButton('Save'), 'Save');
    await gone(tester, dbHas('1 new'), 'the save to finish');
    expect(await countDocs(), '11');
    expect(
      await mongosh("print($shop.docs_safe.countDocuments({label: 'L1'}))"),
      '2',
    );
    expect(
      await mongosh(
        "print($shop.docs_safe.distinct('_id', {label: 'L1'}).length)",
      ),
      '2',
    );
    await seedMongo();
  });

  // ---- Mongo: an edit keeps each number's BSON type ------------------------

  String typesJs(String op) =>
      'print(JSON.stringify($shop.types_safe.aggregate([{\$project: {_id: 0, '
      "a: {$op: '\$small64'}, b: {$op: '\$big64'}, c: {$op: '\$i32'}, "
      "d: {$op: '\$dbl'}}}]).toArray()[0]))";

  dbTest('Mongo safe: editing Int64, Int32 and double fields keeps their BSON '
      'types', (tester) async {
    await openMongo(tester, 'types_safe');
    const types = '{"a":"long","b":"long","c":"int","d":"double"}';
    expect(await mongosh(typesJs(r'$type')), types);
    await dbTap(tester, dbButton('edit'), 'the edit button');
    await dbUntil(
      tester,
      () => dbOn(find.byKey(const ValueKey('field-small64'))),
      'the editor',
    );
    // the labels say what each is
    expect(dbOn(dbHas('Int64', exact: true)), isTrue);
    expect(dbOn(dbHas('Int32', exact: true)), isTrue);
    expect(dbOn(dbHas('Double', exact: true)), isTrue);
    for (final (name, value) in [
      ('small64', '9'),
      ('big64', '3'),
      ('i32', '8'),
      ('dbl', '8'),
    ]) {
      await tester.enterText(
        find.descendant(
          of: find.byKey(ValueKey('field-$name')),
          matching: find.byType(TextField),
        ),
        value,
      );
    }
    await tester.pump(const Duration(milliseconds: 200));
    await dbTap(tester, dbButton('apply'), 'Apply');
    await dbTap(tester, dbButton('Save'), 'Save');
    await gone(tester, dbHas('1 edited'), 'the save to finish');
    // The values changed ...
    expect(
      await mongosh(typesJs(r'$toString')),
      '{"a":"9","b":"3","c":"8","d":"8"}',
    );
    // ... and not one type did.
    expect(await mongosh(typesJs(r'$type')), types);
    await seedMongo();
  });

  // ---- Mongo: Aggregate and Command ----------------------------------------

  Future<void> addStage(WidgetTester tester, String label, String stage) async {
    await dbTap(
      tester,
      find.byKey(const ValueKey('mongo-add-stage')),
      'Add stage',
    );
    await dbUntil(
      tester,
      () => dbOn(dbHas(r'$match', exact: true)),
      'the menu',
    );
    await tester.tap(dbHas(r'$match', exact: true).last);
    await tester.pump(const Duration(milliseconds: 300));
    await dbUntil(tester, () => dbOn(field(label)), label);
    await tester.enterText(field(label), stage);
    await tester.pump(const Duration(milliseconds: 300));
  }

  dbTest('Mongo safe: Aggregate runs a \$match; a bad stage says so and Run '
      'stays off', (tester) async {
    await openMongo(tester, 'docs_safe');
    await dbTap(tester, dbButton('Aggregate'), 'the Aggregate tab');
    final run = find.byKey(const ValueKey('mongo-run-pipeline'));
    await dbUntil(tester, () => dbOn(run), 'the tab');
    expect(enabled(tester, run), isFalse); // no stage yet
    await addStage(tester, 'Stage 1', r"{$match: {status: pending}}");
    expect(dbOn(dbHas('is not a value')), isTrue);
    expect(enabled(tester, run), isFalse);
    expect(dbOn(find.byKey(const ValueKey('mongo-result-note'))), isFalse);
    await tester.enterText(field('Stage 1'), r"{$match: {status: 'pending'}}");
    await tester.pump(const Duration(milliseconds: 300));
    expect(dbOn(dbHas('is not a value')), isFalse);
    expect(enabled(tester, run), isTrue);
    await tester.tap(run);
    await dbUntil(tester, () => dbOn(dbHas('5 documents')), 'the result');
  });

  dbTest(r'Mongo safe: a pipeline with $out at level 3 shows the exact '
      'command; Cancel creates nothing, Send does', (tester) async {
    await openMongo(tester, 'docs_safe', safety: staging3);
    await dbTap(tester, dbButton('Aggregate'), 'the Aggregate tab');
    await addStage(tester, 'Stage 1', r'{$match: {}}');
    await addStage(tester, 'Stage 2', r'{$out: "docs_copy"}');
    final run = find.byKey(const ValueKey('mongo-run-pipeline'));
    await dbTap(tester, run, 'Run');
    await dbUntil(tester, () => dbOn(find.byType(TuiDialog)), 'the question');
    expect(dbOn(dbHas(r'"$out":"docs_copy"')), isTrue);
    expect(await hasCollection('docs_copy'), isFalse);
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, find.byType(TuiDialog), 'the dialog going');
    expect(await hasCollection('docs_copy'), isFalse);
    await dbTap(tester, run, 'Run again');
    await dbUntil(tester, () => dbOn(find.byType(TuiDialog)), 'the question');
    await dbTap(tester, dbButton('send'), 'send');
    await dbUntil(tester, () => !dbOn(find.byType(TuiDialog)), 'it closing');
    await dbUntil(
      tester,
      () async => await hasCollection('docs_copy'),
      'the copy to exist',
    );
    await seedMongo();
  });

  Future<void> runCommand(WidgetTester tester, String json) async {
    await dbTap(tester, dbButton('Command'), 'the Command tab');
    await dbUntil(tester, () => dbOn(field('Command on shop')), 'the box');
    await tester.enterText(field('Command on shop'), json);
    await tester.pump(const Duration(milliseconds: 300));
    await dbTap(tester, find.byKey(const ValueKey('mongo-run-command')), 'Run');
  }

  dbTest('Mongo safe: Command {drop} needs shop.users typed; a wrong name '
      'drops nothing, the right one drops it', (tester) async {
    await openMongo(tester, 'docs_safe', safety: staging3);
    await runCommand(tester, '{drop: "users"}');
    await dbUntil(
      tester,
      () => dbOn(dbHas('Type shop.users to confirm')),
      'the typed name',
    );
    final go = dbButton('run it');
    expect(enabled(tester, go), isFalse);
    await tester.enterText(dialogField(), 'orders');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, go), isFalse);
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, find.byType(TuiDialog), 'the dialog going');
    expect(await hasCollection('users'), isTrue);
    await dbTap(
      tester,
      find.byKey(const ValueKey('mongo-run-command')),
      'Run again',
    );
    await dbUntil(tester, () => dbOn(dialogField()), 'the typed name again');
    await tester.enterText(dialogField(), 'shop.users');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, go), isTrue);
    await dbTap(tester, go, 'run it');
    await dbUntil(
      tester,
      () async => !await hasCollection('users'),
      'the collection to go',
    );
    await seedMongo();
  });

  dbTest('Mongo safe: Command {drop} on a read-only Production tab is '
      'refused', (tester) async {
    await openMongo(
      tester,
      'docs_safe',
      safety: DbSafety.defaultsFor(DbEnvironment.production),
      name: 'Mongo prod',
    );
    expect(dbOn(dbHas('READ-ONLY')), isTrue);
    await runCommand(tester, '{drop: "users"}');
    await dbUntil(
      tester,
      () => dbOn(dbButton('keep read-only')),
      'the read-only question',
    );
    await dbTap(tester, dbButton('keep read-only'), 'Keep read-only');
    await gone(tester, dbButton('keep read-only'), 'it closing');
    expect(await hasCollection('users'), isTrue);
    // and a read still runs, with no question: a Find on the Documents tab
    await dbTap(tester, dbButton('Documents'), 'the Documents tab');
    await dbUntil(tester, () => dbOn(field('Filter')), 'the query bar');
    await tester.enterText(field('Filter'), '{status: "pending"}');
    await tester.pump(const Duration(milliseconds: 300));
    await dbTap(tester, find.byKey(const ValueKey('mongo-find')), 'Find');
    await dbUntil(
      tester,
      () =>
          (dbOn(find.byKey(const ValueKey('mongo-range'))) &&
              (find.byKey(const ValueKey('mongo-range')).evaluate().first.widget
                      as Text)
                  .data!
                  .startsWith('1–5 of 5')) ||
          dbOn(dbButton('keep read-only')),
      'the five pending documents',
    );
    expect(
      dbOn(dbButton('keep read-only')),
      isFalse,
      reason: 'a read is not offered "allow writes"',
    );
  });

  // ---- Mongo: indexes ------------------------------------------------------

  dbTest('Mongo safe: create the ttl_at index; dropping it needs its name '
      'typed; _id_ has no drop', (tester) async {
    await openMongo(tester, 'docs_safe');
    await dbTap(tester, dbButton('Indexes'), 'the Indexes tab');
    final idCard = find.byKey(const ValueKey('index-_id_'));
    await dbUntil(tester, () => dbOn(idCard), 'the index list');
    expect(
      dbOn(find.descendant(of: idCard, matching: dbButton('drop'))),
      isFalse,
    );
    await dbTap(
      tester,
      find.byKey(const ValueKey('mongo-create-index')),
      'create index',
    );
    await dbUntil(tester, () => dbOn(field('Keys')), 'the dialog');
    await tester.enterText(field('Keys'), '{ at: 1 }');
    await tester.enterText(field('Name (optional)'), 'ttl_at');
    await tester.enterText(
      field('Expire after seconds (TTL, optional)'),
      '3600',
    );
    await tester.pump(const Duration(milliseconds: 300));
    // the exact command is on screen before it is sent
    expect(dbOn(dbHas('"createIndexes": "docs_safe"')), isTrue);
    await dbTap(tester, dbButton('create'), 'create');
    final card = find.byKey(const ValueKey('index-ttl_at'));
    await dbUntil(tester, () => dbOn(card), 'the new index');
    expect(
      await mongosh(
        "print(JSON.stringify($shop.docs_safe.getIndexes().filter(i => i.name == 'ttl_at').map(i => i.expireAfterSeconds)))",
      ),
      '[3600]',
    );
    // Drop: the name is typed.
    await dbTap(
      tester,
      find.descendant(of: card, matching: dbButton('drop')),
      'drop',
    );
    await dbUntil(tester, () => dbOn(dialogField()), 'the dialog');
    final dialogDrop = find.descendant(
      of: find.byType(TuiDialog),
      matching: dbButton('drop'),
    );
    expect(dbOn(dbHas('"dropIndexes": "docs_safe"')), isTrue);
    expect(enabled(tester, dialogDrop), isFalse);
    await tester.enterText(dialogField(), 'nope');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, dialogDrop), isFalse);
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, find.byType(TuiDialog), 'the dialog going');
    expect(dbOn(card), isTrue);
    await dbTap(
      tester,
      find.descendant(of: card, matching: dbButton('drop')),
      'drop again',
    );
    await dbUntil(tester, () => dbOn(dialogField()), 'the dialog');
    await tester.enterText(dialogField(), 'ttl_at');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, dialogDrop), isTrue);
    await dbTap(tester, dialogDrop, 'drop');
    // dropping is destructive, so the gate confirms once more, naming it
    await dbUntil(tester, () => dbOn(dbButton('run it')), 'the confirmation');
    expect(dbOn(dbHas('dropIndexes on shop.docs_safe')), isTrue);
    await dbTap(tester, dbButton('run it'), 'run it');
    await gone(tester, card, 'the index going');
    expect(
      await mongosh(
        "print($shop.docs_safe.getIndexes().some(i => i.name == 'ttl_at'))",
      ),
      'false',
    );
  });

  // ---- Safety: Trust ---------------------------------------------------------

  Future<void> scratch() => dbPsql(
    'drop table if exists safe_scratch; create table safe_scratch (a int); '
    'insert into safe_scratch values (1), (2)',
  );

  Future<void> restorePeople() => dbPsql(
    "update people set name = 'person' || id where id in (4, 5, 6, 7, 8, 9) "
    "and name <> 'person' || id",
  );

  /// Saves the edit of [from] to [to] on a level-3 tab and trusts data
  /// changes for the session in the confirmation.
  Future<void> trustForSession(
    WidgetTester tester,
    String from,
    String to,
  ) async {
    await dbUntil(tester, () => dbOn(dbHas(from, exact: true)), 'the row');
    await dbEditCell(tester, from, to);
    await dbTap(tester, dbButton('Save'), 'Save');
    await dbUntil(tester, () => dbOn(find.byType(TuiDialog)), 'the question');
    await dbTap(tester, dialogCheckbox(), 'the Trust box');
    // the session is offered, and "always" too off Production
    expect(dbOn(dbHas('for this session')), isTrue);
    await dbTap(tester, dbButton('send'), 'send');
    await dbUntil(
      tester,
      () => !dbOn(dbHas('1 unsaved change')),
      'the write to finish',
    );
  }

  dbTest('Safety: "Trust, for this session" at level 3 — the next UPDATE '
      'asks nothing, and the tab wears TRUSTED', (tester) async {
    await dbOpenPeople(tester, name: 'PG trust', safety: staging3);
    expect(dbOn(dbHas('TRUSTED', exact: true)), isFalse);
    await trustForSession(tester, 'person5', 'trusted1');
    expect(await dbPsql('select name from people where id = 5'), 'trusted1');
    expect(dbOn(dbHas('TRUSTED', exact: true)), isTrue);
    await dbUntil(tester, () => dbOn(dbHas('person6', exact: true)), 'the row');
    await dbEditCell(tester, 'person6', 'trusted2');
    await dbTap(tester, dbButton('Save'), 'Save');
    var asked = false;
    await dbUntil(tester, () {
      if (dbOn(find.byType(TuiDialog))) asked = true;
      return !dbOn(dbHas('1 unsaved change'));
    }, 'the write to finish');
    expect(asked, isFalse, reason: 'a trusted write asks nothing');
    expect(await dbPsql('select name from people where id = 6'), 'trusted2');
    await restorePeople();
  });

  Future<void> sqlRun(WidgetTester tester, String sql) async {
    final box = find.byKey(const ValueKey('sql-box'));
    await dbUntil(tester, () => dbOn(box), 'the editor');
    await tester.enterText(box, sql);
    await tester.pump();
    await dbTap(tester, dbButton('Run'), 'Run');
  }

  dbTest('Safety: with trust, DELETE without WHERE and DROP still need the '
      'name typed; a wrong name leaves the table', (tester) async {
    await scratch();
    addTearDown(() => dbPsql('drop table if exists safe_scratch'));
    await dbOpenPeople(tester, name: 'PG trust2', safety: staging3);
    await trustForSession(tester, 'person7', 'trusted1');
    await dbTap(tester, dbHas('SQL', exact: true), 'the SQL tab');
    // DELETE FROM with no WHERE
    await sqlRun(tester, 'DELETE FROM safe_scratch');
    await dbUntil(
      tester,
      () => dbOn(dbHas('Type safe_scratch to confirm')),
      'the typed name',
    );
    // no way to trust a destructive command
    expect(dbOn(dialogCheckbox()), isFalse);
    final go = dbButton('run it');
    expect(enabled(tester, go), isFalse);
    await tester.enterText(dialogField(), 'people');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, go), isFalse);
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, find.byType(TuiDialog), 'the dialog going');
    expect(await dbPsql('select count(*) from safe_scratch'), '2');
    await dbTap(tester, dbButton('Run'), 'Run again');
    await dbUntil(tester, () => dbOn(dialogField()), 'the typed name again');
    await tester.enterText(dialogField(), 'safe_scratch');
    await tester.pump(const Duration(milliseconds: 200));
    await dbTap(tester, go, 'run it');
    await dbUntil(
      tester,
      () async => await dbPsql('select count(*) from safe_scratch') == '0',
      'the rows to go',
    );
    // DROP TABLE
    await sqlRun(tester, 'DROP TABLE safe_scratch');
    await dbUntil(tester, () => dbOn(dialogField()), 'the typed name');
    await tester.enterText(dialogField(), 'wrong');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, go), isFalse);
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, find.byType(TuiDialog), 'the dialog going');
    expect(
      await dbPsql("select to_regclass('public.safe_scratch')"),
      'safe_scratch',
    );
    await dbTap(tester, dbButton('Run'), 'Run again');
    await dbUntil(tester, () => dbOn(dialogField()), 'the typed name again');
    await tester.enterText(dialogField(), 'safe_scratch');
    await tester.pump(const Duration(milliseconds: 200));
    await dbTap(tester, go, 'run it');
    await dbUntil(
      tester,
      () async =>
          await dbPsql("select to_regclass('public.safe_scratch')") == '',
      'the table to go',
    );
    await restorePeople();
  });

  dbTest('Safety: revoking the trust makes the next UPDATE ask again', (
    tester,
  ) async {
    await dbOpenPeople(tester, name: 'PG trust3', safety: staging3);
    await trustForSession(tester, 'person8', 'trusted1');
    expect(dbOn(dbHas('TRUSTED', exact: true)), isTrue);
    await tester.pump(const Duration(seconds: 6)); // the save's toast goes
    await dbTap(
      tester,
      find.byKey(const ValueKey('db-trusted-chip')),
      'the TRUSTED chip',
    );
    await dbUntil(
      tester,
      () => dbOn(dbButton('revoke data changes')),
      'the revoke list',
    );
    await dbTap(tester, dbButton('revoke data changes'), 'revoke');
    await dbTap(tester, dbButton('close'), 'close');
    await gone(tester, find.byType(TuiDialog), 'the list closing');
    expect(dbOn(dbHas('TRUSTED', exact: true)), isFalse);
    await dbUntil(tester, () => dbOn(dbHas('person9', exact: true)), 'the row');
    await dbEditCell(tester, 'person9', 'trusted2');
    await dbTap(tester, dbButton('Save'), 'Save');
    await dbUntil(tester, () => dbOn(find.byType(TuiDialog)), 'the question');
    expect(dbOn(dbHas('UPDATE "public"."people"')), isTrue);
    await dbTap(tester, dbButton('cancel'), 'cancel');
    await gone(tester, find.byType(TuiDialog), 'the dialog going');
    expect(await dbPsql('select name from people where id = 9'), 'person9');
    await restorePeople();
  });

  dbTest('Safety: with biometrics switched off, allowing writes asks the '
      'connection name typed', (tester) async {
    await dbOpenPeople(
      tester,
      name: 'PG nobio',
      safety: DbSafety.defaultsFor(DbEnvironment.production),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(DbSafetyPrefs.biometricsKey, false);
    await dbTap(tester, dbHas('SQL', exact: true), 'the SQL tab');
    await sqlRun(tester, "UPDATE people SET name = 'nobio' WHERE id = 4");
    await dbUntil(tester, () => dbOn(dbButton('allow writes')), 'the question');
    await dbTap(tester, dbButton('allow writes'), 'Allow writes');
    await dbUntil(tester, () => dbOn(dbHas('Type PG nobio')), 'the typed name');
    final ok = dbButton('confirm');
    expect(enabled(tester, ok), isFalse);
    await tester.enterText(dialogField(), 'someone else');
    await tester.pump(const Duration(milliseconds: 200));
    expect(enabled(tester, ok), isFalse);
    expect(await dbPsql('select name from people where id = 4'), 'person4');
    await tester.enterText(dialogField(), 'PG nobio');
    await tester.pump(const Duration(milliseconds: 200));
    await dbTap(tester, ok, 'confirm');
    await dbUntil(tester, () => dbOn(dbButton('Send')), 'the command');
    await dbTap(tester, dbButton('Send'), 'Send');
    await dbUntil(
      tester,
      () async =>
          await dbPsql('select name from people where id = 4') == 'nobio',
      'the write',
    );
    await restorePeople();
  });
}
