import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/tui.dart';

Finder _btn(String l) =>
    find.byWidgetPredicate((w) => w is TuiButton && w.label == l);

void main() {
  Future<void> pump(WidgetTester tester, {String? label}) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: label == null
            ? TuiPendingBar(message: '2 unsaved changes', onPreview: () {})
            : TuiPendingBar(
                message: '2 unsaved changes',
                previewLabel: label,
                onPreview: () {},
              ),
      ),
    ),
  );

  testWidgets('says Preview SQL unless told otherwise', (tester) async {
    await pump(tester);
    expect(_btn('Preview SQL'), findsOneWidget);
    expect(_btn('Preview commands'), findsNothing);
  });

  testWidgets('a Redis bar can say Preview commands', (tester) async {
    await pump(tester, label: 'Preview commands');
    expect(_btn('Preview commands'), findsOneWidget);
    expect(_btn('Preview SQL'), findsNothing);
  });
}
