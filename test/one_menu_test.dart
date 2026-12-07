import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/termul/termul_palette.dart';
import 'package:sshbox/src/ui/termul/termul_theme.dart';
import 'package:sshbox/src/ui/termul/tui_menu.dart';
import 'package:sshbox/src/ui/termul/tui_split.dart';

void main() {
  late BuildContext host;
  var outsideTaps = 0;

  // A button above the navigator, as the window buttons are, so the
  // navigator's barrier never takes its press.
  Future<void> pumpApp(WidgetTester tester) async {
    outsideTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: TermulTheme.of(TermulPalette.paper),
        builder: (context, child) => Stack(
          children: [
            child!,
            Positioned(
              right: 0,
              top: 0,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  outsideTaps++;
                  closeOpenMenus();
                },
                child: const SizedBox(width: 40, height: 40, key: Key('out')),
              ),
            ),
          ],
        ),
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold(body: SizedBox.expand());
          },
        ),
      ),
    );
  }

  Future<String?> open(String word, Offset at) => showTuiMenu<String>(
    host,
    at: at,
    entries: [TuiMenuItem(value: word, label: word)],
  );

  testWidgets('opening a second menu closes the first', (tester) async {
    await pumpApp(tester);
    final a = open('Duplicate', const Offset(40, 80));
    await tester.pumpAndSettle();
    expect(find.text('Duplicate'), findsOneWidget);
    expect(openMenuCount, 1);

    final b = open('Zoom in', const Offset(300, 80));
    await tester.pumpAndSettle();
    expect(find.text('Zoom in'), findsOneWidget);
    expect(find.text('Duplicate'), findsNothing);
    expect(openMenuCount, 1);
    expect(await a, isNull);

    await tester.tap(find.text('Zoom in'));
    await tester.pumpAndSettle();
    expect(await b, 'Zoom in');
    expect(openMenuCount, 0);
  });

  testWidgets('an anchored menu and a context menu are not open together', (
    tester,
  ) async {
    await pumpApp(tester);
    final a = showTuiMenu<String>(
      host,
      anchor: host,
      entries: const [TuiMenuItem(value: 'x', label: 'Anchored')],
    );
    await tester.pumpAndSettle();
    final b = open('Context', const Offset(50, 50));
    await tester.pumpAndSettle();
    expect(find.text('Anchored'), findsNothing);
    expect(find.text('Context'), findsOneWidget);
    expect(await a, isNull);
    closeOpenMenus();
    await tester.pumpAndSettle();
    expect(await b, isNull);
  });

  testWidgets('a press on a control above the navigator closes the menu', (
    tester,
  ) async {
    await pumpApp(tester);
    final a = open('Open', const Offset(40, 80));
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);

    await tester.tapAt(tester.getCenter(find.byKey(const Key('out'))));
    await tester.pumpAndSettle();
    expect(outsideTaps, 1);
    expect(find.text('Open'), findsNothing);
    expect(await a, isNull);
    expect(openMenuCount, 0);
  });

  testWidgets('a tap outside closes the menu', (tester) async {
    await pumpApp(tester);
    final a = open('Open', const Offset(40, 80));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(400, 400));
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsNothing);
    expect(await a, isNull);
    expect(openMenuCount, 0);
  });

  testWidgets('Escape closes the menu', (tester) async {
    await pumpApp(tester);
    final a = open('Open', const Offset(40, 80));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsNothing);
    expect(await a, isNull);
    expect(openMenuCount, 0);
  });

  testWidgets('a right-click outside closes the menu', (tester) async {
    await pumpApp(tester);
    final a = open('First', const Offset(40, 80));
    await tester.pumpAndSettle();
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      mouse.addPointer(location: const Offset(400, 400)),
    );
    await tester.sendEventToBinding(
      mouse.down(const Offset(400, 400), buttons: kSecondaryMouseButton),
    );
    await tester.sendEventToBinding(mouse.up());
    await tester.pumpAndSettle();
    expect(find.text('First'), findsNothing);
    expect(await a, isNull);
    expect(openMenuCount, 0);
  });

  testWidgets('the tab group menu is one of them', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TermulTheme.of(TermulPalette.paper),
        home: Builder(
          builder: (context) {
            host = context;
            return Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: TuiTabGroupChip(
                  children: const [
                    TuiTabChip(label: 'a'),
                    TuiTabChip(label: 'b'),
                  ],
                  onActivate: () {},
                  onFlip: () {},
                  onUngroup: () {},
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.longPress(find.byTooltip('Tab group'));
    await tester.pumpAndSettle();
    expect(find.text('Ungroup'), findsOneWidget);
    expect(openMenuCount, 1);

    final b = open('Other', const Offset(300, 300));
    await tester.pumpAndSettle();
    expect(find.text('Ungroup'), findsNothing);
    expect(find.text('Other'), findsOneWidget);
    expect(openMenuCount, 1);
    closeOpenMenus();
    await tester.pumpAndSettle();
    expect(await b, isNull);
  });

  testWidgets('a press on a menu trigger above the navigator, which no barrier '
      'covers, still leaves one menu open', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TermulTheme.of(TermulPalette.paper),
        builder: (context, child) => Stack(
          children: [
            child!,
            Positioned(
              right: 0,
              top: 0,
              child: Builder(
                builder: (inner) => GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  // The ⋯ button: a menu opened from outside the navigator.
                  onTap: () => showTuiMenu<String>(
                    host,
                    at: const Offset(600, 50),
                    entries: const [TuiMenuItem(value: 'z', label: 'Zoom in')],
                  ),
                  child: const SizedBox(
                    width: 40,
                    height: 40,
                    key: Key('dots'),
                  ),
                ),
              ),
            ),
          ],
        ),
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold(body: SizedBox.expand());
          },
        ),
      ),
    );
    final tab = open('Duplicate', const Offset(40, 80));
    await tester.pumpAndSettle();
    expect(find.text('Duplicate'), findsOneWidget);

    await tester.tap(find.byKey(const Key('dots')));
    await tester.pumpAndSettle();
    expect(find.text('Zoom in'), findsOneWidget);
    expect(find.text('Duplicate'), findsNothing);
    expect(openMenuCount, 1);
    expect(await tab, isNull);
    closeOpenMenus();
    await tester.pumpAndSettle();
  });
}
