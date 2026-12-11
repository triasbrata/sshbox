import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/termul/tui_data_grid.dart'
    show TuiJsonCard, TuiJsonNode, TuiJsonTree;

void main() {
  testWidgets('a JSON card copies its row through Copy JSON', (tester) async {
    var copied = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TuiJsonCard(
            index: 0,
            data: const {'name': 'ann'},
            onCopy: () => copied++,
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Copy JSON'));
    expect(copied, 1);
  });

  testWidgets('a document\'s nested values open like a tree, a level at a '
      'time', (tester) async {
    final document = {
      '_id': {r'$oid': '5f1d'},
      'name': 'shop',
      'owner': {
        'name': 'ann',
        'langs': ['dart', 'go'],
      },
      'many': [for (var i = 0; i < 150; i++) i],
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: TuiJsonTree(value: document)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // The top level shows, each nested object or array as one closed line,
    // and an ObjectId as the one value it is.
    expect(find.textContaining('name: "shop"'), findsOneWidget);
    expect(find.textContaining(r'_id: {"$oid":"5f1d"}'), findsOneWidget);
    expect(find.text('owner: Object(2)'), findsOneWidget);
    expect(find.text('many: Array(150)'), findsOneWidget);
    expect(find.textContaining('name: "ann"'), findsNothing);

    await tester.tap(find.text('owner: Object(2)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('name: "ann"'), findsOneWidget);
    await tester.tap(find.text('langs: Array(2)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('0: "dart"'), findsOneWidget);
    expect(find.textContaining('1: "go"'), findsOneWidget);

    // A long array opens to its first hundred, and counts the rest.
    await tester.tap(find.text('many: Array(150)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('99: 99', skipOffstage: false), findsOneWidget);
    expect(find.textContaining('100: 100', skipOffstage: false), findsNothing);
    expect(
      find.textContaining('… 50 more', skipOffstage: false),
      findsOneWidget,
    );
  });

  testWidgets('a root of 50,000 items builds only the first hundred', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TuiJsonTree(value: List.generate(50000, (i) => 'item $i')),
          ),
        ),
      ),
    );
    expect(find.byType(TuiJsonNode, skipOffstage: false), findsNWidgets(100));
    expect(find.text('… 49900 more', skipOffstage: false), findsOneWidget);
  });
}
