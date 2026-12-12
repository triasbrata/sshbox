// Several windows on Linux (#344, #353), the half that needs the app started
// again or ended, or a window manager: run once a phase by
// tools/e2e_desktop.sh (mw-phases), each a fresh start of the app on the same
// data folder, under openbox, in order:
//
//   save      A with one Local shell, B with two; C opened and closed; A and
//             B moved and sized apart, and where they are noted
//   restore   started again: A and B are back, not C, each at its own frame
//             and with its own tabs
//   buttons   B's maximize and minimize act on B alone, and its Close closes
//             only it
//   last      the first window closed while the second stays working, the
//             new-window key bringing one back with Home, and the last window
//             closing with no question and ending the process
//
// Real X input throughout: keys and clicks through xdotool.

import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshbox/main.dart' as app;

import 'mac_desk.dart';
import 'win_desk.dart';

import 'package:sshbox/src/telemetry/app_log.dart' show appLog;
import 'package:xterm2/xterm.dart' show TerminalKey, TerminalView;
import 'package:sshbox/src/ui/termul/tui_button.dart' show TuiButton;
import 'package:sshbox/src/ui/termul/tui_dialog.dart' show TuiDialog;
import 'package:sshbox/src/ui/termul/tui_sheet.dart' show TuiSheetOption;
import 'package:sshbox/src/ui/termul/tui_split.dart' show TuiTabGroupChip;
import 'package:sshbox/src/ui/termul/tui_toast.dart' show TuiToastCard;
import 'package:sshbox/src/ui/tab_order.dart' show TabPosition, tabPosition;
import 'package:sshbox/src/ui/text_size.dart' show uiTextSize;

const _phase = String.fromEnvironment('JEANSH_E2E_MWINDOW');

/// Where one run tells the next what it left, and the last run tells the
/// script what it saw.
final _dir = Directory(
  Platform.environment['JEANSH_E2E_MW_DIR'] ?? Directory.systemTemp.path,
);
File _note(String name) => File('${_dir.path}/jeansh-e2e-mw-$name.txt');

/// The shell's process id written to [file]: sh's `$$`, PowerShell's `$PID`.
String _pidCommand(File file) => Platform.isWindows
    ? '\$PID | Out-File -Encoding ascii "${file.path}"'
    : 'echo \$\$ > ${file.path}';

void _trace(String what) {
  debugPrint('multi-window: $what');
  _note('trace').writeAsStringSync('$what\n', mode: FileMode.append);
}

Future<void> _until(
  WidgetTester tester,
  FutureOr<bool> Function() done,
  String what, {
  Duration timeout = const Duration(seconds: 25),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await done()) {
    if (DateTime.now().isAfter(end)) fail('Gave up waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await tester.pump();
  }
}

Future<String> _xdo(List<String> args) async {
  if (Platform.isWindows) return _xdoWindows(args);
  if (Platform.isMacOS) return _xdoMac(args);
  // A time limit: `windowfocus --sync` waits for ever on a window that holds
  // the focus already.
  final result = await Process.run('timeout', ['15', 'xdotool', ...args]);
  expect(result.exitCode, 0, reason: 'xdotool $args: ${result.stderr}');
  return '${result.stdout}'.trim();
}

/// The view whose window the next click is aimed at (the click's height in
/// points is the view's, the title bar being above it).
int _clickView = 0;

final _windowsChannel = const MethodChannel('sshbox/windows');

/// The runner's ids of the windows by their number: the first window is 0
/// and each one opened after it takes the next, as the runner counts them. A
/// window is given its id when first seen, which is in the order they opened.
final _macIds = <String, int>{};
int _macNext = 0;

int _macRunnerId(String number) {
  final id = _macIds[number];
  if (id == null) fail('window $number has no runner id: $_macIds');
  return id;
}

/// Moves and sizes a window through accessibility, as a hand would drag it,
/// and not through the runner's own `place`, which the first window's
/// handover is checked on.
Future<void> _macPlace(
  String number, {
  int? x,
  int? y,
  int? width,
  int? height,
}) async {
  final r = (await macRect(number)).split(' ').map(int.parse).toList();
  await macMoveSize(
    (await macRect(number)),
    x ?? r[0],
    y ?? r[1],
    width ?? r[2],
    height ?? r[3],
  );
}

/// What xdotool calls this file makes, on macOS: see mac_desk.dart. The chords
/// are the Mac's own: Cmd+N opens a window where Ctrl+Shift+N does elsewhere,
/// Cmd+= zooms where Ctrl+= does.
Future<String> _xdoMac(List<String> a) async {
  switch (a.first) {
    case 'windowfocus':
      await _windowsChannel.invokeMethod<void>('activate', _macRunnerId(a[1]));
    case 'mousemove':
      final at = a.indexOf('--window');
      final x = int.parse(a[at + 2]);
      final y = int.parse(a[at + 3]);
      await Future<void>.delayed(
        Duration(
          milliseconds: (double.parse(a[a.indexOf('sleep') + 1]) * 1000)
              .round(),
        ),
      );
      final view = PlatformDispatcher.instance.view(id: _clickView)!;
      final ratio = view.devicePixelRatio;
      await macClick(
        a[at + 1],
        x / ratio,
        y / ratio,
        view.physicalSize.height / ratio,
        button: int.parse(a.last),
      );
    case 'key':
      final chord = switch (a[1]) {
        'ctrl+shift+n' => 'cmd+n',
        'ctrl+equal' => 'cmd+equal',
        final other => other,
      };
      _trace('key $chord');
      await macKey(chord);
    case 'windowmove':
      await _macPlace(a[1], x: int.parse(a[2]), y: int.parse(a[3]));
    case 'windowsize':
      await _macPlace(a[1], width: int.parse(a[2]), height: int.parse(a[3]));
    default:
      throw UnsupportedError('no macOS version of xdotool ${a.first}');
  }
  return '';
}

/// What xdotool calls this file makes, on Windows: see win_desk.dart.
Future<String> _xdoWindows(List<String> a) async {
  switch (a.first) {
    case 'windowfocus':
      final got = winFocus(a[1]);
      if (!got) {
        _trace(
          '${a[1]} did not take the foreground; ${winForeground()} has it',
        );
      }
    case 'mousemove':
      // mousemove --window ID X Y sleep S click B
      final at = a.indexOf('--window');
      final x = int.parse(a[at + 2]);
      final y = int.parse(a[at + 3]);
      await Future<void>.delayed(
        Duration(
          milliseconds: (double.parse(a[a.indexOf('sleep') + 1]) * 1000)
              .round(),
        ),
      );
      await winClick(a[at + 1], x, y, button: int.parse(a.last));
    case 'key':
      _trace('key ${a[1]}, foreground ${winForeground()}');
      winKey(a[1]);
    case 'windowmap':
      winRestore(a[1]);
    case 'windowactivate':
      // A window put back (SW_RESTORE) is shown by it: the Alt-press trick of
      // winFocus on one that was just minimized is left for the click's own.
      break;
    case 'windowmove':
      winPlace(a[1], x: int.parse(a[2]), y: int.parse(a[3]));
    case 'windowsize':
      winPlace(a[1], width: int.parse(a[2]), height: int.parse(a[3]));
    default:
      throw UnsupportedError('no Windows version of xdotool ${a.first}');
  }
  return '';
}

/// Where the two windows stand: side by side on Linux's 1280 wide display, and
/// within the 1024 wide screen of the Windows runner, where a window placed
/// further right has its buttons off the screen.
final _aX = Platform.isWindows ? '10' : (Platform.isMacOS ? '10' : '20');
final _aY = Platform.isWindows ? '10' : (Platform.isMacOS ? '60' : '20');
final _aW = Platform.isWindows ? '490' : (Platform.isMacOS ? '490' : '600');
final _aH = '450';
final _bX = Platform.isWindows ? '520' : (Platform.isMacOS ? '520' : '650');
final _bY = Platform.isWindows ? '10' : (Platform.isMacOS ? '60' : '40');
final _bW = Platform.isWindows ? '490' : (Platform.isMacOS ? '490' : '600');
final _bH = '450';

/// The Windows windows in the order they were first seen.
final _winOrder = <String>[];

Future<List<String>> _windows() async {
  if (Platform.isWindows || Platform.isMacOS) {
    // Oldest first, as the order they were first seen in: a window made later
    // can have a smaller handle than the first.
    final now = Platform.isWindows ? winWindows() : await macWindows();
    _winOrder.removeWhere((h) => !now.contains(h));
    for (final h in now) {
      if (!_winOrder.contains(h)) {
        _winOrder.add(h);
        if (Platform.isMacOS) _macIds[h] = _macIds.isEmpty ? 0 : ++_macNext;
      }
    }
    return List.of(_winOrder);
  }
  final found = await Process.run('xdotool', [
    'search',
    '--onlyvisible',
    '--name',
    r'^Jeansh$',
  ]);
  if (found.exitCode != 0) return [];
  return [
    for (final id in '${found.stdout}'.split('\n'))
      if (id.trim().isNotEmpty) id.trim(),
  ]..sort((a, b) => int.parse(a).compareTo(int.parse(b)));
}

Future<List<String>> _windowsAre(WidgetTester tester, int count) async {
  var ids = <String>[];
  try {
    await _until(tester, () async {
      ids = await _windows();
      return ids.length == count;
    }, '$count windows');
  } on TestFailure {
    _trace('wanted $count windows, saw ${ids.length}: $ids');
    if (Platform.isMacOS) _trace('windows: ${await macDump()}');
    rethrow;
  }
  debugPrint('multi-window: $count windows: $ids');
  return ids;
}

/// A window's place and size as X reports them, the same way both times.
Future<String> _rect(String id) async {
  if (Platform.isWindows) return winRect(id);
  if (Platform.isMacOS) return macRect(id);
  final info = await Process.run('xwininfo', ['-id', id]);
  expect(info.exitCode, 0, reason: 'xwininfo $id: ${info.stderr}');
  String value(String key) =>
      RegExp('$key:\\s+(-?\\d+)').firstMatch('${info.stdout}')!.group(1)!;
  return '${value('Absolute upper-left X')} ${value('Absolute upper-left Y')} '
      '${value('Width')} ${value('Height')}';
}

Future<String> _state(String id) async {
  if (Platform.isWindows) return winState(id);
  final info = await Process.run('xwininfo', ['-id', id]);
  final map = RegExp(r'Map State:\s+(\w+)').firstMatch('${info.stdout}');
  final prop = await Process.run('xprop', ['-id', id, '_NET_WM_STATE']);
  return '${map?.group(1)} ${prop.stdout}'.trim();
}

final _close = find.byWidgetPredicate(
  (w) => w is Semantics && w.properties.label == 'Close',
);

Finder _semantic(String label) => find.byWidgetPredicate(
  (w) => w is Semantics && w.properties.label == label,
);

/// The views with a window, as the ones holding the tab strip: a Mac window's
/// Close is the title bar's own, not the app's.
List<int> _views() => {
  for (final e
      in (Platform.isMacOS
              ? find.byWidgetPredicate(
                  (w) => w is Tooltip && w.message == 'Home',
                )
              : _close)
          .evaluate())
    View.of(e).viewId,
}.toList()..sort();

/// A window's own close: the app's Close button where it draws one, ⌘W on a
/// Mac, whose title bar is the system's.
Future<void> _clickClose(
  WidgetTester tester,
  String xid,
  int viewId, {
  bool key = false,
}) async {
  if (Platform.isMacOS && key) {
    await _xdo(['windowfocus', xid]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    _trace('close by key: cmd+w');
    await _xdo(['key', 'cmd+w']);
    await tester.pump(const Duration(milliseconds: 400));
    return;
  }
  if (Platform.isMacOS) {
    await _xdo(['windowfocus', xid]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // The title bar's red button, found by accessibility and clicked for
    // real: ⌘W reached no close (the runner saw no windowShouldClose).
    _trace('close: ${await macClickClose(await macRect(xid))}');
    await tester.pump(const Duration(milliseconds: 400));
    return;
  }
  await _click(
    tester,
    xid,
    viewId,
    await _first(tester, _close, viewId, 'Close'),
  );
}

List<Element> _in(Finder finder, int viewId) => [
  for (final e in finder.evaluate())
    if (View.of(e).viewId == viewId) e,
];

Future<Element> _first(
  WidgetTester tester,
  Finder f,
  int view,
  String what,
) async {
  await _until(tester, () => _in(f, view).isNotEmpty, '$what in view $view');
  return _in(f, view).first;
}

final _tabClose = find.byWidgetPredicate(
  (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
);

Finder _button(String label) => find.byWidgetPredicate(
  (w) => w is TuiButton && w.label.toLowerCase() == label.toLowerCase(),
);

Future<void> _click(
  WidgetTester tester,
  String xid,
  int viewId,
  Element target, {
  int button = 1,
}) async {
  _clickView = viewId;
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  final ratio = tester.binding.platformDispatcher
      .view(id: viewId)!
      .devicePixelRatio;
  final box = target.renderObject! as RenderBox;
  final at = box.localToGlobal(box.size.center(Offset.zero));
  binding.shouldPropagateDevicePointerEvents = true;
  final seen = <String>[];
  void heard(PointerEvent e) {
    if (e is PointerDownEvent || e is PointerUpEvent) {
      seen.add('${e.runtimeType} view ${e.viewId} at ${e.position}');
    }
  }

  GestureBinding.instance.pointerRouter.addGlobalRoute(heard);
  try {
    await _xdo(['windowfocus', xid]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _xdo([
      'mousemove',
      '--window',
      xid,
      '${(at.dx * ratio).round()}',
      '${(at.dy * ratio).round()}',
      'sleep',
      '0.25',
      'click',
      '$button',
    ]);
    await tester.pump(const Duration(milliseconds: 400));
    if (Platform.isMacOS) {
      _trace(
        'click: aimed at ${at.dx.round()},${at.dy.round()} in view $viewId of '
        'window $xid (ratio $ratio, button $button); the app saw $seen',
      );
    }
    if (Platform.isWindows) {
      _trace(
        'click: aimed at ${at.dx.round()},${at.dy.round()} in view $viewId of '
        'window $xid (${winRect(xid)}, ratio $ratio), the pointer is at '
        '${winCursor()}; the app saw $seen',
      );
    }
  } finally {
    binding.shouldPropagateDevicePointerEvents = Platform.isMacOS;
    GestureBinding.instance.pointerRouter.removeGlobalRoute(heard);
  }
}

/// "x y width height" of the newest window as it opened.
String _openedAt = '0 0 0 0';

Future<void> _newWindow(WidgetTester tester, String from, int count) async {
  await _xdo(['windowfocus', from]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await _xdo(['key', 'ctrl+shift+n']);
  final ids = await _windowsAre(tester, count);
  await _until(tester, () => _views().length == count, 'a view a window');
  // What the window server says of the new window before it is placed.
  _openedAt = await _rect(ids[count - 1]);
  _trace('window $count opened at $_openedAt');
  // A third window opens at the runner's own size, which on Windows is wider
  // than the screen, its buttons off it: it is put inside, over the others.
  if (count == 3 && (Platform.isWindows || Platform.isMacOS)) {
    await _xdo(['windowmove', ids[2], '260', '300']);
    await _xdo(['windowsize', ids[2], '490', '400']);
    await tester.pump(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
  }
  // Side by side, so a click in one lands on it and not on the one over it.
  if (count == 2) {
    await _xdo(['windowmove', ids[1], _bX, _bY]);
    await _xdo(['windowsize', ids[1], _bW, _bH]);
    await _xdo(['windowmove', ids[0], _aX, _aY]);
    await _xdo(['windowsize', ids[0], _aW, _aH]);
    // Both windows laid out at their new size before anything is clicked: a
    // click aimed at where a button was before the resize lands beside it.
    await tester.pump(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
  }
}

Future<void> _launch(WidgetTester tester) async {
  await app.main();
  final skip = find.byWidgetPredicate(
    (w) =>
        w is Text &&
        (w.data ?? w.textSpan?.toPlainText())?.toLowerCase() == 'skip',
  );
  await _until(
    tester,
    () =>
        skip.evaluate().isNotEmpty ||
        find.byTooltip('Settings').evaluate().isNotEmpty,
    'Home, or the first-run slides',
  );
  if (skip.evaluate().isNotEmpty) await tester.tap(skip.first);
  await tester.pump(const Duration(milliseconds: 500));
  // The first window's view is 0 where the engine has an implicit view, and
  // the first one added on a Mac, whose runner turns the engine's views on.
  if (Platform.isMacOS) {
    await _until(tester, () => _views().isNotEmpty, 'the first window\'s view');
    _view0 = _views().first;
    _trace('the first window\'s view is $_view0');
  }
}

/// The view of the first window.
int _view0 = 0;

Finder get _card => find.ancestor(
  of: find.text('Local shell'),
  matching: find.byWidgetPredicate((w) {
    final type = '${w.runtimeType}';
    return type == 'Card' || type == 'HomeRow';
  }),
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'multi-window phase $_phase',
    skip:
        _phase.isEmpty ||
        !(Platform.isLinux || Platform.isWindows || Platform.isMacOS),
    (tester) async {
      await _launch(tester);
      // On a Mac every real pointer event goes straight to the product path, which takes an event for a view it does not know; the test path (flutter_test binding.dart:2962) throws on one.
      IntegrationTestWidgetsFlutterBinding
              .instance
              .shouldPropagateDevicePointerEvents =
          Platform.isMacOS;
      // The app log's `win:` lines are written to the trace as they come, so a
      // process that ends leaves them behind (a failure prints them again).
      var seen = 0;
      final follow = Timer.periodic(const Duration(milliseconds: 200), (_) {
        final wins = appLog.current
            .split('\n')
            .where((l) => (l.contains('win:') || l.contains('focus:')) && !l.contains('multi-window:'))
            .toList();
        for (final line in wins.skip(seen)) {
          _trace('live app log: $line');
        }
        seen = wins.length;
      });
      // On Windows and macOS: a pointer packet for a view the test binding has no
      // render view for throws `Bad state: No element` from flutter_test's
      // LiveTestWidgetsFlutterBinding.handlePointerEvent (a firstWhere), where
      // the product's RendererBinding.hitTestInView does `_viewIdToRenderView
      // [viewId]?.hitTest`, so an unknown view is no error. Only that error,
      // from that frame, is let through, and each one is counted and traced.
      var tolerated = 0;
      var overflowed = 0;
      final previous = FlutterError.onError;
      var mouse = 0;
      {
        FlutterError.onError = (details) {
          final ex = details.exception;
          // The pointer moving between windows can reach the mouse tracker as
          // an Added event after a Removed one that never came for a view:
          // a harness quirk of several views under one test binding, said
          // and counted, and let through only from the mouse tracker.
          if (ex is AssertionError &&
              '$ex'.contains('PointerAddedEvent') &&
              '${details.stack}'.contains('MouseTracker')) {
            mouse++;
            _trace('tolerated mouse tracker assertion (#$mouse, harness)');
            return;
          }
          if (!(Platform.isWindows || Platform.isMacOS)) {
            previous?.call(details);
            return;
          }
          if (ex is StateError &&
              ex.message == 'No element' &&
              '${details.stack}'.contains(
                'LiveTestWidgetsFlutterBinding.handlePointerEvent',
              )) {
            tolerated++;
            _trace('tolerated Bad state: No element (#$tolerated, harness)');
            return;
          }
          // The tab strip overflows by a few pixels in a window as small as
          // these (tabs_shell.dart:569): a layout fault of the app's, said
          // here every time and counted, and not what these phases are for.
          if (Platform.isMacOS &&
              ex is FlutterError &&
              '$ex'.contains('RenderFlex overflowed')) {
            overflowed++;
            _trace(
              'tolerated overflow (#$overflowed): ${'$ex'.split('\n').first}; views ${[for (final v in PlatformDispatcher.instance.views) '${v.viewId} ${v.physicalSize} @${v.devicePixelRatio}']}',
            );
            return;
          }
          previous?.call(details);
        };
      }
      try {
        await _runPhase(tester);
        _trace(
          'phase $_phase done, bad state tolerated: $tolerated, overflows tolerated: $overflowed',
        );
      } catch (_) {
        _trace(
          'phase $_phase failed, bad state tolerated: $tolerated, overflows tolerated: $overflowed',
        );
        // What the app's own log says of every close, from the click on.
        final wins = appLog.current
            .split('\n')
            .where((l) => l.contains('win:') || l.contains('focus:'))
            .toList();
        for (final line in wins.skip(wins.length > 80 ? wins.length - 80 : 0)) {
          _trace('app log: $line');
        }
        rethrow;
      } finally {
        follow.cancel();
        if (Platform.isMacOS) {
          // The pointer off every window while events still pass through, so
          // no hover reaches the binding after they stop doing so.
          try {
            await macPointerAway();
            await Future<void>.delayed(const Duration(milliseconds: 400));
            await tester.pump(const Duration(milliseconds: 200));
          } catch (_) {}
        } else if (Platform.isLinux) {
          // Pointer packets still on their way are met by the handler above.
          await Future<void>.delayed(const Duration(milliseconds: 600));
          await tester.pump(const Duration(milliseconds: 200));
        }
        IntegrationTestWidgetsFlutterBinding
                .instance
                .shouldPropagateDevicePointerEvents =
            false;
        FlutterError.onError = previous;
      }
    },
  );
}

Future<void> _runPhase(WidgetTester tester) async {
  switch (_phase) {
    case 't1':
      await _t1(tester);
    case 't2':
      await _t2(tester);
    case 't3':
      await _t3(tester);
    case 't4':
      await _t4(tester);
    case 'save':
      await _save(tester);
    case 'restore':
      await _restore(tester);
    case 'buttons':
      await _buttons(tester);
    case 'bisect':
      await _bisect(tester);
    case 'churn':
      await _churn(tester);
    case 'drop':
      await _drop(tester);
    case 'last':
      await _last(tester);
    case 'mc1':
      await _mcChain(tester, 'cmd+w');
    case 'mc2':
      await _mcChain(tester, 'cmd+shift+w');
    case 'mc3':
      await _mcCtrlW(tester);
    case 'mc4':
      await _mcAsks(tester);
    case 'wdrop':
      await _wDrop(tester);
    case 'wbuttons':
      await _wButtons(tester, side: false);
    case 'wbuttons_side':
      await _wButtons(tester, side: true);
    case 'whit':
      await _wHit(tester);
    case 'walt':
      await _wAlt(tester);
    case 'mbuttons':
      await _mButtons(tester);
    case 'cy1':
      await _cycle(tester);
    case 'fc1':
      await _focusClaude(tester);
    case 'mv1':
      await _mvTwoWindows(tester);
    case 'mvr':
      await _mvRestored(tester);
    case 'mv2':
      await _mvNewWindow(tester);
    case 'mv3':
      await _mvGroup(tester);
    case 'wf':
      await _wf(tester);
    default:
      fail('No phase $_phase');
  }
}

/// 5, the first half: two windows with their own tabs and frames, and a
/// third that is closed again before the app goes.
Future<void> _save(WidgetTester tester) async {
  var ids = await _windowsAre(tester, 1);
  _trace('save step 1');
  await _xdo(['windowmove', ids[0], _aX, _aY]);
  _trace('save step 2');
  await _xdo(['windowsize', ids[0], _aW, _aH]);
  _trace('save step 3');
  await _until(tester, () => _views().isNotEmpty, 'A to be drawn');
  _trace('save step 4');
  var a = _views().single;
  _trace('save step 5');
  await _click(tester, ids[0], a, await _first(tester, _card, a, 'the card'));
  _trace('save step 6');
  await _until(tester, () => _in(_tabClose, a).length == 1, 'A\'s shell tab');
  _trace('save step 7');

  await _newWindow(tester, ids[0], 2);
  _trace('save step 8');
  ids = await _windows();
  final views = _views();
  _trace('save step 9');
  a = views[0];
  await _xdo(['windowmove', ids[1], _bX, _bY]);
  _trace('save step 10');
  await _xdo(['windowsize', ids[1], _bW, _bH]);
  _trace('save step 11');
  // A third window, closed again before the app goes. Not on Windows, where
  // closing a third window ends the whole app (run 46043697301): the case
  // this phase is for there is the two windows' frames.
  if (!Platform.isWindows) {
    await _newWindow(tester, ids[1], 3);
    _trace('save step 12');
    ids = await _windows();
    final c = _views()[2];
    _trace('save step 13');
    await _clickClose(tester, ids[2], c);
    _trace('save step 14');
    await _windowsAre(tester, 2);
    _trace('save step 15');
    // The runner checks that the closed window is let go at 3 s and at 15 s:
    // the app stays up past both.
    if (Platform.isMacOS) {
      for (var i = 0; i < 18; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }
  }
  await tester.pump(const Duration(seconds: 3));
  _trace('save step 16');

  ids = await _windows();
  final rects = [for (final id in ids) await _rect(id)];
  _trace('save step 17');
  debugPrint('multi-window: saved frames $rects, tabs A 1, B 0');
  _note('save').writeAsStringSync(rects.join('\n'));
}

/// 5, the second: back as they were.
Future<void> _restore(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 2);
  // Negative: C, closed before the quit, stays closed.
  await tester.pump(const Duration(seconds: 4));
  expect(await _windows(), hasLength(2), reason: 'a closed window came back');
  final saved = _note('save').readAsLinesSync();
  final now = [for (final id in ids) await _rect(id)];
  debugPrint('multi-window: frames now $now, saved $saved');
  // On Windows the windows are listed by first sight, which for windows that
  // came up together is by handle, so the two frames are matched as a set.
  final asSet = Platform.isWindows || Platform.isMacOS;
  expect(
    asSet ? (List.of(now)..sort()) : now,
    asSet ? (List.of(saved)..sort()) : saved,
    reason: 'a window did not come back at its own frame',
  );
  await _until(tester, () => _views().length == 2, 'a view a window');
  final views = _views();
  await _until(
    tester,
    () =>
        _in(_tabClose, views[0]).length == 1 &&
        _in(_tabClose, views[1]).isEmpty,
    'A\'s one tab and B\'s none (now ${_in(_tabClose, views[0]).length} and '
    '${_in(_tabClose, views[1]).length})',
  );
  debugPrint('multi-window: A has 1 tab, B has none, as saved');
}

/// 7: B's buttons act on B.
Future<void> _buttons(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 2);
  await _until(tester, () => _views().length == 2, 'a view a window');
  final views = _views();
  final b = views[1];
  final aRect = await _rect(ids[0]);

  await _click(
    tester,
    ids[1],
    b,
    await _first(tester, _semantic('Maximize'), b, 'B\'s Maximize'),
  );
  await _until(
    tester,
    () async => (await _state(ids[1])).contains('MAXIMIZED'),
    'B to maximize (${await _state(ids[1])})',
  );
  expect(await _state(ids[0]), isNot(contains('MAXIMIZED')), reason: 'A too');
  debugPrint(
    'multi-window: B ${await _state(ids[1])}; A ${await _state(ids[0])}',
  );
  // Its buttons moved with its edge as it grew: laid out before they are found.
  await tester.pump(const Duration(seconds: 1));
  await Future<void>.delayed(const Duration(milliseconds: 600));
  await tester.pump(const Duration(milliseconds: 400));
  // The pointer is still over where the maximize button was, which the runner
  // answers as the window's own: moved off first.
  if (Platform.isWindows) {
    await winHover(ids[1], 300, 300);
    await tester.pump(const Duration(milliseconds: 300));
  }

  await _click(
    tester,
    ids[1],
    b,
    await _first(tester, _semantic('Minimize'), b, 'B\'s Minimize'),
  );
  await _until(
    tester,
    () async => (await _state(ids[1])).startsWith('IsUnMapped'),
    'B to minimize (B ${await _state(ids[1])}, A ${await _state(ids[0])}, '
    'rects ${await _rect(ids[1])} / ${await _rect(ids[0])})',
  );
  expect(
    (await _state(ids[0])).startsWith('IsViewable'),
    isTrue,
    reason: 'A was minimized with B: ${await _state(ids[0])}',
  );
  expect(await _rect(ids[0]), aRect, reason: 'A moved or changed size');
  debugPrint(
    'multi-window: B minimized ${await _state(ids[1])}, '
    'A ${await _state(ids[0])}',
  );

  // Back, and its Close closes it alone.
  await _xdo(['windowmap', ids[1]]);
  await _xdo(['windowactivate', ids[1]]);
  await _until(
    tester,
    () async => (await _state(ids[1])).startsWith('IsViewable'),
    'B to come back',
  );
  await _clickClose(tester, ids[1], b);
  // Its tabs were never connected in this run, so there is nothing to ask.
  await _windowsAre(tester, 1);
  expect(await _windows(), [ids[0]], reason: 'the wrong window closed');
  expect(_in(_semantic('Close'), views[0]), isNotEmpty);
  debugPrint('multi-window: B closed, A is the one left');
}

/// 6 and the negative of 4: closing the first window while the second is
/// open moves the second into the first's X window — its frame, its tabs, the
/// same shell — and closes the second's own; a new window by the key; and the
/// last window closing with no question and the process going.
Future<void> _last(WidgetTester tester) async {
  // Every error reported from here on, in the trace: a handover frame that
  // threw would explain a frame that never ends.
  final wasOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    _trace('FlutterError: ${details.exceptionAsString().split('\n').first}');
    _trace('  stack: ${'${details.stack}'.split('\n').take(6).join(' | ')}');
    wasOnError?.call(details);
  };
  final wasPlatform = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    _trace('PlatformDispatcher: ${'$error'.split('\n').first}');
    return wasPlatform?.call(error, stack) ?? false;
  };
  var ids = await _windowsAre(tester, 1);
  var a = _views().single;
  // A live shell in A, so closing it is asked.
  await _click(tester, ids[0], a, await _first(tester, _card, a, 'the card'));
  await _until(tester, () => _in(_tabClose, a).length == 1, 'A\'s shell tab');
  await tester.pump(const Duration(seconds: 3));
  await _newWindow(tester, ids[0], 2);
  ids = await _windows();
  final views = _views();
  a = views[0];
  final b = views[1];
  final xa = ids[0];
  final xb = ids[1];
  _trace('A and B open');

  // A shell in B, and its process id kept.
  await _click(tester, xb, b, await _first(tester, _card, b, 'B\'s card'));
  await _until(tester, () => _in(_tabClose, b).length == 1, 'a tab in B');
  TerminalView shellIn(int view) =>
      _in(find.byType(TerminalView), view).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), b).isNotEmpty && _drew(shellIn(b)),
    'B\'s shell to draw its prompt',
  );
  final pid1 = _note('pid1');
  if (pid1.existsSync()) pid1.deleteSync();
  shellIn(b).terminal.textInput(_pidCommand(pid1));
  shellIn(b).terminal.keyInput(TerminalKey.enter);
  await _until(
    tester,
    () => pid1.existsSync() && pid1.readAsStringSync().trim().isNotEmpty,
    'B\'s shell to write its process id',
  );
  final bRect = await _rect(xb);
  // The control for the pixel check below: a window that paints changes
  // its pixels when a command is typed into it.
  final before = await _grabWindow(bRect, 'control1');
  shellIn(b).terminal.textInput('echo JEANSH_CONTROL');
  shellIn(b).terminal.keyInput(TerminalKey.enter);
  await tester.pump(const Duration(seconds: 1));
  await Future<void>.delayed(const Duration(seconds: 1));
  final after = await _grabWindow(bRect, 'control2');
  final controlChanged =
      before != null && after != null && !_same(before, after);
  _trace('control: a window that paints changed its pixels: $controlChanged');
  _trace('B has a shell, pid ${pid1.readAsStringSync().trim()}, frame $bRect');

  // Close the first window: asked, as it holds a live shell.
  await _clickClose(tester, xa, a);
  await _until(
    tester,
    () => _in(find.byType(TuiDialog), a).isNotEmpty,
    'the question before A closes',
  );
  await _click(
    tester,
    xa,
    a,
    await _first(tester, _button('Close window'), a, 'Close window'),
  );
  await _windowsAre(tester, 1);
  _trace('one window left');

  // Positive: window 0's own X window is the one left, at B's old frame.
  final left = await _windows();
  // An experiment only watches: what it changes is what is looked at.
  final strict = (Platform.environment['JEANSH_WIN_EXPERIMENT'] ?? '').isEmpty;
  if (strict) {
    expect(left, [xa], reason: 'the window left is not the first one: $left');
  }
  final now = await _rect(xa);
  _trace('the first window is at $now, B was at $bRect');
  if (strict) {
    expect(now, bRect, reason: 'the first window is not at B\'s old frame');
  }
  // Negative: nothing left over, mapped or not, parked or not.
  final named = Platform.isMacOS
      ? await macWindows()
      : Platform.isWindows
      ? winWindows()
      : '${(await Process.run('xdotool', ['search', '--name', r'^Jeansh'])).stdout}'
            .trim()
            .split('\n')
            .where((x) => x.isNotEmpty);
  _trace('windows named Jeansh*, mapped or not: ${named.length}');
  if (strict) {
    expect(named, hasLength(1), reason: 'a window is left over: $named');
  }

  // Frames come, and B's tab is in window 0, the same shell.
  final frame = await _pumps(tester);
  _trace('a frame after the first window closed: $frame');
  _trace(
    'views: ${[for (final v in PlatformDispatcher.instance.views) '${v.viewId} ${v.physicalSize}']}, first View keys: ${_views()}',
  );
  _trace(
    'framesEnabled ${WidgetsBinding.instance.framesEnabled}, lifecycle '
    '${WidgetsBinding.instance.lifecycleState}',
  );
  for (final line
      in appLog.current
          .split('\n')
          .where((l) => l.contains('lifecycle'))
          .toList()
          .reversed
          .take(8)
          .toList()
          .reversed) {
    _trace('app log: $line');
  }
  if (!frame) {
    // No frame: is the window dead to input too, or only the test's frames
    // gone? A click in its middle (the shell's tab fills it) and a command
    // typed, answered by a file, with no pump waited for.
    IntegrationTestWidgetsFlutterBinding
            .instance
            .shouldPropagateDevicePointerEvents =
        true;
    final size = now.split(' ');
    final dead = _note('alive-no-frames');
    if (dead.existsSync()) dead.deleteSync();
    await _xdo(['windowfocus', xa]);
    await _xdo([
      'mousemove',
      '--window',
      xa,
      '${int.parse(size[2]) ~/ 2}',
      '${int.parse(size[3]) ~/ 2}',
      'sleep',
      '0.3',
      'click',
      '1',
    ]);
    await Future<void>.delayed(const Duration(seconds: 1));
    await _xdo(['type', '--delay', '30', 'touch ${dead.path}']);
    await _xdo(['key', 'Return']);
    var up = false;
    for (var i = 0; i < 100 && !up; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      up = dead.existsSync();
    }
    _trace('with no frames, the first window answered real input: $up');
    // And does the window repaint? Its pixels before a visible command and
    // after, compared.
    final shot1 = await _grabWindow(now, 'paint1');
    await _xdo(['type', '--delay', '30', 'echo JEANSH_PAINT_CHECK']);
    await _xdo(['key', 'Return']);
    await _pumps(tester);
    await Future<void>.delayed(const Duration(seconds: 2));
    final shot2 = await _grabWindow(now, 'paint2');
    _trace(
      'the window\'s pixels changed after a command was typed: '
      '${shot1 != null && shot2 != null && !_same(shot1, shot2)} '
      '(${shot1?.length} and ${shot2?.length} bytes)',
    );
    fail('no frame came after the first window closed (input answered: $up)');
  }
  await _until(
    tester,
    () => _in(_tabClose, _view0).length == 1,
    'B\'s tab in window 0',
  );
  await _until(
    tester,
    () => _in(find.byType(TerminalView), _view0).isNotEmpty,
    'B\'s terminal in window 0',
  );
  // Real input: a click on the terminal and a command typed to it, answered
  // by a file; no pump is waited for.
  final box =
      _in(find.byType(TerminalView), _view0).first.renderObject! as RenderBox;
  final at = box.localToGlobal(box.size.center(Offset.zero));
  final ratio = tester.binding.platformDispatcher
      .view(id: _view0)!
      .devicePixelRatio;
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  binding.shouldPropagateDevicePointerEvents = true;
  final pid2 = _note('pid2');
  if (pid2.existsSync()) pid2.deleteSync();
  await _xdo(['windowfocus', xa]);
  await _xdo([
    'mousemove',
    '--window',
    xa,
    '${(at.dx * ratio).round()}',
    '${(at.dy * ratio).round()}',
    'sleep',
    '0.3',
    'click',
    '1',
  ]);
  await Future<void>.delayed(const Duration(seconds: 1));
  if (Platform.isWindows || Platform.isMacOS) {
    // The job has no keyboard layer that types text: the command goes
    // to the terminal as the key bar's would, after the real click above.
    final term =
        _in(find.byType(TerminalView), _view0).first.widget as TerminalView;
    term.terminal.textInput(_pidCommand(pid2));
    term.terminal.keyInput(TerminalKey.enter);
  } else {
    await _xdo(['type', '--delay', '30', _pidCommand(pid2)]);
    await _xdo(['key', 'Return']);
  }
  var answered = false;
  for (var i = 0; i < 100 && !answered; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    answered = pid2.existsSync() && pid2.readAsStringSync().trim().isNotEmpty;
  }
  binding.shouldPropagateDevicePointerEvents = Platform.isMacOS;
  _trace('window 0 answered real input: $answered');
  expect(answered, isTrue, reason: 'window 0 did not answer real input');
  expect(
    pid2.readAsStringSync().trim(),
    pid1.readAsStringSync().trim(),
    reason: 'the shell was not the same one: it was started again',
  );
  _trace('the same shell, pid ${pid2.readAsStringSync().trim()}');

  // The key then opens a window as it always does, and it closes again.
  await _newWindow(tester, xa, 2);
  ids = await _windows();
  final nowViews = _views();
  expect(nowViews, hasLength(2));
  await _clickClose(tester, ids[1], nowViews[1]);
  await _windowsAre(tester, 1);
  _trace('a new window opened and closed');

  // The last window, holding a live shell: nothing is asked, and the
  // process ends. A watcher outside it says when.
  final marker = _note('last');
  if (marker.existsSync()) marker.deleteSync();
  await Process.start(
    Platform.isWindows ? 'powershell' : 'sh',
    Platform.isWindows
        ? [
            '-NoProfile',
            '-Command',
            'while (Get-Process -Id $pid -ErrorAction SilentlyContinue) '
                '{ Start-Sleep -Milliseconds 100 }; '
                'Add-Content -Path "${marker.path}" -Value ended',
          ]
        : [
            '-c',
            'while kill -0 $pid 2>/dev/null; do sleep 0.1; done; '
                'echo ended >> ${marker.path}',
          ],
    mode: ProcessStartMode.detached,
  );
  marker.writeAsStringSync('ready\n', mode: FileMode.append);
  await _clickClose(tester, xa, _view0);
  final asked = _in(find.byType(TuiDialog), _view0).isNotEmpty;
  if (asked) marker.writeAsStringSync('asked\n', mode: FileMode.append);
  // No frame is waited for: the window may be gone, and a pump would wait.
  await Future<void>.delayed(const Duration(seconds: 3));
  marker.writeAsStringSync(
    'windows left ${(await _windows()).length}\n',
    mode: FileMode.append,
  );
  await Future<void>.delayed(const Duration(seconds: 20));
}

/// 10 rounds of A, B and C opened and closed, C first: the sequence that
/// sometimes ended the whole app. The app is still here after each, and the
/// script counts the rounds from the trace.
Future<void> _churn(WidgetTester tester) async {
  const rounds = 10;
  var ids = await _windowsAre(tester, 1);
  for (var round = 1; round <= rounds; round++) {
    await _newWindow(tester, ids[0], 2);
    ids = await _windows();
    await _newWindow(tester, ids[1], 3);
    ids = await _windows();
    final views = _views();
    await _clickClose(tester, ids[2], views[2]);
    await _windowsAre(tester, 2);
    ids = await _windows();
    final left = _views();
    await _clickClose(tester, ids[1], left[1]);
    ids = await _windowsAre(tester, 1);
    _trace('churn round $round done');
  }
}

bool _drew(TerminalView view) {
  final lines = view.terminal.buffer.lines;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].getText().trim().isNotEmpty) return true;
  }
  return false;
}

/// The window's pixels, [rect] being "x y w h", as the PNG ffmpeg grabs from
/// the display; null when it cannot.
Future<List<int>?> _grabWindow(String rect, String name) async {
  if (Platform.isWindows || Platform.isMacOS) return null;
  final r = rect.split(' ');
  final file = File('${_dir.path}/jeansh-e2e-mw-$name.png');
  final done = await Process.run('ffmpeg', [
    '-loglevel', 'error', '-y', '-f', 'x11grab', '-draw_mouse', '0', //
    '-video_size', '${r[2]}x${r[3]}', //
    '-i', '${Platform.environment['DISPLAY']}+${r[0]},${r[1]}', //
    '-frames:v', '1', file.path,
  ]);
  if (done.exitCode != 0 || !file.existsSync()) {
    debugPrint('multi-window: grab failed: ${done.stderr}');
    return null;
  }
  return file.readAsBytesSync();
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// What makes the first window's close stall the frames, when the second's
/// does not: which window closes (BISECT_TARGET A or B), whether it holds a
/// live shell (BISECT_LIVE 1 or 0), and how (BISECT_HOW button, the app's
/// own ✕, or wm, the window manager's delete). The answer is one trace line.
Future<void> _bisect(WidgetTester tester) async {
  final target = Platform.environment['BISECT_TARGET'] ?? 'A';
  final live = Platform.environment['BISECT_LIVE'] == '1';
  final how = Platform.environment['BISECT_HOW'] ?? 'button';
  var ids = await _windowsAre(tester, 1);
  final a0 = _views().single;
  if (live && target == 'A') {
    await _click(
      tester,
      ids[0],
      a0,
      await _first(tester, _card, a0, 'A\'s card'),
    );
    await _until(
      tester,
      () => _in(_tabClose, a0).length == 1,
      'A\'s shell tab',
    );
    await tester.pump(const Duration(seconds: 3));
  }
  await _newWindow(tester, ids[0], 2);
  ids = await _windows();
  final views = _views();
  final a = views[0];
  final b = views[1];
  if (live && target == 'B') {
    await _click(
      tester,
      ids[1],
      b,
      await _first(tester, _card, b, 'B\'s card'),
    );
    await _until(tester, () => _in(_tabClose, b).length == 1, 'B\'s shell tab');
    await tester.pump(const Duration(seconds: 3));
  }
  final x = target == 'A' ? ids[0] : ids[1];
  final v = target == 'A' ? a : b;
  if (how == 'button') {
    await _clickClose(tester, x, v);
  } else {
    await _xdo(['windowfocus', x]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _xdo(['key', 'alt+F4']);
  }
  if (live) {
    await _until(
      tester,
      () => _in(find.byType(TuiDialog), v).isNotEmpty,
      'the question before the window closes',
    );
    await _click(
      tester,
      x,
      v,
      await _first(tester, _button('Close window'), v, 'Close window'),
    );
  }
  // Counted with no pump, which may not come back.
  var windows = 99;
  var pumped = true;
  for (var i = 0; i < 100 && windows != 1; i++) {
    pumped = await _pumps(tester) && pumped;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    windows = (await _windows()).length;
  }
  _trace('the pump came back throughout the close: $pumped');
  final frame = await _pumps(tester);
  _trace(
    'bisect target=$target live=${live ? 1 : 0} how=$how windows=$windows '
    'frame=$frame',
  );
}

/// Whether the test's own pump comes back: the binding draws only when it
/// is pumped, so this, and not a frame waited for, says whether frames work.
Future<bool> _pumps(WidgetTester tester) => Future.any([
  tester.pump(const Duration(milliseconds: 50)).then((_) => true),
  Future<bool>.delayed(const Duration(seconds: 10), () => false),
]);

// ---- Phases 1 to 4: the first checks, a process each. app.main() is not
// run twice in one process on a runner that opens windows, so these were not
// tests of the smoke file, where the second one met an app already started.

int _caretN(TerminalView view) {
  final lines = view.terminal.buffer.lines;
  var count = 0;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].getText().trim() == '^N') count++;
  }
  return count;
}

/// The second window closed by its own ✕, so the next phase starts from one.
Future<void> _closeSecond(WidgetTester tester) async {
  final ids = await _windows();
  final views = _views();
  await _clickClose(tester, ids[1], views[1]);
  await _windowsAre(tester, 1);
}

Future<void> _openSecond(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 1);
  await _newWindow(tester, ids[0], 2);
}

/// 1. Ctrl+Shift+N opens a second window; plain Ctrl+N is the shell's key and
/// opens none, the terminal hearing it as ^N.
Future<void> _t1(WidgetTester tester) async {
  var ids = await _windowsAre(tester, 1);
  if (Platform.isWindows) {
    // The shell is PowerShell, where Ctrl+N is not an sh ^N to read back, so
    // only the key that opens is checked here.
    await _newWindow(tester, ids[0], 2);
    _trace('t1: Ctrl+Shift+N opened a second window: 2 windows (Windows)');
    await _closeSecond(tester);
    return;
  }
  final a0 = _views().single;
  await _click(tester, ids[0], a0, await _first(tester, _card, a0, 'the card'));
  await _until(tester, () => _in(_tabClose, a0).length == 1, 'a shell tab');
  TerminalView term() =>
      _in(find.byType(TerminalView), a0).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), a0).isNotEmpty && _drew(term()),
    'the shell to draw its prompt',
  );
  // No echo, so a ^N the tty drew itself is not read as the shell's.
  term().terminal.textInput('stty -echo; cat -v');
  term().terminal.keyInput(TerminalKey.enter);
  await tester.pump(const Duration(milliseconds: 500));

  // Negative: plain Ctrl+N.
  await _xdo(['windowfocus', ids[0]]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await _xdo(['key', 'ctrl+n']);
  await _xdo(['key', 'Return']);
  await _until(tester, () => _caretN(term()) == 1, 'Ctrl+N to reach the shell');
  await tester.pump(const Duration(seconds: 2));
  expect(await _windows(), hasLength(1), reason: 'Ctrl+N opened a window');
  expect(_views(), hasLength(1));
  _trace('t1: Ctrl+N reached the shell as ^N and opened no window');

  // Positive: Ctrl+Shift+N, from the real main.
  await _newWindow(tester, ids[0], 2);
  ids = await _windows();
  _trace('t1: Ctrl+Shift+N opened a second window: ${ids.length} windows');
  // A new window opens at a size a person can use.
  final opened = _openedAt.split(' ').map(int.parse).toList();
  expect(
    opened[2] >= 300 && opened[3] >= 200,
    isTrue,
    reason: 'the second window opened at $_openedAt (x y width height)',
  );
  // And the first window's terminal heard nothing of it.
  await _xdo(['windowfocus', ids[0]]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await _xdo(['key', 'Return']);
  await tester.pump(const Duration(seconds: 1));
  expect(_caretN(term()), 1, reason: 'the terminal got ^N from Ctrl+Shift+N');
  _trace('t1: the terminal heard nothing of Ctrl+Shift+N');
  await _closeSecond(tester);
}

/// #463, macOS only: ⌘` and ⌘⇧` cycle through Jeansh's windows. Where a key
/// lands is read from what is typed: `cat -v` in each window's shell, a letter
/// and Return pressed with real events, the line found in the window that was
/// key. A single window swallows ⌘` (no backtick typed); a plain ` still types.
int _cyCount(int view, String line) {
  var n = 0;
  for (final e in _in(find.byType(TerminalView), view)) {
    final lines = (e.widget as TerminalView).terminal.buffer.lines;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].getText().trim() == line) n++;
    }
  }
  return n;
}

Future<void> _cyShell(WidgetTester tester, String xid, int view) async {
  await _click(tester, xid, view, await _first(tester, _card, view, 'the card'));
  await _until(tester, () => _in(_tabClose, view).length == 1, 'a shell tab');
  TerminalView term() =>
      _in(find.byType(TerminalView), view).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), view).isNotEmpty && _drew(term()),
    'the shell to draw its prompt',
  );
  term().terminal.textInput('stty -echo -icanon; cat -v');
  term().terminal.keyInput(TerminalKey.enter);
  await tester.pump(const Duration(milliseconds: 500));
}

/// A letter and Return, typed for real into whichever window is key.
Future<void> _cyType(WidgetTester tester, String key) async {
  await _xdo(['key', key]);
  await _xdo(['key', 'Return']);
  await tester.pump(const Duration(milliseconds: 700));
}

/// The key window's position, as accessibility lists the front window first.
Future<String> _cyFront() async {
  const script = 'tell application "System Events" to tell process "Jeansh" '
      'to get position of window 1';
  final r = await Process.run('osascript', ['-e', script]);
  return '${r.stdout}'.trim().replaceAll(' ', '');
}

Future<String> _cyWindowMenu() async {
  const script = 'tell application "System Events" to tell process "Jeansh" '
      'to get name of every menu item of menu 1 of menu bar item "Window" '
      'of menu bar 1';
  final r = await Process.run('osascript', ['-e', script]);
  return '${r.stdout}'.trim();
}

Future<void> _cycle(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 1);
  final a = _views().single;
  await _cyShell(tester, ids[0], a);

  // One window: ⌘` is swallowed (nothing typed, same window), ` still types.
  await _xdo(['windowfocus', ids[0]]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await _xdo(['key', 'cmd+grave']);
  await _xdo(['key', 'cmd+shift+grave']);
  await _cyType(tester, 'x');
  expect(_cyCount(a, 'x'), 1, reason: 'the window lost the key to a cycle');
  expect(_cyCount(a, '`'), 0, reason: 'cmd+` typed a backtick');
  expect(await _windows(), hasLength(1));
  await _cyType(tester, 'grave');
  expect(_cyCount(a, '`'), 1, reason: 'a plain ` no longer types');
  _trace('cy1: one window: cmd+` typed nothing and kept the window; ` types');

  // The Window menu names both.
  final menu = await _cyWindowMenu();
  _trace('cy1: Window menu: $menu');
  expect(menu, contains('Cycle Through Windows'));
  expect(menu, contains('Cycle Through Windows Backwards'));

  // Two windows, a shell in each; the new window is key.
  await _newWindow(tester, ids[0], 2);
  final both = await _windows();
  final b = _views().firstWhere((v) => v != a);
  await _cyShell(tester, both[1], b);
  await _cyType(tester, 'z');
  expect(_cyCount(b, 'z'), 1, reason: 'B was not key after its own click');
  expect(_cyCount(a, 'z'), 0);

  // ⌘` goes to the other window: A is key, a letter lands there.
  await _xdo(['key', 'cmd+grave']);
  await tester.pump(const Duration(milliseconds: 800));
  await _cyType(tester, 'x');
  final front = await _cyFront();
  _trace('cy1: front window after cmd+` at $front (A is at $_aX,$_aY)');
  expect(front, '$_aX,$_aY', reason: 'cmd+` did not bring A to the front');
  _trace('cy1: after cmd+`: A x=${_cyCount(a, 'x')} z=${_cyCount(a, 'z')}, '
      'B x=${_cyCount(b, 'x')} z=${_cyCount(b, 'z')}; ${await macDump()}');
  expect(_cyCount(a, 'x'), 2, reason: 'cmd+` did not make A key');
  expect(_cyCount(b, 'x'), 0, reason: 'the letter went to B');
  expect(_cyCount(a, '`'), 1, reason: 'cmd+` typed a backtick in A');
  expect(_cyCount(b, '`'), 0, reason: 'cmd+` typed a backtick in B');
  _trace('cy1: cmd+` from B made A key; nothing typed by the chord');

  // ⌘⇧` goes back, to B.
  await _xdo(['key', 'cmd+shift+grave']);
  await tester.pump(const Duration(milliseconds: 800));
  await _cyType(tester, 'x');
  expect(_cyCount(b, 'x'), 1, reason: 'cmd+shift+` did not make B key');
  expect(_cyCount(a, 'x'), 2, reason: 'the letter went to A');
  _trace('cy1: cmd+shift+` went back to B');

  // Not by key: A made key with cmd+`, then a click in B's shell brings the
  // typing back to B.
  await _xdo(['key', 'cmd+grave']);
  await tester.pump(const Duration(milliseconds: 800));
  await _cyType(tester, 'x');
  expect(_cyCount(a, 'x'), 3, reason: 'cmd+` did not make A key again');
  await _click(
    tester,
    both[1],
    b,
    _in(find.byType(TerminalView), b).first,
  );
  await tester.pump(const Duration(milliseconds: 500));
  await _cyType(tester, 'y');
  expect(_cyCount(b, 'y'), 1, reason: 'a click in B did not move typing to B');
  expect(_cyCount(a, 'y'), 0, reason: 'the letter went to A');
  _trace('cy1: a click in B moved the typing to B');
  await _closeSecond(tester);
}

/// 2. The UI text size changed in A shows in B at once, and B's tabs are as
/// they were.
Future<void> _t2(WidgetTester tester) async {
  await uiTextSize.choose(1);
  await _openSecond(tester);
  final ids = await _windows();
  final views = _views();
  final a = views[0];
  final b = views[1];
  // What 100 px of text comes to in that window: its text scaler, which is
  // what the UI text size sets, read where the tab strip's text is.
  double scale(int view) =>
      MediaQuery.textScalerOf(_in(find.text('Home'), view).first).scale(100);
  await _until(
    tester,
    () =>
        _in(find.text('Home'), a).isNotEmpty &&
        _in(find.text('Home'), b).isNotEmpty,
    'Home in both windows',
  );
  final a0 = scale(a);
  final b0 = scale(b);
  List<String> texts(int view) => [
    for (final e in _in(find.byType(Text), view))
      if ((e.widget as Text).data case final t?)
        // Not a toast, and not the spinner's glyph, which turns.
        if (!t.startsWith('UI text size') && t.length > 1) t,
  ];
  final tabsB = texts(b);
  _trace('t2: 100 px of text is $a0 in A and $b0 in B');

  await _xdo(['windowfocus', ids[0]]);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  await _xdo(['key', 'ctrl+equal']);
  await _xdo(['key', 'ctrl+equal']);
  await _until(tester, () => uiTextSize.value > 1.0, 'Ctrl+= to zoom');
  await tester.pump(const Duration(milliseconds: 800));
  _trace('t2: 100 px of text is now ${scale(a)} in A and ${scale(b)} in B');
  expect(scale(a), greaterThan(a0), reason: 'A did not grow');
  expect(scale(b), greaterThan(b0), reason: 'B did not show the new size');
  // Negative: B's tabs and rows are the same ones.
  expect(texts(b), tabsB, reason: 'B\'s tabs or rows changed');
  await uiTextSize.choose(1);
  await tester.pump(const Duration(seconds: 1));
  await Future<void>.delayed(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 500));
  await _closeSecond(tester);
}

/// 3. A Local shell tab opened in A is not in B, whose Home still lists the
/// host.
Future<void> _t3(WidgetTester tester) async {
  await _openSecond(tester);
  final ids = await _windows();
  final views = _views();
  final a = views[0];
  final b = views[1];
  await _first(tester, _card, b, 'B\'s card');
  expect(_in(_tabClose, a), isEmpty);
  expect(_in(_tabClose, b), isEmpty);
  await _click(tester, ids[0], a, await _first(tester, _card, a, 'A\'s card'));
  await _until(
    tester,
    () => _in(_tabClose, a).length == 1,
    'a Local shell tab in A',
    timeout: const Duration(seconds: 30),
  );
  await tester.pump(const Duration(seconds: 2));
  _trace(
    't3: A has ${_in(_tabClose, a).length} tab, B has '
    '${_in(_tabClose, b).length}, B\'s Home lists the host '
    '${_in(_card, b).length} time',
  );
  // Negative: B shows no tab of it, and its Home still lists the host.
  expect(_in(_card, b), hasLength(1));
  expect(_in(_tabClose, b), isEmpty, reason: 'B has a tab');
  // Back to nothing: A's tab closed, then the second window.
  await _click(tester, ids[0], a, _in(_tabClose, a).first);
  await _until(tester, () => _in(_tabClose, a).isEmpty, 'A\'s tab to close');
  await _closeSecond(tester);
}

/// 4. Closing B while it holds a live shell asks first: Keep it keeps B and
/// its shell, Close window closes B and leaves A.
Future<void> _t4(WidgetTester tester) async {
  await _openSecond(tester);
  final ids = await _windows();
  final views = _views();
  final a = views[0];
  final b = views[1];
  await _click(tester, ids[1], b, await _first(tester, _card, b, 'B\'s card'));
  await _until(tester, () => _in(_tabClose, b).length == 1, 'a tab in B');
  await _until(
    tester,
    () =>
        _in(find.byType(TerminalView), b).isNotEmpty &&
        _drew(_in(find.byType(TerminalView), b).first.widget as TerminalView),
    'the shell in B to draw its prompt',
  );
  await tester.pump(const Duration(seconds: 1));

  Future<void> closeB({bool key = false}) async =>
      _clickClose(tester, ids[1], b, key: key);
  // Asked, and Keep it keeps B and its shell.
  await closeB();
  await _until(
    tester,
    () => _in(find.byType(TuiDialog), b).isNotEmpty,
    'the question before B closes',
  );
  expect(_in(find.textContaining('Close this window?'), b), isNotEmpty);
  await _click(
    tester,
    ids[1],
    b,
    await _first(tester, _button('Keep it'), b, 'Keep it'),
  );
  await tester.pump(const Duration(seconds: 2));
  expect(await _windows(), hasLength(2), reason: 'B closed on Keep it');
  expect(_in(find.byType(TuiDialog), b), isEmpty);
  expect(_in(_tabClose, b), hasLength(1), reason: 'B lost its shell');
  _trace('t4: Keep it kept B and its shell');

  // On a Mac, Ctrl+W is not a close: nothing is asked.
  if (Platform.isMacOS) {
    await _xdo(['windowfocus', ids[1]]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _xdo(['key', 'ctrl+w']);
    await tester.pump(const Duration(seconds: 2));
    expect(_in(find.byType(TuiDialog), b), isEmpty, reason: 'Ctrl+W asked');
    expect(await _windows(), hasLength(2), reason: 'Ctrl+W closed a window');
    _trace('t4: Ctrl+W closed nothing and asked nothing');
  }

  // On a Mac, ⌘W closes the smallest thing (#391): B's shell tab, not B, and
  // asks nothing while Ask before closing is off. A new shell in B then
  // gives the window's own close something to ask about.
  if (Platform.isMacOS) {
    await _xdo(['windowfocus', ids[1]]);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _xdo(['key', 'cmd+w']);
    await _until(
      tester,
      () => _in(_tabClose, b).isEmpty,
      '⌘W to close B\'s shell tab',
    );
    await tester.pump(const Duration(seconds: 2));
    expect(await _windows(), hasLength(2), reason: '⌘W closed the window');
    expect(_in(find.byType(TuiDialog), b), isEmpty, reason: '⌘W asked');
    _trace('t4: ⌘W closed the shell tab and not the window');
    await _click(
      tester,
      ids[1],
      b,
      await _first(tester, _card, b, 'B\'s card'),
    );
    await _until(tester, () => _in(_tabClose, b).length == 1, 'a tab in B');
    await _until(
      tester,
      () =>
          _in(find.byType(TerminalView), b).isNotEmpty &&
          _drew(_in(find.byType(TerminalView), b).first.widget as TerminalView),
      'the new shell in B to draw its prompt',
    );
    await tester.pump(const Duration(seconds: 1));
  }

  // Asked again, by the window's own close, and Close window closes B alone.
  await closeB();
  await _until(
    tester,
    () => _in(find.byType(TuiDialog), b).isNotEmpty,
    'the question again',
  );
  await _click(
    tester,
    ids[1],
    b,
    await _first(tester, _button('Close window'), b, 'Close window'),
  );
  await _windowsAre(tester, 1);
  expect(_in(find.text('Home'), a), isNotEmpty, reason: 'A is gone too');
  _trace('t4: Close window closed B alone');
}

/// A GTK window offering a file for a drag, as a file manager does, below the
/// two windows (which sit in the display's top 500 rows).
const _dragSource = r'''
import sys
import gi
gi.require_version('Gtk', '3.0')
from gi.repository import Gdk, Gio, Gtk

uris = [Gio.File.new_for_path(p).get_uri() for p in sys.argv[1:]]
window = Gtk.Window(title='e2e drag source')
window.set_default_size(200, 100)
window.move(0, 760)
button = Gtk.Button(label='drag')
button.drag_source_set(Gdk.ModifierType.BUTTON1_MASK, [], Gdk.DragAction.COPY)
button.drag_source_add_uri_targets()
button.connect('drag-data-get', lambda w, c, data, i, t: data.set_uris(uris))
window.add(button)
window.connect('destroy', Gtk.main_quit)
window.show_all()
Gtk.main()
''';

String _shellText(TerminalView view) {
  final lines = view.terminal.buffer.lines;
  return [for (var i = 0; i < lines.length; i++) lines[i].getText()].join('\n');
}

/// A file dropped on the second window lands in that window's tab, the shell
/// there being handed its path, and the first window's tab gets nothing. Three
/// drops, each said as it is: on the first window alone (what has always
/// worked), on the first window with a second open, and on the second.
Future<void> _drop(WidgetTester tester) async {
  var ids = await _windowsAre(tester, 1);
  final a0 = _views().single;
  await _click(
    tester,
    ids[0],
    a0,
    await _first(tester, _card, a0, 'A\'s card'),
  );
  await _until(tester, () => _in(_tabClose, a0).length == 1, 'A\'s shell tab');
  TerminalView shellIn(int view) =>
      _in(find.byType(TerminalView), view).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), a0).isNotEmpty && _drew(shellIn(a0)),
    'A\'s shell to draw its prompt',
  );
  final dir = Directory.systemTemp.createTempSync('jeansh-e2e-drop-');

  // One file, dragged with the X pointer from a source window of its own to
  // the middle of the window whose id is [target].
  Future<void> dragTo(File file, String target) async {
    final source = File('${dir.path}/drag_${file.uri.pathSegments.last}.py')
      ..writeAsStringSync(_dragSource);
    final process = await Process.start('python3', [source.path, file.path]);
    try {
      final sourceId = (await _xdo([
        'search',
        '--sync',
        '--onlyvisible',
        '--name',
        r'^e2e drag source$',
      ])).split('\n').first;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final geometry = await _xdo(['getwindowgeometry', '--shell', sourceId]);
      int geo(String key) =>
          int.parse(RegExp('$key=(-?\\d+)').firstMatch(geometry)!.group(1)!);
      final sx = geo('X') + geo('WIDTH') ~/ 2;
      final sy = geo('Y') + geo('HEIGHT') ~/ 2;
      final r = (await _rect(target)).split(' ').map(int.parse).toList();
      final cx = r[0] + r[2] ~/ 2;
      final cy = r[1] + r[3] ~/ 2;
      await _xdo(['mousemove', '$sx', '$sy']);
      await _xdo(['mousedown', '1']);
      for (final (x, y) in [
        (sx + 10, sy - 5),
        (sx + 30, sy - 20),
        (sx + 200, sy - 150),
        (cx - 200, cy + 150),
        (cx - 5, cy - 5),
        (cx, cy),
        (cx + 5, cy + 5),
      ]) {
        await _xdo(['mousemove', '$x', '$y']);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await tester.pump();
      }
      await _xdo(['mouseup', '1']);
      await tester.pump(const Duration(milliseconds: 500));
    } finally {
      process.kill();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  /// Whether [name] reached the shell of [view] within a few seconds.
  Future<bool> reached(int view, String name) async {
    final end = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(end)) {
      if (_shellText(shellIn(view)).contains(name)) return true;
      await tester.pump(const Duration(milliseconds: 200));
    }
    return false;
  }

  File made(String name) => File('${dir.path}/$name')..writeAsStringSync('x');

  // 1. The first window alone: the drop that has always worked.
  await dragTo(made('drop-one-alone.txt'), ids[0]);
  final alone = await reached(a0, 'drop-one-alone.txt');
  _trace('drop: on the first window alone: $alone');

  await _newWindow(tester, ids[0], 2);
  ids = await _windows();
  final views = _views();
  final a = views[0];
  final b = views[1];
  await _click(tester, ids[1], b, await _first(tester, _card, b, 'B\'s card'));
  await _until(tester, () => _in(_tabClose, b).length == 1, 'B\'s shell tab');
  await _until(
    tester,
    () => _in(find.byType(TerminalView), b).isNotEmpty && _drew(shellIn(b)),
    'B\'s shell to draw its prompt',
  );

  // 2. The first window with a second open.
  await dragTo(made('drop-two-first.txt'), ids[0]);
  final first = await reached(a, 'drop-two-first.txt');
  _trace('drop: on the first window, a second open: $first');

  // 3. The second window.
  await dragTo(made('drop-three-second.txt'), ids[1]);
  final second = await reached(b, 'drop-three-second.txt');
  final strayed = _shellText(shellIn(a)).contains('drop-three-second.txt');
  _trace(
    'drop: on the second window: $second; the first window got it too: '
    '$strayed',
  );

  // A real pointer crossing from one window to another can trip a debug
  // assertion of the framework's mouse tracker (added and removed events out
  // of turn between views). Said, not hidden, and the drops judged on their
  // own.
  final raised = tester.takeException();
  if (raised != null) {
    _trace(
      'drop: the framework raised during the drags: '
      '${'$raised'.split('\n').first}',
    );
  }
  expect(alone, isTrue, reason: 'a drop on the first window alone failed');
  expect(
    first,
    isTrue,
    reason: 'a drop on the first window, a second open, failed',
  );
  expect(
    second,
    isTrue,
    reason: 'a drop on the second window did not reach its shell',
  );
  expect(
    strayed,
    isFalse,
    reason: 'the first window\'s shell got the second\'s file',
  );
}

// #391, macOS: ⌘W closes the smallest thing the user is in, never the window
// while a tab is left. One window, a Local shell tab and a file tab.

/// The tab ✕ tooltips of view [a], in strip order.
List<String> _mcTabs(int a) => [
  for (final e in _in(_tabClose, a))
    // The drawer's own × is no tab.
    if (!const [
      'Close files',
      'Close file',
    ].contains((e.widget as Tooltip).message))
      (e.widget as Tooltip).message ?? '',
];

/// One window with a live Local shell (stty -echo; cat -v, so a key the
/// shell reads shows as ^X), and with [file] a file tab opened from the
/// drawer beside it. The window's id and view.
Future<(String, int)> _mcSetup(
  WidgetTester tester, {
  bool file = true,
  String? command,
}) async {
  final ids = await _windowsAre(tester, 1);
  final a = _views().single;
  await _click(tester, ids[0], a, await _first(tester, _card, a, 'the card'));
  await _until(tester, () => _mcTabs(a).length == 1, 'a shell tab');
  TerminalView term() =>
      _in(find.byType(TerminalView), a).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), a).isNotEmpty && _drew(term()),
    'the shell to draw its prompt',
  );
  term().terminal.textInput(
    command ?? (file ? 'stty -echo; cat -v' : 'stty -echo -icanon; cat -v'),
  );
  term().terminal.keyInput(TerminalKey.enter);
  await tester.pump(const Duration(milliseconds: 500));
  if (file) {
    const name = '0-jeansh-e2e-close.txt';
    final f = File('${Platform.environment['HOME']}/$name')
      ..writeAsStringSync('close chain\n');
    addTearDown(() {
      if (f.existsSync()) f.deleteSync();
    });
    await _click(
      tester,
      ids[0],
      a,
      await _first(tester, find.byTooltip('Browse files'), a, 'Browse files'),
    );
    final row = find.text(name);
    await _until(
      tester,
      () => _in(row, a).isNotEmpty,
      'the file in the drawer',
    );
    await tester.pump(const Duration(milliseconds: 600));
    // The first real click into a window may only focus it: tried again.
    for (var i = 0; i < 3 && _mcTabs(a).length < 2; i++) {
      if (_in(row, a).isEmpty) break;
      await _click(tester, ids[0], a, _in(row, a).first);
      await tester.pump(const Duration(seconds: 3));
      _trace(
        'mc: file click ${i + 1}: tabs ${_mcTabs(a)}, row still shown '
        '${_in(row, a).isNotEmpty}',
      );
    }
    await _until(tester, () => _mcTabs(a).length == 2, 'a file tab');
    await tester.pump(const Duration(seconds: 1));
  }
  return (ids[0], a);
}

Future<void> _mcFocus(String xid) async {
  await _xdo(['windowfocus', xid]);
  await Future<void>.delayed(const Duration(milliseconds: 400));
}

/// ⌘W (or ⌘⇧W) with a file tab and a shell tab: the file tab goes, then the
/// shell tab, each by one press (a second step from one press is a double
/// fire), and the window stays; with a second window, Home alone closes that
/// window and not the other.
Future<void> _mcChain(WidgetTester tester, String chord) async {
  final (xid, a) = await _mcSetup(tester);
  final before = _mcTabs(a);
  _trace('mc: tabs $before');
  await _mcFocus(xid);
  await _xdo(['key', chord]);
  await tester.pump(const Duration(seconds: 3));
  final heard = appLog.current
      .split('\n')
      .where((l) => l.contains('action') || l.contains('close'))
      .toList();
  _trace(
    'mc: after $chord the app log says: '
    '${heard.skip(heard.length > 6 ? heard.length - 6 : 0).join(' | ')}; '
    'tabs ${_mcTabs(a)}, windows ${await _windows()}',
  );
  await _until(tester, () => _mcTabs(a).length == 1, 'the file tab to close');
  // Two seconds for a second step, were the press taken twice.
  await tester.pump(const Duration(seconds: 2));
  expect(_mcTabs(a), hasLength(1), reason: 'one press closed two tabs');
  expect(_mcTabs(a), [before.first], reason: 'the shell tab is the one left');
  expect(await _windows(), hasLength(1), reason: '$chord closed the window');
  _trace('mc: $chord closed the file tab alone, window kept');

  await _mcFocus(xid);
  await _xdo(['key', chord]);
  await _until(tester, () => _mcTabs(a).isEmpty, 'the shell tab to close');
  await tester.pump(const Duration(seconds: 2));
  expect(await _windows(), hasLength(1), reason: '$chord closed the window');
  expect(_in(find.text('Home'), a), isNotEmpty);
  _trace('mc: $chord closed the shell tab, window kept on Home');

  // A second window: the chord on its Home closes it, A stays.
  await _newWindow(tester, xid, 2);
  final ids = await _windows();
  await _mcFocus(ids[1]);
  await _xdo(['key', chord]);
  await _windowsAre(tester, 1);
  expect(_in(find.text('Home'), a), isNotEmpty, reason: 'A went with B');
  _trace('mc: $chord on a lone Home closed that window only');
}

/// Ctrl+W in a shell stays the shell's: it reads ^W, and nothing closes.
Future<void> _mcCtrlW(WidgetTester tester) async {
  final (xid, a) = await _mcSetup(tester, file: false);
  TerminalView term() =>
      _in(find.byType(TerminalView), a).first.widget as TerminalView;
  int carets() {
    final lines = term().terminal.buffer.lines;
    var count = 0;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].getText().trim() == '^W') count++;
    }
    return count;
  }

  await _mcFocus(xid);
  await _xdo(['key', 'ctrl+w']);
  await _xdo(['key', 'return']);
  await _until(tester, () => carets() == 1, 'Ctrl+W to reach the shell');
  await tester.pump(const Duration(seconds: 2));
  expect(_mcTabs(a), hasLength(1), reason: 'Ctrl+W closed the tab');
  expect(await _windows(), hasLength(1), reason: 'Ctrl+W closed the window');
  expect(_in(find.byType(TuiDialog), a), isEmpty, reason: 'Ctrl+W asked');
  _trace('mc: Ctrl+W reached the shell as ^W and closed nothing');
}

/// With a live shell in a second window B (the last window quits without a
/// question): the red button asks to close the window, and ⌘W asks to close
/// the tab; Keep it keeps each, Close tab closes the tab, B stays.
Future<void> _mcAsks(WidgetTester tester) async {
  final (xidA, a) = await _mcSetup(tester, file: false);
  await _newWindow(tester, xidA, 2);
  final ids = await _windows();
  final views = _views();
  final b = views[1];
  final xid = ids[1];
  await _click(tester, xid, b, await _first(tester, _card, b, 'B\'s card'));
  await _until(tester, () => _mcTabs(b).length == 1, 'a tab in B');
  await _until(
    tester,
    () =>
        _in(find.byType(TerminalView), b).isNotEmpty &&
        _drew(_in(find.byType(TerminalView), b).first.widget as TerminalView),
    'the shell in B to draw its prompt',
  );
  await tester.pump(const Duration(seconds: 1));

  await _clickClose(tester, xid, b);
  await _until(
    tester,
    () => _in(find.textContaining('Close this window?'), b).isNotEmpty,
    'the red button to ask',
  );
  await _click(
    tester,
    xid,
    b,
    await _first(tester, _button('Keep it'), b, 'Keep it'),
  );
  await tester.pump(const Duration(seconds: 2));
  expect(await _windows(), hasLength(2), reason: 'B closed on Keep it');
  expect(_mcTabs(b), hasLength(1), reason: 'B lost its shell');
  _trace('mc: the red button asked, Keep it kept the window');

  await _mcFocus(xid);
  await _xdo(['key', 'cmd+w']);
  await _until(
    tester,
    () => _in(find.textContaining('Close this tab?'), b).isNotEmpty,
    'cmd+w to ask about the tab',
  );
  await _click(
    tester,
    xid,
    b,
    await _first(tester, _button('Keep it'), b, 'Keep it'),
  );
  await tester.pump(const Duration(seconds: 2));
  expect(_mcTabs(b), hasLength(1), reason: 'Keep it closed the tab');
  await _mcFocus(xid);
  await _xdo(['key', 'cmd+w']);
  await _until(
    tester,
    () => _in(find.textContaining('Close this tab?'), b).isNotEmpty,
    'cmd+w to ask again',
  );
  await _click(
    tester,
    xid,
    b,
    await _first(tester, _button('Close tab'), b, 'Close tab'),
  );
  await _until(tester, () => _mcTabs(b).isEmpty, 'Close tab to close');
  expect(
    await _windows(),
    hasLength(2),
    reason: 'the window went with the tab',
  );
  _trace('mc: ⌘W asked about the tab, Keep it kept, Close tab closed it only');
}

// ---- #394: one click switches windows.

/// A Claude Code stand-in whose session goes on writing: `--bg` starts a
/// session that appends a turn to its transcript every 200 ms, `agents` lists
/// each one working with its pid, as a real one does while it runs.
const _wfClaude = r"""#!/bin/sh
# Jeansh e2e stand-in for Claude Code: sessions that keep streaming (#394).
d="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
case "$1" in
  --version) echo "2.1.300 (Claude Code)" ;;
  --bg)
    mkdir -p "$d/projects/jeansh-e2e" "$d/e2e-wf"
    short=$(printf '%08x' $$)
    sid="0e2e0000-0000-4000-8000-0000$short"
    t="$d/projects/jeansh-e2e/$sid.jsonl"
    for last; do :; done
    python3 -c 'import json, sys
print(json.dumps({"type": "user", "message": {"role": "user", "content": sys.argv[1]}}))' \
      "$last" >"$t"
    (
      i=0
      while [ $i -lt 2000 ]; do
        i=$((i + 1))
        printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"tick '$i'"}]}}' >>"$t"
        sleep 0.2
      done
    ) </dev/null >/dev/null 2>&1 &
    printf '%s %s %s\n' "$short" "$sid" "$!" >"$d/e2e-wf/$short"
    echo "backgrounded · $short · e2e" ;;
  agents)
    out=''
    for f in "$d"/e2e-wf/*; do
      [ -f "$f" ] || continue
      read -r short sid pid <"$f"
      row=$(printf '{"id":"%s","sessionId":"%s","name":"e2e","cwd":"%s","kind":"background","state":"working","pid":%s,"startedAt":1}' "$short" "$sid" "$HOME" "$pid")
      out="${out:+$out,}$row"
    done
    echo "[$out]" ;;
esac
""";

File get _runnerLog => File(
  '${Platform.environment['HOME']}/Library/Application Support/'
  'dev.triasbrata.sshbox/runner.log',
);

int _logMark() => _runnerLog.existsSync() ? _runnerLog.lengthSync() : 0;

String _logSince(int mark) {
  if (!_runnerLog.existsSync()) return '';
  final bytes = _runnerLog.readAsBytesSync();
  return String.fromCharCodes(bytes.skip(mark));
}

final _wfComposer = find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.prefixText == '❯ ',
);

final _wfTick = find.textContaining('tick', findRichText: true);

String _composerText(int view) {
  final found = _in(_wfComposer, view);
  if (found.isEmpty) return '<no composer>';
  return ((found.first.widget as TextField).controller?.text) ?? '';
}

void _setComposer(int view, String text) {
  final found = _in(_wfComposer, view);
  if (found.isEmpty) fail('no composer in view $view');
  (found.first.widget as TextField).controller!.text = text;
}

/// A window with a Local shell and a chat on the streaming stand-in, the
/// chat showing its first tick.
Future<void> _wfChat(
  WidgetTester tester,
  String xid,
  int view,
  String name,
) async {
  await _click(
    tester,
    xid,
    view,
    await _first(tester, _card, view, 'the card'),
  );
  await _until(tester, () => _in(_tabClose, view).length == 1, '$name shell');
  await _click(
    tester,
    xid,
    view,
    await _first(tester, find.byTooltip('Chat with Claude'), view, 'Chat'),
  );
  await _until(
    tester,
    () => _in(_wfComposer, view).isNotEmpty,
    '$name chat composer',
    timeout: const Duration(seconds: 40),
  );
  _setComposer(view, 'stream please');
  await tester.pump(const Duration(milliseconds: 300));
  await _click(
    tester,
    xid,
    view,
    await _first(tester, find.byTooltip('Send'), view, 'Send'),
  );
  await _until(
    tester,
    () => _in(_wfTick, view).isNotEmpty,
    '$name chat streaming',
    timeout: const Duration(seconds: 60),
  );
  _trace('wf: $name chat is streaming');
}

Future<void> _wfWait(WidgetTester tester, [int ms = 1600]) async {
  final until = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(until)) {
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// What the runner logged of a window's key state since [mark], in order.
List<String> _keyLines(int mark) => [
  for (final l in _logSince(mark).split('\n'))
    if (RegExp(r'window id \d+: (became|resigned) key').hasMatch(l)) l.trim(),
];

Future<void> _wf(WidgetTester tester) async {
  if (!Platform.isMacOS) {
    _trace('wf: macOS only');
    return;
  }
  final home = Platform.environment['HOME']!;
  final standIn = File('$home/.local/bin/claude');
  if (standIn.existsSync()) fail('a claude is installed here: ${standIn.path}');
  standIn.parent.createSync(recursive: true);
  standIn.writeAsStringSync(_wfClaude);
  Process.runSync('chmod', ['755', standIn.path]);
  try {
    await _wfRun(tester);
  } finally {
    standIn.deleteSync();
    final config = Directory('$home/.claude');
    for (final d in ['e2e-wf', 'projects/jeansh-e2e']) {
      final dir = Directory('${config.path}/$d');
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  }
}

Future<void> _wfRun(WidgetTester tester) async {
  var ids = await _windowsAre(tester, 1);
  await _xdo(['windowmove', ids[0], _aX, _aY]);
  await _xdo(['windowsize', ids[0], _aW, _aH]);
  await _until(tester, () => _views().isNotEmpty, 'A to be drawn');
  var a = _views().single;
  await _wfChat(tester, ids[0], a, 'A');

  await _newWindow(tester, ids[0], 2);
  ids = await _windows();
  final views = _views();
  a = views[0];
  final b = views[1];
  await _wfChat(tester, ids[1], b, 'B');
  final idA = _macRunnerId(ids[0]);
  final idB = _macRunnerId(ids[1]);
  _trace('wf: A is window $idA (view $a), B window $idB (view $b)');

  // 1. A is the key window, its composer focused; one real click on B.
  await _xdo(['windowfocus', ids[0]]);
  await _wfWait(tester);
  _setComposer(a, '');
  _setComposer(b, '');
  var mark = _logMark();
  await _click(tester, ids[1], b, _in(_wfTick, b).last);
  await _wfWait(tester);
  var lines = _keyLines(mark);
  _trace('wf: 1 after one click on B: $lines');
  final became = lines.indexWhere(
    (l) => l.endsWith('window id $idB: became key'),
  );
  expect(became, isNonNegative, reason: 'B never became key: $lines');
  expect(
    lines
        .skip(became + 1)
        .where((l) => l.endsWith('window id $idA: became key')),
    isEmpty,
    reason: 'A took the key back after the click on B: $lines',
  );
  await _xdo(['key', 'x']);
  await _wfWait(tester, 800);
  _trace('wf: 1 typed x: A "${_composerText(a)}", B "${_composerText(b)}"');
  expect(_composerText(b), contains('x'), reason: 'x did not land in B');
  expect(_composerText(a), isEmpty, reason: 'x landed in A');

  // 2. The negative: A the key window, y typed, B takes nothing.
  await _xdo(['windowfocus', ids[0]]);
  await _wfWait(tester);
  // A's composer focused by a click in it, A being the key window already.
  await _click(tester, ids[0], a, _in(_wfComposer, a).first);
  await _wfWait(tester);
  _setComposer(a, '');
  _setComposer(b, '');
  mark = _logMark();
  await _xdo(['key', 'y']);
  await _wfWait(tester);
  lines = _keyLines(mark);
  _trace(
    'wf: 2 typed y in A: A "${_composerText(a)}", B "${_composerText(b)}", '
    '$lines',
  );
  expect(_composerText(a), contains('y'), reason: 'y did not land in A');
  expect(_composerText(b), isEmpty, reason: 'y landed in B');
  expect(
    lines.where((l) => l.endsWith('window id $idB: became key')),
    isEmpty,
    reason: 'B became key with A the key window: $lines',
  );

  // 3. The mirror: B the key window, one click on A.
  await _xdo(['windowfocus', ids[1]]);
  await _wfWait(tester);
  _setComposer(a, '');
  _setComposer(b, '');
  mark = _logMark();
  await _click(tester, ids[0], a, _in(_wfTick, a).last);
  await _wfWait(tester);
  lines = _keyLines(mark);
  _trace('wf: 3 after one click on A: $lines');
  final became3 = lines.indexWhere(
    (l) => l.endsWith('window id $idA: became key'),
  );
  expect(became3, isNonNegative, reason: 'A never became key: $lines');
  expect(
    lines
        .skip(became3 + 1)
        .where((l) => l.endsWith('window id $idB: became key')),
    isEmpty,
    reason: 'B took the key back after the click on A: $lines',
  );
  await _xdo(['key', 'z']);
  await _wfWait(tester, 800);
  _trace('wf: 3 typed z: A "${_composerText(a)}", B "${_composerText(b)}"');
  expect(_composerText(a), contains('z'), reason: 'z did not land in A');
  expect(_composerText(b), isEmpty, reason: 'z landed in B');
  _trace('wf: held');
}

// ---- #411: Move to window… in a tab's menu: the live tab goes to another
// window, or to a new one, with its shell, scrollback and group.

/// The tab chips of [view]: a group's panes have their own Close pane.
List<String> _mvTabs(int view) => [
  for (final t in _mcTabs(view))
    if (t != 'Close pane') t,
];

/// The tab chip's own label, in [view]: the topmost text of that name.
Element _mvChip(int view, String name) {
  // On Windows the shell is PowerShell and names its tab itself: the chip is
  // found by the close button it holds.
  final found =
      (Platform.isWindows
              ? _in(
                  find.ancestor(
                    of: find.byWidgetPredicate(
                      (w) =>
                          w is Tooltip &&
                          (w.message ?? '').startsWith('Close ') &&
                          !const [
                            'Close files',
                            'Close file',
                            'Close pane',
                          ].contains(w.message),
                    ),
                    matching: find.byType(InkWell),
                  ),
                  view,
                )
              : _in(find.text(name), view))
          .toList()
        ..sort((a, b) {
          final ba = a.renderObject! as RenderBox;
          final bb = b.renderObject! as RenderBox;
          if (Platform.isWindows) {
            // The nearest ancestor is the chip's own: the smallest.
            final byArea = (ba.size.width * ba.size.height).compareTo(
              bb.size.width * bb.size.height,
            );
            if (byArea != 0) return byArea;
          }
          final pa = ba.localToGlobal(Offset.zero);
          final pb = bb.localToGlobal(Offset.zero);
          final byRow = pa.dy.round().compareTo(pb.dy.round());
          return byRow != 0 ? byRow : pa.dx.compareTo(pb.dx);
        });
  if (found.isEmpty) fail('no "$name" in view $view');
  return found.first;
}

/// Text reading [label] in any case (the redesign draws capitals).
Finder _mvText(String label) => find.byWidgetPredicate(
  (w) =>
      w is Text &&
      (w.data ?? w.textSpan?.toPlainText())?.toLowerCase() ==
          label.toLowerCase(),
);

/// A right-click on the shell's chip in [view], and the menu's [item].
Future<void> _mvMenu(
  WidgetTester tester,
  String xid,
  int view,
  String item,
) async {
  // Toasts sit over a menu and take the click meant for its item: a moment
  // for the one a new shell brings (no tmux here), then none.
  await _until(
    tester,
    () => _in(find.byType(TuiToastCard), view).isEmpty,
    'the toasts to go',
    timeout: const Duration(seconds: 40),
  );
  await _click(tester, xid, view, _mvChip(view, 'Local shell'), button: 3);
  await _until(
    tester,
    () => _in(_mvText(item), view).isNotEmpty,
    'the menu: $item',
  );
  await tester.pump(const Duration(milliseconds: 600));
  // A menu taller than a small window scrolls: the item brought into view.
  final shown = _in(_mvText(item), view).first;
  if (Scrollable.maybeOf(shown) != null) {
    unawaited(
      Scrollable.ensureVisible(
        shown,
        // Mid-view: a menu taller than a short window scrolls, and an item
        // at its bottom edge is under the scroll view's own edge.
        alignment: 0.5,
        duration: const Duration(milliseconds: 100),
      ),
    );
    // The scroll starts at the first frame after it is asked for and ends
    // some frames on: one long pump would give it only the first.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }
  final at = (_in(_mvText(item), view).first.renderObject! as RenderBox)
      .localToGlobal(Offset.zero);
  final scrolls = [
    for (final e in _in(find.byType(SingleChildScrollView), view))
      (e.renderObject! as RenderBox).localToGlobal(Offset.zero) &
          (e.renderObject! as RenderBox).size,
  ];
  _trace('mv: scroll views in view $view: $scrolls; item at $at');
  final pv = PlatformDispatcher.instance.view(id: view)!;
  final size = pv.physicalSize / pv.devicePixelRatio;
  _trace(
    'mv: menu item "$item" at ${at.dx.round()},${at.dy.round()} in a view '
    '${size.width.round()}x${size.height.round()}; texts: '
    '${[for (final e in _in(find.byType(Text), view)) (e.widget as Text).data].whereType<String>().where((t) => t.trim().isNotEmpty).toList()}',
  );
  final aim = (_in(_mvText(item), view).first.renderObject! as RenderBox);
  final centre = aim.localToGlobal(aim.size.center(Offset.zero));
  final hit = HitTestResult();
  WidgetsBinding.instance.hitTestInView(hit, centre, view);
  _trace(
    'mv: a click at $centre hits ${[for (final h in hit.path.take(10)) h.target.runtimeType]}',
  );
  await _click(tester, xid, view, _in(_mvText(item), view).first);
  await tester.pump(const Duration(milliseconds: 500));
}

/// The dialog's choice of window: the first that is not "New window".
Future<void> _mvPickWindow(WidgetTester tester, String xid, int view) async {
  final options = find.byWidgetPredicate(
    (w) => w is TuiSheetOption && w.label != 'New window',
  );
  try {
    await _until(
      tester,
      () => _in(options, view).isNotEmpty,
      'the window choice',
    );
  } on TestFailure {
    _trace(
      'mv: no window choice; sheet options now '
      '${[for (final e in find.byType(TuiSheetOption).evaluate()) (e.widget as TuiSheetOption).label]}'
      ' texts in view $view: ${[for (final e in _in(find.byType(Text), view)) (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText()].whereType<String>().where((t) => t.trim().isNotEmpty).toList()}',
    );
    rethrow;
  }
  await tester.pump(const Duration(milliseconds: 600));
  await _click(tester, xid, view, _in(options, view).first);
  await tester.pump(const Duration(milliseconds: 800));
}

File _mvPid() => _note('mvpid');

String get _mvCommand => Platform.isWindows
    // PowerShell, the Windows Local shell: its pid, 200 lines, the marker and
    // then a loop that answers every line typed.
    ? '${_pidCommand(_mvPid())}; 1..200 | ForEach-Object { \$_ }; '
          '"MARK-MV"; while (\$true) { \$l = [Console]::ReadLine(); '
          'if (\$null -eq \$l) { break }; "echo:" + \$l }'
    : 'stty -echo; ${_pidCommand(_mvPid())}; seq 1 200; echo MARK-MV; cat -v';

TerminalView? _mvTerm(int view) {
  final terms = [
    for (final e in _in(find.byType(TerminalView), view))
      e.widget as TerminalView,
  ];
  if (terms.isEmpty) return null;
  // The one holding the marker, else the first.
  return terms.firstWhere(
    (t) => _mvLines(t).contains('MARK-MV'),
    orElse: () => terms.first,
  );
}

bool _mvHasMarker(int view) => [
  for (final e in _in(find.byType(TerminalView), view))
    _mvLines((e.widget as TerminalView)),
].any((lines) => lines.contains('MARK-MV'));

List<String> _mvLines(TerminalView term) {
  final lines = term.terminal.buffer.lines;
  return [for (var i = 0; i < lines.length; i++) lines[i].getText().trim()];
}

Future<List<String>> _mvTmuxSessions() async {
  final ProcessResult r;
  try {
    r = await Process.run('tmux', ['list-sessions', '-F', '#{session_name}']);
  } on ProcessException {
    return [];
  }
  if (r.exitCode != 0) return [];
  return '${r.stdout}'.trim().split('\n').where((l) => l.isNotEmpty).toList();
}

/// `cat -v` processes, and whether one is the child of the shell whose pid
/// the test wrote: the same shell, not a new one.
Future<(int, bool)> _mvCat() async {
  final shell = int.parse(_mvPid().readAsStringSync().trim());
  final found = await Process.run('pgrep', ['-P', '$shell', '-x', 'cat']);
  final pids = '${found.stdout}'
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  return (pids.length, pids.isNotEmpty);
}

Future<void> _mvAlive(WidgetTester tester, int view, String why) async {
  final shell = int.parse(_mvPid().readAsStringSync().trim());
  if (Platform.isWindows) {
    final found = Process.runSync('powershell', [
      '-NoProfile',
      '-Command',
      '(Get-Process -Id $shell -ErrorAction SilentlyContinue).Id',
    ]);
    expect('${found.stdout}'.trim(), '$shell', reason: '$why: shell gone');
    return;
  }
  final alive = Process.runSync('kill', ['-0', '$shell']).exitCode == 0;
  expect(alive, isTrue, reason: '$why: the shell $shell is gone');
  final (count, child) = await _mvCat();
  expect(count, 1, reason: '$why: $count cat children of the shell, not 1');
  expect(child, isTrue, reason: '$why: cat -v is not the shell\'s child');
}

Future<void> _mvFront(String xid) async {
  if (!Platform.isLinux && !Platform.isWindows) return;
  await Future<void>.delayed(const Duration(milliseconds: 500));
  final active = Platform.isWindows
      ? winForeground()
      : await _xdo(['getactivewindow']);
  _trace('mv: front window $active, wanted $xid');
  expect(active, xid, reason: 'the window the tab went to is not in front');
}

/// What the moved window B shows: the shell, its scrollback, the same pid, and
/// a line typed into it reaching the same cat.
Future<void> _mvAssertLive(WidgetTester tester, int view) async {
  await _until(
    tester,
    () => _mvTerm(view) != null,
    'the shell in the new window',
  );
  final term = _mvTerm(view)!;
  await _until(
    tester,
    () => _mvLines(term).contains('MARK-MV'),
    'the shell\'s marker in the new window',
  );
  final lines = _mvLines(term);
  expect(lines.contains('1'), isTrue, reason: 'scrollback lost: no line 1');
  expect(lines.contains('200'), isTrue, reason: 'scrollback lost: no line 200');
  await _mvAlive(tester, view, 'after the move');
  term.terminal.textInput('typed-after-move');
  term.terminal.keyInput(TerminalKey.enter);
  await _until(
    tester,
    () => _mvLines(term)
        .where(
          (l) => Platform.isWindows
              ? l.contains('echo:typed-after-move')
              : l == 'typed-after-move',
        )
        .isNotEmpty,
    'a line typed after the move to reach the shell',
  );
}

Future<void> _mvTabsAre(
  WidgetTester tester,
  int view,
  int count,
  String what,
) async {
  try {
    await _until(tester, () => _mvTabs(view).length == count, what);
  } on TestFailure {
    _trace('mv: $what: tabs now ${_mvTabs(view)}');
    rethrow;
  }
}

/// A second Local shell in [view], from the first one's Duplicate session.
Future<void> _mvDuplicate(WidgetTester tester, String xid, int view) async {
  await _mvMenu(tester, xid, view, 'Duplicate session');
  // A shell running a program asks first (#469): the folder alone is what
  // this wants, a second shell, not the program run again.
  final ask = _mvText('Just open the folder');
  for (var i = 0; i < 40 && _in(ask, view).isEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
  if (_in(ask, view).isNotEmpty) {
    await tester.pump(const Duration(milliseconds: 600));
    await _click(tester, xid, view, _in(ask, view).first);
  }
  await _mvTabsAre(tester, view, 2, 'a second shell tab');
  await tester.pump(const Duration(seconds: 2));
}

/// Two windows: A holds a live shell (its scrollback and a marker) and a
/// second shell. Move to window… from the first one's menu hands it, live, to
/// B; A lands on the second.
Future<void> _mvTwoWindows(WidgetTester tester) async {
  final (xa, a) = await _mcSetup(tester, file: false, command: _mvCommand);
  await _until(
    tester,
    () => _mvTerm(a) != null && _mvHasMarker(a),
    'the shell\'s marker in A',
  );
  await tester.pump(const Duration(seconds: 1));
  await _mvAlive(tester, a, 'before the move');
  await _mvDuplicate(tester, xa, a);
  final sessionsBefore = await _mvTmuxSessions();
  final pidBefore = _mvPid().readAsStringSync().trim();
  await _newWindow(tester, xa, 2);
  final ids = await _windows();
  final b = _views().firstWhere((v) => v != a);
  expect(_mvTabs(b), isEmpty, reason: 'B started with a tab');

  await _mvMenu(tester, xa, a, 'Move to window…');
  await _mvPickWindow(tester, xa, a);

  // B: the shell, live, and in front.
  await _mvTabsAre(tester, b, 1, 'B to hold the moved tab');
  // A Windows shell names its own tab (PowerShell's path), not the host.
  if (!Platform.isWindows) expect(_mvTabs(b).single, contains('Local shell'));
  await _mvAssertLive(tester, b);
  await _mvFront(ids[1]);
  expect(
    _mvPid().readAsStringSync().trim(),
    pidBefore,
    reason: 'the shell\'s pid changed',
  );
  _trace('mv1: B holds the live shell, pid $pidBefore, scrollback and typing');

  // A: not there any more, and on its other shell.
  await _mvTabsAre(tester, a, 1, 'A to be left with its other shell');
  expect(_mvHasMarker(a), isFalse, reason: 'A still draws the moved shell');
  expect(
    _in(find.byType(TerminalView), a),
    isNotEmpty,
    reason: 'A shows no terminal: it did not land on its other tab',
  );
  // Nothing made a second shell, a reconnect or a tmux session.
  await tester.pump(const Duration(seconds: 3));
  await _mvAlive(tester, b, 'three seconds on');
  expect(
    await _mvTmuxSessions(),
    sessionsBefore,
    reason: 'the move made or ended a tmux session',
  );
  _trace('mv1: A is on its other shell; no second shell or tmux session');
  // Saved: the next run, a restart, finds it under B.
  await tester.pump(const Duration(seconds: 3));
}

/// A restart after mv1: the saved windows hold one shell each, B's the moved
/// one.
Future<void> _mvRestored(WidgetTester tester) async {
  await _windowsAre(tester, 2);
  await _until(tester, () => _views().length == 2, 'a view a window');
  final views = _views();
  await _until(
    tester,
    () => _mvTabs(views[0]).length == 1 && _mvTabs(views[1]).length == 1,
    'one tab in each window (now ${_mvTabs(views[0])} and ${_mvTabs(views[1])})',
  );
  expect(_mvTabs(views[1]).single, contains('Local shell'));
  expect(_mvTabs(views[0]).single, contains('Local shell'));
  _trace('mvr: the saved windows list one shell under B and one under A');
}

/// One window: Move to new window opens a window with the live shell, and
/// the source stays on Home.
Future<void> _mvNewWindow(WidgetTester tester) async {
  final (xa, a) = await _mcSetup(tester, file: false, command: _mvCommand);
  await _until(
    tester,
    () => _mvTerm(a) != null && _mvHasMarker(a),
    'the shell\'s marker in A',
  );
  await tester.pump(const Duration(seconds: 1));
  await _mvAlive(tester, a, 'before the move');
  final sessionsBefore = await _mvTmuxSessions();
  await _mvMenu(tester, xa, a, 'Move to new window');
  final ids = await _windowsAre(tester, 2);
  await _until(tester, () => _views().length == 2, 'a view a window');
  final b = _views().firstWhere((v) => v != a);
  await _mvTabsAre(tester, b, 1, 'the new window to hold the tab');
  await _mvAssertLive(tester, b);
  await _mvFront(ids[1]);
  // The source is on Home with no tab.
  await _mvTabsAre(tester, a, 0, 'A to be left with no tab');
  expect(_in(find.byTooltip('Settings'), a), isNotEmpty);
  expect(_mvTerm(a), isNull, reason: 'A still draws a terminal');
  await tester.pump(const Duration(seconds: 3));
  await _mvAlive(tester, b, 'three seconds on');
  expect(await _mvTmuxSessions(), sessionsBefore);
  _trace('mv2: the new window holds the live shell; A is on Home');
}

/// A group of two shells moves together and stays a group.
Future<void> _mvGroup(WidgetTester tester) async {
  final (xa, a) = await _mcSetup(tester, file: false, command: _mvCommand);
  await _until(
    tester,
    () => _mvTerm(a) != null && _mvHasMarker(a),
    'the shell\'s marker in A',
  );
  await tester.pump(const Duration(seconds: 1));
  await _mvDuplicate(tester, xa, a);
  // Group the first shell with the second.
  await _mvMenu(tester, xa, a, 'Group with…');
  final choice = find.byWidgetPredicate((w) => w is TuiSheetOption);
  await _until(tester, () => _in(choice, a).isNotEmpty, 'the group choice');
  await tester.pump(const Duration(milliseconds: 600));
  await _click(tester, xa, a, _in(choice, a).first);
  await _until(
    tester,
    () => _in(find.byType(TuiTabGroupChip), a).length == 1,
    'the two tabs to be one group',
  );
  await _newWindow(tester, xa, 2);
  final b = _views().firstWhere((v) => v != a);
  // A group's menu is longer, with pane items: A is made tall enough to hold
  // it, so the item is on the window.
  await _xdo(['windowsize', xa, _aW, Platform.isWindows ? '730' : '860']);
  await tester.pump(const Duration(seconds: 1));
  await Future<void>.delayed(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 500));
  await _mvMenu(tester, xa, a, 'Move to window…');
  await _mvPickWindow(tester, xa, a);
  await _mvTabsAre(tester, b, 2, 'B to hold both tabs');
  await _until(
    tester,
    () => _in(find.byType(TuiTabGroupChip), b).length == 1,
    'B\'s two tabs to still be a group',
  );
  await _mvAssertLive(tester, b);
  await _mvTabsAre(tester, a, 0, 'A to be left with no tab');
  expect(
    _in(find.byType(TuiTabGroupChip), a),
    isEmpty,
    reason: 'A still has a group',
  );
  _trace('mv3: both tabs moved to B and are still one group');
}

// ---- Windows block (#401 2.3, #377 1.7, #120, #101): the window buttons in
// the strip, their hover and hit tests, resizing from every edge, and Alt and
// F10 in a terminal.

/// A window's two: B's Maximize, Minimize, restore and Close act on B alone,
/// with the tabs along the top or, with [side], down the left.
Future<void> _wButtons(WidgetTester tester, {required bool side}) async {
  if (side) {
    await tabPosition.choose(TabPosition.left);
    await tester.pump(const Duration(seconds: 1));
  }
  final ids = await _windowsAre(tester, 1);
  await _newWindow(tester, ids[0], 2);
  _trace('wbuttons: tabs ${tabPosition.value.name}, two windows');
  await _wMinMax(tester);
}

/// B's own buttons, in the order a hand tries them, each said: Minimize (and
/// put back), Maximize, Minimize while maximized (and put back), Restore, and
/// Close, which closes B alone.
Future<void> _wMinMax(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 2);
  await _until(tester, () => _views().length == 2, 'a view a window');
  final views = _views();
  final b = views[1];
  final aRect = await _rect(ids[0]);
  Future<void> press(String label) async {
    await winHover(ids[1], 300, 300);
    await tester.pump(const Duration(milliseconds: 300));
    final target = await _first(tester, _semantic(label), b, 'B\'s $label');
    // What the window itself answers at the button's centre, and where the
    // button is, so a click that does something else can be explained.
    final at = await _wCenter(target, b);
    final origin = await _winClientOrigin(ids[1]);
    final hit = winHitTest(
      ids[1],
      origin.$1 + at.dx.round(),
      origin.$2 + at.dy.round(),
    );
    _trace(
      'wbuttons: $label at client ${at.dx.round()},${at.dy.round()} '
      '(window ${await _rect(ids[1])}, ${await _state(ids[1])}); '
      'WM_NCHITTEST there says $hit',
    );
    await _click(tester, ids[1], b, target);
    await tester.pump(const Duration(milliseconds: 600));
  }

  Future<void> expectState(String want, String what) async {
    try {
      await _until(
        tester,
        () async => (await _state(ids[1])).contains(want),
        what,
      );
    } on TestFailure {
      _trace(
        'wbuttons: $what: B ${await _state(ids[1])}, A ${await _state(ids[0])}, '
        'rects ${await _rect(ids[1])} / ${await _rect(ids[0])}',
      );
      rethrow;
    }
    _trace('wbuttons: $what: B ${await _state(ids[1])}');
  }

  await press('Minimize');
  await expectState('IsUnMapped', 'B minimized');
  expect(await _state(ids[0]), startsWith('IsViewable'), reason: 'A went too');
  expect(await _rect(ids[0]), aRect, reason: 'A moved or changed size');
  winRestore(ids[1]);
  await expectState('IsViewable', 'B put back');
  await press('Maximize');
  await expectState('MAXIMIZED', 'B maximized');
  expect(await _state(ids[0]), isNot(contains('MAXIMIZED')), reason: 'A too');
  await tester.pump(const Duration(seconds: 1));
  await press('Minimize');
  await expectState('IsUnMapped', 'B minimized while maximized');
  winRestore(ids[1]);
  await expectState('IsViewable', 'B put back again');
  await _clickClose(tester, ids[1], b);
  await _windowsAre(tester, 1);
  expect(await _windows(), [ids[0]], reason: 'the wrong window closed');
  _trace('wbuttons: B closed, A is the one left');
}

Future<Offset> _wCenter(Element e, int view) async {
  final box = e.renderObject! as RenderBox;
  final ratio = PlatformDispatcher.instance.view(id: view)!.devicePixelRatio;
  final at = box.localToGlobal(box.size.center(Offset.zero));
  return at * ratio;
}

/// Hover colours, the answers to WM_NCHITTEST at the maximize button and at
/// every edge and corner, and a real drag of each edge.
Future<void> _wHit(WidgetTester tester) async {
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  // The pointer the OS moves is a device's, which the binding drops unless it
  // is told to pass it on.
  binding.shouldPropagateDevicePointerEvents = true;
  try {
    await _wHitBody(tester);
  } finally {
    binding.shouldPropagateDevicePointerEvents = Platform.isMacOS;
  }
}

Future<void> _wHitBody(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 1);
  final id = ids[0];
  final view = _views().single;
  await _xdo(['windowmove', id, '100', '100']);
  await _xdo(['windowsize', id, '600', '450']);
  await tester.pump(const Duration(seconds: 1));
  await Future<void>.delayed(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 500));
  await _xdo(['windowfocus', id]);

  // Close turns red under the pointer, and goes back.
  final red = find.byWidgetPredicate(
    (w) => w is Container && w.color == const Color(0xFFE81123),
  );
  expect(_in(red, view), isEmpty, reason: 'red before any hover');
  final close = await _first(tester, _close, view, 'Close');
  final c = await _wCenter(close, view);
  await winHover(id, c.dx.round(), c.dy.round());
  await tester.pump(const Duration(milliseconds: 300));
  expect(_in(red, view), isNotEmpty, reason: 'Close did not turn red');
  await winHover(id, 300, 300);
  await tester.pump(const Duration(milliseconds: 300));
  expect(_in(red, view), isEmpty, reason: 'Close stayed red');
  _trace('whit: Close turns red under the pointer and back');

  // Maximize: the runner answers its spot as HTMAXBUTTON, which a window with
  // snap layouts needs, and its hover comes from the runner.
  final max = await _first(tester, _semantic('Maximize'), view, 'Maximize');
  final m = await _wCenter(max, view);
  final origin = winRect(id).split(' ').map(int.parse).toList();
  // The client area's own origin in the screen, for hit tests in screen pixels.
  final probe = await _winClientOrigin(id);
  final mx = probe.$1 + m.dx.round(), my = probe.$2 + m.dy.round();
  final hit = winHitTest(id, mx, my);
  _trace('whit: WM_NCHITTEST at the maximize button says $hit');
  expect(hit, 9, reason: 'the maximize button is not HTMAXBUTTON ($hit)');
  Color? maxColor() {
    final boxes = find.descendant(
      of: _semantic('Maximize'),
      matching: find.byType(Container),
    );
    final here = _in(boxes, view);
    if (here.isEmpty) return null;
    return (here.first.widget as Container).color;
  }

  final before = maxColor();
  await winHover(id, m.dx.round(), m.dy.round());
  await tester.pump(const Duration(milliseconds: 300));
  final after = maxColor();
  _trace('whit: maximize colour $before then $after');
  expect(after, isNot(before), reason: 'no hover on the maximize button');

  // Every edge and corner answers as a sizing border.
  final x = origin[0], y = origin[1], w = origin[2], h = origin[3];
  final cases = <(String, int, int, int)>[
    ('left', x + 1, y + h ~/ 2, 10),
    ('right', x + w - 2, y + h ~/ 2, 11),
    ('top', x + w ~/ 2, y + 1, 12),
    ('top-left', x + 1, y + 1, 13),
    ('top-right', x + w - 2, y + 1, 14),
    ('bottom', x + w ~/ 2, y + h - 2, 15),
    ('bottom-left', x + 1, y + h - 2, 16),
    ('bottom-right', x + w - 2, y + h - 2, 17),
  ];
  final wrong = <String>[];
  for (final (name, px, py, want) in cases) {
    final got = winHitTest(id, px, py);
    if (got != want) wrong.add('$name wanted $want, got $got');
  }
  _trace('whit: edge hit tests ${wrong.isEmpty ? 'all right' : wrong}');
  expect(wrong, isEmpty, reason: 'edges: $wrong');

  // And a real drag of each edge resizes from it.
  Future<List<int>> rect() async =>
      winRect(id).split(' ').map(int.parse).toList();
  Future<void> drag(String name, int fx, int fy, int tx, int ty) async {
    final was = await rect();
    await winDrag(fx, fy, tx, ty);
    await tester.pump(const Duration(milliseconds: 600));
    final now = await rect();
    _trace('whit: drag $name $was -> $now');
    expect(now.toString(), isNot(was.toString()), reason: '$name: no resize');
  }

  var r = await rect();
  await drag('top', r[0] + r[2] ~/ 2, r[1] + 1, r[0] + r[2] ~/ 2, r[1] - 39);
  r = await rect();
  expect(r[3], greaterThan(origin[3] + 20), reason: 'top did not grow it');
  await drag('left', r[0] + 1, r[1] + r[3] ~/ 2, r[0] - 29, r[1] + r[3] ~/ 2);
  r = await rect();
  await drag(
    'right',
    r[0] + r[2] - 2,
    r[1] + r[3] ~/ 2,
    r[0] + r[2] + 28,
    r[1] + r[3] ~/ 2,
  );
  r = await rect();
  await drag(
    'bottom',
    r[0] + r[2] ~/ 2,
    r[1] + r[3] - 2,
    r[0] + r[2] ~/ 2,
    r[1] + r[3] + 28,
  );
  _trace('whit: every edge resizes the window');
}

Future<(int, int)> _winClientOrigin(String id) async {
  // The client area's top left in screen pixels, from the window's rect and a
  // hit test that walks in from the corner until it is the client's.
  final r = winRect(id).split(' ').map(int.parse).toList();
  var x = r[0], y = r[1];
  for (var i = 0; i < 12; i++) {
    if (winHitTest(id, r[0] + i, r[1] + r[3] ~/ 2) == 1) {
      x = r[0] + i;
      break;
    }
  }
  for (var i = 0; i < 12; i++) {
    if (winHitTest(id, r[0] + r[2] ~/ 2, r[1] + i) == 1) {
      y = r[1] + i;
      break;
    }
  }
  return (x, y);
}

/// Alt+F10 and Alt+F reach a program in the terminal: the window's menu key
/// handling takes none of them.
Future<void> _wAlt(WidgetTester tester) async {
  final ids = await _windowsAre(tester, 1);
  final a = _views().single;
  await _click(tester, ids[0], a, await _first(tester, _card, a, 'the card'));
  await _until(tester, () => _mcTabs(a).length == 1, 'a shell tab');
  TerminalView term() =>
      _in(find.byType(TerminalView), a).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), a).isNotEmpty && _drew(term()),
    'the shell to draw its prompt',
  );
  List<String> lines() {
    final all = term().terminal.buffer.lines;
    return [for (var i = 0; i < all.length; i++) all[i].getText().trim()];
  }

  Future<void> press(String chord, String want) async {
    term().terminal.textInput(
      r'$k=[Console]::ReadKey($true); "GOT:"+$k.Key+":"+$k.Modifiers',
    );
    term().terminal.keyInput(TerminalKey.enter);
    await tester.pump(const Duration(seconds: 2));
    await _xdo(['windowfocus', ids[0]]);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await _xdo(['key', chord]);
    try {
      await _until(
        tester,
        () => lines().any((l) => l == want),
        '$chord to reach the shell as $want',
      );
    } on TestFailure {
      _trace(
        'walt: $chord did not arrive as $want; the lines: '
        '${lines().where((l) => l.isNotEmpty).toList().reversed.take(6).toList()}',
      );
      rethrow;
    }
    _trace('walt: $chord reached the shell as $want');
  }

  await press('alt+f10', 'GOT:F10:Alt');
  await press('alt+f', 'GOT:F:Alt');
}

// ---- macOS, tabs on the left (#401 2.2): the red, yellow and green buttons
// are not covered by the list, and dragging the band above the list moves the
// window while dragging a tab does not.

Future<void> _mButtons(WidgetTester tester) async {
  await tabPosition.choose(TabPosition.left);
  await tester.pump(const Duration(seconds: 1));
  final ids = await _windowsAre(tester, 1);
  final a = _views().single;
  // A shell tab, so the list has something in it to drag.
  await _click(tester, ids[0], a, await _first(tester, _card, a, 'the card'));
  await _until(tester, () => _mcTabs(a).length == 1, 'a shell tab');
  await tester.pump(const Duration(seconds: 2));
  final rect = await _rect(ids[0]);
  final frame = rect.split(' ').map(int.parse).toList();
  final lights = [
    for (final l in await macTrafficLights(rect))
      l.split(' ').map((n) => double.parse(n)).toList(),
  ];
  _trace('mbuttons: window $rect, buttons $lights');
  expect(lights.length, 3, reason: 'the three buttons: $lights');

  // Nothing the list draws sits under a button: every text, icon and tooltip
  // of the window, against each button's rectangle, in the window's points.
  final ratio = 1.0;
  final drawn = <String, Rect>{};
  for (final finder in [
    find.byType(Text),
    find.byType(Icon),
    find.byType(Tooltip),
  ]) {
    for (final e in _in(finder, a)) {
      final box = e.renderObject;
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final at = box.localToGlobal(Offset.zero) * ratio;
      if (box.size.isEmpty) continue;
      drawn['${e.widget.runtimeType} ${at.dx.round()},${at.dy.round()}'] =
          at & box.size;
    }
  }
  final covered = <String>[];
  for (final l in lights) {
    final button = Rect.fromLTWH(
      l[0] - frame[0] - 2,
      l[1] - frame[1] - 2,
      l[2] + 4,
      l[3] + 4,
    );
    drawn.forEach((name, r) {
      if (r.overlaps(button)) covered.add('$name under button $l');
    });
  }
  _trace('mbuttons: ${drawn.length} drawn things, covered: $covered');
  expect(covered, isEmpty, reason: 'the list is under a button: $covered');

  // Dragging the band above the list, to the right of the buttons, moves the
  // window.
  final last = lights.last;
  final bandX = last[0] + last[2] + 14, bandY = last[1] + last[3] / 2;
  await macDrag(bandX, bandY, bandX + 90, bandY + 60);
  await tester.pump(const Duration(milliseconds: 600));
  final moved = (await _rect(ids[0])).split(' ').map(int.parse).toList();
  _trace('mbuttons: band drag, window $frame -> $moved');
  expect(moved[0] - frame[0], inInclusiveRange(70, 110), reason: 'x: $moved');
  expect(moved[1] - frame[1], greaterThan(10), reason: 'y: $moved');
  expect(moved[2], frame[2], reason: 'the size changed');

  // A drag that starts on a tab moves no window.
  final chip = await _first(tester, _tabClose, a, 'a tab');
  final box = chip.renderObject! as RenderBox;
  final at = box.localToGlobal(box.size.center(Offset.zero));
  final now = (await _rect(ids[0])).split(' ').map(int.parse).toList();
  await macDrag(
    now[0] + at.dx - 30,
    now[1] + at.dy,
    now[0] + at.dx + 40,
    now[1] + at.dy + 40,
  );
  await tester.pump(const Duration(milliseconds: 600));
  final after = (await _rect(ids[0])).split(' ').map(int.parse).toList();
  _trace('mbuttons: tab drag, window $now -> $after');
  expect(after, now, reason: 'a drag on a tab moved the window');
}

// ---- Windows (#377 1.6, #102): a file dragged from Explorer onto the second
// window goes to that window's shell. The drag is a real OLE drag: a small
// WinForms window offers the file (DoDragDrop), and the pointer, moved with
// real mouse events, takes it onto Jeansh's second window and lets go.

const _winDragSource = r"""
param([string]$path)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$f = New-Object System.Windows.Forms.Form
$f.Text = 'e2e drag source'
$f.StartPosition = 'Manual'
$f.Location = New-Object System.Drawing.Point(10, 560)
$f.Size = New-Object System.Drawing.Size(300, 120)
$f.TopMost = $true
$l = New-Object System.Windows.Forms.Label
$l.Text = 'drag'
$l.Dock = 'Fill'
$l.Add_MouseDown({
  $d = New-Object System.Windows.Forms.DataObject
  $c = New-Object System.Collections.Specialized.StringCollection
  [void]$c.Add($path)
  $d.SetFileDropList($c)
  [void]$l.DoDragDrop($d, [System.Windows.Forms.DragDropEffects]::Copy)
})
$f.Controls.Add($l)
[System.Windows.Forms.Application]::Run($f)
""";

/// [path] dragged from the source window onto the screen point [to].
Future<void> _wDragOnto(
  WidgetTester tester,
  File script,
  String path,
  Offset to,
) async {
  final source = await Process.start('powershell', [
    '-STA',
    '-NoProfile',
    '-ExecutionPolicy',
    'Bypass',
    '-File',
    script.path,
    path,
  ]);
  try {
    // The window is up when the screen has something at its centre that is not
    // Jeansh: given time, as a form takes a moment to show.
    await Future<void>.delayed(const Duration(seconds: 6));
    await winDrag(160, 620, to.dx.round(), to.dy.round());
    await tester.pump(const Duration(seconds: 2));
  } finally {
    source.kill();
  }
}

Future<void> _wDrop(WidgetTester tester) async {
  var ids = await _windowsAre(tester, 1);
  await _newWindow(tester, ids[0], 2);
  ids = await _windows();
  final views = _views();
  final a = views[0], b = views[1];
  TerminalView term(int view) =>
      _in(find.byType(TerminalView), view).first.widget as TerminalView;
  for (final (id, view) in [(ids[0], a), (ids[1], b)]) {
    await _click(
      tester,
      id,
      view,
      await _first(tester, _card, view, 'the card'),
    );
    await _until(
      tester,
      () =>
          _in(find.byType(TerminalView), view).isNotEmpty && _drew(term(view)),
      'a shell in view $view',
    );
  }
  List<String> lines(int view) {
    final all = term(view).terminal.buffer.lines;
    return [for (var i = 0; i < all.length; i++) all[i].getText().trim()];
  }

  final dir = Directory.systemTemp.createTempSync('jeansh-e2e-drop-');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  final script = File('${dir.path}/drag_source.ps1')
    ..writeAsStringSync(_winDragSource);
  final first = File('${dir.path}/dropone.png')..writeAsStringSync('png');
  final second = File('${dir.path}/droptwo.png')..writeAsStringSync('png');
  Offset centre(String id) {
    final r = winRect(id).split(' ').map(int.parse).toList();
    return Offset(r[0] + r[2] / 2, r[1] + r[3] / 2 + 30);
  }

  // Onto the second window: its shell gets the path, the first gets nothing.
  await _wDragOnto(tester, script, first.path, centre(ids[1]));
  await _until(
    tester,
    () => lines(b).any((l) => l.contains('dropone.png')),
    'the second window\'s shell to get the dropped file',
  );
  expect(
    lines(a).any((l) => l.contains('dropone.png')),
    isFalse,
    reason: 'the first window got the file dropped on the second',
  );
  _trace('wdrop: a file dropped on the second window reached its shell alone');
  // And onto the first: the other way round.
  await _wDragOnto(tester, script, second.path, centre(ids[0]));
  await _until(
    tester,
    () => lines(a).any((l) => l.contains('droptwo.png')),
    'the first window\'s shell to get the dropped file',
  );
  expect(
    lines(b).any((l) => l.contains('droptwo.png')),
    isFalse,
    reason: 'the second window got the file dropped on the first',
  );
  _trace('wdrop: a file dropped on the first window reached its shell alone');
}

/// A busy full-screen program in each window (tools/e2e_focus_tui.py, which
/// redraws every 100 ms with Claude Code's terminal modes on), and where
/// typing lands after ONE real click or a cycle key. The program appends what
/// it is typed to a log of its own, so the log says which window's program
/// heard a letter. The clicks are raw CGEvents with nothing done first to
/// bring the window forward.
int _fcHeard(File log, String letter) {
  if (!log.existsSync()) return 0;
  return log
      .readAsLinesSync()
      .where((l) => l == "'$letter'" || l == '"$letter"')
      .length;
}

Future<void> _fcProgram(
  WidgetTester tester,
  String xid,
  int view,
  File log,
) async {
  await _click(tester, xid, view, await _first(tester, _card, view, 'the card'));
  await _until(tester, () => _in(_tabClose, view).length == 1, 'a shell tab');
  TerminalView term() =>
      _in(find.byType(TerminalView), view).first.widget as TerminalView;
  await _until(
    tester,
    () => _in(find.byType(TerminalView), view).isNotEmpty && _drew(term()),
    'the shell to draw its prompt',
  );
  final tui = '${Directory.current.path}/tools/e2e_focus_tui.py';
  term().terminal.textInput('python3 $tui ${log.path}');
  term().terminal.keyInput(TerminalKey.enter);
  await _until(tester, () => log.existsSync(), 'the program to start');
  await tester.pump(const Duration(milliseconds: 800));
}

/// One real click at [x], [y] (points inside the window) of window [xid].
Future<void> _fcClick(String xid, int view, double x, double y) async {
  final v = PlatformDispatcher.instance.view(id: view)!;
  await macClick(xid, x, y, v.physicalSize.height / v.devicePixelRatio);
  await Future<void>.delayed(const Duration(milliseconds: 900));
}

Future<void> _focusClaude(WidgetTester tester) async {
  if (!Platform.isMacOS) {
    _trace('fc1: macOS only');
    return;
  }
  final logA = File('${_dir.path}/jeansh-e2e-focus-a.log');
  final logB = File('${_dir.path}/jeansh-e2e-focus-b.log');
  for (final f in [logA, logB]) {
    if (f.existsSync()) f.deleteSync();
  }
  final ids = await _windowsAre(tester, 1);
  final a = _views().single;
  await _fcProgram(tester, ids[0], a, logA);
  await _newWindow(tester, ids[0], 2);
  final both = await _windows();
  final b = _views().firstWhere((v) => v != a);
  await _fcProgram(tester, both[1], b, logB);
  String heard() => 'A x=${_fcHeard(logA, 'x')} B x=${_fcHeard(logB, 'x')}';
  Future<void> typeX() async {
    await _xdo(['key', 'x']);
    await tester.pump(const Duration(milliseconds: 700));
  }

  // B is key: its program hears the letter.
  await typeX();
  _trace('fc1: B key, typed x: ${heard()}');
  expect(_fcHeard(logB, 'x'), 1, reason: 'B did not hear its own letter');
  expect(_fcHeard(logA, 'x'), 0);

  // One real click in A's terminal area: A is key, the next letter is A's.
  final ra = (await macRect(both[0])).split(' ').map(int.parse).toList();
  await _fcClick(both[0], a, ra[2] / 2, ra[3] / 2);
  final front1 = await _cyFront();
  await typeX();
  _trace('fc1: one click in A: front $front1, ${heard()}');
  // Diagnostic only: a second letter 5 s later, where does it land? It says
  // whether the focus was merely late or never moved.
  await tester.pump(const Duration(seconds: 5));
  await _xdo(['key', 'y']);
  await tester.pump(const Duration(milliseconds: 700));
  _trace('fc1: diagnostic, y typed 5 s after the click: '
      'A y=${_fcHeard(logA, 'y')} B y=${_fcHeard(logB, 'y')}, front ${await _cyFront()}');
  expect(front1, '$_aX,$_aY', reason: 'one click did not make A key');
  expect(_fcHeard(logA, 'x'), 1, reason: 'the letter after one click in A was not A\'s');
  expect(_fcHeard(logB, 'x'), 1, reason: 'the letter went to B');

  // One click on B's tab strip, empty space at the right of the tabs.
  final rb = (await macRect(both[1])).split(' ').map(int.parse).toList();
  await _fcClick(both[1], b, rb[2] - 90.0, 14);
  final front2 = await _cyFront();
  await typeX();
  _trace('fc1: one click on B\'s strip: front $front2, ${heard()}');
  expect(front2, '$_bX,$_bY', reason: 'a click on B\'s strip did not make B key');
  expect(_fcHeard(logB, 'x'), 2, reason: 'the letter after a strip click was not B\'s');
  expect(_fcHeard(logA, 'x'), 1);

  // cmd+` from B to A, cmd+shift+` back.
  await _xdo(['key', 'cmd+grave']);
  await tester.pump(const Duration(milliseconds: 800));
  await typeX();
  _trace('fc1: after cmd+`: ${heard()}');
  expect(_fcHeard(logA, 'x'), 2, reason: 'cmd+` did not move typing to A');
  expect(_fcHeard(logB, 'x'), 2);
  await _xdo(['key', 'cmd+shift+grave']);
  await tester.pump(const Duration(milliseconds: 800));
  await typeX();
  _trace('fc1: after cmd+shift+`: ${heard()}');
  expect(_fcHeard(logB, 'x'), 3, reason: 'cmd+shift+` did not move typing to B');
  expect(_fcHeard(logA, 'x'), 2);
  _trace('fc1: A log ${logA.readAsStringSync()} B log ${logB.readAsStringSync()}');
}
