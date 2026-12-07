import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/ui/settings_page.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    closeKeepsTmux.value = false;
    tmuxSessionLimit.value = 5;
  });

  Finder fieldWith(String text) => find.byWidgetPredicate(
    (w) => w is EditableText && w.controller.text == text,
  );

  Future<void> pump(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(home: SettingsPage(initialSection: 'tmux')));
  }

  testWidgets('Settings offers what closing a tmux tab does, ending the '
      'session by default, and saves the pick', (tester) async {
    await pump(tester);
    expect(find.bySemanticsLabel('Closing a tmux tab'), findsOneWidget);
    expect(closeKeepsTmux.value, isFalse);

    await tester.tap(find.bySemanticsLabel('Keep it running'));
    await tester.pump();
    expect(closeKeepsTmux.value, isTrue);
    final next = CloseKeepsTmuxSetting();
    await next.load();
    expect(next.value, isTrue);

    await tester.tap(find.bySemanticsLabel('End the session'));
    await tester.pump();
    await next.load();
    expect(next.value, isFalse);
  });

  testWidgets('the reminder number defaults to 5, takes a typed number and '
      'refuses what is not one', (tester) async {
    await pump(tester);
    final field = fieldWith('5');
    expect(field, findsOneWidget);

    await tester.enterText(field, '7');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(tmuxSessionLimit.value, 7);
    final next = TmuxSessionLimitSetting();
    await next.load();
    expect(next.value, 7);

    await tester.enterText(fieldWith('7'), '0');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(tmuxSessionLimit.value, 0);

    // Not a number: the saved one stays and the field goes back to it.
    await tester.enterText(fieldWith('0'), 'many');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(tmuxSessionLimit.value, 0);
    expect(fieldWith('0'), findsOneWidget);
  });
}
