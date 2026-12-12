import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/termul/termul_palette.dart';
import 'package:sshbox/src/ui/termul/termul_theme.dart';
import 'package:sshbox/src/ui/termul/tui_menu.dart';

// A context menu taller than a short window stays inside it, and every item
// is still reachable: the pane menu of a grouped tab has about twenty items
// and a user's window may be 450 px tall.
void main() {
  Future<BuildContext> pumpApp(WidgetTester tester) async {
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        theme: TermulTheme.of(TermulPalette.paper),
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold(body: SizedBox.expand());
          },
        ),
      ),
    );
    return host;
  }

  final words = [for (var i = 0; i < 24; i++) 'Item $i'];

  testWidgets('a tall menu opened near the bottom of a 800x450 window fits '
      'and its last item can be tapped', (tester) async {
    tester.view.physicalSize = const Size(800, 450);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final host = await pumpApp(tester);

    final picked = showTuiMenu<String>(
      host,
      at: const Offset(300, 400),
      entries: [for (final w in words) TuiMenuItem(value: w, label: w)],
    );
    await tester.pumpAndSettle();

    final window = const Offset(0, 0) & const Size(800, 450);
    final menu = tester.getRect(find.byType(SingleChildScrollView).last);
    expect(window.contains(menu.topLeft), isTrue, reason: '$menu');
    expect(window.contains(menu.bottomRight), isTrue, reason: '$menu');

    // The last item is reached by scrolling the menu, and then it is tapped.
    await tester.ensureVisible(find.text('Item 23'));
    await tester.pumpAndSettle();
    final item = tester.getRect(find.text('Item 23'));
    expect(window.contains(item.center), isTrue, reason: '$item');
    await tester.tap(find.text('Item 23'));
    await tester.pumpAndSettle();
    expect(await picked, 'Item 23');
  });
}
