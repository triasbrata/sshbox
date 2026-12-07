// The close chord and "Ask before closing" (#391), a process a phase on Linux
// under openbox, real X keys from xdotool, started by tools/e2e_desktop.sh
// (close-phases). Each writes "done" to a file of its own, or "ready" when its
// last step ends the app (the last window closing), read by the script rather
// than flutter test's exit code.
//
//   k1  Ctrl+W is a terminal's (readline's delete-word) and closes nothing;
//       Ctrl+Shift+W closes a tab, a second one the other, with Home showing
//       and a tab left it brings the tab back and not the window, and with
//       no tab left it ends the app
//   k2  Settings' Ask before closing on: the chord and a tab's ✕ ask "Close
//       this tab?", Keep it keeps and Close tab closes; off, the ✕ closes at once
//   k3  the same on the side tab list (Tab position Left): its ✕ asks, the
//       chord closes a tab and then the window

import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/ui/settings_index.dart' show settingsSection;
import 'package:sshbox/src/ui/settings_page.dart'
    show SettingsPage, askBeforeClosing, localTmux;
import 'package:sshbox/src/ui/tab_order.dart' show TabPosition, tabPosition;
import 'package:sshbox/src/ui/termul/tui_switch.dart' show TuiSwitch;
import 'package:xterm2/xterm.dart';

const _phase = String.fromEnvironment('JEANSH_E2E_CLOSE');

final _dir = Directory(
  Platform.environment['JEANSH_E2E_CLOSE_DIR'] ?? Directory.systemTemp.path,
);

void _trace(String what) {
  debugPrint('close: $what');
  File('${_dir.path}/close-trace.txt')
      .writeAsStringSync('$_phase $what\n', mode: FileMode.append);
}

void _result(String what) =>
    File('${_dir.path}/close-$_phase.result').writeAsStringSync(what);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'close chain $_phase',
    skip: _phase.isEmpty || !Platform.isLinux,
    (tester) async {
      try {
        switch (_phase) {
          case 'k1':
            await _k1(tester);
          case 'k2':
            await _k2(tester);
          case 'k3':
            await _k3(tester);
          case 'k4':
            await _k4(tester);
          default:
            fail('No phase $_phase');
        }
        _result('done');
      } catch (error) {
        final text = '$error'.split('\n').take(3).join(' ');
        _result('failed: $text');
        rethrow;
      }
    },
  );
}

// ---- The app.

Future<void> _until(
  WidgetTester tester,
  FutureOr<bool> Function() done,
  String what, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await done()) {
    if (DateTime.now().isAfter(end)) {
      _trace('gave up on $what; tabs ${_closes().length}, home $_onHome');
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

/// The tabs' ✕ buttons, one a tab (Home has none).
List<Element> _closes() => find
    .byWidgetPredicate(
      (w) =>
          w is Tooltip &&
          (w.message ?? '').startsWith('Close ') &&
          !(w.message ?? '').toLowerCase().contains('pane'),
    )
    .evaluate()
    .toList();

Finder get _firstClose => find
    .byWidgetPredicate(
      (w) =>
          w is Tooltip &&
          (w.message ?? '').startsWith('Close ') &&
          !(w.message ?? '').toLowerCase().contains('pane'),
    )
    .first;

bool get _onHome => find.byTooltip('Settings').evaluate().isNotEmpty;

bool get _asking => _label('Close this tab?').evaluate().isNotEmpty;

// ---- Real input.

Future<String> _xdo(List<String> args) async {
  final result = await Process.run('timeout', ['15', 'xdotool', ...args]);
  expect(result.exitCode, 0, reason: 'xdotool $args: ${result.stderr}');
  return '${result.stdout}'.trim();
}

Future<void> _focusWindow() async {
  final id = (await _xdo(['search', '--onlyvisible', '--name', r'^Jeansh$']))
      .split('\n')
      .first;
  await _xdo(['windowfocus', id]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
}

/// One real key, with the window in front.
Future<void> _key(WidgetTester tester, String chord) async {
  await _focusWindow();
  await _xdo(['key', chord]);
  await tester.pump(const Duration(milliseconds: 900));
}

/// The close chord.
Future<void> _chord(WidgetTester tester) => _key(tester, 'ctrl+shift+w');

// ---- Local shells, marked.

Future<void> _shells(WidgetTester tester, int count) async {
  await _launch(tester);
  await tester.tap(_homeCard('Local shell'));
  await _until(
    tester,
    () => _focused() != null && _lines(_focused()!).isNotEmpty,
    'the Local shell to draw its prompt',
    timeout: const Duration(seconds: 30),
  );
  _run(_focused()!, 'echo TAB1');
  for (var n = 2; n <= count; n++) {
    await tester.tapAt(
      tester.getCenter(_firstClose) - const Offset(40, 0),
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
      () => _closes().length == n,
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
  }
  await tester.pump(const Duration(seconds: 1));
}

Future<void> _settings(WidgetTester tester, String section) async {
  await settingsSection.choose(section);
  if (!_onHome) {
    await tester.tap(find.byTooltip('Home').first);
    await _until(tester, () => _onHome, 'Home');
  }
  await tester.tap(find.byTooltip('Settings'));
  await _until(
    tester,
    () => find.byType(SettingsPage).evaluate().isNotEmpty,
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

/// Settings' Ask before closing, set to [on] by its switch.
Future<void> _setAsk(WidgetTester tester, bool on) async {
  await _settings(tester, 'keyboard');
  final label = find.text('Ask before closing');
  await tester.scrollUntilVisible(
    label,
    300,
    scrollable: find
        .descendant(
          of: find.byKey(const ValueKey('settings-scroll:keyboard')),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  await tester.pump(const Duration(milliseconds: 600));
  if (askBeforeClosing.value != on) {
    await tester.tap(
      find.descendant(
        of: find.ancestor(of: label, matching: find.byType(TuiSwitch)),
        matching: find.byType(GestureDetector),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));
  }
  expect(askBeforeClosing.value, on, reason: 'the switch did not set it');
  await _backHome(tester);
}

/// The last window closing: ready is noted, and if the app is still there a
/// while after the chord, that is a failure.
Future<void> _endsApp(WidgetTester tester, String what) async {
  _result('ready');
  _trace('$what: the app should end now');
  await _chord(tester);
  // Asked first when Ask before closing is on.
  if (_label('Close this window?').evaluate().isNotEmpty) {
    await tester.tap(_label('Close window').last);
  }
  await Future<void>.delayed(const Duration(seconds: 15));
  _result('failed: the app did not end after $what');
  fail('the app did not end after $what');
}

// ---- The phases.

Future<void> _k1(WidgetTester tester) async {
  await _shells(tester, 2);
  expect(_closes(), hasLength(2));

  // Negative: Ctrl+W is the terminal's. Typed at the prompt, it deletes the
  // last word, and no tab closes.
  await _focusWindow();
  await _xdo(['type', '--delay', '60', 'echo ONE TWO']);
  await _xdo(['key', 'ctrl+w']);
  await _xdo(['key', 'Return']);
  await _until(
    tester,
    () => _lines(_focused()!).contains('ONE'),
    'Ctrl+W to have deleted TWO at the prompt',
  );
  expect(_lines(_focused()!).contains('ONE TWO'), isFalse);
  expect(_closes(), hasLength(2), reason: 'Ctrl+W closed a tab');
  _trace('k1: Ctrl+W deleted a word and closed nothing');

  // Ctrl+Shift+W closes the tab in front.
  await _chord(tester);
  await _until(tester, () => _closes().length == 1, 'the chord to close a tab');
  expect(_onHome, isFalse);
  _trace('k1: the chord closed a tab');

  // With Home showing and a tab left, it brings the tab back.
  await tester.tap(find.byTooltip('Home').first);
  await _until(tester, () => _onHome, 'Home');
  await _chord(tester);
  expect(_onHome, isFalse, reason: 'the chord on Home did not show the tab');
  expect(_closes(), hasLength(1), reason: 'the chord on Home closed the tab');
  _trace('k1: on Home with a tab left, the chord showed the tab');

  // Then it closes that tab; with none left Home shows.
  await _chord(tester);
  await _until(tester, () => _closes().isEmpty, 'the last tab to close');
  await _until(tester, () => _onHome, 'Home with no tab left');
  _trace('k1: the last tab closed, Home shows');

  // And on Home with no tab, the window, which is the app.
  await _endsApp(tester, 'the chord on Home with no tab');
}

Future<void> _k2(WidgetTester tester) async {
  await _shells(tester, 2);
  await _setAsk(tester, true);

  // A tab's ✕ asks; Keep it keeps the tab.
  await tester.tap(_firstClose);
  await _until(tester, () => _asking, 'the ✕ to ask');
  await tester.tap(_label('Keep it'));
  await tester.pump(const Duration(milliseconds: 700));
  expect(_closes(), hasLength(2), reason: 'Keep it closed the tab');
  _trace('k2: the ✕ asked, Keep it kept the tab');

  // The chord asks too, with a tab in front.
  await tester.tapAt(tester.getCenter(_firstClose) - const Offset(40, 0));
  await tester.pump(const Duration(milliseconds: 800));
  expect(_onHome, isFalse, reason: 'a tap on the chip did not show the tab');
  await _chord(tester);
  await _until(tester, () => _asking, 'the chord to ask');
  await tester.tap(_label('Keep it'));
  await tester.pump(const Duration(milliseconds: 700));
  expect(_closes(), hasLength(2), reason: 'Keep it closed a tab');
  await _chord(tester);
  await _until(tester, () => _asking, 'the chord to ask once more');
  await tester.tap(_label('Close tab').last);
  await _until(tester, () => _closes().length == 1, 'Close tab to close');
  _trace('k2: the chord asked, Keep it kept, Close tab closed');

  // Off, the ✕ closes at once.
  await _setAsk(tester, false);
  await tester.tap(_firstClose);
  await tester.pump(const Duration(milliseconds: 900));
  expect(_asking, isFalse, reason: 'the ✕ asked with the setting off');
  expect(_closes(), isEmpty, reason: 'the ✕ did not close at once');
  _trace('k2: with it off the ✕ closed at once');
}

Future<void> _k3(WidgetTester tester) async {
  await _shells(tester, 2);
  await tabPosition.choose(TabPosition.left);
  await tester.pump(const Duration(seconds: 1));
  await askBeforeClosing.choose(true);
  final closes = _closes();
  expect(
    (tester.getCenter(find.byWidget(closes[0].widget)).dx -
            tester.getCenter(find.byWidget(closes[1].widget)).dx)
        .abs(),
    lessThan(4),
    reason: 'the tabs are not stacked in a side list',
  );
  _trace('k3: Left, the ✕s are in a column');

  await tester.tap(_firstClose);
  await _until(tester, () => _asking, 'the side list ✕ to ask');
  await tester.tap(_label('Keep it'));
  await tester.pump(const Duration(milliseconds: 700));
  expect(_closes(), hasLength(2), reason: 'Keep it closed the tab');
  await tester.tap(_firstClose);
  await _until(tester, () => _asking, 'the side list ✕ to ask again');
  await tester.tap(_label('Close tab').last);
  await _until(tester, () => _closes().length == 1, 'Close to close the tab');
  _trace('k3: the side list ✕ asked, Keep it kept, Close closed');

  // The chord, asked too: a tab, then the window.
  await _chord(tester);
  await _until(tester, () => _asking, 'the chord to ask');
  await tester.tap(_label('Close tab').last);
  await _until(tester, () => _closes().isEmpty, 'the chord to close the tab');
  await _until(tester, () => _onHome, 'Home');
  _trace('k3: the chord closed the last tab');
  await _endsApp(tester, 'the chord on Home, Left');
}

// ---- A group's panes.

/// The tabs' chips in order along the strip, as points to tap.
List<Offset> _chipPoints(WidgetTester tester) {
  final points = [
    for (final e in _closes())
      tester.getCenter(find.byWidget(e.widget)) - const Offset(40, 0),
  ];
  points.sort((a, b) => a.dx.compareTo(b.dx));
  return points;
}

/// What a dialog or menu on screen says: every Text, for a trace.
String _texts() => [
  for (final e in find.byType(Text).evaluate())
    ((e.widget as Text).data ?? '').trim(),
].where((t) => t.isNotEmpty).join(' | ');

/// The tab at [chip] grouped with one of the [candidates] the picker lists,
/// the [pick]th of them (0 first); they are the picker's last rows.
Future<void> _groupWith(
  WidgetTester tester,
  Offset chip, {
  required int candidates,
  required int pick,
}) async {
  await tester.tapAt(
    chip,
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await _until(
    tester,
    () => _label('Group with…').evaluate().isNotEmpty,
    'the tab menu',
  );
  await tester.pump(const Duration(milliseconds: 600));
  await tester.tap(_label('Group with…'));
  await tester.pump(const Duration(milliseconds: 900));
  _trace('k4: the picker says: ${_texts()}');
  final rows = find.textContaining('Local shell').evaluate().toList();
  final row = rows[rows.length - candidates + pick];
  await tester.tap(find.byWidget(row.widget));
  await tester.pump(const Duration(milliseconds: 1200));
}

/// The marker (TAB1…) the pane in front has printed.
String? _focusedMarker() {
  final view = _focused();
  if (view == null) return null;
  for (final line in _lines(view)) {
    if (RegExp(r'^TAB\d$').hasMatch(line)) return line;
  }
  return null;
}

Future<void> _focusPane(WidgetTester tester, String marker) async {
  final view = _terminals().firstWhere(
    (t) => _lines(t).contains(marker),
    orElse: () => fail('no pane shows $marker'),
  );
  await _focusWindow();
  final at = tester.getCenter(find.byWidget(view));
  _binding.shouldPropagateDevicePointerEvents = true;
  try {
    final id = (await _xdo(['search', '--onlyvisible', '--name', r'^Jeansh$']))
        .split('\n')
        .first;
    final ratio = tester.view.devicePixelRatio;
    await _xdo([
      'mousemove',
      '--window',
      id,
      '${(at.dx * ratio).round()}',
      '${(at.dy * ratio).round()}',
      'sleep',
      '0.25',
      'click',
      '1',
    ]);
    await tester.pump(const Duration(milliseconds: 700));
  } finally {
    _binding.shouldPropagateDevicePointerEvents = false;
  }
  expect(_focusedMarker(), marker, reason: 'a click did not focus $marker');
}

IntegrationTestWidgetsFlutterBinding get _binding =>
    IntegrationTestWidgetsFlutterBinding.instance;

/// k4. A group of three panes (TAB1, TAB2, TAB3) and a tab outside it (TAB4):
/// focused TAB3, TAB1, TAB2, then the outside tab shown and the group shown
/// again, the chord closes TAB2 and TAB1, the pane focused before it, has
/// the focus. The outside tab does not.
Future<void> _k4(WidgetTester tester) async {
  await _shells(tester, 4);
  // TAB2 with TAB1, then TAB3 with that group.
  await _groupWith(tester, _chipPoints(tester)[1], candidates: 3, pick: 0);
  _trace('k4: after the first group: chips ${_chipPoints(tester).length}');
  await _groupWith(tester, _chipPoints(tester)[2], candidates: 2, pick: 0);
  await _until(
    tester,
    () => _terminals().length >= 3,
    'three panes of the group on show',
    timeout: const Duration(seconds: 10),
  );
  _trace(
    'k4: ${_terminals().length} terminals; chips ${_chipPoints(tester).length}',
  );

  await _focusPane(tester, 'TAB3');
  await _focusPane(tester, 'TAB1');
  await _focusPane(tester, 'TAB2');
  // The outside tab, then back to the group: its chip shows the pane last
  // focused.
  final outside = _chipPoints(tester).last;
  await tester.tapAt(outside);
  await _until(
    tester,
    () => _focusedMarker() == 'TAB4',
    'the outside tab to be shown (focus ${_focusedMarker()}, at $outside, '
    'chips ${_chipPoints(tester)})',
  );
  await tester.tap(find.byTooltip('Tab group').first);
  await tester.pump(const Duration(milliseconds: 900));
  _trace('k4: back in the group, focus ${_focusedMarker()}');
  expect(_focusedMarker(), 'TAB2', reason: 'the group did not return to TAB2');

  await _chord(tester);
  await tester.pump(const Duration(milliseconds: 900));
  _trace('k4: after the chord, focus ${_focusedMarker()}');
  expect(
    _terminals().any((t) => _lines(t).contains('TAB2')),
    isFalse,
    reason: 'the chord did not close the pane of TAB2',
  );
  expect(
    _focusedMarker(),
    'TAB1',
    reason: 'the pane focused before is not in front',
  );
  expect(_focusedMarker(), isNot('TAB4'), reason: 'the outside tab took it');
}
