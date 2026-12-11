import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/tui.dart';

/// TuiInput draws its own frame; under the app theme (whose input fields
/// have enabled/focused borders and a fill) the TextField inside it must not
/// draw a second box: the Settings search showed a box in a box.
void main() {
  testWidgets('TuiInput under the app theme has one frame, not two', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: jeanshTheme(TermulPalette.mocha),
        home: const Scaffold(
          body: TuiInput(prompt: '/', hint: 'Search settings'),
        ),
      ),
    );
    final decorator = tester.widget<InputDecorator>(
      find.descendant(
        of: find.byType(TuiInput),
        matching: find.byType(InputDecorator),
      ),
    );
    final theme = Theme.of(tester.element(find.byType(TuiInput)));
    final d = decorator.decoration.applyDefaults(theme.inputDecorationTheme);
    for (final b in [
      d.border,
      d.enabledBorder,
      d.focusedBorder,
      d.disabledBorder,
      d.errorBorder,
      d.focusedErrorBorder,
    ]) {
      expect(b == null || b == InputBorder.none, isTrue, reason: '$b');
    }
    expect(d.filled, isFalse);

    // Focused too: the focused border is the one that showed most.
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(
      decorator.decoration
          .applyDefaults(theme.inputDecorationTheme)
          .focusedBorder,
      InputBorder.none,
    );
  });
}
