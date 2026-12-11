// Closing one pane without its tab, and moving a pane by drag, menu and keys
// (#385), on the real Linux build: a Local shell in tmux, real X input from
// xdotool (clicks, a drag, keys), and tmux itself asked what it holds.
//
// One phase a process (--dart-define=JEANSH_E2E_PANE=p1..p5), run by
// tools/e2e_desktop.sh's pane-phases target under a window manager, since the
// app is started once a process. A phase says "done" in a file of its own
// when its checks are over.
//
//   p1  split from the menu; both panes have a handle and a ×; × closes one
//       pane and the tab stays; a lone pane has neither, Close pane greyed
//   p2  × on a pane running something asks; Keep it keeps it, Close pane
//       ends it; × on a pane at its prompt asks nothing
//   p3  a drag of a pane's handle: onto a side joins, onto the middle swaps,
//       onto itself does nothing; the marker shows during the drag
//   p4  Ctrl+Shift+arrows move the focused pane and Ctrl+Shift+W closes it;
//       with one pane the same keys reach the program
//   p6  Ctrl+Shift+Right moves the pane focused by a click, the left one
//   p7  Ctrl+Shift+Left and then Ctrl+Shift+Right: the pane goes back
//   p5  a group of two plain shells: × closes that tab and the group goes;
//       Move pane right and down from the menu; the first pane's Move left
//       is greyed

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/telemetry/app_log.dart' show appLog;
import 'package:sshbox/src/ui/settings_page.dart' show localTmux;
import 'package:sshbox/src/ui/pane_chrome.dart' show PaneChrome;
import 'package:sshbox/src/ui/termul/tui_button.dart' show TuiButton;
import 'package:xterm2/xterm.dart';

import 'mac_desk.dart';

const _phase = String.fromEnvironment('JEANSH_E2E_PANE');

final _dir = Directory(
  Platform.environment['JEANSH_E2E_PANE_DIR'] ?? Directory.systemTemp.path,
);

void _trace(String what) {
  debugPrint('pane: $what');
  File('${_dir.path}/pane-trace.txt')
      .writeAsStringSync('$_phase $what\n', mode: FileMode.append);
}

void _result(String what) =>
    File('${_dir.path}/pane-$_phase.result').writeAsStringSync(what);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'pane close and move $_phase',
    skip: _phase.isEmpty || !(Platform.isLinux || Platform.isMacOS),
    (tester) async {
      // These phases look at every pane's handle and ×; since #451 those rest
      // as one faint icon until the pointer comes, so they are kept open here
      // (the new split test covers the collapsed rest and the hover).
      PaneChrome.debugAlwaysExpanded = true;
      addTearDown(() => PaneChrome.debugAlwaysExpanded = false);
      try {
        switch (_phase) {
          case 'p1':
            await _p1(tester);
          case 'p2':
            await _p2(tester);
          case 'p3':
            await _p3(tester);
          case 'p4':
            await _p4(tester);
          case 'p5':
            await _p5(tester);
          case 'p6':
            await _p6(tester);
          case 'p7':
            await _p7(tester);
          case 'c1':
            await _c1(tester);
          case 'h1':
            await _h1(tester);
          case 'h2':
            await _h2(tester);
          case 'h3':
            await _h3(tester);
          case 'h4':
            await _h4(tester);
          case 'h5':
            await _h5(tester);
          case 'm1':
            await _m1(tester);
          case 'm2':
            await _m2(tester);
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

// ---- The app, as the other desktop tests start it.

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
        'gave up on $what; tmux: ${await _panes()}; terminals: ${[for (final t in _terminals()) _text(t).take(6).toList()]}',
      );
      await _environment();
      fail('Gave up waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await tester.pump();
  }
}

/// What a run that gives up leaves to be read: the processes and the tmux
/// sockets of this machine, and what the app's log says of tmux.
Future<void> _environment() async {
  final ps = await Process.run('sh', [
    '-c',
    "ps -eo pid,etime,args | grep -E 'tmux|jeansh' | grep -v grep | cut -c1-140",
  ]);
  _trace('processes: ${'${ps.stdout}'.trim().replaceAll('\n', ' | ')}');
  final dir = Platform.environment['TMUX_TMPDIR'] ?? '/tmp';
  final ls = await Process.run('sh', [
    '-c',
    'ls -laR $dir 2>&1 | grep -iE "tmux|default" | head -8',
  ]);
  _trace('TMUX_TMPDIR $dir: ${'${ls.stdout}'.trim().replaceAll('\n', ' | ')}');
  final version = await Process.run('tmux', ['-V']);
  _trace('tmux ${'${version.stdout}'.trim()} ${version.stderr}');
  final lines = appLog.current
      .split('\n')
      .where((l) => l.toLowerCase().contains('tmux'))
      .toList();
  _trace('app log, tmux: ${lines.reversed.take(6).toList()}');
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

Finder _button(String label) => find.byWidgetPredicate(
  (w) => w is TuiButton && w.label.toLowerCase() == label.toLowerCase(),
);

final _handleKey = find.byKey(const ValueKey('pane handle'));
final _closeKey = find.byKey(const ValueKey('pane close'));
final _marker = find.byKey(const ValueKey('pane drop marker'));

/// The tabs' own ✕, not a pane's.
final _tabCloses = find.byWidgetPredicate(
  (w) =>
      w is Tooltip &&
      (w.message ?? '').startsWith('Close ') &&
      w.message != 'Close pane',
);

List<TerminalView> _terminals() => [
  for (final e in find.byType(TerminalView).evaluate())
    e.widget as TerminalView,
];

/// The panes' terminals in the order tmux lists them: top to bottom, then
/// left to right.
List<TerminalView> _terminalsInOrder(WidgetTester tester) =>
    _terminals()..sort((a, b) {
      final ra = tester.getRect(find.byWidget(a));
      final rb = tester.getRect(find.byWidget(b));
      final dy = ra.top.compareTo(rb.top);
      return dy != 0 ? dy : ra.left.compareTo(rb.left);
    });

List<Offset> _centers(WidgetTester tester, Finder f) {
  final list = f
      .evaluate()
      .map((e) => tester.getCenter(find.byWidget(e.widget)))
      .toList();
  list.sort((a, b) {
    final dy = a.dy.compareTo(b.dy);
    return dy != 0 ? dy : a.dx.compareTo(b.dx);
  });
  return list;
}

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
}

/// A Local shell, in tmux unless [tmux] is false, holding focus with its
/// prompt drawn.
Future<void> _shell(WidgetTester tester, {bool tmux = true}) async {
  await _launch(tester);
  await localTmux.choose(on: tmux);
  await tester.tap(_homeCard('Local shell'));
  await _until(
    tester,
    () => _terminals().any(
      (t) => (t.focusNode?.hasFocus ?? false) && _text(t).isNotEmpty,
    ),
    'the Local shell to open, take focus and draw its prompt',
    timeout: const Duration(seconds: 30),
  );
  if (tmux) {
    await _until(
      tester,
      () async => (await _panes()).length == 1,
      'an sshbox- tmux session with one pane',
    );
  }
}

List<String> _text(TerminalView view) {
  final lines = view.terminal.buffer.lines;
  return [
    for (var i = 0; i < lines.length; i++)
      if (lines[i].getText().trim().isNotEmpty) lines[i].getText(),
  ];
}

void _run(TerminalView view, String command) {
  view.terminal.textInput(command);
  view.terminal.keyInput(TerminalKey.enter);
}

TerminalView _focused() =>
    _terminals().firstWhere((t) => t.focusNode?.hasFocus ?? false);

// ---- tmux, asked directly.

class _Pane {
  _Pane(this.id, this.left, this.top, this.command, this.active);
  final String id;
  final int left;
  final int top;
  final String command;
  final bool active;
  @override
  String toString() => '$id@$left,$top $command${active ? '*' : ''}';

  /// Where it is, which a click on another pane does not change.
  String get place => '$id@$left,$top';
}

/// The panes of the sshbox- sessions, top to bottom, then left to right.
Future<List<_Pane>> _panes() async {
  final listed = await Process.run('tmux', [
    'list-panes',
    '-a',
    '-F',
    '#{session_name} #{pane_id} #{pane_left} #{pane_top} #{pane_active} '
        '#{pane_current_command}',
  ]);
  if (listed.exitCode != 0) return [];
  final panes = <_Pane>[
    for (final line in '${listed.stdout}'.trim().split('\n'))
      if (line.startsWith('sshbox-'))
        () {
          final p = line.split(' ');
          return _Pane(
            p[1],
            int.parse(p[2]),
            int.parse(p[3]),
            p[5],
            p[4] == '1',
          );
        }(),
  ];
  panes.sort((a, b) {
    final dy = a.top.compareTo(b.top);
    return dy != 0 ? dy : a.left.compareTo(b.left);
  });
  return panes;
}

Future<bool> _sessionAlive() async {
  final listed = await Process.run('tmux', [
    'list-sessions',
    '-F',
    '#{session_name}',
  ]);
  return listed.exitCode == 0 && '${listed.stdout}'.contains('sshbox-');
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

/// The first window's runner id is 0.
const _windowsChannel = MethodChannel('sshbox/windows');

Future<void> _focusWindow() async {
  if (Platform.isMacOS) {
    await _windowsChannel.invokeMethod<void>('activate', 0);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    return;
  }
  await _xdo(['windowfocus', await _window()]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
}

/// A click of the real pointer at [at], in the window's own points.
Future<void> _click(WidgetTester tester, Offset at, {int button = 1}) async {
  _binding.shouldPropagateDevicePointerEvents = true;
  try {
    if (Platform.isMacOS) {
      await _focusWindow();
      final ratio = tester.view.devicePixelRatio;
      await macClick(
        (await macWindows()).first,
        at.dx,
        at.dy,
        tester.view.physicalSize.height / ratio,
        button: button,
      );
      await tester.pump(const Duration(milliseconds: 400));
      return;
    }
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
      '$button',
    ]);
    await tester.pump(const Duration(milliseconds: 400));
  } finally {
    _binding.shouldPropagateDevicePointerEvents = false;
  }
}

/// A drag of the real pointer from [from] to [to], [during] run with the
/// button still down, over the target.
Future<void> _drag(
  WidgetTester tester,
  Offset from,
  Offset to, {
  Future<void> Function()? during,
}) async {
  _binding.shouldPropagateDevicePointerEvents = true;
  try {
    final id = await _window();
    await _focusWindow();
    await _xdo(['mousemove', '--window', id, ..._px(tester, from)]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await _xdo(['mousedown', '1']);
    for (var i = 1; i <= 14; i++) {
      final at = Offset.lerp(from, to, i / 14)!;
      await _xdo(['mousemove', '--window', id, ..._px(tester, at)]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await tester.pump();
    }
    await _xdo([
      'mousemove',
      '--window',
      id,
      ..._px(tester, to + const Offset(1, 1)),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 300));
    if (during != null) await during();
    await _xdo(['mouseup', '1']);
    await tester.pump(const Duration(milliseconds: 500));
  } finally {
    _binding.shouldPropagateDevicePointerEvents = false;
  }
}

Future<void> _key(String chord) async {
  await _focusWindow();
  if (Platform.isMacOS) {
    await macKey(chord);
    return;
  }
  await _xdo(['key', chord]);
}

/// The row of an open menu, scrolled into the window.
Future<Offset> _menuItem(WidgetTester tester, String label) async {
  await _until(
    tester,
    () => _label(label).evaluate().isNotEmpty,
    'the menu to offer $label',
  );
  await tester.pump(const Duration(milliseconds: 600));
  await tester.ensureVisible(_label(label).first);
  await tester.pump();
  return tester.getCenter(_label(label).first);
}

/// A right-click on the terminal [of] (its centre).
Future<void> _paneMenu(WidgetTester tester, TerminalView of) async {
  await _click(tester, tester.getCenter(find.byWidget(of)), button: 3);
}

Color? _colorOf(WidgetTester tester, String label) =>
    tester.widget<Text>(_label(label).first).style?.color;

Future<void> _closeMenu(WidgetTester tester) async {
  await _key('Escape');
  await tester.pump(const Duration(milliseconds: 400));
}

/// Right-click Split pane vertically, on the focused pane, and wait for the
/// panes it makes.
Future<void> _splitVertically(WidgetTester tester, {int panes = 2}) async {
  await _paneMenu(tester, _focused());
  await _click(tester, await _menuItem(tester, 'Split pane vertically'));
  await _until(
    tester,
    () async => (await _panes()).length == panes,
    'tmux to hold $panes panes',
  );
  await _until(
    tester,
    () =>
        _handleKey.evaluate().length == panes &&
        _closeKey.evaluate().length == panes,
    '$panes panes each with a handle and a ×',
  );
  await tester.pump(const Duration(seconds: 1));
}

// ---- The phases.

/// 1. A lone pane has no × and no handle and its menu's Close pane is
/// greyed; split from the menu, both panes have them; × closes one pane
/// (tmux holds one) and the tab stays.
Future<void> _p1(WidgetTester tester) async {
  await _shell(tester);
  expect(_handleKey, findsNothing, reason: 'a lone pane has a handle');
  expect(_closeKey, findsNothing, reason: 'a lone pane has a ×');
  expect(_tabCloses, findsOneWidget);
  _trace('p1: a lone pane has no handle and no ×');

  // Greyed: drawn in the dim colour a live row is not, and doing nothing.
  await _paneMenu(tester, _focused());
  await _menuItem(tester, 'Close pane');
  final grey = _colorOf(tester, 'Close pane');
  final live = _colorOf(tester, 'Paste');
  expect(grey, isNot(live), reason: 'Close pane is drawn as Paste is');
  _trace('p1: Close pane is greyed in a lone pane');
  await _click(tester, await _menuItem(tester, 'Close pane'));
  await tester.pump(const Duration(seconds: 1));
  expect(await _panes(), hasLength(1), reason: 'the greyed row did something');
  expect(_tabCloses, findsOneWidget);
  await _closeMenu(tester);

  // Positive: split, and both panes carry the chrome.
  await _splitVertically(tester);
  expect(_handleKey, findsNWidgets(2));
  expect(_closeKey, findsNWidgets(2));
  _trace('p1: two panes, each with a handle and a ×: ${await _panes()}');

  // Close pane from the menu is live now.
  await _paneMenu(tester, _focused());
  await _menuItem(tester, 'Close pane');
  expect(
    _colorOf(tester, 'Close pane'),
    _colorOf(tester, 'Paste'),
    reason: 'Close pane is still greyed with two panes',
  );
  await _closeMenu(tester);

  // The × of the second pane closes it, and not the tab.
  final closes = _centers(tester, _closeKey);
  await _click(tester, closes.last);
  await _until(
    tester,
    () async => (await _panes()).length == 1,
    'one pane left',
  );
  await _until(tester, () => _closeKey.evaluate().isEmpty, 'the chrome to go');
  expect(
    await _sessionAlive(),
    isTrue,
    reason: 'the tmux session went with the pane',
  );
  expect(_tabCloses, findsOneWidget, reason: 'the tab closed with its pane');
  expect(_handleKey, findsNothing);
  _trace(
    'p1: × closed one pane, tmux holds ${(await _panes()).length}, the tab stays',
  );
}

/// 2. A pane running something asks before it goes.
Future<void> _p2(WidgetTester tester) async {
  await _shell(tester);
  await _splitVertically(tester);
  final busy = _focused();
  _run(busy, 'sleep 100');
  await _until(
    tester,
    () async => (await _panes()).any((p) => p.command == 'sleep'),
    'sleep to run in a pane',
  );
  final order = await _panes();
  final busyAt = order.indexWhere((p) => p.command == 'sleep');
  _trace('p2: sleep runs in pane ${order[busyAt]}');

  // Positive: × asks; Keep it leaves it alive.
  await _click(tester, _centers(tester, _closeKey)[busyAt]);
  await _until(
    tester,
    () => _label('Close this pane?').evaluate().isNotEmpty,
    'the question',
  );
  await _click(tester, tester.getCenter(_button('Keep it').first));
  await tester.pump(const Duration(seconds: 1));
  expect(_label('Close this pane?'), findsNothing);
  expect(await _panes(), hasLength(2), reason: 'Keep it closed the pane');
  expect(
    (await _panes()).any((p) => p.command == 'sleep'),
    isTrue,
    reason: 'Keep it ended the program',
  );
  _trace('p2: Keep it kept the pane and its program');

  // Close pane kills it.
  await _click(tester, _centers(tester, _closeKey)[busyAt]);
  await _until(
    tester,
    () => _label('Close this pane?').evaluate().isNotEmpty,
    'the question again',
  );
  await _click(tester, tester.getCenter(_button('Close pane').first));
  await _until(
    tester,
    () async => (await _panes()).length == 1,
    'one pane left',
  );
  await _until(tester, () async {
    final alive = await Process.run('pgrep', ['-f', 'sleep 100']);
    return alive.exitCode != 0;
  }, 'the sleep to end');
  expect(await _sessionAlive(), isTrue);
  _trace('p2: Close pane ended the pane and the program');

  // Negative: a pane at its prompt closes with no question.
  await _splitVertically(tester);
  await _click(tester, _centers(tester, _closeKey).last);
  await tester.pump(const Duration(seconds: 2));
  expect(
    _label('Close this pane?'),
    findsNothing,
    reason: 'an idle pane asked',
  );
  await _until(
    tester,
    () async => (await _panes()).length == 1,
    'the idle pane to close',
  );
  _trace('p2: an idle pane closed with no question');
}

/// 3. A drag of a pane's handle.
Future<void> _p3(WidgetTester tester) async {
  await _shell(tester);
  await _splitVertically(tester);
  final start = await _panes();
  final a = start.first.id; // the left pane
  final b = start.last.id;

  Future<_Pane> pane(String id) async =>
      (await _panes()).firstWhere((p) => p.id == id);
  Offset handleOf(int rank) => _centers(tester, _handleKey)[rank];
  Rect rectOf(int rank) =>
      tester.getRect(find.byWidget(_terminalsInOrder(tester)[rank]));
  Future<int> rankOf(String id) async =>
      (await _panes()).indexWhere((p) => p.id == id);

  // Negative: onto itself, nothing, and no marker.
  String layout(List<_Pane> p) => p.map((e) => e.place).join(' ');
  final before = layout(await _panes());
  final aRank = await rankOf(a);
  await _drag(
    tester,
    handleOf(aRank),
    rectOf(aRank).center,
    during: () async {
      expect(
        _marker,
        findsNothing,
        reason: 'a drop marker over the pane itself',
      );
    },
  );
  expect(
    layout(await _panes()),
    before,
    reason: 'a drop on itself changed tmux',
  );
  _trace('p3: a drop on itself changed nothing and showed no marker');

  // Positive: onto B's right edge, with the marker; A ends up right of B.
  final bRank = await rankOf(b);
  final bRect = rectOf(bRank);
  await _drag(
    tester,
    handleOf(await rankOf(a)),
    Offset(bRect.right - bRect.width * 0.08, bRect.center.dy),
    during: () async {
      expect(_marker, findsOneWidget, reason: 'no drop marker over the edge');
    },
  );
  await _until(
    tester,
    () async => (await pane(a)).left > (await pane(b)).left,
    'A to be right of B',
  );
  _trace('p3: dropped on the right edge: ${await _panes()}');

  // An edge across: onto B's bottom stacks A under B (a join, not a swap).
  await tester.pump(const Duration(seconds: 1));
  final b2 = rectOf(await rankOf(b));
  await _drag(
    tester,
    handleOf(await rankOf(a)),
    Offset(b2.center.dx, b2.bottom - b2.height * 0.08),
    during: () async {
      expect(_marker, findsOneWidget, reason: 'no marker over the bottom edge');
    },
  );
  await _until(tester, () async {
    final pa = await pane(a);
    final pb = await pane(b);
    return pa.left == pb.left && pa.top > pb.top;
  }, 'A to be stacked under B');
  _trace('p3: dropped on the bottom edge: ${await _panes()}');

  // The middle swaps.
  await tester.pump(const Duration(seconds: 1));
  final b3 = rectOf(await rankOf(b));
  await _drag(tester, handleOf(await rankOf(a)), b3.center);
  await _until(
    tester,
    () async => (await pane(a)).top < (await pane(b)).top,
    'A and B to swap',
  );
  _trace('p3: dropped on the middle: ${await _panes()}');
}

/// 4. The keys.
Future<void> _p4(WidgetTester tester) async {
  await _shell(tester);
  // Negative first: one pane, the program hears the keys.
  _run(_focused(), 'cat -v');
  await tester.pump(const Duration(milliseconds: 600));
  await _key('ctrl+shift+Left');
  // Ctrl+Shift+W is not sent to the program any more (#391): with one pane it
  // closes the tab, which the close chain's own phases check.
  await _key('Return');
  await tester.pump(const Duration(seconds: 1));
  expect(await _panes(), hasLength(1));
  expect(
    await _sessionAlive(),
    isTrue,
    reason: 'Ctrl+Shift+Left closed the only pane',
  );
  expect(_tabCloses, findsOneWidget);
  _trace(
    'p4: with one pane nothing moved: ${_text(_focused()).where((l) => l.contains('^')).toList()}',
  );
  await _key('ctrl+c');
  await tester.pump(const Duration(milliseconds: 500));

  // Positive: two panes; the focused pane (the new one) moves left.
  await _splitVertically(tester);
  var panes = await _panes();
  final active = panes.firstWhere((p) => p.active).id;
  expect(panes.last.id, active, reason: 'the new pane is not the right one');
  await _key('ctrl+shift+Left');
  await _until(
    tester,
    () async => (await _panes()).first.id == active,
    'the pane to move left',
  );
  _trace('p4: Ctrl+Shift+Left moved the focused pane left: ${await _panes()}');
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(seconds: 1));
  await _key('ctrl+shift+w');
  await _until(
    tester,
    () async => (await _panes()).length == 1,
    'Ctrl+Shift+W to close the pane',
  );
  expect(await _sessionAlive(), isTrue);
  expect(_tabCloses, findsOneWidget);
  _trace('p4: Ctrl+Shift+W closed the focused pane: ${await _panes()}');
}

/// 5. A group of two plain shells.
Future<void> _p5(WidgetTester tester) async {
  await _shell(tester, tmux: false);
  expect(_handleKey, findsNothing);
  await _paneMenu(tester, _focused());
  // A shell with no tmux has no tmux to split: since #476 its menu offers a
  // new session beside it, which makes the same group of two shells.
  await _click(tester, await _menuItem(tester, 'Open a new session beside'));
  await _until(
    tester,
    () => _terminals().length == 2 && _handleKey.evaluate().length == 2,
    'a group of two shells, each pane with a handle',
  );
  await tester.pump(const Duration(seconds: 2));
  // #451: a group is one chip with one × for the whole split, which this finder counts once.
  expect(_tabCloses, findsOneWidget);
  _trace('p5: two tabs shown as a group of two panes');

  // Negative: the first pane cannot move left.
  var order = _terminalsInOrder(tester);
  await _paneMenu(tester, order.first);
  await _menuItem(tester, 'Move pane left');
  expect(
    _colorOf(tester, 'Move pane left'),
    isNot(_colorOf(tester, 'Paste')),
    reason: 'Move pane left is live on the first pane',
  );
  expect(
    _colorOf(tester, 'Move pane right'),
    _colorOf(tester, 'Paste'),
    reason: 'Move pane right is greyed on the first pane',
  );
  _trace('p5: the first pane\'s Move pane left is greyed');

  // Positive: Move pane right swaps the two.
  final firstBefore = order.first.terminal;
  await _click(tester, await _menuItem(tester, 'Move pane right'));
  await _until(
    tester,
    () => _terminalsInOrder(tester).first.terminal != firstBefore,
    'the first pane to move right',
  );
  _trace('p5: Move pane right reordered the group');
  await tester.pump(const Duration(seconds: 1));

  // Move pane down stacks them.
  order = _terminalsInOrder(tester);
  await _paneMenu(tester, order.first);
  await _click(tester, await _menuItem(tester, 'Move pane down'));
  await _until(tester, () {
    final r = [for (final t in _terminals()) tester.getRect(find.byWidget(t))];
    return r.length == 2 &&
        (r[0].left - r[1].left).abs() < 2 &&
        (r[0].top - r[1].top).abs() > 20;
  }, 'the group to stack');
  _trace('p5: Move pane down stacked the group');
  await tester.pump(const Duration(seconds: 1));

  // × on one pane closes that tab, and the group goes.
  await _click(tester, _centers(tester, _closeKey).last);
  await _until(tester, () => _tabCloses.evaluate().length == 1, 'one tab left');
  await _until(
    tester,
    () => _closeKey.evaluate().isEmpty && _handleKey.evaluate().isEmpty,
    'the group to go',
  );
  expect(_terminals(), hasLength(1));
  _trace('p5: × closed one tab and the group went');
}

/// 6. Ctrl+Shift+Right moves the pane that has the focus by a click on it,
/// the left one, to the right.
Future<void> _p6(WidgetTester tester) async {
  await _shell(tester);
  await _splitVertically(tester);
  final left = (await _panes()).first.id;
  // The focus on the left pane by a real click on its terminal.
  await _click(
    tester,
    tester.getCenter(find.byWidget(_terminalsInOrder(tester).first)),
  );
  await _until(
    tester,
    () async => (await _panes()).firstWhere((p) => p.active).id == left,
    'the left pane to take the focus',
  );
  await _key('ctrl+shift+Right');
  await _until(
    tester,
    () async => (await _panes()).last.id == left,
    'the left pane to move right',
  );
  _trace(
    'p6: Ctrl+Shift+Right moved the focused left pane right: ${await _panes()}',
  );
}

/// 7. The two keys one after the other: a pane moved left by Ctrl+Shift+Left
/// goes back right with Ctrl+Shift+Right.
Future<void> _p7(WidgetTester tester) async {
  await _shell(tester);
  await _splitVertically(tester);
  final active = (await _panes()).firstWhere((p) => p.active).id;
  await _key('ctrl+shift+Left');
  await _until(
    tester,
    () async => (await _panes()).first.id == active,
    'the pane to move left',
  );
  await tester.pump(const Duration(seconds: 2));
  var presses = 0;
  while ((await _panes()).last.id != active && presses < 3) {
    presses++;
    await _key('ctrl+shift+Right');
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump();
      if ((await _panes()).last.id == active) break;
    }
  }
  _trace('p7: Ctrl+Shift+Right took $presses press(es): ${await _panes()}');
  expect(
    (await _panes()).last.id,
    active,
    reason: 'the pane did not move back right in $presses presses',
  );
  expect(presses, 1);
}

/// m1 (macOS). With one pane in a tab that runs a shell, ⌘⇧← moves nothing;
/// ⌘⇧W closes the smallest thing the user is in (#391), the tab, with no
/// question while Ask before closing is off, and the window stays.
Future<void> _m1(WidgetTester tester) async {
  await _shell(tester);
  // Negative: one pane, the move chord does nothing.
  await _key('cmd+shift+left');
  await tester.pump(const Duration(seconds: 2));
  expect(
    await _panes(),
    hasLength(1),
    reason: 'the move chord changed a lone pane',
  );
  expect(await _sessionAlive(), isTrue);
  expect(_tabCloses, findsOneWidget);
  expect((await macWindows()), hasLength(1));
  _trace('m1: with one pane ⌘⇧← moved nothing');

  // Positive: ⌘⇧W closes the tab, not the window.
  await _key('cmd+shift+w');
  await _until(
    tester,
    () async => _tabCloses.evaluate().isEmpty,
    '⌘⇧W to close the tab of a lone pane',
  );
  await tester.pump(const Duration(seconds: 2));
  expect(
    (await macWindows()),
    hasLength(1),
    reason: '⌘⇧W closed the window with a tab to close',
  );
  _trace('m1: ⌘⇧W closed the lone pane\'s tab and kept the window');
}

/// m2 (macOS). With two panes ⌘⇧← moves the focused pane left and ⌘⇧W
/// closes it.
Future<void> _m2(WidgetTester tester) async {
  await _shell(tester);
  await _splitVertically(tester);
  final active = (await _panes()).firstWhere((p) => p.active).id;
  await _key('cmd+shift+left');
  await _until(
    tester,
    () async => (await _panes()).first.id == active,
    'the focused pane to move left with ⌘⇧←',
  );
  _trace('m2: ⌘⇧← moved the focused pane left: ${await _panes()}');
  await tester.pump(const Duration(seconds: 1));
  await _key('cmd+shift+w');
  await _until(
    tester,
    () async => (await _panes()).length == 1,
    '⌘⇧W to close the pane',
  );
  expect(await _sessionAlive(), isTrue);
  expect(_tabCloses, findsOneWidget);
  _trace('m2: ⌘⇧W closed the focused pane: ${await _panes()}');
}

// ---- #393: Resume session… on the Local shell's row.

Future<List<String>> _sessionNames() async {
  final listed = await Process.run('tmux', [
    'list-sessions',
    '-F',
    '#{session_name}',
  ]);
  if (listed.exitCode != 0) return [];
  return [
    for (final line in '${listed.stdout}'.trim().split('\n'))
      if (line.isNotEmpty) line,
  ];
}

Future<int> _clientsOn(String session) async {
  final listed = await Process.run('tmux', [
    'list-clients',
    '-t',
    session,
    '-F',
    'x',
  ]);
  if (listed.exitCode != 0) return 0;
  return '${listed.stdout}'
      .trim()
      .split('\n')
      .where((l) => l.isNotEmpty)
      .length;
}

/// A session of the user's own, on the machine's default tmux server, with a
/// marker on its screen.
Future<void> _makeMine() async {
  final made = await Process.run('tmux', [
    'new-session',
    '-d',
    '-s',
    'mine',
    '-x',
    '100',
    '-y',
    '30',
    'sh -c "echo MINE-READY; exec sh"',
  ]);
  expect(made.exitCode, 0, reason: 'tmux new-session: ${made.stderr}');
}

bool _anyTerminalSays(String text) =>
    _terminals().any((t) => _text(t).any((l) => l.contains(text)));

/// A right-click on the Local shell row, and its Resume session… item.
Future<void> _resume(WidgetTester tester) async {
  await _click(tester, tester.getCenter(_homeCard('Local shell')), button: 3);
  await _click(tester, await _menuItem(tester, 'Resume session…'));
}

/// Resume's list, one pick: the row for [name] clicked once the sheet lists it.
Future<void> _pickMine(WidgetTester tester) async {
  final row = find.textContaining('mine');
  await _until(
    tester,
    () =>
        _label('Resume a tmux session').evaluate().isNotEmpty &&
        row.evaluate().isNotEmpty,
    'the sheet to list the tmux sessions, mine among them',
    timeout: const Duration(seconds: 30),
  );
  await tester.pump(const Duration(milliseconds: 600));
  _trace('the sheet lists: ${await _sessionNames()}');
  await _click(tester, tester.getCenter(row.first));
}

/// h1. With tmux on for the Local shell: Resume lists the user's session, a
/// pick joins it, and no session of the app's is made.
Future<void> _h1(WidgetTester tester) async {
  await _launch(tester);
  await localTmux.choose(on: true);
  await _makeMine();
  await _resume(tester);
  await _pickMine(tester);
  await _until(
    tester,
    () => _anyTerminalSays('MINE-READY'),
    'the tab to show the session mine',
    timeout: const Duration(seconds: 30),
  );
  await _until(
    tester,
    () async => await _clientsOn('mine') >= 1,
    'a client attached to mine',
  );
  expect(await _sessionNames(), ['mine'], reason: 'a session was made');
  expect(_tabCloses, findsOneWidget);
  _trace(
    'h1: Resume joined mine (${await _clientsOn('mine')} client), made none',
  );
}

/// h2. No session at all: Resume says so and makes nothing; New session then
/// makes one.
Future<void> _h2(WidgetTester tester) async {
  await _launch(tester);
  await localTmux.choose(on: true);
  expect(await _sessionNames(), isEmpty);
  await _resume(tester);
  final none = find.textContaining('No tmux sessions are running');
  await _until(
    tester,
    () => none.evaluate().isNotEmpty,
    'the sheet to say no tmux session runs',
    timeout: const Duration(seconds: 30),
  );
  await tester.pump(const Duration(seconds: 2));
  expect(_button('New session'), findsOneWidget);
  expect(await _sessionNames(), isEmpty, reason: 'Resume made a session');
  expect(_tabCloses, findsNothing, reason: 'a tab opened by itself');
  _trace('h2: no sessions said, New session offered, nothing made');
  await _click(tester, tester.getCenter(_button('New session')));
  await _until(
    tester,
    () async => (await _sessionNames()).any((n) => n.startsWith('sshbox-')),
    'New session to make an sshbox- session',
    timeout: const Duration(seconds: 30),
  );
  _trace('h2: New session made ${await _sessionNames()}');
}

/// h3. With tmux off for the Local shell, Resume is still offered and joins
/// mine; the shell's own setting is untouched, so a tap on the row after it is
/// a plain shell.
Future<void> _h3(WidgetTester tester) async {
  await _launch(tester);
  await localTmux.choose(on: false);
  await _makeMine();
  await _resume(tester);
  await _pickMine(tester);
  await _until(
    tester,
    () => _anyTerminalSays('MINE-READY'),
    'the tab to show the session mine with tmux off',
    timeout: const Duration(seconds: 30),
  );
  await _until(
    tester,
    () async => await _clientsOn('mine') >= 1,
    'a client attached to mine',
  );
  _trace('h3: Resume joined mine with tmux off');
  // Home, and the row tapped: a new tab that is a plain shell.
  await _click(tester, tester.getCenter(find.bySemanticsLabel('Home').first));
  await _until(
    tester,
    () => _homeCard('Local shell').evaluate().isNotEmpty,
    'Home',
  );
  await _click(tester, tester.getCenter(_homeCard('Local shell')));
  await _until(
    tester,
    () => _tabCloses.evaluate().length == 2,
    'a second tab, a plain shell',
    timeout: const Duration(seconds: 30),
  );
  await tester.pump(const Duration(seconds: 3));
  expect(await _sessionNames(), [
    'mine',
  ], reason: 'the plain tab made a session');
  _trace('h3: the row after Resume is a plain shell, no sshbox- session');
}

/// h4, the first half of a restart: Resume on a Local shell with tmux off, and
/// the app ended with the tab open. h5 is the app started again.
Future<void> _h4(WidgetTester tester) async {
  await _launch(tester);
  await localTmux.choose(on: false);
  await _makeMine();
  await _resume(tester);
  await _pickMine(tester);
  await _until(
    tester,
    () => _anyTerminalSays('MINE-READY'),
    'the tab to show the session mine',
    timeout: const Duration(seconds: 30),
  );
  await tester.pump(const Duration(seconds: 2));
  _trace('h4: resumed mine with tmux off, ending the app with the tab open');
}

/// h5. The app started again on h4's data and tmux server: the tab comes back
/// attached to mine, and no session of the app's is made.
Future<void> _h5(WidgetTester tester) async {
  expect(await _sessionNames(), ['mine'], reason: 'h4 left no session mine');
  await app.main();
  await _until(
    tester,
    () => find.byTooltip('Settings').evaluate().isNotEmpty,
    'Home',
  );
  await _until(
    tester,
    () => _tabCloses.evaluate().length == 1,
    'the restored tab',
  );
  // The tab is shown when its chip is clicked, as a restored one is connected
  // when first shown: the strip's own "Local shell", above the row's.
  if (!_anyTerminalSays('MINE-READY')) {
    final chips = find.text('Local shell').evaluate().toList()
      ..sort(
        (a, b) => tester
            .getCenter(find.byWidget(a.widget))
            .dy
            .compareTo(tester.getCenter(find.byWidget(b.widget)).dy),
      );
    await _click(tester, tester.getCenter(find.byWidget(chips.first.widget)));
  }
  await _until(
    tester,
    () => _anyTerminalSays('MINE-READY'),
    'the restored tab to show the session mine',
    timeout: const Duration(seconds: 40),
  );
  await _until(
    tester,
    () async => await _clientsOn('mine') >= 1,
    'a client attached to mine again',
  );
  await tester.pump(const Duration(seconds: 2));
  expect(await _sessionNames(), ['mine'], reason: 'the restart made a session');
  _trace('h5: the restored tab is attached to mine, no sshbox- session');
}

// ---- #391: the close chord and the pane focused before.

Future<void> _focusPaneAt(WidgetTester tester, int index) async {
  final view = _terminalsInOrder(tester)[index];
  await _click(tester, tester.getCenter(find.byWidget(view)));
  await tester.pump(const Duration(milliseconds: 600));
}

Future<String> _activePane() async =>
    (await _panes()).firstWhere((p) => p.active).id;

/// c1. Three panes, focused 1, 3, 2 (the first, the third, the second):
/// Ctrl+Shift+W closes the second and the third, the one focused before it,
/// is the one in front, the tab staying. And a × on a pane that is not
/// focused closes that pane and leaves the focus where it was.
Future<void> _c1(WidgetTester tester) async {
  await _shell(tester);
  await _splitVertically(tester);
  await _splitVertically(tester, panes: 3);
  final ids = [for (final p in await _panes()) p.id];
  await _focusPaneAt(tester, 0);
  await _focusPaneAt(tester, 2);
  await _focusPaneAt(tester, 1);
  expect(await _activePane(), ids[1], reason: 'pane 2 is not the active one');
  _trace('c1: three panes $ids, focused 1, 3, 2');

  await _key('ctrl+shift+w');
  await _until(
    tester,
    () async => (await _panes()).length == 2,
    'the chord to close the focused pane',
  );
  final left = [for (final p in await _panes()) p.id];
  expect(left, [ids[0], ids[2]], reason: 'the chord closed another pane');
  expect(
    await _activePane(),
    ids[2],
    reason: 'the pane focused before did not take the focus',
  );
  expect(_tabCloses, findsOneWidget, reason: 'the chord closed the tab');
  expect(await _sessionAlive(), isTrue);
  // The app's own focus is on that pane too, not only tmux's.
  expect(
    _terminalsInOrder(tester).indexOf(_focused()),
    1,
    reason: 'the pane focused before does not hold the app focus',
  );
  _trace('c1: the chord closed pane 2, pane 3 has the focus, the tab stays');

  // Negative: a × on a pane that is not focused.
  await _splitVertically(tester, panes: 3);
  final three = [for (final p in await _panes()) p.id];
  await _focusPaneAt(tester, 0);
  final focused = await _activePane();
  expect(focused, three[0]);
  await _click(tester, _centers(tester, _closeKey)[2]);
  await _until(
    tester,
    () async => (await _panes()).length == 2,
    'the × to close the unfocused pane',
  );
  expect(
    await _activePane(),
    focused,
    reason: 'closing an unfocused pane moved the focus',
  );
  expect(_tabCloses, findsOneWidget);
  _trace('c1: a × on an unfocused pane left the focus where it was');
}
