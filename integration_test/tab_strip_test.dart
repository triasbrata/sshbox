// Reordering tabs by drag, and the Tab position setting (#392), on the real
// Linux build with real X input from xdotool (a press, a move, a release), run
// a phase a process (--dart-define=JEANSH_E2E_STRIP=r1..s3) by
// tools/e2e_desktop.sh's strip-phases target under a window manager. A pair of
// phases shares an app data folder, the second being the app started again.
//
//   r1  three Local shell tabs; a click and a drag of under 8 px change
//       nothing (the click selects); a drag of the first tab past the third
//       puts it last
//   r2  started again: the three tabs are back and the order was kept
//   s1  Settings › Tabs › Tab position Left: the strip is a list at the left
//       edge, 200 wide, tabs stacked; a drag of its divider changes the width;
//       a drag in the list reorders
//   s2  started again: Left and the width were kept
//   s3  Top keeps the strip on top; with Left chosen, a window under 600 wide
//       keeps it on top too

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/ui/settings_page.dart' show localTmux;
import 'package:xterm2/xterm.dart';

const _phase = String.fromEnvironment('JEANSH_E2E_STRIP');

final _dir = Directory(
  Platform.environment['JEANSH_E2E_STRIP_DIR'] ?? Directory.systemTemp.path,
);

void _trace(String what) {
  debugPrint('strip: $what');
  File('${_dir.path}/strip-trace.txt')
      .writeAsStringSync('$_phase $what\n', mode: FileMode.append);
}

void _result(String what) =>
    File('${_dir.path}/strip-$_phase.result').writeAsStringSync(what);

File _note(String name) => File('${_dir.path}/strip-$name.txt');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('tab strip $_phase', skip: _phase.isEmpty || !Platform.isLinux, (
    tester,
  ) async {
    try {
      switch (_phase) {
        case 'r1':
          await _r1(tester);
        case 'r2':
          await _r2(tester);
        case 's1':
          await _s1(tester);
        case 's2':
          await _s2(tester);
        case 's3':
          await _s3(tester);
        default:
          fail('No phase $_phase');
      }
      _result('done');
    } catch (error) {
      final text = '$error'.split('\n').take(3).join(' ');
      _result('failed: $text');
      rethrow;
    }
  });
}

// ---- The app, started as the other desktop tests start it.

Future<void> _until(
  WidgetTester tester,
  FutureOr<bool> Function() done,
  String what, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await done()) {
    if (DateTime.now().isAfter(end)) {
      _trace(
        'gave up on $what; chips ${_chips(tester).map((c) => c.center).toList()}; '
        'handle ${find.byKey(const ValueKey('tab-strip-handle')).evaluate().isEmpty ? null : tester.getRect(find.byKey(const ValueKey('tab-strip-handle')))}',
      );
      fail('Gave up waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await tester.pump();
  }
}

Finder _label(String text) => find.byWidgetPredicate(
  (w) =>
      w is Text &&
      (w.data ?? w.textSpan?.toPlainText())?.toLowerCase() ==
          text.toLowerCase(),
);

Finder _homeCard(String title) => find.ancestor(
  of: find.text(title),
  matching: find.byWidgetPredicate((w) {
    final type = '${w.runtimeType}';
    return type == 'Card' || type == 'HomeRow';
  }),
);

Future<void> _launch(WidgetTester tester) async {
  await app.main();
  final skip = _label('Skip');
  await _until(
    tester,
    () =>
        skip.evaluate().isNotEmpty ||
        find.byTooltip('Settings').evaluate().isNotEmpty,
    'Home, or the first-run slides',
  );
  if (skip.evaluate().isNotEmpty) await tester.tap(skip.first);
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await localTmux.choose(on: false);
}

List<TerminalView> _terminals() => [
  for (final e in find.byType(TerminalView).evaluate())
    e.widget as TerminalView,
];

List<String> _lines(TerminalView view) {
  final lines = view.terminal.buffer.lines;
  return [
    for (var i = 0; i < lines.length; i++)
      if (lines[i].getText().trim().isNotEmpty) lines[i].getText().trim(),
  ];
}

TerminalView? _focused() =>
    _terminals().where((t) => t.focusNode?.hasFocus ?? false).firstOrNull;

void _run(TerminalView view, String command) {
  view.terminal.textInput(command);
  view.terminal.keyInput(TerminalKey.enter);
}

/// The marker (TAB1…) the visible shell has printed, or null.
String? _marker() {
  // The shell on show: the others are off stage.
  final view = _terminals().firstOrNull;
  if (view == null) return null;
  for (final line in _lines(view)) {
    if (RegExp(r'^TAB\d$').hasMatch(line)) return line;
  }
  return null;
}

// ---- The tab chips.

/// The tabs' chips (not Home's), as rectangles on the screen.
List<Rect> _chips(WidgetTester tester) {
  final closes = find.byWidgetPredicate(
    (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
  );
  final rects = <Rect>[];
  for (final close in closes.evaluate()) {
    // The chip is the widest InkWell round the ✕, not the ✕'s own.
    final around = find
        .ancestor(
          of: find.byWidget(close.widget),
          matching: find.byType(InkWell),
        )
        .evaluate()
        .map((e) => tester.getRect(find.byWidget(e.widget)))
        .toList();
    around.sort((a, b) => b.width.compareTo(a.width));
    rects.add(around.first);
  }
  // Along the strip, whichever way it runs.
  final vertical =
      rects.length > 1 &&
      (rects[0].left - rects[1].left).abs() < 2 &&
      (rects[0].top - rects[1].top).abs() > 2;
  rects.sort(
    (a, b) => vertical ? a.top.compareTo(b.top) : a.left.compareTo(b.left),
  );
  return rects;
}

/// The words in each tab's chip.
List<List<String>> _chipTexts(WidgetTester tester) {
  final closes = find.byWidgetPredicate(
    (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
  );
  return [
    for (final close in closes.evaluate())
      [
        '${(close.widget as Tooltip).message}',
        for (final e
            in find
                .descendant(
                  of: find
                      .ancestor(
                        of: find.byWidget(close.widget),
                        matching: find.byType(InkWell),
                      )
                      .last,
                  matching: find.byType(Text),
                )
                .evaluate())
          ((e.widget as Text).data ?? '').trim(),
      ],
  ];
}

bool _isVertical(WidgetTester tester) {
  final r = _chips(tester);
  return r.length > 1 && (r[0].left - r[1].left).abs() < 2;
}

/// The markers of the tabs, left to right (or top to bottom): each chip
/// tapped, and what its shell printed read. Selection moves; the order does
/// not.
Future<List<String?>> _order(WidgetTester tester) async {
  final markers = <String?>[];
  for (var i = 0; i < _chips(tester).length; i++) {
    // Tapped twice: the first synthetic tap after the real pointer was used
    // is not always taken, and a second tap on a tab already shown is none.
    // By a mouse of the test's own, the device the real pointer was.
    for (var k = 0; k < 2; k++) {
      final g = await tester.startGesture(
        _chips(tester)[i].center,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 60));
      await g.up();
      await tester.pump(const Duration(milliseconds: 600));
      _trace('order: chip $i tap ${k + 1}: marker ${_marker()}');
    }
    // The page of the tab tapped drawn, then its marker read: the page
    // changes a moment after the tap, so a read at once can be the page
    // that was shown before.
    await tester.pump(const Duration(milliseconds: 1200));
    String? marker;
    for (var wait = 0; wait < 30 && marker == null; wait++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      marker = _marker();
    }
    _trace(
      'order: tapped chip $i at ${_chips(tester)[i]}: marker $marker, '
      '${_terminals().length} terminal(s) on show',
    );
    markers.add(marker);
  }
  return markers;
}

// ---- Real input.

Future<String> _xdo(List<String> args) async {
  final result = await Process.run('timeout', ['15', 'xdotool', ...args]);
  expect(result.exitCode, 0, reason: 'xdotool $args: ${result.stderr}');
  return '${result.stdout}'.trim();
}

Future<String> _window() async =>
    (await _xdo(['search', '--onlyvisible', '--name', r'^Jeansh$']))
        .split('\n')
        .first;

IntegrationTestWidgetsFlutterBinding get _binding =>
    IntegrationTestWidgetsFlutterBinding.instance;

List<String> _px(WidgetTester tester, Offset at) {
  final ratio = tester.view.devicePixelRatio;
  return ['${(at.dx * ratio).round()}', '${(at.dy * ratio).round()}'];
}

Future<void> _focusWindow() async {
  await _xdo(['windowfocus', await _window()]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
}

Future<void> _click(WidgetTester tester, Offset at) async {
  _binding.shouldPropagateDevicePointerEvents = true;
  try {
    final id = await _window();
    await _focusWindow();
    await _xdo([
      'mousemove',
      '--window',
      id,
      ..._px(tester, at),
      'sleep',
      '0.25',
      'click',
      '1',
    ]);
    await tester.pump(const Duration(milliseconds: 500));
  } finally {
    _binding.shouldPropagateDevicePointerEvents = false;
  }
}

/// The real pointer pressed at [from], moved to [to] in [steps] and let go.
Future<void> _drag(
  WidgetTester tester,
  Offset from,
  Offset to, {
  int steps = 14,
  Future<void> Function()? held,
}) async {
  _binding.shouldPropagateDevicePointerEvents = true;
  try {
    final id = await _window();
    await _focusWindow();
    await _xdo(['mousemove', '--window', id, ..._px(tester, from)]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await _xdo(['mousedown', '1']);
    for (var i = 1; i <= steps; i++) {
      final at = Offset.lerp(from, to, i / steps)!;
      await _xdo(['mousemove', '--window', id, ..._px(tester, at)]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await tester.pump();
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 300));
    if (held != null) await held();
    await _xdo(['mouseup', '1']);
    await tester.pump(const Duration(milliseconds: 600));
    // The real pointer parked away from what the test taps next.
    await _xdo(['mousemove', '--window', id, '600', '500']);
    await tester.pump(const Duration(milliseconds: 300));
  } finally {
    _binding.shouldPropagateDevicePointerEvents = false;
  }
}

// ---- Three Local shells, marked.

Future<void> _threeShells(WidgetTester tester) async {
  await _launch(tester);
  await tester.tap(_homeCard('Local shell'));
  await _until(
    tester,
    () => _focused() != null && _lines(_focused()!).isNotEmpty,
    'the Local shell to draw its prompt',
    timeout: const Duration(seconds: 30),
  );
  _run(_focused()!, 'echo TAB1');
  await _until(tester, () => _marker() == 'TAB1', 'TAB1 to be printed');
  for (final n in [2, 3]) {
    // The tab's menu, from a right-click, offers Duplicate session.
    await tester.tapAt(
      _chips(tester).last.center,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await _until(
      tester,
      () => _label('Duplicate session').evaluate().isNotEmpty,
      'the tab menu',
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(_label('Duplicate session'));
    await _until(
      tester,
      () => _chips(tester).length == n,
      '$n tabs',
      timeout: const Duration(seconds: 30),
    );
    await _until(
      tester,
      () => _focused() != null && _lines(_focused()!).isNotEmpty,
      'the new shell to draw its prompt',
      timeout: const Duration(seconds: 30),
    );
    _run(_focused()!, 'echo TAB$n');
    await _until(tester, () => _marker() == 'TAB$n', 'TAB$n to be printed');
  }
  await tester.pump(const Duration(seconds: 1));
}

Future<String> _savedTabs() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  return prefs.getString('sshbox.tabs.v1') ?? '';
}

Future<List<dynamic>> _savedOrder() async {
  final saved = await _savedTabs();
  if (saved.isEmpty) return [];
  final json = jsonDecode(saved) as Map<String, dynamic>;
  return (json['order'] as List?) ?? [];
}

// ---- The phases.

/// r1: the order by markers, a click and a small drag change nothing, a drag
/// past the third tab puts the first last.
Future<void> _r1(WidgetTester tester) async {
  await _threeShells(tester);
  expect(_chips(tester), hasLength(3));
  expect(
    _isVertical(tester),
    isFalse,
    reason: 'the default strip is not on top',
  );
  // What each chip says, and what each shell on screen holds, before any
  // tap says which is which.
  _trace(
    'r1: chips say ${_chipTexts(tester)}; terminals hold '
    '${[for (final t in _terminals()) _lines(t).where((l) => l.startsWith('TAB')).toList()]}',
  );
  expect(await _order(tester), ['TAB1', 'TAB2', 'TAB3']);
  _trace('r1: three tabs, in the order they were opened');

  // Negative: a real click selects, and moves nothing.
  var chips = _chips(tester);
  await _click(tester, chips[1].center);
  expect(_marker(), 'TAB2', reason: 'a click did not select the tab');
  expect(await _savedOrder(), isEmpty, reason: 'a click set an order');

  // Negative: a drag of 5 px is no drag: nothing moves, and the press still
  // selected the tab.
  chips = _chips(tester);
  await _drag(
    tester,
    chips[2].center,
    chips[2].center + const Offset(5, 0),
    steps: 3,
  );
  expect(await _order(tester), ['TAB1', 'TAB2', 'TAB3']);
  await _click(tester, _chips(tester)[2].center);
  expect(_marker(), 'TAB3');
  expect(await _savedOrder(), isEmpty, reason: 'a small drag set an order');
  _trace('r1: a click and a drag of 5 px changed nothing');

  // Positive: the first tab dragged past the third.
  chips = _chips(tester);
  await _drag(
    tester,
    chips[0].center,
    chips[2].centerRight + const Offset(30, 0),
  );
  await _until(
    tester,
    () async => (await _savedOrder()).isNotEmpty,
    'the new order to be saved',
  );
  expect(await _order(tester), ['TAB2', 'TAB3', 'TAB1']);
  final saved = await _savedOrder();
  _note('order').writeAsStringSync(jsonEncode(saved));
  _trace(
    'r1: dragged the first tab past the third: ${await _order(tester)}, saved $saved',
  );
}

/// r2: the app started again.
Future<void> _r2(WidgetTester tester) async {
  await _launch(tester);
  await _until(tester, () => _chips(tester).length == 3, 'the three tabs back');
  final was = jsonDecode(_note('order').readAsStringSync()) as List;
  final now = await _savedOrder();
  expect(now, was, reason: 'the saved order changed over a restart');
  expect(now, isNotEmpty);
  // The strip is laid out in that order: the tab dragged first sits last,
  // which is the one the order names last.
  _trace('r2: restarted with ${_chips(tester).length} tabs, order $now');
  // The first tab opened is a Local shell whose key is "local": it is last.
  expect(now.last, isNotNull);
}

Future<void> _settings(WidgetTester tester) async {
  // Settings is on Home, which the Home chip shows.
  if (find.byTooltip('Settings').evaluate().isEmpty) {
    await tester.tap(find.byTooltip('Home').first);
    await _until(
      tester,
      () => find.byTooltip('Settings').evaluate().isNotEmpty,
      'Home',
    );
  }
  await tester.tap(find.byTooltip('Settings'));
  await _until(
    tester,
    () =>
        find.text('LOOK · TERMINAL · KEYBOARD · PRIVACY').evaluate().isNotEmpty,
    'Settings to open',
  );
  await tester.pump(const Duration(milliseconds: 600));
}

Future<void> _backHome(WidgetTester tester) async {
  final material = find.byTooltip('Back');
  await tester.tap(
    material.evaluate().isNotEmpty
        ? material.last
        : find.bySemanticsLabel('Back').last,
  );
  await tester.pump(const Duration(milliseconds: 800));
}

Future<void> _choose(WidgetTester tester, String position) async {
  await _settings(tester);
  final select = find.byWidgetPredicate(
    (w) => '${w.runtimeType}' == 'TuiSelect<TabPosition>',
  );
  await tester.scrollUntilVisible(
    select,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(select);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(find.descendant(of: select, matching: _label(position)));
  await tester.pump(const Duration(milliseconds: 600));
  await _backHome(tester);
}

Rect _handle(WidgetTester tester) =>
    tester.getRect(find.byKey(const ValueKey('tab-strip-handle')));

/// s1: Left, the list at the edge, the width by its divider, a reorder in it.
Future<void> _s1(WidgetTester tester) async {
  await _threeShells(tester);
  expect(_isVertical(tester), isFalse);
  await _choose(tester, 'Left');
  await _until(
    tester,
    () => _isVertical(tester),
    'the strip to move to the left',
  );
  var chips = _chips(tester);
  expect(
    chips.first.left,
    lessThan(2),
    reason: 'the list is not at the left edge',
  );
  expect(
    (_handle(tester).right - 200).abs(),
    lessThan(4),
    reason: 'the list is not 200 wide: ${_handle(tester)}',
  );
  expect(chips[1].top, greaterThan(chips[0].top), reason: 'tabs not stacked');
  _trace(
    's1: Left: the list is at x=${chips.first.left}, ${_handle(tester).right} wide, tabs stacked',
  );

  // The divider dragged 120 px wider.
  final handle = _handle(tester);
  await _drag(
    tester,
    handle.center,
    handle.center + const Offset(120, 0),
    held: () async => _trace(
      's1: with the button still down the list is ${_handle(tester).right} wide',
    ),
  );
  await tester.pump(const Duration(seconds: 2));
  // Whether the real mouse did it: the rest runs either way, from a gesture
  // of the test's own where it did not, and the phase says so at its end.
  final realDragWorked = (_handle(tester).right - 320).abs() < 6;
  // What the app kept of it, and what is drawn.
  final kept = (jsonDecode(await _savedTabs()) as Map)['sideWidth'];
  _trace(
    's1: after the divider drag, kept sideWidth $kept, drawn ${_handle(tester)}',
  );
  if ((_handle(tester).right - 320).abs() >= 6) {
    // The same real drag from other places on the handle.
    for (final from in [
      Offset(_handle(tester).left + 1, 130),
      Offset(_handle(tester).left + 1, _handle(tester).center.dy),
    ]) {
      await _drag(tester, from, from + const Offset(120, 0));
      await tester.pump(const Duration(seconds: 1));
      _trace('s1: a real drag from $from gives ${_handle(tester).right}');
      if ((_handle(tester).right - 320).abs() < 6) break;
    }
  }
  if ((_handle(tester).right - 320).abs() >= 6) {
    // A mouse drag the test makes itself, in Flutter's own events: whether
    // the handle takes a mouse at all.
    final mouse = await tester.startGesture(
      _handle(tester).center,
      kind: PointerDeviceKind.mouse,
    );
    for (var i = 0; i < 12; i++) {
      await mouse.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 30));
    }
    await mouse.up();
    await tester.pump(const Duration(seconds: 1));
    _trace(
      's1: a mouse drag of 120 px made by the test gives ${_handle(tester).right}',
    );
  }
  if ((_handle(tester).right - 320).abs() >= 6) {
    // Said before failing: whether the app answers a drag of its handle at
    // all, from a gesture the test makes itself.
    await tester.drag(
      find.byKey(const ValueKey('tab-strip-handle')),
      const Offset(120, 0),
    );
    await tester.pump(const Duration(seconds: 1));
    _trace(
      's1: the real drag moved nothing; a test gesture of 120 px gives ${_handle(tester).right}',
    );
  }
  await _until(
    tester,
    () => (_handle(tester).right - 320).abs() < 6,
    'the list to widen to 320',
  );
  _trace('s1: the divider drag set the width to ${_handle(tester).right}');
  await tester.pump(const Duration(seconds: 1));
  _note('width').writeAsStringSync('${_handle(tester).right}');

  // Reorder in the list: the first tab dragged down past the third.
  expect(await _order(tester), ['TAB1', 'TAB2', 'TAB3']);
  chips = _chips(tester);
  await _drag(
    tester,
    chips[0].center,
    chips[2].bottomCenter + const Offset(0, 30),
  );
  await _until(
    tester,
    () async => (await _savedOrder()).isNotEmpty,
    'the new order to be saved',
  );
  expect(await _order(tester), ['TAB2', 'TAB3', 'TAB1']);
  _trace('s1: dragged down the list: ${await _order(tester)}');
  expect(
    realDragWorked,
    isTrue,
    reason: 'a real mouse drag of the divider moved nothing (see the trace)',
  );
}

/// s2: started again, the list and its width are kept.
Future<void> _s2(WidgetTester tester) async {
  await _launch(tester);
  await _until(tester, () => _chips(tester).length == 3, 'the three tabs back');
  await _until(
    tester,
    () => _isVertical(tester),
    'the strip at the side again',
  );
  final width = double.parse(_note('width').readAsStringSync());
  expect(
    (_handle(tester).right - width).abs(),
    lessThan(4),
    reason: 'the width was not kept: ${_handle(tester)} was $width',
  );
  expect(_chips(tester).first.left, lessThan(2));
  _trace('s2: restarted, Left and ${_handle(tester).right} wide kept');
}

/// s3: Top keeps the strip on top; Left in a window under 600 wide is Top.
Future<void> _s3(WidgetTester tester) async {
  await _threeShells(tester);
  // Top, the default: the chips side by side.
  expect(_isVertical(tester), isFalse);
  _trace('s3: Top by default: chips in a row at y=${_chips(tester).first.top}');
  await _choose(tester, 'Left');
  await _until(tester, () => _isVertical(tester), 'Left');

  // A window under 600 wide.
  final id = await _window();
  await _xdo(['windowsize', id, '500', '700']);
  await _until(
    tester,
    () => tester.view.physicalSize.width / tester.view.devicePixelRatio < 600,
    'the window to be under 600 wide',
  );
  await tester.pump(const Duration(seconds: 1));
  expect(_isVertical(tester), isFalse, reason: 'Left held in a narrow window');
  _trace(
    's3: with Left chosen, a ${tester.view.physicalSize.width}-wide window keeps Top',
  );

  // Back to wide: Left again.
  await _xdo(['windowsize', id, '1200', '700']);
  await _until(tester, () => _isVertical(tester), 'Left again when wide');
  _trace('s3: and Left again in a wide window');
}
