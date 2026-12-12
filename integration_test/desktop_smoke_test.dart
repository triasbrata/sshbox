// The desktop build, driven on the real desktop embedder.
//
// Everything under test/ runs through `flutter test`, which reports Android —
// so `isDesktop` is false there and desktop_test.dart has to fake the platform
// with debugDefaultTargetPlatformOverride. Nothing under test/ has ever loaded
// the GTK, Win32 or Cocoa embedder, the real plugins, or a real window. These
// do, which is the only reason they are worth their minutes.
//
// Native and headless on each platform, which is what the user asked for:
//
//   Linux    xvfb-run -a dbus-run-session -- flutter test integration_test -d linux
//   Windows  flutter test integration_test -d windows   (in a runner session)
//   macOS    flutter test integration_test -d macos     (in a runner session)
//
// Only Linux is headless in the strict sense — a virtual framebuffer, no
// display at all. On Windows and macOS there is a window; it is simply that
// nobody is looking at it. tools/e2e_desktop.sh picks the right one.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart'
    show
        DropdownButton,
        IconButton,
        Icons,
        InkWell,
        ListTile,
        TextField,
        Tooltip;
import 'package:flutter/rendering.dart'
    show OffsetLayer, RenderParagraph, SemanticsBinding;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sshbox/main.dart' as app;
import 'package:sshbox/src/ui/toast.dart' show shownToasts;
import 'package:sshbox/src/chat/claude_chat.dart' show ChatNotice, ChatSaid;
import 'package:sshbox/src/data/draft_store.dart' show DraftStore;
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/known_host_store.dart' show KnownHostStore;
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/files/file_browser.dart'
    show FileBrowser, RemoteEntry, RemoteEntryKind;
import 'package:sshbox/src/files/local_file_browser.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:sshbox/src/ui/file_browser_page.dart' show FileBrowserPage;
import 'package:sshbox/src/ui/pane_chrome.dart' show PaneChrome;
import 'package:sshbox/src/files/html_site.dart' show HtmlSite;
import 'package:sshbox/src/ui/web_page.dart' show WebPage;
import 'package:sshbox/src/session/session_manager.dart' show LiveSession;
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/key_bar.dart'
    show KeyBarController, TerminalKeyBar;
import 'package:sshbox/src/ui/terminal_page.dart' show TerminalPage;
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/ui/chat_page.dart' show ChatPage, ContextGauge;
import 'package:sshbox/src/files/transfers.dart'
    show Transfer, TransferState, transfers;
import 'package:sshbox/src/platform.dart';
import 'package:sshbox/src/telemetry/app_log.dart' show appLog;
import 'package:sshbox/src/telemetry/input_log.dart' show inputLog;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/update/updater.dart'
    show Updater, downloadsFolder, updateAvailable, updateHost, updatePlatform;
import 'package:sshbox/src/ui/file_download.dart'
    show downloadFile, openDownload;
import 'package:sshbox/src/ui/file_editor_page.dart' show FileEditorPage;
import 'package:sshbox/src/agent/agent_ensure.dart' show ensureAgent;
import 'package:sshbox/src/agent/agent_install.dart'
    show AgentInstall, AgentStatus, agentConsent, agentTrustKey;
import 'package:sshbox/src/ui/tabs_shell.dart' show TabsShell;
import 'package:sshbox/src/ui/agent/agent_shell.dart' show AgentWorkspaceView;
import 'package:sshbox/src/ui/agent_window.dart' show AgentWindowPage;
import 'package:sshbox/src/ui/duplicate_tab.dart'
    show DuplicateTabMode, duplicateTab, duplicateTrust;
import 'package:sshbox/src/ui/git_diff_page.dart' show GitDiffPage;
import 'package:sshbox/src/ui/markdown_rich_editor.dart'
    show MarkdownRichEditor;
import 'package:sshbox/src/ui/mermaid_canvas.dart' show MermaidCanvas;
import 'package:sshbox/src/ui/mermaid_view.dart' show MermaidBlock, MermaidView;
import 'package:sshbox/src/ui/termul/tui_chat.dart'
    show TuiChatBubble, TuiChatSessionList;
import 'package:sshbox/src/ui/termul/tui_checkbox.dart' show TuiCheckbox;
import 'package:sshbox/src/ui/termul/tui_toast.dart' show TuiToastCard;
import 'package:sshbox/src/ui/termul/tui_code_editor.dart' show TuiFindBar;
import 'package:sshbox/src/ui/termul/tui_dialog.dart' show TuiDialog;
import 'package:sshbox/src/ui/settings_index.dart' show settingsSection;
import 'package:sshbox/src/ui/termul/termul_theme.dart' show TermulThemeData;
import 'package:sshbox/src/ui/termul/tui_input.dart' show TuiInput;
import 'package:sshbox/src/ui/termul/tui_side_list.dart' show TuiSideList;
import 'package:sshbox/src/ui/settings_page.dart'
    show
        SettingsPage,
        ClipboardWrite,
        clipboardWrite,
        localOpenCommand,
        closeKeepsTmux,
        localTmux,
        tmuxSessionLimit,
        maxFontSize,
        terminalFonts,
        terminalSettings;
import 'package:sshbox/src/ui/termul/tui_slider.dart' show TuiSlider;
import 'package:sshbox/src/ui/termul/tui_button.dart' show TuiButton;
import 'package:sshbox/src/ui/termul/tui_switch.dart' show TuiSwitch;
import 'package:sshbox/src/ui/text_size.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor, CodeLineSelection;
import 'package:xterm2/xterm.dart';
import 'package:sshbox/src/security/app_lock.dart' show appLock;

import 'package:sshbox/src/ui/connect_sheet.dart' show AuthPromptForm;

import 'win_desk.dart' show winRect, winWindows;
import 'win_ole_drag.dart';

/// Where [_shot] writes, from `--dart-define=JEANSH_SHOTS=folder`; empty, as
/// on CI, writes nothing.
const _shots = String.fromEnvironment('JEANSH_SHOTS');

/// The window as drawn, as [name].png in [_shots], for a person to look at.
Future<void> _shot(WidgetTester tester, String name) async {
  if (_shots.isEmpty) return;
  await tester.pumpAndSettle();
  final view = tester.binding.renderViews.first;
  final layer = view.debugLayer! as OffsetLayer;
  final image = await layer.toImage(Offset.zero & view.paintBounds.size);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  await Directory(_shots).create(recursive: true);
  await File('$_shots/$name.png').writeAsBytes(png!.buffer.asUint8List());
}

/// The stand-in Claude where the chat's finder looks, taken away after: see
/// the chat tests, which skip where this machine has a Claude of its own.
void _standInClaudeFor([String script = _standInClaude]) {
  final home = Platform.environment['HOME']!;
  final standIn = File('$home/.local/bin/claude');
  final config = Directory('$home/.claude');
  final hadConfig = config.existsSync();
  final hadBin = standIn.parent.existsSync();
  standIn.parent.createSync(recursive: true);
  standIn.writeAsStringSync(script);
  Process.runSync('chmod', ['755', standIn.path]);
  addTearDown(() {
    if (standIn.readAsStringSync() == script) standIn.deleteSync();
    if (!hadBin) standIn.parent.deleteSync(recursive: true);
    // A chat that never started a session wrote nothing there.
    final ours = hadConfig
        ? Directory('${config.path}/projects/jeansh-e2e')
        : config;
    if (ours.existsSync()) ours.deleteSync(recursive: true);
  });
}

/// The chat's composer.
final _composer = find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.prefixText == '❯ ',
);

/// The stand-in's answer.
final _answer = find.textContaining(
  'Echo from the stand-in',
  findRichText: true,
);

/// A Local shell's chat opened, a message sent, and the stand-in's answer in.
Future<void> _chatAnswered(WidgetTester tester) async {
  await _localShell(tester);
  await tester.tap(find.byTooltip('Chat with Claude'));
  await _until(
    tester,
    () => _composer.evaluate().isNotEmpty,
    'the chat tab to open, its version check passed',
  );
  await tester.enterText(_composer, 'hello from the e2e');
  await tester.pump();
  await tester.tap(find.byTooltip('Send'));
  await _until(
    tester,
    () => _answer.evaluate().isNotEmpty,
    "the stand-in's answer in the chat",
    timeout: const Duration(seconds: 40),
  );
}

/// pumpAndSettle's first argument is the length of each step it pumps, not
/// a limit: given 5 s it pumped two steps of 5 s whatever the screen did, 10 s
/// at the start of every test. A step is a frame or so.
const _settleStep = Duration(milliseconds: 100);

/// Home, from a cold start, settled.
///
/// A generous settle: this is a real app doing real work at launch — reading
/// preferences off disk, asking the keychain, starting notifications — not a
/// widget tree pumped in memory.
Future<void> _launch(WidgetTester tester) =>
    _timed('launch', () => _launchTimed(tester));

Future<void> _launchTimed(WidgetTester tester) async {
  await app.main();
  // A fresh install opens on the redesign's first-run slides, which animate,
  // so nothing settles until they are skipped; main has none and opens on
  // Home. Waited for rather than settled, for either.
  final skip = _label('Skip');
  await _until(
    tester,
    () =>
        skip.evaluate().isNotEmpty ||
        find.byTooltip('Settings').evaluate().isNotEmpty,
    'Home, or the first-run slides',
  );
  if (skip.evaluate().isNotEmpty) await tester.tap(skip.first);
  await tester.pumpAndSettle(_settleStep);
}

/// Pumps until [done] says so, failing with [what] after [timeout]. A live
/// terminal never settles — its cursor blinks — so pumpAndSettle cannot wait
/// on one.
Future<void> _until(
  WidgetTester tester,
  FutureOr<bool> Function() done,
  String what, {
  Duration timeout = const Duration(seconds: 20),
}) => _timed('until', () => _untilTimed(tester, done, what, timeout: timeout));

/// Taps [finder] once it is drawn inside the window: the files drawer slides
/// in from the right, and its rows exist before they are on the screen.
Future<void> _tapInWindow(
  WidgetTester tester,
  Finder finder,
  String what,
) async {
  final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
  await _until(
    tester,
    () => finder.evaluate().isNotEmpty && tester.getCenter(finder).dx < width,
    '$what to slide into the window',
  );
  await tester.tap(finder);
}

Future<void> _untilTimed(
  WidgetTester tester,
  FutureOr<bool> Function() done,
  String what, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final end = DateTime.now().add(timeout);
  while (!await done()) {
    if (DateTime.now().isAfter(end)) {
      // What the screen showed instead: its labels and its buttons' tooltips,
      // the app's own words. A terminal's text is painted, not a widget, so
      // none of it is here.
      String words<T extends Widget>(String? Function(T) of) => find
          .byType(T)
          .evaluate()
          .map((e) => of(e.widget as T))
          .whereType<String>()
          .take(60)
          .join(' | ');
      debugPrint(
        'On screen: ${words<Text>((t) => t.data ?? t.textSpan?.toPlainText())}',
      );
      debugPrint('Buttons: ${words<Tooltip>((t) => t.message)}');
      fail('Gave up waiting for $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await tester.pump();
  }
}

/// A Local shell opened from its card, holding focus, ready to be typed into.
///
/// A plain login shell unless [tmux]: tmux between a program and Jeansh
/// answers or drops some sequences itself, which would make the other tests
/// ones of tmux. Saved, not only set, so a later launch reads the same — held
/// in memory alone, the next launch read tmux on again. The run's data folder
/// is its own (tools/e2e_desktop.sh), so nothing of this machine's is changed.
Future<TerminalView> _localShell(
  WidgetTester tester, {
  bool tmux = false,
}) async {
  await localTmux.choose(on: tmux);
  // Whatever a test before this one left open, had it failed before closing
  // its tabs, goes first, so one failure does not become the next test's.
  await _closeTabs(tester);
  // The card, not a tab of the same name brought back from a run before.
  await tester.tap(_homeCard('Local shell'));
  // Ready once a terminal holds focus and its shell has drawn a prompt: typed
  // before that, a command can reach a terminal with no shell behind it yet.
  // The focused one, where a tab shows several panes; looked up afresh each
  // time, since a restored tab gets a new terminal as it reconnects.
  TerminalView? view() => find
      .byType(TerminalView)
      .evaluate()
      .map((element) => element.widget as TerminalView)
      .where((each) => each.focusNode?.hasFocus ?? false)
      .firstOrNull;
  try {
    await _until(
      tester,
      () {
        final shown = view();
        return shown != null && _text(shown).isNotEmpty;
      },
      'the Local shell to open, take focus and draw its prompt',
      // A first PowerShell on a fresh Windows runner took past 20 s to
      // draw its prompt in v1.0.114's gate; the shells after it were quick.
      timeout: Duration(seconds: Platform.isWindows ? 60 : 20),
    );
  } on TestFailure {
    // What there is instead: which terminals, where, and what is on screen.
    for (final element
        in find.byType(TerminalView, skipOffstage: false).evaluate()) {
      final each = element.widget as TerminalView;
      final onstage = find.byWidget(each).evaluate().isNotEmpty;
      debugPrint(
        'terminal ${onstage ? 'on screen' : 'offstage'}, '
        'focused ${each.focusNode?.hasFocus}, '
        'lines with text ${_text(each).length}',
      );
    }
    rethrow;
  }
  return view()!;
}

/// Pids of the processes whose command line holds [tag], the e2e's own marker.
Future<List<int>> dupPids(String tag) async {
  final found = await Process.run('pgrep', ['-f', '--', '--flag-$tag']);
  return '${found.stdout}'
      .split('\n')
      .map((l) => int.tryParse(l.trim()))
      .whereType<int>()
      .toList()
    ..sort();
}

/// A process's own working folder, as the OS says it.
Future<String> dupCwd(int pid) async {
  if (Platform.isLinux) {
    // A process of the sshd's throwaway user: its cwd link is its own to
    // read, so the runner's passwordless sudo reads it.
    final out = await Process.run('sudo', ['-n', 'readlink', '-f', '/proc/$pid/cwd']);
    if (out.exitCode == 0 && '${out.stdout}'.trim().isNotEmpty) {
      return '${out.stdout}'.trim();
    }
    return Link('/proc/$pid/cwd').resolveSymbolicLinksSync();
  }
  final out = await Process.run('lsof', [
    '-a',
    '-p',
    '$pid',
    '-d',
    'cwd',
    '-Fn',
  ]);
  return '${out.stdout}'
      .split('\n')
      .firstWhere((l) => l.startsWith('n'), orElse: () => 'n')
      .substring(1);
}

/// A process's whole command line.
Future<String> dupArgs(int pid) async =>
    '${(await Process.run('ps', ['-o', 'args=', '-p', '$pid'])).stdout}'.trim();

/// The lines [view] shows that hold anything.
List<String> _text(TerminalView view) {
  final lines = view.terminal.buffer.lines;
  return [
    for (var i = 0; i < lines.length; i++)
      if (lines[i].getText().trim().isNotEmpty) lines[i].getText(),
  ];
}

/// Runs [command] in [view]'s shell: what a key press ends in, typed where
/// the keyboard would type it.
void _run(TerminalView view, String command) {
  view.terminal.textInput(command);
  view.terminal.keyInput(TerminalKey.enter);
}

/// A folder of the test's own under /tmp, with a short name: a Mac's temp
/// folder is long enough to wrap a printed path across two rows.
Directory _shortScratch() {
  final dir = Directory('/tmp').createTempSync('je-');
  addTearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  return dir;
}

/// A folder of the test's own, gone after it. The Local shell runs on this
/// machine, so a test reads what a program left there straight off the disk.
Directory _scratch() {
  final dir = Directory.systemTemp.createTempSync('jeansh-e2e-');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

/// Text reading [text] in any case: the redesign's buttons draw their labels
/// in capitals, and main's as written.
Finder _label(String text) => find.byWidgetPredicate(
  (w) =>
      w is Text &&
      (w.data ?? w.textSpan?.toPlainText())?.toLowerCase() ==
          text.toLowerCase(),
);

/// Widgets whose type is named one of [names], generics and all: main's
/// Material widget beside the redesign's termul one, found by name so this
/// file builds on both.
Finder _kind(String a, String b) => find.byWidgetPredicate((w) {
  final type = '${w.runtimeType}';
  return type == a || type == b;
});

/// Home's own card or row for [title], not a tab of the same name: a Card on
/// main, a HomeRow in the redesign.
Finder _homeCard(String title) =>
    find.ancestor(of: find.text(title), matching: _kind('Card', 'HomeRow'));

/// Text on screen containing [part], whatever its case, in a Text or a RichText.
Finder _textHas(String part) => find.byWidgetPredicate((w) {
  final text = w is Text
      ? (w.data ?? w.textSpan?.toPlainText())
      : w is RichText
      ? w.text.toPlainText()
      : null;
  return text != null && text.toLowerCase().contains(part.toLowerCase());
});

/// A TuiSwitch tapped at its toggle: the right end of its first row. The
/// middle of the widget is its hint, which takes no tap.
Future<void> _tapSwitch(WidgetTester tester, Finder switchFinder) async {
  await tester.ensureVisible(switchFinder);
  await tester.pump(const Duration(milliseconds: 800));
  await tester.tapAt(tester.getTopRight(switchFinder) + const Offset(-30, 22));
  await tester.pump(const Duration(milliseconds: 600));
}

/// Waits until no list on screen is scrolling: a Scrollable still moving
/// ignores the pointer, so a tap made meanwhile hits nothing.
Future<void> _scrollsStill(WidgetTester tester) => _until(
  tester,
  () => find
      .byType(Scrollable)
      .evaluate()
      .map((e) => (e as StatefulElement).state as ScrollableState)
      .every((s) => !s.position.isScrollingNotifier.value),
  'the lists to stop scrolling',
);

/// Picks [item] from a menu once it has finished opening. A menu grows open,
/// and its items are built before they can be hit: tapped as soon as one is
/// built, the tap can land on the barrier beside a clipped item, which shuts
/// the menu and does nothing — a test that passed or failed on the machine's
/// speed.
Future<void> _pick(WidgetTester tester, String item) async {
  await _until(
    tester,
    () => _label(item).evaluate().isNotEmpty,
    'the menu to offer $item',
  );
  await tester.pump(const Duration(milliseconds: 600));
  // A pane's menu is taller than a small window, and scrolls.
  await tester.ensureVisible(_label(item));
  await tester.pump();
  await tester.tap(_label(item));
}

/// Settings, opened from Home and slid all the way in. Scrolled sooner, a
/// drag lands on what Home still shows beneath it — its tab strip is a list
/// too, and first in the tree.
///
/// A wide window opens the section last used, so [section] is set first: the
/// settings a test goes for are in it as soon as the page is up.
Future<void> _settings(
  WidgetTester tester, [
  String section = 'terminal',
]) async {
  await settingsSection.choose(section);
  await tester.tap(find.byTooltip('Settings'));
  // Waited for, not assumed after a fixed time: on 22.04's runner Settings
  // was not on screen yet 600 ms after the tap.
  await _until(
    tester,
    () => find.byType(SettingsPage).evaluate().isNotEmpty,
    'Settings to open',
  );
  await tester.pump(const Duration(milliseconds: 600));
}

/// The scroll of one Settings section, which the page holds apart from its
/// list of sections.
Finder _settingsScroll(String section) => find
    .descendant(
      of: find.byKey(ValueKey('settings-scroll:$section')),
      matching: find.byType(Scrollable),
    )
    .first;

/// Back from Settings to Home, and Settings all the way gone. Home's card is
/// found while Settings is still sliding out over it, and a tap on it then
/// lands on the page leaving — a Mac run opened no shell that way.
Future<void> _backHome(WidgetTester tester) async {
  // An AppBar's BackButton on main, its tooltip Back; the redesign's ← BACK,
  // which has no tooltip and is named Back for accessibility instead.
  final material = find.byTooltip('Back');
  await tester.tap(
    material.evaluate().isNotEmpty
        ? material.last
        : find.bySemanticsLabel('Back').last,
  );
  await _until(
    tester,
    () => _homeCard('Local shell').evaluate().isNotEmpty,
    'Home again',
  );
  await tester.pump(const Duration(milliseconds: 600));
}

/// Closes every tab, so the next test's launch brings none back. A Local tab
/// left open is saved and restored at the next launch, and that restore
/// lands whenever it lands — before or after the next test taps the card or
/// counts its tabs — which made a test pass or fail by timing alone.
Future<void> _closeTabs(WidgetTester tester) async {
  final close = find.byWidgetPredicate(
    (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
  );
  // Capped, so a "Close …" that closes nothing cannot hold the run.
  for (var i = 0; i < 20 && close.evaluate().isNotEmpty; i++) {
    await tester.tap(close.first);
    await tester.pump(const Duration(milliseconds: 300));
  }
}

/// Shows chat's sessions so [row] can be found: already there in a wide
/// window's sidebar, else in the drawer, which an empty tab's own button
/// opens and, once a session is picked, the ⋮ menu's "Sessions on this
/// host". The composer has no sessions button of its own any more.
/// The « at the head of a wide window's sessions list, a termul glyph named
/// by its semantics rather than a tooltip.
final _collapse = find.byWidgetPredicate(
  (w) => w is Semantics && w.properties.label == 'Collapse the sessions',
);

Future<void> _showSessions(WidgetTester tester, Finder row) async {
  final settings = find.byTooltip('Chat settings');
  await _until(
    tester,
    () => row.evaluate().isNotEmpty || settings.evaluate().isNotEmpty,
    'the sessions, or the chat that shows them',
  );
  // A wide window's sidebar, perhaps still loading: [row] is waited for there.
  await tester.pump(const Duration(milliseconds: 500));
  if (row.evaluate().isNotEmpty ||
      find.byType(TuiChatSessionList).evaluate().isNotEmpty) {
    return;
  }
  final button = find.text('Sessions on this host');
  if (button.evaluate().isEmpty) {
    await tester.tap(settings);
    await tester.pumpAndSettle();
  }
  await tester.tap(button.last);
  await tester.pumpAndSettle();
}

Future<String?> _clipboard() async =>
    (await Clipboard.getData(Clipboard.kTextPlain))?.text;

/// A program in [view]'s shell that asks for bracketed paste, or turns it
/// off, and keeps every byte it reads until it is asked what it got: what a
/// paste or a drop really sends, which the prompt's own drawing of it hides.
Future<_Recording> _record(
  WidgetTester tester,
  TerminalView view, {
  required bool bracketed,
  bool mouse = false,
}) async {
  final dir = _scratch();
  final got = File('${dir.path}/got');
  final ready = File('${dir.path}/ready');
  final stop = File('${dir.path}/stop');
  final done = 'recorded-${dir.path.hashCode}';
  final script = File('${dir.path}/record.sh')
    ..writeAsStringSync(
      "printf '\\033[?2004${bracketed ? 'h' : 'l'}'\n"
      // Every mouse mode, in SGR, as Claude Code's fullscreen view asks.
      "${mouse ? r"printf '\033[?1000h\033[?1002h\033[?1003h\033[?1006h'" : ':'}\n"
      'stty raw -echo\n'
      'touch ${ready.path}\n'
      // From the terminal by name: a background job of a non-interactive sh
      // reads /dev/null otherwise.
      'dd bs=1 of=${got.path} </dev/tty 2>/dev/null &\n'
      'while [ ! -e ${stop.path} ]; do sleep 0.2; done\n'
      'kill \$! 2>/dev/null\n'
      'stty sane\n'
      "printf '\\033[?1006l\\033[?1003l\\033[?1002l\\033[?1000l\\033[?2004l'\n"
      'echo $done\n',
    );
  _run(view, 'sh ${script.path}');
  await _until(tester, ready.existsSync, 'the program to start reading');
  await tester.pump(const Duration(milliseconds: 300));
  return _Recording(tester, view, got, stop, done);
}

class _Recording {
  _Recording(this._tester, this._view, this._got, this._stop, this._done);

  final WidgetTester _tester;
  final TerminalView _view;
  final File _got;
  final File _stop;
  final String _done;

  /// What the program read, once [length] bytes are in or they have stopped
  /// coming for a second — so fewer than expected still reach the caller's
  /// comparison, which says what did come — and the program ended.
  Future<String> bytes(String what, {int? length}) async {
    var last = -1;
    var still = DateTime.now();
    await _until(_tester, () {
      final now = _got.existsSync() ? _got.lengthSync() : 0;
      if (length != null && now >= length) return true;
      if (now != last) {
        last = now;
        still = DateTime.now();
        return false;
      }
      return now > 0 &&
          DateTime.now().difference(still) > const Duration(seconds: 1);
    }, what);
    _stop.createSync();
    await _until(
      _tester,
      () => _text(_view).any((line) => line.contains(_done)),
      'the recording program to end',
    );
    return utf8.decode(_got.readAsBytesSync(), allowMalformed: true);
  }
}

/// xdotool, which drives this run's own Xvfb display as a person would.
Future<String> _xdo(List<String> args) async {
  final result = await Process.run('xdotool', args);
  expect(result.exitCode, 0, reason: 'xdotool $args: ${result.stderr}');
  return '${result.stdout}'.trim();
}

/// Jeansh's window on the display.
///
/// Looked for again, for up to 5 s, when a search finds nothing or fails:
/// xdotool walks every window on the display, and one that goes while it
/// walks makes the search exit 1 with the app's own window mapped all along.
/// The rail test met it after the sidebar folded (tag run 38503185765).
Future<String> _window() async {
  const args = ['search', '--onlyvisible', '--name', r'^Jeansh$'];
  late ProcessResult last;
  for (var tries = 0; tries < 20; tries++) {
    if (tries > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    last = await Process.run('xdotool', args);
    final id = '${last.stdout}'.trim().split('\n').first;
    if (last.exitCode == 0 && id.isNotEmpty) {
      if (tries > 0) debugPrint('xdotool found the window at try ${tries + 1}');
      return id;
    }
  }
  fail('xdotool $args, 20 tries: exit ${last.exitCode} ${last.stderr}');
}

/// Escape as a keyboard sends it: on Linux a real key, through X and GTK to
/// the embedder, which is how a menu is shut.
///
/// A menu it shuts is gone only once its closing animation has run, and this
/// binding draws a frame only when pumped: one pump after the key is the
/// animation's first tick, the menu still fully drawn. So a check that it
/// closed waits for it with [_until], as the one after this does — a single
/// pump read an open menu that had already been popped (run 35782032581).
Future<void> _escape(WidgetTester tester) async {
  if (Platform.isLinux) {
    await _xdo(['windowfocus', '--sync', await _window()]);
    await _xdo(['key', 'Escape']);
  } else {
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  }
  await tester.pump(const Duration(milliseconds: 600));
}

/// A GTK window offering files for a drag, as a file manager does, put
/// below Jeansh's window, which fills the top 720 rows of the 1280x900
/// display tools/e2e_desktop.sh gives the run.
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

/// Drags [path], and [more] with it, from [_dragSource] onto the middle of
/// Jeansh's window — the terminal of the tab showing — with the X pointer,
/// as a hand would.
Future<void> _drag(
  WidgetTester tester,
  String path,
  Directory dir, {
  List<String> more = const [],
}) async {
  if (Platform.isMacOS) {
    await _dragMac(tester, path, dir, more: more);
    return;
  }
  if (Platform.isWindows) {
    // Explorer's drag: an OLE source, then the pointer onto the middle of the
    // terminal showing, in screen pixels.
    final r = winRect(winWindows().first).split(' ').map(int.parse).toList();
    final ratio = tester.view.devicePixelRatio;
    final at = tester.getCenter(find.byType(TerminalView).first);
    await winOleDrag(
      dir,
      path,
      (r[0] + at.dx * ratio).round(),
      (r[1] + at.dy * ratio).round(),
    );
    await tester.pump(const Duration(milliseconds: 800));
    return;
  }
  final source = File('${dir.path}/drag_source.py')
    ..writeAsStringSync(_dragSource);
  final process = await Process.start('python3', [source.path, path, ...more]);
  try {
    Future<void> xdo(List<String> args) async {
      final result = await Process.run('xdotool', args);
      expect(result.exitCode, 0, reason: 'xdotool $args: ${result.stderr}');
    }

    await xdo([
      'search',
      '--sync',
      '--onlyvisible',
      '--name',
      r'^e2e drag source$',
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await xdo(['mousemove', '100', '810']);
    await xdo(['mousedown', '1']);
    for (final (x, y) in [
      (110, 805),
      (130, 790),
      (300, 650),
      (500, 500),
      (640, 400),
      (645, 405),
    ]) {
      await xdo(['mousemove', '$x', '$y']);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await tester.pump();
    }
    await xdo(['mouseup', '1']);
    await tester.pump(const Duration(milliseconds: 500));
  } finally {
    process.kill();
  }
}

/// A Mac file manager's drag, in one Swift process: a small window offering
/// the files (an NSDraggingSource, as Finder is), and, a moment after it is
/// up, CoreGraphics events — pointer to the window, button down, a drag in
/// steps onto the point in Jeansh's window it was given, button up.
const _macDragSource = r"""
import AppKit
import CoreGraphics

let args = CommandLine.arguments
let pid = pid_t(args[1])!
let viewX = Double(args[2])!
let viewY = Double(args[3])!
let viewHeight = Double(args[4])!
let urls = args.dropFirst(5).map { URL(fileURLWithPath: $0) }

final class Source: NSView, NSDraggingSource {
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { .copy }
  override func mouseDown(with event: NSEvent) {
    let items = urls.map { url -> NSDraggingItem in
      let item = NSDraggingItem(pasteboardWriter: url as NSURL)
      item.setDraggingFrame(NSRect(x: 0, y: 0, width: 40, height: 40), contents: nil)
      return item
    }
    beginDraggingSession(with: items, event: event, source: self)
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(
  contentRect: NSRect(x: 20, y: 20, width: 220, height: 80), styleMask: [.titled],
  backing: .buffered, defer: false)
window.title = "e2e drag source"
window.contentView = Source(frame: NSRect(x: 0, y: 0, width: 220, height: 80))
window.level = .floating
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

func post(_ type: CGEventType, _ at: CGPoint) {
  let e = CGEvent(
    mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left)!
  e.post(tap: .cghidEventTap)
  usleep(30_000)
}

DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
  let screen = NSScreen.main!.frame.height
  let f = window.frame
  let from = CGPoint(x: f.midX, y: screen - f.midY)
  let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
  guard let target = list.first(where: {
    ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
  }), let bounds = CGRect(dictionaryRepresentation: target[kCGWindowBounds as String] as! CFDictionary)
  else { print("no Jeansh window"); exit(1) }
  let to = CGPoint(x: bounds.minX + viewX, y: bounds.maxY - viewHeight + viewY)
  post(.mouseMoved, from)
  usleep(300_000)
  post(.leftMouseDown, from)
  usleep(200_000)
  for i in 1...20 {
    let t = Double(i) / 20
    post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
    usleep(50_000)
  }
  usleep(400_000)
  post(.leftMouseUp, to)
  usleep(1_500_000)
  print("dragged to \(Int(to.x)),\(Int(to.y))")
  exit(0)
}
app.run()
""";

/// [path] and [more] dragged onto the middle of the terminal showing, as a
/// Mac file manager's drag, by [_macDragSource].
Future<void> _dragMac(
  WidgetTester tester,
  String path,
  Directory dir, {
  List<String> more = const [],
}) async {
  final script = File('${dir.path}/drag_source.swift')
    ..writeAsStringSync(_macDragSource);
  final at = tester.getCenter(find.byType(TerminalView).first);
  final ratio = tester.view.devicePixelRatio;
  final size = tester.view.physicalSize / ratio;
  final ran = await Process.run('swift', [
    script.path,
    '$pid',
    '${at.dx}',
    '${at.dy}',
    '${size.height}',
    path,
    ...more,
  ]);
  debugPrint('The drag said: ${ran.stdout}${ran.stderr}');
  expect(ran.exitCode, 0, reason: 'the drag: ${ran.stderr}${ran.stdout}');
  await tester.pump(const Duration(milliseconds: 800));
}

/// Why the Windows SSH tests skip: they want the job's own sshd, with its
/// throwaway user, on this machine.
final _winSshSkip = !Platform.isWindows
    ? 'a Windows host: the job starts an OpenSSH server on this runner'
    : Platform.environment['CI'] != 'true' ||
          (Platform.environment['SSH_USER'] ?? '').isEmpty ||
          (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
    ? "needs the job's own sshd and its throwaway user"
    : null;

/// A tab on the job's own sshd, connected and showing a prompt.
Future<TerminalView> _winSshTab(WidgetTester tester) =>
    _sshTab(tester, id: 'e2e-ssh-win', label: 'e2e sshd');

/// [_winSshTab] under any id and label, on any platform whose job has the sshd
/// (SSH_USER and SSH_PASSWORD): the host saved with its password, its card
/// tapped, the host key trusted.
Future<TerminalView> _sshTab(
  WidgetTester tester, {
  required String id,
  required String label,
  bool password = true,
  bool tmux = false,
}) async {
  final user = Platform.environment['SSH_USER']!;
  final secret = Platform.environment['SSH_PASSWORD']!;
  final secrets = KeystoreSecretStore();
  final hosts = HostRepository(secrets);
  if (password) {
    await secrets
        .write(SecretKeys.password(id), secret)
        .timeout(
          const Duration(seconds: 30),
          onTimeout: () => fail('the credential store never took the password'),
        );
  }
  await hosts.upsert(
    HostProfile(
      id: id,
      label: label,
      host: '127.0.0.1',
      username: user,
      useTmux: tmux,
    ),
  );
  addTearDown(() => hosts.delete(id));
  await _launch(tester);
  await _closeTabs(tester);
  await tester.tap(_homeCard(label));
  TerminalView? view() => find
      .byType(TerminalView)
      .evaluate()
      .map((e) => e.widget as TerminalView)
      .where((v) => v.focusNode?.hasFocus ?? false)
      .firstOrNull;
  // The first connection of a run asks to trust the host key; a later one
  // finds it already trusted.
  await _until(
    tester,
    () {
      if (_label('Trust').evaluate().isNotEmpty) {
        tester.tap(_label('Trust'));
        return false;
      }
      final shown = view();
      return shown != null && _text(shown).isNotEmpty;
    },
    'the SSH tab to connect and draw a prompt',
    timeout: const Duration(seconds: 70),
  );
  return view()!;
}

/// Why the keyboard-interactive tests skip: they want the job's second sshd,
/// the one that asks for a password and then a code (tools/e2e_sshd_2fa.sh).
final _twoFaSkip = !Platform.isLinux
    ? 'real X typing, and a PAM sshd made by the Linux job'
    : (Platform.environment['SSH_2FA_USER'] ?? '').isEmpty ||
          (Platform.environment['SSH_2FA_CODE'] ?? '').isEmpty
    ? "needs the job's sshd that asks for a one-time code"
    : null;

/// Types [text] into the window with real X keys, then [enter] if asked.
Future<void> _xType(
  WidgetTester tester,
  String text, {
  bool enter = true,
}) async {
  await _xdo(['windowfocus', '--sync', await _window()]);
  await _xdo(['type', '--delay', '40', text]);
  if (enter) await _xdo(['key', '--clearmodifiers', 'Return']);
  await tester.pump(const Duration(milliseconds: 300));
}

/// The 2FA host saved with its password, the app started and the host tapped:
/// returns once the Sign in sheet is up, the host key trusted if it asked.
Future<void> _twoFaConnect(WidgetTester tester) async {
  final user = Platform.environment['SSH_2FA_USER']!;
  final password = Platform.environment['SSH_2FA_PASSWORD']!;
  final port = int.parse(Platform.environment['SSH_2FA_PORT']!);
  final secrets = KeystoreSecretStore();
  final hosts = HostRepository(secrets);
  const id = 'e2e-2fa';
  await secrets
      .write(SecretKeys.password(id), password)
      .timeout(
        const Duration(seconds: 30),
        onTimeout: () => fail('the keyring never took the password'),
      );
  await hosts.upsert(
    HostProfile(
      id: id,
      label: 'e2e 2fa',
      host: '127.0.0.1',
      port: port,
      username: user,
    ),
  );
  addTearDown(() => hosts.delete(id));
  await _launch(tester);
  await _closeTabs(tester);
  await tester.tap(_homeCard('e2e 2fa'));
  await _until(
    tester,
    () {
      if (_label('Trust').evaluate().isNotEmpty) {
        tester.tap(_label('Trust'));
        return false;
      }
      return find.byType(AuthPromptForm).evaluate().isNotEmpty;
    },
    'the Sign in sheet',
    timeout: const Duration(seconds: 40),
  );
  // Let the sheet finish sliding in: a tap on a button still moving misses.
  await tester.pump(const Duration(seconds: 1));
}

/// Text on screen containing [part], whatever its case: the sheet draws its
/// labels in capitals.
Finder _said(String part) => find.byWidgetPredicate((w) {
  final text = w is Text
      ? (w.data ?? w.textSpan?.toPlainText())
      : w is RichText
      ? w.text.toPlainText()
      : null;
  return text != null && text.toLowerCase().contains(part.toLowerCase());
});

/// Cancel on the Sign in sheet itself.
Finder get _signInCancel => find.descendant(
  of: find.byType(AuthPromptForm),
  matching: _label('Cancel'),
);

Finder get _signInField => find.descendant(
  of: find.byType(AuthPromptForm),
  matching: find.byType(TextField),
);

bool get _signInHasTerminal => find.byType(TerminalView).evaluate().isNotEmpty;

/// Opens the Git panel from a Local shell and picks [repo] in it.
Future<void> _gitPanelOn(WidgetTester tester, Directory repo) async {
  await tester.tap(find.byTooltip('Git'));
  await _pickRepo(tester, repo);
}

/// Picks [repo] in the Git panel on screen.
///
/// Where the home holds this repository alone it is picked already; where it
/// holds others it is picked from the list. A runner's home holds ~/.nvm, a
/// git checkout, which sorts first and so is picked first.
Future<void> _pickRepo(WidgetTester tester, Directory repo) async {
  final name = repo.path.split('/').last;
  bool ours(String? root) => root != null && root.endsWith('/$name');
  // Material's DropdownButton on main, the redesign's TuiDropdown: both
  // hold a value, an onChanged and choices that each have a value.
  final picker = _kind('DropdownButton<String>', 'TuiDropdown<String>');
  dynamic shown() => tester.widget(picker.first);
  Iterable<String?> choices() => [
    for (final dynamic item
        in shown() is DropdownButton
            ? shown().items as List
            : shown().options as List)
      item.value as String?,
  ];
  await _until(
    tester,
    () => picker.evaluate().isNotEmpty && choices().any(ours),
    "the Git panel to find this test's repository",
  );
  if (!ours(shown().value as String?)) {
    debugPrint(
      'Git panel picked ${shown().value} first, of ${choices().join(', ')}',
    );
    // Picked through the picker's own onChanged, which is what choosing it
    // from the list calls: a long list in a small menu is its own fight.
    final root = choices().firstWhere(ours);
    shown().onChanged!(root);
    await _until(
      tester,
      () => ours(shown().value as String?),
      "this test's repository to be picked",
    );
  }
}

/// testWidgets, with a skip that says why in the log: flutter test prints only
/// a skipped test's name, and a skip is no coverage, so it has to be read as
/// one.
void _test(
  String name,
  WidgetTesterCallback body, {
  String? skip,
  bool semantics = true,
}) {
  final mine = _inShard(_declared++);
  if (skip != null) {
    debugPrint('Skipped on ${Platform.operatingSystem}: $name: $skip');
  }
  testWidgets(
    name,
    (tester) async {
      _spent.clear();
      final watch = Stopwatch()..start();
      try {
        await body(tester);
      } finally {
        debugPrint(
          'time: ${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)}s '
          '${_spent.entries.map((e) => '${e.key} ${(e.value / 1000).toStringAsFixed(1)}s').join(', ')}'
          ' | $name',
        );
      }
    },
    skip: skip != null || !mine,
    semanticsEnabled: semantics,
  );
}

/// How many tests have been declared, for the shard each belongs to.
var _declared = 0;

/// JEANSH_E2E_SHARD=i/n runs the tests whose place in this file is i modulo n,
/// the others skipped, so one runner's share of the file fits its step: the
/// whole file took 31 min 50 s of a 32 minute step on Linux, 93 tests of which
/// 11 minutes were waits for a screen and the rest taps, pumps and checks,
/// each test starting from a cold app of its own and none leaning on another.
/// Unset, every test runs.
bool _inShard(int index) {
  final shard = Platform.environment['JEANSH_E2E_SHARD'];
  if (shard == null || shard.isEmpty) return true;
  final parts = shard.split('/').map(int.parse).toList();
  return index % parts[1] == parts[0];
}

/// Where a test's time went, by step, printed after it as `time:`: a Linux
/// run of the whole file had passed its 32 minutes, and the log said only
/// when each test ended.
final _spent = <String, int>{};

Future<T> _timed<T>(String step, Future<T> Function() body) async {
  final watch = Stopwatch()..start();
  try {
    return await body();
  } finally {
    _spent[step] = (_spent[step] ?? 0) + watch.elapsedMilliseconds;
  }
}

const _powershell =
    'its Local shell is PowerShell under ConPTY, which '
    'redraws what a program writes, and this test drives sh';

/// Why a picture-paste test skips here, or null where it runs.
final _pictureSkip = Platform.isWindows
    ? 'a picture pasted into PowerShell goes through %TEMP%, which this test '
          'does not check'
    : Platform.isMacOS && Platform.environment['CI'] != 'true'
    ? "off CI a Mac's pasteboard is its user's own"
    : null;

/// Check for updates… as a person picks it: on Linux and Windows from Help,
/// the ⋯ the app draws beside the window's buttons, the title bar and its
/// menu bar being gone; on macOS from the Jeansh menu, through System
/// Events, the menu being outside Flutter.
Future<void> _menuCheckForUpdates(WidgetTester tester) async {
  if (!Platform.isMacOS) {
    await tester.tap(_named('Help'));
    await _pick(tester, 'Check for updates…');
    return;
  }
  final done = await Process.run('osascript', [
    '-e',
    'tell application "System Events" to tell process "Jeansh"',
    '-e',
    'set frontmost to true',
    '-e',
    'click menu item "Check for Updates…" of menu 1 of menu bar item 2 '
        'of menu bar 1',
    '-e',
    'end tell',
  ]);
  expect(done.exitCode, 0, reason: 'the Jeansh menu: ${done.stderr}');
}

/// [body] with the real pointer reaching the app, given back however it
/// ends: left on after a failure, it fails every test after this one.
Future<void> _realPointer(Future<void> Function() body) async {
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  binding.shouldPropagateDevicePointerEvents = true;
  try {
    await body();
  } finally {
    binding.shouldPropagateDevicePointerEvents = false;
  }
}

/// Prints every key event the app is handed, tagged [where], until the
/// returned function is called: what X made of a chord, in the job log.
void Function() _logKeys(String where) {
  bool log(KeyEvent event) {
    debugPrint(
      'key[$where] ${event.runtimeType} logical=${event.logicalKey.debugName} '
      '(${event.logicalKey.keyId.toRadixString(16)}) '
      'physical=${event.physicalKey.debugName} char=${event.character} '
      'ctrl=${HardwareKeyboard.instance.isControlPressed} '
      'meta=${HardwareKeyboard.instance.isMetaPressed}',
    );
    return false;
  }

  HardwareKeyboard.instance.addHandler(log);
  return () => HardwareKeyboard.instance.removeHandler(log);
}

/// [body], and on a failure what reached the app of the keys and the
/// buttons meanwhile: whether a real key arrived at all.
Future<void> _hearing(Future<void> Function() body) async {
  final heard = <String>[];
  bool key(KeyEvent event) {
    heard.add('${event.runtimeType} ${event.logicalKey.debugName}');
    return false;
  }

  void pointer(PointerEvent event) {
    if (event is PointerDownEvent || event is PointerUpEvent) {
      heard.add(
        '${event.runtimeType} buttons ${event.buttons}, keys held '
        '${HardwareKeyboard.instance.logicalKeysPressed}',
      );
    }
  }

  HardwareKeyboard.instance.addHandler(key);
  GestureBinding.instance.pointerRouter.addGlobalRoute(pointer);
  try {
    await body();
  } on TestFailure {
    debugPrint('What the app heard:\n${heard.join('\n')}');
    rethrow;
  } finally {
    HardwareKeyboard.instance.removeHandler(key);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(pointer);
  }
}

/// Two fingers on a Mac's trackpad, pushing the content down over [at], a
/// global position in this window: the phased scroll events a trackpad
/// makes — began, changed a step at a time, ended — posted through
/// CoreGraphics at the HID tap, as the hardware's would be, with the pointer
/// moved over this window first; the Cocoa embedder turns them into a pan as
/// it does a real one. (Posted to the pid instead, none arrived.) The window
/// is found by this process's pid; its content
/// fills its bottom, under whatever title bar there is.
Future<void> _trackpad(WidgetTester tester, Offset at) async {
  final dir = Directory.systemTemp.createTempSync('jeansh-e2e-');
  try {
    final script = File('${dir.path}/trackpad.swift')
      ..writeAsStringSync(_trackpadScript);
    final size = tester.view.physicalSize / tester.view.devicePixelRatio;
    var done = false;
    // What reached the app, for a failure to say whether the pan arrived.
    final seen = <String>[];
    void hear(PointerEvent event) => seen.add('${event.runtimeType}');
    GestureBinding.instance.pointerRouter.addGlobalRoute(hear);
    final run = Process.run('swift', [
      script.path, '$pid', '${at.dx}', '${at.dy}', '${size.height}', //
    ]).whenComplete(() => done = true);
    // Pumped while it runs, so the pan is drawn as it comes.
    while (!done) {
      await tester.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    final ran = await run;
    expect(ran.exitCode, 0, reason: 'the trackpad: ${ran.stderr}${ran.stdout}');
    await tester.pump(const Duration(seconds: 1));
    GestureBinding.instance.pointerRouter.removeGlobalRoute(hear);
    debugPrint(
      'The trackpad posted ${'${ran.stdout}'.trim()}; '
      'the app heard ${seen.toSet()} (${seen.length} events)',
    );
  } finally {
    dir.deleteSync(recursive: true);
  }
}

const _trackpadScript = r"""
import AppKit
import ApplicationServices
import CoreGraphics

let args = CommandLine.arguments
let pid = pid_t(args[1])!
let x = Double(args[2])!, y = Double(args[3])!, viewHeight = Double(args[4])!

let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
  as! [[String: Any]]
guard let window = windows.first(where: {
  ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
    && ($0[kCGWindowLayer as String] as? Int) == 0
}) else { print("no window for \(pid)"); exit(1) }
let bounds = CGRect(
  dictionaryRepresentation: window[kCGWindowBounds as String] as! CFDictionary)!
let at = CGPoint(x: bounds.minX + x, y: bounds.maxY - viewHeight + y)
print("at \(at) in \(bounds), trusted \(AXIsProcessTrusted())")

NSRunningApplication(processIdentifier: pid)?.activate()
usleep(300_000)
CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: at,
        mouseButton: .left)!.post(tap: .cghidEventTap)
usleep(100_000)

func scroll(_ dy: Int32, _ phase: Int64) {
  let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                  wheel1: dy, wheel2: 0, wheel3: 0)!
  e.location = at
  e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
  e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
  e.post(tap: .cghidEventTap)
  usleep(16_000)
}
// kCGScrollPhaseBegan, Changed, Ended.
scroll(0, 1)
for _ in 0..<40 { scroll(4, 2) }
scroll(0, 4)
""";

/// A widget by the name it gives a screen reader, with no semantics tree
/// asked for: the window's buttons have no text or tooltip to find them by.
Finder _named(String label) => find.byWidgetPredicate(
  (w) => w is Semantics && w.properties.label == label,
);

/// Where the window's content is on the screen. Linux through xwininfo, not
/// xdotool's geometry, which counts a window manager's title bar twice once
/// the window sits in its frame; Windows through [_winMouse] with nothing to
/// do.
Future<Rect> _windowRect() async {
  if (Platform.isWindows) return (await _winMouse(const [])).rect;
  // xwininfo fails the same way for a window that went as it looked, so a
  // failed read is taken again.
  var info = await Process.run('xwininfo', ['-id', await _window()]);
  for (var tries = 1; info.exitCode != 0 && tries < 10; tries++) {
    debugPrint('xwininfo failed, try $tries: ${info.stderr}');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    info = await Process.run('xwininfo', ['-id', await _window()]);
  }
  expect(info.exitCode, 0, reason: 'xwininfo: ${info.stderr}');
  double value(String key) => double.parse(
    RegExp('$key:\\s+(-?\\d+)').firstMatch('${info.stdout}')!.group(1)!,
  );
  return Rect.fromLTWH(
    value('Absolute upper-left X'),
    value('Absolute upper-left Y'),
    value('Width'),
    value('Height'),
  );
}

/// openbox has taken the display and framed Jeansh's window, which the test's
/// clicks are measured from: a window manager started two seconds earlier was
/// not always done, and a click worked out from where the window was before
/// its frame went on landed beside the Maximize button (run 46149960895). It
/// owns _NET_SUPPORTING_WM_CHECK once it is up, and the window has been
/// framed when its place stops changing.
Future<void> _windowManagerReady(WidgetTester tester) async {
  Rect? last;
  var steady = 0;
  final end = DateTime.now().add(const Duration(seconds: 20));
  while (steady < 4) {
    if (DateTime.now().isAfter(end)) {
      fail('the window manager did not settle: $last');
    }
    final wm = await Process.run('xprop', [
      '-root',
      '_NET_SUPPORTING_WM_CHECK',
    ]);
    final up = wm.exitCode == 0 && '${wm.stdout}'.contains('window id');
    final rect = up ? await _windowRect() : null;
    steady = rect != null && rect == last ? steady + 1 : 0;
    last = rect;
    await tester.pump(const Duration(milliseconds: 300));
  }
  debugPrint('the window manager settled, the window at $last');
}

/// The real pointer on Windows, moved and pressed as a hand would: each
/// step `move x y` in the client area's physical pixels, `moveby dx dy` on
/// the screen, `down`, `up`, `restore` (the window, from minimized) or
/// `sleep ms`. Answers where the window is then, and whether it is
/// maximized or minimized, read off Win32 itself.
Future<({Rect rect, bool zoomed, bool iconic})> _winMouse(
  List<String> steps,
) async {
  final dir = Directory.systemTemp.createTempSync('jeansh-e2e-');
  try {
    final script = File('${dir.path}\\mouse.ps1')
      ..writeAsStringSync(_winMouseScript);
    final done = await Process.run('powershell', [
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script.path, //
      steps.join(';'),
    ]);
    expect(done.exitCode, 0, reason: 'the mouse: ${done.stderr}${done.stdout}');
    final [l, t, r, b, zoomed, iconic] = '${done.stdout}'.trim().split(' ');
    return (
      rect: Rect.fromLTRB(
        double.parse(l),
        double.parse(t),
        double.parse(r),
        double.parse(b),
      ),
      zoomed: zoomed == 'True',
      iconic: iconic == 'True',
    );
  } finally {
    dir.deleteSync(recursive: true);
  }
}

/// The real pointer, moved and pressed as a hand would, over this window:
/// each step `move x y` to a point in the app (logical pixels, as a finder
/// gives them), `down`, `up` (the primary button), `rdown`, `rup` (the
/// secondary, #132's), `sleep ms`, or
/// `clickstate N` (what a Mac's events carry for the count of a double click,
/// the app counting them itself elsewhere), `shiftdown` and `shiftup` (Linux
/// and macOS only), or `cmdc`, ⌘ held, C
/// typed and ⌘ let go as three key events (macOS only). On Linux
/// through xdotool on this run's Xvfb, on Windows through [_winMouse], on a
/// Mac through CoreGraphics at the HID tap, as [_trackpad] posts its pan.
/// Not pumped while it goes: the app takes the pointer on its own, and a
/// check failing inside a pump would be lost to it.
Future<void> _osMouse(WidgetTester tester, List<String> steps) async {
  final ratio = tester.view.devicePixelRatio;
  final Future<Object?> run;
  if (Platform.isWindows) {
    run = _winMouse([
      for (final step in steps)
        if (step.startsWith('clickstate'))
          ...<String>[]
        else if (step.split(' ') case ['move', final x, final y])
          'move ${(double.parse(x) * ratio).round()} '
              '${(double.parse(y) * ratio).round()}'
        else
          step,
    ]);
  } else if (Platform.isLinux) {
    final window = await _windowRect();
    final frame = (window.width - tester.view.physicalSize.width) / 2;
    final origin = window.topLeft + Offset(frame, frame);
    // Keys go to the focused window, which Xvfb with no window manager
    // gives nobody: as _escape does.
    await _xdo(['windowfocus', '--sync', await _window()]);
    run = _xdo([
      for (final step in steps)
        ...switch (step.split(' ')) {
          ['move', final x, final y] => [
            'mousemove',
            '${(origin.dx + double.parse(x) * ratio).round()}',
            '${(origin.dy + double.parse(y) * ratio).round()}',
          ],
          ['down'] => ['mousedown', '1'],
          ['rdown'] => ['mousedown', '3'],
          ['rup'] => ['mouseup', '3'],
          ['dclick'] => ['click', '--repeat', '2', '--delay', '80', '1'],
          ['ctrlc'] => ['key', 'ctrl+c'],
          ['shiftdown'] => ['keydown', 'Shift_L'],
          ['shiftup'] => ['keyup', 'Shift_L'],
          ['up'] => ['mouseup', '1'],
          ['sleep', final ms] => ['sleep', '${int.parse(ms) / 1000}'],
          // X carries no click count: the app counts them.
          ['clickstate', _] => <String>[],
          _ => throw ArgumentError(step),
        },
    ]);
  } else {
    final dir = Directory.systemTemp.createTempSync('jeansh-e2e-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final script = File('${dir.path}/mouse.swift')
      ..writeAsStringSync(_macMouseScript);
    final size = tester.view.physicalSize / ratio;
    // Frontmost, for its keys: the pointer reaches the window under it
    // anyway, but keys go to the active app, and a Mac will not let the
    // script's own activate() take that from another app.
    final front = await Process.run('osascript', [
      '-e',
      'tell application "System Events" to set frontmost of '
          '(first process whose unix id is $pid) to true',
    ]);
    expect(front.exitCode, 0, reason: 'frontmost: ${front.stderr}');
    run =
        Process.run('swift', [
          script.path, '$pid', '${size.height}', steps.join(';'), //
        ]).then((ran) {
          expect(
            ran.exitCode,
            0,
            reason: 'the mouse: ${ran.stderr}${ran.stdout}',
          );
          debugPrint('The mouse said: ${ran.stdout}');
          return ran;
        });
  }
  await run;
  await tester.pump(const Duration(milliseconds: 300));
}

const _macMouseScript = r"""
import AppKit
import CoreGraphics

let args = CommandLine.arguments
let pid = pid_t(args[1])!
let viewHeight = Double(args[2])!
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
  as! [[String: Any]]
guard let window = windows.first(where: {
  ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
    && ($0[kCGWindowLayer as String] as? Int) == 0
}) else { print("no window for \(pid)"); exit(1) }
let bounds = CGRect(
  dictionaryRepresentation: window[kCGWindowBounds as String] as! CFDictionary)!
NSRunningApplication(processIdentifier: pid)?.activate()
usleep(300_000)

var at = CGPoint(x: bounds.midX, y: bounds.midY)
var pressed = false
var flags: CGEventFlags = []
// What a real double click carries: kCGMouseEventClickState, 2 on the second
// down and on its drags and its up.
var clickState: Int64 = 0
func post(_ type: CGEventType, _ button: CGMouseButton = .left) {
  let e = CGEvent(mouseEventSource: nil, mouseType: type,
                  mouseCursorPosition: at, mouseButton: button)!
  e.flags = flags
  if clickState > 0 {
    e.setIntegerValueField(.mouseEventClickState, value: clickState)
  }
  e.post(tap: .cghidEventTap)
  usleep(10_000)
}
// Keys from the HID system's own source, so a modifier pressed changes the
// state the window server stamps on every event after it: from no source,
// its flags were put back to the real keyboard's, which holds nothing.
let keys = CGEventSource(stateID: .hidSystemState)
// Each flag with the bit naming its left key, as a keyboard sets it
// (NX_DEVICELSHIFTKEYMASK, NX_DEVICELCMDKEYMASK): Flutter tells a modifier's
// press from its release by that bit, and without it heard neither.
let shiftLeft = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x2)
let commandLeft =
  CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
func modifier(_ key: CGKeyCode, _ mask: CGEventFlags, _ down: Bool) {
  flags = down ? mask : []
  let e = CGEvent(keyboardEventSource: keys, virtualKey: key, keyDown: down)!
  e.flags = flags
  e.post(tap: .cghidEventTap)
  usleep(150_000)
  print("after \(key) \(down ? "down" : "up"): hid "
    + "\(CGEventSource.flagsState(.hidSystemState).rawValue), session "
    + "\(CGEventSource.flagsState(.combinedSessionState).rawValue)")
}
for step in args[3].split(separator: ";") {
  let p = step.split(separator: " ")
  switch p[0] {
  case "move":
    at = CGPoint(x: bounds.minX + Double(p[1])!,
                 y: bounds.maxY - viewHeight + Double(p[2])!)
    post(pressed ? .leftMouseDragged : .mouseMoved)
  case "down": pressed = true; post(.leftMouseDown)
  case "up": pressed = false; post(.leftMouseUp)
  case "dclick":
    // Click state 1, then 2: what makes the second press a double-click.
    for n in [Int64(1), Int64(2)] {
      clickState = n
      post(.leftMouseDown)
      post(.leftMouseUp)
      usleep(60_000)
    }
    clickState = 0
  case "wheel":
    // A mouse wheel's notch: lines, not the trackpad's phased pixels.
    let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                    wheel1: Int32(p[1])!, wheel2: 0, wheel3: 0)!
    e.location = at
    e.post(tap: .cghidEventTap)
    usleep(60_000)
  case "cmdtab":
    // What a hand does mid-drag: the app goes behind, the button still held.
    modifier(55, commandLeft, true)
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: keys, virtualKey: 48, keyDown: down)!
      e.flags = commandLeft
      e.post(tap: .cghidEventTap)
      usleep(150_000)
    }
    modifier(55, commandLeft, false)
    usleep(500_000)
  case "activate":
    NSRunningApplication(processIdentifier: pid)?.activate()
    usleep(500_000)
  case "forget": pressed = false  // the button's up went to nobody
  case "rdown": post(.rightMouseDown, .right)
  case "rup": post(.rightMouseUp, .right)
  case "shiftdown": modifier(56, shiftLeft, true)
  case "cmdc":
    modifier(55, commandLeft, true)
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: keys, virtualKey: 8, keyDown: down)!
      e.flags = commandLeft
      e.post(tap: .cghidEventTap)
      usleep(150_000)
    }
    modifier(55, commandLeft, false)
  case "shiftup": modifier(56, shiftLeft, false)
  case "escape":
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: keys, virtualKey: 53, keyDown: down)!
      e.post(tap: .cghidEventTap)
      usleep(150_000)
    }
  case "cmdequal", "cmdminus":
    modifier(55, commandLeft, true)
    for down in [true, false] {
      let e = CGEvent(
        keyboardEventSource: keys, virtualKey: p[0] == "cmdequal" ? 24 : 27, keyDown: down)!
      e.flags = commandLeft
      e.post(tap: .cghidEventTap)
      usleep(150_000)
    }
    modifier(55, commandLeft, false)
    usleep(300_000)
  case "clickstate": clickState = Int64(p[1])!
  case "sleep": usleep(useconds_t(Int(p[1])! * 1000))
  default: print("unknown step \(step)"); exit(1)
  }
}
""";

/// A right-click with the real pointer at [local], a point in the app, sent
/// through the OS as a hand sends it, by [_osMouse].
///
/// [shift] holds Shift down around it, as a hand does: Windows has no test
/// that asks for it.
///
/// Wants the binding's shouldPropagateDevicePointerEvents on, or the
/// integration binding drops what the device sends.
Future<void> _realRightClick(
  WidgetTester tester,
  Offset local, {
  bool shift = false,
}) async {
  assert(!shift || !Platform.isWindows, 'no Shift on Windows here');
  await _osMouse(tester, [
    'move ${local.dx} ${local.dy}',
    if (shift) ...['shiftdown', 'sleep 100'],
    'rdown',
    'sleep 40',
    'rup',
    if (shift) ...['sleep 100', 'shiftup'],
  ]);
}

const _winMouseScript = r'''
param([string]$steps)
$ErrorActionPreference = 'Stop'
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class W {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string c, string n);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint x, uint y, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
"@
[W]::SetProcessDPIAware() | Out-Null
$h = [W]::FindWindow('FLUTTER_RUNNER_WIN32_WINDOW', 'Jeansh')
if ($h -eq [IntPtr]::Zero) { throw 'no Jeansh window' }
if ($steps) {
  [W]::SetForegroundWindow($h) | Out-Null
  foreach ($step in $steps.Split(';')) {
    $p = $step.Split(' ')
    switch ($p[0]) {
      'move' {
        $pt = New-Object W+POINT
        $pt.X = [int]$p[1]; $pt.Y = [int]$p[2]
        [W]::ClientToScreen($h, [ref]$pt) | Out-Null
        [W]::SetCursorPos($pt.X, $pt.Y) | Out-Null
        [W]::mouse_event(1, 0, 0, 0, [UIntPtr]::Zero)
      }
      'moveby' {
        $pt = New-Object W+POINT
        [W]::GetCursorPos([ref]$pt) | Out-Null
        [W]::SetCursorPos($pt.X + [int]$p[1], $pt.Y + [int]$p[2]) | Out-Null
        [W]::mouse_event(1, 0, 0, 0, [UIntPtr]::Zero)
      }
      'restore' { [W]::ShowWindow($h, 9) | Out-Null }
      'down' { [W]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero) }
      'up' { [W]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero) }
      'rdown' { [W]::mouse_event(8, 0, 0, 0, [UIntPtr]::Zero) }
      'rup' { [W]::mouse_event(16, 0, 0, 0, [UIntPtr]::Zero) }
      'sleep' { Start-Sleep -Milliseconds ([int]$p[1]) }
    }
  }
  Start-Sleep -Milliseconds 500
}
$r = New-Object W+RECT
[W]::GetWindowRect($h, [ref]$r) | Out-Null
"$($r.L) $($r.T) $($r.R) $($r.B) $([W]::IsZoomed($h)) $([W]::IsIconic($h))"
''';

/// [png] on the machine's clipboard as a picture: xclip on Linux's X11,
/// AppleScript's PNG class on macOS.
Future<void> _putPicture(String png) async {
  final put = Platform.isWindows
      ? await Process.run('powershell', [
          '-STA',
          '-NoProfile',
          '-Command',
          'Add-Type -AssemblyName System.Windows.Forms; '
              'Add-Type -AssemblyName System.Drawing; '
              '[System.Windows.Forms.Clipboard]::SetImage('
              "[System.Drawing.Image]::FromFile('$png'))",
        ])
      : Platform.isMacOS
      ? await Process.run('osascript', [
          '-e', 'on run argv', //
          '-e', 'set the clipboard to (read (POSIX file (item 1 of argv)) as «class PNGf»)',
          '-e', 'end run',
          png,
        ])
      // xclip stays behind to hand the picture over, so it is given nothing
      // of ours to hold open, or this would wait for it.
      : await Process.run('sh', [
          '-c',
          r'xclip -selection clipboard -t image/png -i "$1" >/dev/null 2>&1',
          'sh',
          png,
        ]);
  expect(
    put.exitCode,
    0,
    reason: 'the clipboard would not take the picture: ${put.stderr}',
  );
}

/// The key a click holds to open a terminal link: ⌘ on a Mac, Ctrl elsewhere
/// (Settings › Keyboard, whose defaults these are).
final _linkKey = Platform.isMacOS
    ? LogicalKeyboardKey.metaLeft
    : LogicalKeyboardKey.controlLeft;

/// `ls -d` of [d]'s entries as GNU ls prints them on a terminal, a name with
/// a space in single quotes. A Mac's ls prints it bare, so there the shell
/// quotes every name.
String _lsQuoted(String d) => Platform.isMacOS
    ? 'for f in $d/*; do printf "\'%s\'\\n" "\$f"; done'
    : 'ls -d $d/*';

/// The paste chord: ⌘V on a Mac, Ctrl+V elsewhere.
Future<void> _paste(WidgetTester tester) async {
  final key = Platform.isMacOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(key);
}

/// Whether chat's finder would find a Claude Code on this machine: on PATH,
/// where its installers put it, or on the login shell's PATH.
bool _claudeInstalled() {
  final home = Platform.environment['HOME'] ?? '';
  for (final path in [
    '$home/.local/bin/claude',
    '$home/.claude/local/claude',
    '$home/.bun/bin/claude',
    '/opt/homebrew/bin/claude',
    '/usr/local/bin/claude',
  ]) {
    if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
      return true;
    }
  }
  final found = Process.runSync('/bin/sh', [
    '-c',
    'command -v claude || "\${SHELL:-/bin/sh}" -lc "command -v claude" '
        '</dev/null',
  ]);
  return '${found.stdout}'.trim().isNotEmpty;
}

/// A stand-in for Claude Code, as much of it as a new chat goes through: its
/// version, `--bg` starting a session whose transcript holds one answer,
/// `agents --json` listing it, and a `-p` that answers each message after.
const _standInClaude = r'''#!/bin/sh
# Jeansh e2e stand-in for Claude Code.
d="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
sid=0e2e0000-0000-4000-8000-00000000c0de
t="$d/projects/jeansh-e2e/$sid.jsonl"
# Thirty diagrams after it (#131): a long reply's worth, past the 27 a Mac
# preview once drew as one grey area.
fences=''
i=1
while [ $i -le 30 ]; do
  fences="$fences\\n\\n\`\`\`mermaid\\ngraph LR\\n  E2E$i --> Done$i\\n\`\`\`"
  i=$((i + 1))
done
answer='{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Echo from the stand-in'"$fences"'"}]}}'
# A test that wants a particular answer leaves the whole event here.
[ -f "$d/e2e-answer.json" ] && answer=$(cat "$d/e2e-answer.json")
case "$1" in
  --version) echo "2.1.300 (Claude Code)" ;;
  --bg)
    mkdir -p "$d/projects/jeansh-e2e"
    # The message, the last argument, as the session's first turn.
    for last; do :; done
    python3 -c 'import json, sys
print(json.dumps({"type": "user", "message": {"role": "user", "content": sys.argv[1]}}))' \
      "$last" >"$t"
    printf '%s\n' "$answer" >>"$t"
    echo "backgrounded · e2e0c0de · e2e" ;;
  agents)
    # A test that wants particular sessions leaves their listing here.
    if [ -f "$d/e2e-agents.json" ]; then
      cat "$d/e2e-agents.json"
    elif [ -f "$t" ]; then
      printf '[{"id":"e2e0c0de","sessionId":"%s","name":"e2e","cwd":"%s","kind":"background","state":"done","startedAt":1}]\n' "$sid" "$HOME"
    else
      echo '[]'
    fi ;;
  -p)
    printf '{"type":"system","subtype":"init","session_id":"%s"}\n' "$sid"
    while IFS= read -r line; do
      printf '%s\n' "$answer" '{"type":"result","subtype":"success"}'
    done ;;
esac
''';

/// A stand-in for the chat's own Claude (`claude -p --resume`) that reports
/// what the composer shows: the model and the permission mode it was started
/// with, each reply's usage, a rate_limit_event, a result with its cost; it
/// answers `set_permission_mode` and `get_settings` as 2.1.346 does, and logs
/// every start and every line it is given to ~/.e2e-composer-calls. A test
/// sets what the next reply reports in files beside it (context tokens, the
/// five-hour utilisation, whether that limit is rejected).
const _composerStandIn = r'''#!/bin/sh
# Jeansh e2e stand-in for Claude Code, composer.
d="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
case "$1" in
  --version) echo "2.1.300 (Claude Code)" ;;
  agents) cat "$d/e2e-agents.json" ;;
  -p) exec python3 "$HOME/.e2e-composer.py" "$@" ;;
esac
''';

const _composerStandInPy = r'''import json, os, sys, time

home = os.path.expanduser('~')


def read(name, default):
    try:
        with open(os.path.join(home, name)) as f:
            return f.read().strip()
    except OSError:
        return default


def log(line):
    with open(os.path.join(home, '.e2e-composer-calls'), 'a') as f:
        f.write(line.rstrip('\n') + '\n')


def out(event):
    sys.stdout.write(json.dumps(event) + '\n')
    sys.stdout.flush()


args = sys.argv[1:]
if '/usage' in args:
    # What the details ask for when they open: not a session, so not a start.
    print('Usage is not available.')
    sys.exit(0)
mode = 'default'
if '--permission-mode' in args:
    mode = args[args.index('--permission-mode') + 1]
log('START ' + ' '.join(args))
out({'type': 'system', 'subtype': 'init', 'model': 'claude-opus-5-5',
     'session_id': '0e2e0000-0000-4000-8000-0000000000f1',
     'permissionMode': mode})
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    log('IN ' + line)
    event = json.loads(line)
    if event.get('type') == 'control_request':
        request = event['request']
        rid = event['request_id']
        if request['subtype'] == 'set_permission_mode':
            mode = request['mode']
            out({'type': 'control_response', 'response': {
                'subtype': 'success', 'request_id': rid,
                'response': {'mode': mode}}})
            out({'type': 'system', 'subtype': 'status', 'status': None,
                 'permissionMode': mode})
        elif request['subtype'] == 'get_settings':
            out({'type': 'control_response', 'response': {
                'subtype': 'success', 'request_id': rid, 'response': {
                    'applied': {'model': 'claude-opus-5-5',
                                'effort': 'medium'}}}})
        else:
            out({'type': 'control_response', 'response': {
                'subtype': 'success', 'request_id': rid}})
    elif event.get('type') == 'user':
        context = int(read('.e2e-composer-ctx', '56000'))
        five = float(read('.e2e-composer-five', '0.28'))
        rejected = read('.e2e-composer-rejected', '') == '1'
        reset = int(time.time()) + 50 * 60 + 30
        status = 'rejected' if rejected else 'allowed'
        out({'type': 'assistant', 'message': {
            'id': 'm%d' % int(time.time() * 1000),
            'role': 'assistant', 'model': 'claude-opus-5-5',
            'stop_reason': 'end_turn',
            'usage': {'input_tokens': 1,
                      'cache_read_input_tokens': context - 1,
                      'output_tokens': 0},
            'content': [{'type': 'text', 'text': 'Echo from the composer'}]}})
        out({'type': 'rate_limit_event', 'rate_limit_info': {
            'status': status, 'resetsAt': reset,
            'rateLimitType': 'five_hour',
            'unifiedWindows': {
                'five_hour': {'utilization': five, 'resetsAt': reset,
                              'status': status},
                'seven_day': {'utilization': 0.12,
                              'resetsAt': reset + 3 * 86400,
                              'status': 'allowed'}}}})
        out({'type': 'result', 'subtype': 'success', 'total_cost_usd': 0.42,
             'usage': {'input_tokens': 1, 'output_tokens': 7},
             'modelUsage': {'claude-opus-5-5': {'contextWindow': 200000}}})
''';

/// A stand-in for a Claude Code whose `--bg` session runs on, as a real one
/// does: a live process left behind, listed running with no pid on the first
/// two listings after it starts, as a user's host listed one, and with that
/// process's pid after. Its `-p --resume` refuses in the CLI's own words while
/// the process lives. With ~/.e2e-bg-finished the session is listed as ended,
/// and `--resume` takes it. Every call goes to ~/.e2e-bg-calls.
const _bgStandIn = r'''#!/bin/sh
# Jeansh e2e stand-in for Claude Code, background sessions.
d="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
sid=0e2eb9a1-0000-4000-8000-0000000b9a10
t="$d/projects/jeansh-e2e/$sid.jsonl"
p="$HOME/.e2e-bg-pid"
printf '%s\n' "$*" >>"$HOME/.e2e-bg-calls"
case "$1" in
  --version) echo "2.1.300 (Claude Code)" ;;
  --bg)
    mkdir -p "$d/projects/jeansh-e2e"
    for last; do :; done
    python3 -c 'import json, sys
print(json.dumps({"type": "user", "message": {"role": "user", "content": sys.argv[1]}}))
print(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "Answered in the background"}]}}))' \
      "$last" >"$t"
    setsid sleep 600 </dev/null >/dev/null 2>&1 &
    echo $! >"$p"
    echo "backgrounded · e2e0b9a1 · hello" ;;
  agents)
    if [ ! -f "$t" ]; then echo '[]'; exit 0; fi
    n=$(( $(cat "$HOME/.e2e-bg-looks" 2>/dev/null || echo 0) + 1 ))
    echo "$n" >"$HOME/.e2e-bg-looks"
    row='"id":"e2e0b9a1","sessionId":"'"$sid"'","name":"hello","cwd":"'"$HOME"'","kind":"background","startedAt":1'
    if [ -f "$HOME/.e2e-bg-finished" ]; then
      printf '[{%s,"state":"done"}]\n' "$row"
    elif [ "$n" -le 2 ]; then
      printf '[{%s,"status":"idle","state":"done"}]\n' "$row"
    else
      printf '[{%s,"pid":%s,"status":"idle","state":"done"}]\n' "$row" "$(cat "$p")"
    fi ;;
  -p)
    if [ ! -f "$HOME/.e2e-bg-finished" ] && kill -0 "$(cat "$p")" 2>/dev/null; then
      echo 'Error: That session is running in the background (e2e0b9a1). Run `claude attach e2e0b9a1` to open it, or `claude stop e2e0b9a1` first to resume it here. Add --fork-session to branch off a copy instead.' >&2
      exit 1
    fi
    printf '{"type":"system","subtype":"init","session_id":"%s"}\n' "$sid"
    while IFS= read -r line; do
      printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Continued by --resume"}]}}' '{"type":"result","subtype":"success"}'
    done ;;
esac
''';

/// The X display as it is now, as [name].png in E2E_SHOTS, for a person to
/// look at on CI: evidence, never checked. Nothing where E2E_SHOTS is unset.
/// Beside [_shot], which renders the layer and settles first, and so stays
/// off on CI.
Future<void> _grab(WidgetTester tester, String name) async {
  final dir = Platform.environment['E2E_SHOTS'];
  final display = Platform.environment['DISPLAY'];
  if (dir == null || dir.isEmpty || display == null) return;
  Directory(dir).createSync(recursive: true);
  // This binding draws only when pumped, and X shows a frame a moment after
  // it is drawn: without this the grab was a frame or two behind.
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  await Process.run('ffmpeg', [
    '-loglevel', 'error', '-y', '-f', 'x11grab', '-draw_mouse', '0', //
    '-i', display, '-frames:v', '1', '$dir/$name.png',
  ]);
}

/// Answers the desktop's save dialog as a person would, once it is up: saves
/// to [path], or cancels it when [path] is null. A Mac's panel saves where it
/// opens, so [path] there only says to save. Done outside Flutter, which the
/// dialog is too, and waited on outside the test's own pumping.
Future<ProcessResult> _answerSaveDialog(String? path) {
  if (Platform.isMacOS) {
    final key = path == null ? 'key code 53' : 'keystroke return';
    return Process.run('osascript', [
      '-e',
      'tell application "System Events" to tell process "Jeansh"',
      '-e',
      'set frontmost to true',
      '-e',
      'repeat 120 times',
      '-e',
      'repeat with w in windows',
      '-e',
      'if exists sheet 1 of w then',
      '-e',
      'delay 1',
      '-e',
      key,
      '-e',
      'return "answered"',
      '-e',
      'end if',
      '-e',
      'end repeat',
      '-e',
      'delay 0.5',
      '-e',
      'end repeat',
      '-e',
      'error "no save sheet, windows: " & (name of every window as text)',
      '-e',
      'end tell',
    ]);
  }
  if (Platform.isLinux) {
    // Focused rather than activated: Xvfb has no window manager to ask.
    // Return in a call of its own: xdotool's type takes every word after it
    // as text to type.
    //
    // Waited on until the window is viewable, not merely created: focus set
    // on a window still unmapped fails with BadMatch (X_SetInputFocus), which
    // is what sank this on a slow runner. And tried again a few times, since
    // viewable and focusable are not quite the same moment.
    const dialog =
        r'w=$(timeout 60 xdotool search --sync --onlyvisible '
        r'--name "^Save File$" | head -n 1) && [ -n "$w" ] && '
        r'{ ok=; for i in 1 2 3 4 5 6 7 8 9 10; do '
        r'xdotool windowfocus --sync "$w" && ok=1 && break; sleep 0.5; done; '
        r'[ -n "$ok" ] && sleep 1; }';
    return Process.run('sh', [
      '-c',
      path == null
          ? '$dialog && xdotool key Escape'
          : '$dialog && xdotool key ctrl+a && '
                'xdotool type "\$1" && xdotool key Return',
      if (path != null) ...['sh', path],
    ]);
  }

  // SendKeys reads +^%~(){}[] as keys of its own: each goes in braces.
  final keys = path == null
      ? '{ESC}'
      : '${path.replaceAllMapped(RegExp(r'[+^%~(){}\[\]]'), (m) => '{${m[0]}}')}'
            '{ENTER}';
  return Process.run('powershell', [
    '-NoProfile',
    '-Command',
    r"$ws = New-Object -ComObject WScript.Shell; "
        r"for ($i = 0; $i -lt 120; $i++) { "
        r"if ($ws.AppActivate('Save As')) { break }; "
        r"Start-Sleep -Milliseconds 500 }; "
        r"if ($i -eq 120) { throw 'no Save As window' }; "
        r"Start-Sleep -Milliseconds 1000; "
        "\$ws.SendKeys('${keys.replaceAll("'", "''")}')",
  ]);
}

/// Readies this desktop to see a text file opened, and hands back what waits
/// for it: on Linux a stand-in handler for text/plain in the run's own data
/// folder, which notes what it is given; on a Mac TextEdit, and on Windows
/// Notepad, each closed once seen. CI only, as the test is.
Future<Future<void> Function(String path)> _opener() async {
  if (Platform.isLinux) {
    final data = Platform.environment['XDG_DATA_HOME']!;
    final noted = File('$data/e2e-opened-files');
    final opener = File('$data/e2e-opener')
      ..writeAsStringSync(
        '#!/bin/sh\nprintf "%s\\n" "\$1" >> \'${noted.path}\'\n',
      );
    Process.runSync('chmod', ['755', opener.path]);
    Directory('$data/applications').createSync(recursive: true);
    File('$data/applications/e2e-opener.desktop').writeAsStringSync(
      '[Desktop Entry]\nType=Application\nName=e2e opener\nNoDisplay=true\n'
      'Exec=${opener.path} %f\n'
      'MimeType=text/plain;x-scheme-handler/file;\n',
    );
    // Added to, not written over: the link test keeps its browser here.
    final apps = File('$data/applications/mimeapps.list');
    apps.writeAsStringSync(
      '${apps.existsSync() ? apps.readAsStringSync() : '[Default Applications]\n'}'
      // The file scheme too: GIO asks a scheme's handler before the file's
      // type, and a desktop may have one, as WSL's wslview is.
      'text/plain=e2e-opener.desktop\n'
      'x-scheme-handler/file=e2e-opener.desktop\n',
    );
    return (path) async {
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(end)) {
        if (noted.existsSync() && noted.readAsStringSync().contains(path)) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      fail('nothing opened $path');
    };
  }
  final (name, look, kill) = Platform.isMacOS
      ? ('TextEdit', ['pgrep', '-x', 'TextEdit'], ['pkill', '-x', 'TextEdit'])
      : (
          'Notepad',
          ['tasklist', '/FI', 'IMAGENAME eq notepad.exe', '/NH'],
          ['taskkill', '/IM', 'notepad.exe', '/F'],
        );
  return (path) async {
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(end)) {
      final seen = await Process.run(look.first, look.skip(1).toList());
      final up = Platform.isMacOS
          ? seen.exitCode == 0
          : '${seen.stdout}'.toLowerCase().contains('notepad.exe');
      if (up) {
        await Process.run(kill.first, kill.skip(1).toList());
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    fail('$name never opened $path');
  };
}

/// This machine's `jeansh-zip.*` folders, which the archive script makes
/// under $TMPDIR and removes however it ends.
List<String> _zipTemps() => Directory.systemTemp
    .listSync()
    .map((e) => e.path.split('/').last)
    .where((n) => n.startsWith('jeansh-zip.'))
    .toList();

/// The desktop's folder picker answered by the test, and its save dialog
/// passed on to the real one, counting both. Installed until the test ends.
class _PickFolder extends FileSelectorPlatform {
  _PickFolder(this._real);

  final FileSelectorPlatform _real;

  /// What the folder picker answers.
  String? directory;
  int asked = 0;
  int saveAsked = 0;

  static _PickFolder install() {
    final real = FileSelectorPlatform.instance;
    final picker = _PickFolder(real);
    FileSelectorPlatform.instance = picker;
    addTearDown(() => FileSelectorPlatform.instance = real);
    return picker;
  }

  @override
  Future<String?> getDirectoryPathWithOptions(FileDialogOptions options) async {
    asked++;
    return directory;
  }

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) {
    saveAsked++;
    return _real.getSaveLocation(
      acceptedTypeGroups: acceptedTypeGroups,
      options: options,
    );
  }
}

/// One HTTP request to 127.0.0.1:[port] on a raw socket, so nothing
/// normalises the path (`..` stays `..`) and the Host can be any text.
Future<({int status, String body})> _rawRequest(
  int port,
  String path, {
  String method = 'GET',
  String? host,
}) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.write(
    '$method $path HTTP/1.1\r\nHost: ${host ?? '127.0.0.1:$port'}\r\n'
    'Connection: close\r\n\r\n',
  );
  final bytes = <int>[];
  await socket.forEach(bytes.addAll).timeout(const Duration(seconds: 15));
  socket.destroy();
  final text = latin1.decode(bytes);
  final split = text.indexOf('\r\n\r\n');
  return (
    status: int.parse(text.split(' ')[1]),
    body: split < 0 ? '' : text.substring(split + 4),
  );
}

/// What a served HTML file's address must and must not give, over real
/// sockets: the page and its css and js to a request that is right, and a
/// refusal, never the page or the secret, to every request that is not.
Future<void> _assertSiteConfined(
  Uri url, {
  required String secret,
  required bool link,
}) async {
  final port = url.port;
  final token = url.pathSegments.first;
  // A real HTTP client's GET, then the files the page loads.
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(url)).close();
    final body = await utf8.decodeStream(response);
    expect(response.statusCode, 200);
    expect(body, contains('app.js'));
  } finally {
    client.close(force: true);
  }
  final css = await _rawRequest(port, '/$token/style.css');
  expect(css.status, 200);
  expect(css.body, contains('e2e-css'));
  final js = await _rawRequest(port, '/$token/app.js');
  expect(js.status, 200);
  expect(js.body, contains('Jeansh e2e js ran'));

  // Refused, each one: a status of 403 or 404, with neither the page nor
  // what is outside the folder in what comes back.
  Future<void> refused(
    String what,
    Future<({int status, String body})> request, {
    List<int> statuses = const [403, 404],
  }) async {
    final r = await request;
    expect(statuses, contains(r.status), reason: '$what gave ${r.status}');
    expect(r.body, isNot(contains(secret)), reason: '$what leaked the secret');
    expect(r.body, isNot(contains('app.js')), reason: '$what gave the page');
  }

  await refused('a ..', _rawRequest(port, '/$token/../secret.txt'));
  await refused(
    'an escaped ..',
    _rawRequest(port, '/$token/%2e%2e/secret.txt'),
  );
  await refused(
    'a separator in an escape',
    _rawRequest(port, '/$token/%2e%2e%2fsecret.txt'),
  );
  await refused(
    'a wrong token',
    _rawRequest(port, '/${'0' * 32}/page.html'),
    statuses: const [404],
  );
  await refused(
    'no token',
    _rawRequest(port, '/page.html'),
    statuses: const [404],
  );
  await refused(
    'a Host that is not this machine (DNS rebinding)',
    _rawRequest(port, '/$token/page.html', host: 'rebind.example:$port'),
    statuses: const [403],
  );
  await refused(
    'a POST',
    _rawRequest(port, '/$token/page.html', method: 'POST'),
    statuses: const [405],
  );
  if (link) {
    await refused(
      'a link out of the folder',
      _rawRequest(port, '/$token/link.txt'),
      statuses: const [403],
    );
  }
}

/// The files a served page loads, in a folder of the test's own, with a
/// secret beside it that nothing may serve. Returns the page's path.
({String page, String secret}) _htmlSite(Directory dir, {required bool link}) {
  final site = Directory('${dir.path}/site')..createSync();
  final secret = 'SECRET-${dir.path.hashCode}';
  File('${dir.path}/secret.txt').writeAsStringSync(secret);
  File('${site.path}/page.html').writeAsStringSync(
    '<!doctype html><title>js did not run</title>'
    '<link rel="stylesheet" href="style.css">'
    '<p id="out">hello</p><script src="app.js"></script>\n',
  );
  File('${site.path}/style.css').writeAsStringSync('/* e2e-css */ p{}\n');
  File('${site.path}/app.js')
      .writeAsStringSync("document.title = 'Jeansh e2e js ran';\n");
  File('${site.path}/note.txt').writeAsStringSync('not html\n');
  if (link) Link('${site.path}/link.txt').createSync('../secret.txt');
  return (page: '${site.path}/page.html', secret: secret);
}

/// The drawer of a Local shell, opened and walked down to [dir]'s `site`
/// folder, which it lists.
Future<void> _drawerAtSite(WidgetTester tester, Directory dir) async {
  await _localShell(tester);
  await tester.tap(find.byTooltip('Browse files'));
  final folder = find.text(dir.path.split('/').last);
  await _until(
    tester,
    () => folder.evaluate().isNotEmpty,
    "the drawer to list the test's folder in the home",
  );
  await tester.pump(const Duration(milliseconds: 600));
  await tester.tap(folder);
  final site = find.text('site');
  await _until(
    tester,
    () => site.evaluate().isNotEmpty,
    'the drawer to list the site folder',
  );
  await tester.tap(site);
  await _until(
    tester,
    () => find.text('page.html').evaluate().isNotEmpty,
    'the drawer to list the page',
  );
}

/// Selects [name] in the drawer with a right-click, and shuts the menu that
/// opens, so the header's Open in browser tab is for it.
Future<void> _selectInDrawer(WidgetTester tester, String name) async {
  await tester.tapAt(
    tester.getCenter(find.text(name)),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pump(const Duration(milliseconds: 600));
  await _escape(tester);
  await tester.pump(const Duration(milliseconds: 300));
}

/// A host whose connect waits on [gate], then comes up or refuses, and keeps
/// what the app wrote to it: a stand-in for a shell that is slow to start.
class _EarlyHost implements SessionTransport, TerminalSession {
  _EarlyHost(this.gate, {this.refuse = false});

  final Completer<void> gate;
  final bool refuse;
  final sent = <String>[];

  @override
  Future<TerminalSession> connect({
    required HostProfile host,
    required SecretStore secrets,
    required int columns,
    required int rows,
    bool shell = true,
    Map<String, String> environment = const {},
    Future<Map<String, String>> Function(ForwardCapable host)? beforeShell,
  }) async {
    await gate.future;
    if (refuse) throw const SshSessionException('Connection refused.');
    status.value = SessionStatus.connected;
    return this;
  }

  @override
  final ValueNotifier<SessionStatus> status = ValueNotifier(
    SessionStatus.connecting,
  );

  @override
  Stream<String> get output => const Stream.empty();

  @override
  String? get failure => null;

  @override
  void send(String data) => sent.add(data);

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}
}

/// Duplicates the shown tab from its chip's right-click menu, and, the moment
/// the new tab is on the strip and before anything is waited for, types into
/// it: a line, Enter, a pasted line, Enter. Each line appends its text to
/// [out], so what reached the shell, in what order and how often, is read
/// off the file. Returns the new tab's terminal.
Future<TerminalView> _duplicateAndTypeAtOnce(
  WidgetTester tester,
  File out,
  String early,
  String pasted,
) async {
  final tabs = find.byWidgetPredicate(
    (w) =>
        w is Tooltip &&
        ((w.message ?? '').startsWith('Close ') || w.message == 'Reconnect'),
  );
  final before = tabs.evaluate().length;
  final first = find
      .ancestor(of: tabs.first, matching: find.byType(InkWell))
      .first;
  await tester.tapAt(
    tester.getCenter(first),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await _pick(tester, 'Duplicate session');
  TerminalView? typed;
  await _until(tester, () {
    if (tabs.evaluate().length != before + 1) return false;
    final views = find.byType(TerminalView).evaluate();
    if (views.isEmpty) return false;
    final view = views.first.widget as TerminalView;
    view.terminal.textInput('echo $early >> ${out.path}');
    view.terminal.keyInput(TerminalKey.enter);
    view.terminal.paste('echo $pasted >> ${out.path}');
    view.terminal.keyInput(TerminalKey.enter);
    typed = view;
    return true;
  }, 'the duplicated tab, typed into the moment it exists');
  return typed!;
}

/// Reads [out] until it holds [lines] lines, then waits a moment and reads it
/// again: that it holds exactly these, once each, in this order.
Future<void> _expectLines(
  WidgetTester tester,
  File out,
  List<String> lines,
) async {
  List<String> read() => out.existsSync()
      ? out.readAsLinesSync().where((l) => l.isNotEmpty).toList()
      : <String>[];
  await _until(
    tester,
    () => read().length >= lines.length,
    'the shell to have run what was typed (it has run ${read()})',
    timeout: const Duration(seconds: 30),
  );
  await tester.pump(const Duration(seconds: 2));
  expect(
    read(),
    lines,
    reason: 'what reached the shell, in order and once each',
  );
}

/// Ends this run's sshbox- sessions on its private tmux server: a test that
/// failed before closing its tab left one, which the next tmux test, that
/// begins by expecting none, then failed on.
Future<void> _killSshboxTmux() async {
  final listed = await Process.run('tmux', [
    'list-sessions',
    '-F',
    '#{session_name}',
  ]);
  for (final name in '${listed.stdout}'.split('\n')) {
    if (name.startsWith('sshbox-')) {
      await Process.run('tmux', ['kill-session', '-t', name]);
    }
  }
}

/// Every session on this run's private tmux server, by name (#447).
Future<List<String>> _tmuxNames() async {
  final listed = await Process.run('tmux', [
    'list-sessions',
    '-F',
    '#{session_name}',
  ]);
  return '${listed.stdout}'.split('\n').where((n) => n.isNotEmpty).toList();
}

/// The sessions Jeansh made, by name.
Future<List<String>> _sshboxNames() async => [
  for (final name in await _tmuxNames())
    if (name.startsWith('sshbox-')) name,
];

/// Sessions of a user's own, made by hand on the run's tmux server.
Future<void> _tmuxMake(List<String> names) async {
  for (final name in names) {
    // A server just killed by the test before can still be going down.
    ProcessResult? made;
    for (var i = 0; i < 8; i++) {
      final logs = Directory.systemTemp.createTempSync('tmuxlog');
      made = await Process.run(
        'sh',
        [
          '-c',
          'exec tmux -vv -f /dev/null new-session -d -s "\$1" -x 80 -y 24 '
              '</dev/null; true',
          'sh',
          name,
        ],
        environment: {'TERM': 'xterm-256color'},
        workingDirectory: logs.path,
      );
      if (made.exitCode != 0) {
        for (final f in logs.listSync().whereType<File>()) {
          final lines = f.readAsLinesSync();
          debugPrint(
            'tmux log ${f.uri.pathSegments.last}: '
            '${lines.skip(lines.length > 25 ? lines.length - 25 : 0).join(" | ")}',
          );
        }
      }
      if (made.exitCode == 0) break;
      debugPrint(
        'tmux new-session $name try $i: ${made.exitCode} ${made.stderr}; '
        'TERM=${Platform.environment['TERM']} '
        'TMUX_TMPDIR=${Platform.environment['TMUX_TMPDIR']} '
        'sockets: ${Process.runSync('sh', ['-c', 'ls -la \$TMUX_TMPDIR/tmux-*/ 2>&1; tmux -V; tail -n 12 /tmux-server-*.log 2>&1 | cut -c1-160; ps -eo pid,args | grep "[t]mux" | cut -c1-120']).stdout}',
      );
      await Future<void>.delayed(const Duration(milliseconds: 750));
    }
    expect(made!.exitCode, 0, reason: 'tmux new-session $name: ${made.stderr}');
  }
}

/// This run's tmux server gone, with whatever a test left on it.
Future<void> _tmuxEnd() async {
  await Process.run('tmux', ['kill-server']);
  await Future<void>.delayed(const Duration(seconds: 1));
}

/// Whether text reading [part] shows at any moment of the next [within],
/// looked for every 100 ms: a toast lives a second.
Future<bool> _toastSeen(
  WidgetTester tester,
  String part, {
  Duration within = const Duration(seconds: 2),
  bool orRecord = false,
}) async {
  final end = DateTime.now().add(within);
  while (true) {
    if (_textHas(part).evaluate().isNotEmpty) return true;
    if (DateTime.now().isAfter(end)) {
      // Its card may have come and gone between two frames: where asked, the
      // app's own record of what it said stands in.
      return orRecord && shownToasts.any((m) => m.contains(part));
    }
    // A toast lasts a second: sampled often, so one frame's delay cannot step
    // over it.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await tester.pump();
  }
}

/// What the one pane of this run's private tmux server is running in the
/// foreground, as tmux names it: `bash`, `cat`.
Future<String> _paneCommand() async {
  final listed = await Process.run('tmux', [
    'list-panes',
    '-a',
    '-F',
    '#{pane_current_command}',
  ]);
  return '${listed.stdout}'.trim().split('\n').first;
}

/// A program in [view]'s tmux pane that asks for bracketed paste, or turns it
/// off, and keeps every byte it reads in the returned file until [stop] is
/// created: what a paste really sends, which the prompt's drawing hides.
/// Its foreground command is `sh`.
Future<({File got, File stop})> _paneRecorder(
  WidgetTester tester,
  TerminalView view, {
  required bool bracketed,
}) async {
  final dir = _scratch();
  final got = File('${dir.path}/got');
  final ready = File('${dir.path}/ready');
  final stop = File('${dir.path}/stop');
  File('${dir.path}/record.sh').writeAsStringSync(
    "printf '\\033[?2004${bracketed ? 'h' : 'l'}'\n"
    'stty raw -echo\n'
    'touch ${ready.path}\n'
    'dd bs=1 of=${got.path} </dev/tty 2>/dev/null &\n'
    'while [ ! -e ${stop.path} ]; do sleep 0.2; done\n'
    'kill \$! 2>/dev/null\n'
    'stty sane\n'
    "printf '\\033[?2004l'\n",
  );
  _run(view, 'sh ${dir.path}/record.sh');
  await _until(tester, ready.existsSync, 'the program to start reading');
  await tester.pump(const Duration(milliseconds: 300));
  return (got: got, stop: stop);
}

/// The tab's tmux client is cut, as a dropped connection takes it, and the
/// tab reconnected: a new terminal drawn from tmux's capture, which holds
/// text and no modes. Returns that terminal's view, focused.
Future<TerminalView> _reattach(WidgetTester tester, TerminalView before) async {
  final clients = await Process.run('tmux', [
    'list-clients',
    '-F',
    '#{client_pid}',
  ]);
  for (final pid in '${clients.stdout}'.trim().split('\n')) {
    Process.killPid(int.parse(pid));
  }
  final reconnect = find.byWidgetPredicate(
    (w) => w is Tooltip && w.message == 'Reconnect',
  );
  await _until(
    tester,
    () => reconnect.evaluate().isNotEmpty,
    'the tab to offer Reconnect',
  );
  await tester.tap(reconnect.first);
  await _until(tester, () {
    final shown = find.byType(TerminalView).evaluate();
    if (shown.isEmpty) return false;
    final now = shown.first.widget as TerminalView;
    return !identical(now.terminal, before.terminal) && _text(now).isNotEmpty;
  }, 'the tab to be rebuilt from the capture');
  await tester.pump(const Duration(seconds: 1));
  // A tap gives the new terminal the keyboard, for Ctrl+V.
  await tester.tap(find.byType(TerminalView).first);
  await tester.pump(const Duration(milliseconds: 500));
  return find.byType(TerminalView).evaluate().first.widget as TerminalView;
}

/// One minimal PNG, a transparent pixel.
final _onePixelPng = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
  'CB0C8AAAAASUVORK5CYII=',
);

/// A Mac's window made 1000 wide through System Events, as a hand would drag
/// it, and put back to its own size when the test ends. The window opens 800
/// wide, which is narrower than a layout that wants 840 dp.
Future<void> _macWidenWindow(WidgetTester tester) async {
  Future<String> mac(String command) async {
    final done = await Process.run('osascript', [
      '-e',
      'tell application "System Events" to tell process "Jeansh" to $command',
    ]);
    expect(done.exitCode, 0, reason: 'System Events: ${done.stderr}');
    return '${done.stdout}'.trim();
  }

  final was = (await mac('get size of window 1')).split(RegExp(r',\s*'));
  addTearDown(() => mac('set size of window 1 to {${was[0]}, ${was[1]}}'));
  await mac('set size of window 1 to {1000, 760}');
  await _until(
    tester,
    () => tester.view.physicalSize.width / tester.view.devicePixelRatio >= 900,
    'the window to be wider than 900 dp',
  );
  await tester.pump(const Duration(milliseconds: 500));
}

// ---- Packed scrollback (#351): helpers -----------------------------------

/// What line [n] of the packed-scrollback tests' output reads. A colour for
/// the line, a background behind the wide characters, bold and underline on
/// the last word, and [pad] after it where a line is to wrap.
String _packedLine(int n, String pad) =>
    '\x1b[3${n % 7 + 1}mline $n \x1b[4${n % 5 + 1}m日本語\x1b[49m '
    '\x1b[1;4mbold\x1b[0m${pad.isEmpty ? '' : ' $pad'}';

/// What [_packedLine] reads once drawn, escapes gone.
String _packedText(int n, String pad) =>
    'line $n 日本語 bold${pad.isEmpty ? '' : ' $pad'}';

/// A file holding [count] lines of [_packedLine], for the shell to `cat`.
File _packedFile(int count, String pad) {
  final file = File('${_scratch().path}/out.txt');
  file.writeAsStringSync(
    '${[for (var n = 0; n < count; n++) _packedLine(n, pad)].join('\n')}\n',
  );
  return file;
}

/// A terminal that packs nothing, given the same output: what a line should
/// read cell by cell, the packed one's twin. Packing is switched off for as
/// long as it is written to or resized, which is synchronous, so the app's
/// own terminals are not caught in it.
class _Twin {
  _Twin(int count, String pad, int cols, int rows) {
    _unpacked(() {
      terminal = Terminal(maxLines: 10000)..resize(cols, rows);
      terminal.write(
        '${[for (var n = 0; n < count; n++) _packedLine(n, pad)].join('\r\n')}'
        '\r\n',
      );
    });
  }

  late final Terminal terminal;

  void resize(int cols, int rows) =>
      _unpacked(() => terminal.resize(cols, rows));

  static void _unpacked(void Function() body) {
    Buffer.compactionEnabled = false;
    try {
      body();
    } finally {
      Buffer.compactionEnabled = true;
    }
  }
}

/// The row of [terminal]'s main buffer that starts line [n] of the output.
int _rowOfLine(Terminal terminal, int n) {
  final lines = terminal.buffer.lines;
  final start = RegExp('^line $n ');
  for (var i = 0; i < lines.length; i++) {
    if (!lines[i].isWrapped && start.hasMatch(lines[i].getText())) return i;
  }
  return -1;
}

/// How many lines of [terminal]'s buffer are held packed, read off without
/// unpacking any of them.
int _packedCount(Terminal terminal) {
  final lines = terminal.buffer.lines;
  var packed = 0;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].isPacked) packed++;
  }
  return packed;
}

/// Where two lines differ, cell by cell over [cols], or null where they read
/// the same: the character, its width, both colours and its attributes.
String? _lineDiff(BufferLine a, BufferLine b, int cols) {
  if (a.isWrapped != b.isWrapped) {
    return 'wrapped ${a.isWrapped} v ${b.isWrapped}';
  }
  for (var i = 0; i < cols && i < a.length && i < b.length; i++) {
    if (a.getCodePoint(i) != b.getCodePoint(i) ||
        a.getWidth(i) != b.getWidth(i) ||
        a.getForeground(i) != b.getForeground(i) ||
        a.getBackground(i) != b.getBackground(i) ||
        a.getAttributes(i) != b.getAttributes(i)) {
      return 'col $i: '
          'char ${a.getCodePoint(i)} v ${b.getCodePoint(i)}, '
          'width ${a.getWidth(i)} v ${b.getWidth(i)}, '
          'fg ${a.getForeground(i)} v ${b.getForeground(i)}, '
          'bg ${a.getBackground(i)} v ${b.getBackground(i)}, '
          'attrs ${a.getAttributes(i)} v ${b.getAttributes(i)}';
    }
  }
  return null;
}

/// The rows from line 0 to line [last] of [view] against [twin]'s: every cell
/// alike. Returns what differed first, as a line, or null.
String? _packedAgainstTwin(Terminal view, Terminal twin, int last, int cols) {
  final at = _rowOfLine(view, 0);
  final twinAt = _rowOfLine(twin, 0);
  final end = _rowOfLine(twin, last);
  if (at < 0 || twinAt < 0 || end < 0) {
    return 'no line 0 or line $last found ($at, $twinAt, $end)';
  }
  for (var k = 0; k <= end - twinAt; k++) {
    final diff = _lineDiff(
      view.buffer.lines[at + k],
      twin.buffer.lines[twinAt + k],
      cols,
    );
    if (diff != null) return 'row $k from line 0: $diff';
  }
  return null;
}

/// The viewport's rows as one string per row, every cell's character and
/// look in it, so two takings of it can be compared whole.
List<String> _viewportLook(Terminal terminal) {
  final lines = terminal.buffer.lines;
  final top = lines.length - terminal.viewHeight;
  return [
    for (var i = top; i < lines.length; i++)
      [
        for (var c = 0; c < terminal.viewWidth && c < lines[i].length; c++)
          '${lines[i].getCodePoint(c)}/${lines[i].getForeground(c)}/'
              '${lines[i].getBackground(c)}/${lines[i].getAttributes(c)}',
      ].join(' '),
  ];
}

/// [view]'s shell made to `cat` [file], and waited for until the last of its
/// [count] lines is drawn.
Future<void> _catPacked(
  WidgetTester tester,
  TerminalView view,
  File file,
  int count,
) async {
  _run(view, 'cat ${file.path}');
  final last = RegExp('^line ${count - 1} ');
  await _until(
    tester,
    () {
      final lines = view.terminal.buffer.lines;
      for (var i = lines.length - 1; i >= 0 && i > lines.length - 60; i--) {
        if (last.hasMatch(lines[i].getText())) return true;
      }
      return false;
    },
    'the last line of the output to be drawn',
    timeout: const Duration(seconds: 60),
  );
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  _test('it is a real desktop, not a faked one', (tester) async {
    // No override anywhere: this is what the embedder really reports. If this
    // ever passes under `flutter test` the suite is not running where it
    // claims to be.
    expect(
      defaultTargetPlatform,
      anyOf(TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.macOS),
    );
    expect(isDesktop, isTrue);
  });

  // Issue #133: the UI text size at its largest, set as a person sets it, by
  // a drag on Settings' own slider, and the app still usable on the real
  // embedder: Settings to its end, Home, and a Local shell whose terminal
  // keeps the columns and rows it had. Any overflow on the way fails it.
  _test('the UI text size at its largest leaves Home, Settings and a '
      'terminal usable, the terminal at its own size', (tester) async {
    addTearDown(() => uiTextSize.choose(1));
    await uiTextSize.choose(1);
    await _launch(tester);
    await _shot(tester, 'desktop-home-default');
    final before = await _localShell(tester);
    final columns = before.terminal.viewWidth;
    final rows = before.terminal.viewHeight;
    await _shot(tester, 'desktop-terminal-default');
    await _closeTabs(tester);

    await _settings(tester, 'terminal');
    await _shot(tester, 'desktop-settings-default');
    // The Terminal section's own scroll: Home's tab strip under it is a list
    // too.
    final page = _settingsScroll('terminal');
    await tester.scrollUntilVisible(
      _label('UI text size'),
      300,
      scrollable: page,
    );
    await tester.scrollUntilVisible(
      find.byType(TuiSlider).first,
      100,
      scrollable: page,
    );
    final slider = find.byType(TuiSlider).first;
    await tester.pumpAndSettle();
    await tester.drag(slider, const Offset(3000, 0));
    await tester.pumpAndSettle();
    expect(uiTextSize.value, UiTextSize.max);
    expect(find.text('160%'), findsOneWidget);
    await _shot(tester, 'desktop-settings-largest');

    // Settings to its end at that size.
    await tester.scrollUntilVisible(
      _label('Programs may copy to the clipboard'),
      300,
      scrollable: page,
    );
    await tester.pumpAndSettle();
    await _backHome(tester);
    expect(
      MediaQuery.textScalerOf(tester.element(find.byTooltip('Settings')))
          .scale(13),
      closeTo(13 * UiTextSize.max, 0.01),
    );
    await _shot(tester, 'desktop-home-largest');

    final after = await _localShell(tester);
    expect(
      MediaQuery.textScalerOf(tester.element(find.byWidget(after))).scale(13),
      13,
      reason: 'a terminal takes the content size alone',
    );
    expect(after.terminal.viewWidth, columns);
    expect(after.terminal.viewHeight, rows);
    await _shot(tester, 'desktop-terminal-largest');
    await _closeTabs(tester);
  });

  _test('the app boots and draws Home', (tester) async {
    await _launch(tester);

    // If a plugin threw on the way up — secure storage with no Secret Service,
    // notifications, app_links — this is where it shows, as nothing drawn.
    expect(_label('Jeansh'), findsWidgets);
    expect(find.text('Terminal buddy in your pocket'), findsOneWidget);
  });

  _test('a desktop offers a shell on the machine itself', (tester) async {
    await _launch(tester);

    // Desktop only, through flutter_pty: a phone has no pty to open. This is
    // native code, so no widget test can reach it — the card being here means
    // the plugin loaded on this embedder.
    // Home's card, not a Local shell tab a test before left open and a
    // launch brought back, which bears the same name.
    expect(_homeCard('Local shell'), findsOneWidget);
  });

  // Deliberately not tested here: that a desktop drops the key bar and the
  // magic key. Both only exist on a terminal page, so asserting their absence
  // on Home would pass on a phone too — a test that cannot fail. It needs a
  // live session, which means the runner's own sshd; it belongs with that work
  // rather than as a green tick that proves nothing. desktop_test.dart covers
  // the choice itself against a faked platform.

  _test('Settings offers updates, and says so honestly when it cannot', (
    tester,
  ) async {
    await _launch(tester);

    await settingsSection.choose('updates');
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle(_settleStep);

    // Asserted before scrolling, so a Settings page that never opened fails
    // saying that rather than "no Updates section", which would send the next
    // reader looking at the updater.
    expect(find.text('Settings'), findsWidgets);

    // Updates is the last section, well below the fold: a ListView does not
    // build what is off screen, so find.text would report it missing on a page
    // that has it. Scroll until it is built rather than weakening the
    // assertion.
    await tester.scrollUntilVisible(
      _label('Check for updates'),
      300,
      scrollable: _settingsScroll('updates'),
    );
    await tester.pumpAndSettle();

    // Desktop only: Android updates through Play, so this section is not built
    // there at all.
    // The list's row and the section's own heading both say it.
    expect(_label('Updates'), findsWidgets);
    expect(_label('Check for updates'), findsOneWidget);

    // With no JEANSH_UPDATE_HOST baked in — which is every build until the
    // bucket is served — the row must say the build takes no updates rather
    // than offering a check that could only fail. A release build with a host
    // baked in says which version it is instead, so accept either and fail on
    // silence.
    expect(
      find.textContaining(RegExp('takes no updates|This is Jeansh')),
      findsOneWidget,
    );
  });

  // UAT issue #13. OSC 52 lets a program copy to the clipboard, which Jeansh
  // allows, and also ask for it back, `ESC ] 52 ; c ; ? BEL`, which it must
  // never answer: the answer goes to the host, password and all. xterm2's own
  // view answers it for a focused terminal, and every build before b11f5bc
  // let it. ClipboardTerminal is what refuses.
  //
  // Here rather than on Android: xterm2 answers only while its view holds
  // focus, and a Maestro flow typing through the soft keyboard never gives it
  // focus, so a leaking build read as refused there — twice, in mutation runs.
  // A desktop terminal holds focus the way a hardware keyboard gives it.
  //
  // Three things make the silence mean something, and each is asserted: the
  // view has focus; the program's copy of a canary landed on the clipboard,
  // which _programCopied only lets a focused terminal do, so there is
  // something to leak; and the reply is read where the program read it. A
  // mutation run of the pre-fix terminal must fail this test.
  _test(
    'a program in the shell cannot read the clipboard back',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      // A program's write now asks first (#432); this test needs the canary
      // on the clipboard, so the setting is Always for it, and Ask again after.
      await clipboardWrite.choose(ClipboardWrite.always);
      addTearDown(() => clipboardWrite.choose(ClipboardWrite.ask));
      await _launch(tester);
      final view = await _localShell(tester);

      final dir = _scratch();
      final reply = File('${dir.path}/reply');
      final done = File('${dir.path}/done');
      // Plain sh, and no `timeout`, which a Mac does not have. The reader is
      // given the terminal outright: sh hands a background job /dev/null.
      final script = File('${dir.path}/query.sh')
        ..writeAsStringSync('''
printf '\\033]52;c;%s\\a' "\$(printf e2e-canary | base64)"
sleep 1
stty -echo raw
printf '\\033]52;c;?\\a'
cat -v < /dev/tty > '${reply.path}' & reader=\$!
sleep 2
kill \$reader
stty sane
touch '${done.path}'
''');

      _run(view, 'sh ${script.path}');
      await _until(tester, done.existsSync, 'the query script to finish');

      expect(
        await _clipboard(),
        'e2e-canary',
        reason:
            'the program\'s copy never reached the clipboard, so an empty reply '
            'would prove nothing: a leaking terminal answers from the clipboard, '
            'and an empty one gives it nothing to send',
      );
      final answer = reply.readAsStringSync();
      // The length is what is logged. A failure shows the bytes too, which
      // can only be the canary above: the clipboard is this run's own display's.
      debugPrint('OSC 52 query reply: ${answer.length} bytes');
      expect(
        answer,
        isEmpty,
        reason: 'the terminal answered a clipboard query: a host can read it',
      );

      await _closeTabs(tester);
    },
  );

  // #12, #10 and the terminal half of #11: what a mouse selects in a desktop
  // terminal is copied as it reads, gaps and all. Claude Code draws a gap by
  // moving the cursor over it rather than printing a space, and xterm2's own
  // getText leaves out every cell nothing was written to, so a line drawn
  // `git ESC[1C push ESC[1C origin` copied as gitpushorigin until every copy
  // went through selectedText. Drawn here the same way, selected with a real
  // mouse drag, which copy on select — on by default on a desktop — puts on
  // the clipboard, and copied again from the right-click menu.
  _test(
    'a mouse selection copies what the line reads, a drawn gap as a space',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      await _launch(tester);
      final view = await _localShell(tester);
      final script = File('${_scratch().path}/draw.sh')
        ..writeAsStringSync("printf 'git\\033[1Cpush\\033[1Corigin\\n'\n");
      _run(view, 'sh ${script.path}');

      // Found by what xterm2 itself makes of the line, gaps or none.
      final lines = view.terminal.buffer.lines;
      final drawn = RegExp(r'^git ?push ?origin');
      var row = -1;
      try {
        await _until(tester, () {
          for (var i = 0; i < lines.length; i++) {
            if (drawn.hasMatch(lines[i].getText())) row = i;
          }
          return row >= 0;
        }, 'the line to be drawn');
      } on TestFailure {
        // What the terminal holds instead: this test's own shell and nothing
        // else, so it says whether the command ran at all.
        final shown = _text(view);
        final tail = shown.sublist(shown.length > 12 ? shown.length - 12 : 0);
        debugPrint('The terminal holds:\n${tail.join('\n')}');
        rethrow;
      }

      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      Offset cell(int col) => render.localToGlobal(
        render.getOffset(CellOffset(col, row)) +
            Offset(render.cellSize.width / 2, render.lineHeight / 2),
      );
      Future<String?> copied() async {
        String? now;
        await _until(
          tester,
          () async => (now = await _clipboard()) != 'untouched',
          'something to be copied',
        );
        return now;
      }

      // Across the fifteen cells of the line, a cell at a time.
      await Clipboard.setData(const ClipboardData(text: 'untouched'));
      final mouse = await tester.startGesture(
        cell(0),
        kind: PointerDeviceKind.mouse,
      );
      for (var col = 1; col < 15; col++) {
        await mouse.moveTo(cell(col));
        await tester.pump();
      }
      await mouse.up();
      expect(
        await copied(),
        'git push origin',
        reason: 'copy on select copied the selection without its drawn gaps',
      );

      await Clipboard.setData(const ClipboardData(text: 'untouched'));
      await tester.tapAt(
        cell(5),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      // Every toast gone first: toasts sit over every menu, and on Windows
      // and Linux, below the window's buttons, one covers the menu's Copy.
      // A moment first, for a toast the click itself brings up.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
      await _until(
        tester,
        () => find.byType(TuiToastCard).evaluate().isEmpty,
        'the toasts to go',
      );
      await _pick(tester, 'Copy');
      expect(
        await copied(),
        'git push origin',
        reason: 'the right-click menu copied the selection without its gaps',
      );

      await _closeTabs(tester);
    },
  );

  // #395: a path with escaped or quoted spaces is one link. Printed the way a
  // shell writes one, `ini\ file\(20\).txt`, or the way ls quotes one,
  // `'other file.txt'`, a Ctrl+click opens it in a file tab; a selection of one
  // opens from the right-click menu; and what is not a path (`foo\ bar`, a
  // selection with `; rm -rf victim` after it) opens nothing and runs nothing.
  // Mouse and key events through the test binding, as the link test above.
  _test(
    'a path with escaped or quoted spaces opens as one link, and no more',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      final dir = _scratch();
      final d = dir.path;
      File('$d/ini file(20).txt').writeAsStringSync('first\n');
      File('$d/other file.txt').writeAsStringSync('second\n');
      File('$d/third file.txt').writeAsStringSync('third\n');
      final victim = Directory('$d/victim')..createSync();
      File('${victim.path}/keep').writeAsStringSync('keep\n');
      File('$d/list.txt').writeAsStringSync(
        'see $d/ini\\ file\\(20\\).txt\n'
        'see foo\\ bar\n'
        'see $d/third\\ file.txt\n'
        'see $d/third\\ file.txt; rm -rf victim\n',
      );
      await _launch(tester);
      final view = await _localShell(tester);
      _run(view, 'cd $d; cat list.txt; ${_lsQuoted(d)}');
      final lines = view.terminal.buffer.lines;
      int rowWhere(bool Function(String) test) {
        for (var i = 0; i < lines.length; i++) {
          if (test(lines[i].getText())) return i;
        }
        return -1;
      }

      await _until(
        tester,
        () =>
            rowWhere((l) => l.contains("other file.txt'")) >= 0 &&
            rowWhere((l) => l.contains('; rm -rf victim')) >= 0,
        'the list and ls to be drawn',
      );
      Offset cell(int col, int row) {
        final render = tester
            .state<TerminalViewState>(find.byType(TerminalView))
            .renderTerminal;
        return render.localToGlobal(
          render.getOffset(CellOffset(col, row)) +
              Offset(render.cellSize.width / 2, render.lineHeight / 2),
        );
      }

      // A file tab covers the shell when it opens: back to the shell's own.
      Future<void> backToShell() async {
        await tester.tap(find.text('Local shell').first);
        await tester.pump(const Duration(milliseconds: 500));
        await _until(
          tester,
          () => find.byType(TerminalView).hitTestable().evaluate().isNotEmpty,
          'the shell tab to show again',
        );
      }

      // File tabs on the strip (a hidden page is not built, so the pages
      // themselves cannot be counted): their chips read "host · file".
      int tabs() => find
          .byWidgetPredicate(
            (w) =>
                w is Tooltip &&
                (w.message ?? '').startsWith('Close ') &&
                (w.message ?? '').contains(' · '),
          )
          .evaluate()
          .length;
      Future<void> ctrlClick(Offset at) async {
        await tester.sendKeyDownEvent(_linkKey);
        await tester.tapAt(at, kind: PointerDeviceKind.mouse);
        await tester.sendKeyUpEvent(_linkKey);
        await tester.pump(const Duration(milliseconds: 300));
      }

      // Drags from column [from] to [to] (inclusive) of [row], a cell at a time.
      Future<void> select(int row, int from, int to) async {
        final mouse = await tester.startGesture(
          cell(from, row),
          kind: PointerDeviceKind.mouse,
        );
        for (var col = from + 1; col <= to; col++) {
          await mouse.moveTo(cell(col, row));
          await tester.pump();
        }
        await mouse.up();
        await tester.pump(const Duration(milliseconds: 300));
      }

      Future<void> menuAt(Offset at) async {
        await tester.tapAt(
          at,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await tester.pump();
        await _until(
          tester,
          () => find.byType(TuiToastCard).evaluate().isEmpty,
          'the toasts to go',
        );
      }

      // Negatives first: nothing opens.
      final foo = rowWhere((l) => l.startsWith('see foo'));
      await ctrlClick(cell(7, foo));
      await Future<void>.delayed(const Duration(seconds: 2));
      await tester.pump();
      expect(tabs(), 0, reason: 'Ctrl+click on foo\\ bar opened a file');

      // A selection with a command behind the path: Open selection does
      // nothing, and nothing runs.
      final unsafe = rowWhere((l) => l.contains('; rm -rf victim'));
      final unsafeEnd = lines[unsafe].getText().trimRight().length - 1;
      await select(unsafe, 4, unsafeEnd);
      await menuAt(cell(10, unsafe));
      await _pick(tester, 'Open selection');
      await Future<void>.delayed(const Duration(seconds: 2));
      await tester.pump();
      expect(tabs(), 0, reason: 'Open selection opened a path with a command');
      expect(
        File('${victim.path}/keep').existsSync(),
        isTrue,
        reason: 'the selection ran its rm -rf',
      );
      await tester.tapAt(cell(0, unsafe), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 300));

      // Positive 1: an escaped path, Ctrl+click.
      final ini = rowWhere((l) => l.contains('ini\\ file\\(20\\).txt'));
      final iniCol = lines[ini].getText().indexOf('ini\\');
      await ctrlClick(cell(iniCol + 2, ini));
      await _until(
        tester,
        () => tabs() == 1,
        'Ctrl+click on the escaped path to open a file tab',
      );
      await backToShell();

      // Positive 2: ls's quoted name, Ctrl+click.
      final quoted = rowWhere((l) => l.contains("other file.txt'"));
      final quotedCol = lines[quoted].getText().indexOf('other file');
      debugPrint('ls row $quoted col $quotedCol: ${lines[quoted].getText()}');
      await ctrlClick(cell(quotedCol + 3, quoted));
      await _until(
        tester,
        () => tabs() == 2,
        "Ctrl+click on ls's quoted name to open a file tab",
      );
      await backToShell();

      // Positive 3: a selection of the escaped path, Open selection.
      final third = rowWhere(
        (l) =>
            l.trimRight().endsWith('third\\ file.txt') && l.startsWith('see'),
      );
      final thirdEnd = lines[third].getText().trimRight().length - 1;
      await select(third, 4, thirdEnd);
      await menuAt(cell(10, third));
      await _pick(tester, 'Open selection');
      await _until(
        tester,
        () => tabs() == 3,
        'Open selection to open the third file in a tab',
      );
      expect(File('${victim.path}/keep').existsSync(), isTrue);
      await _closeTabs(tester);
    },
  );

  // #326 1.3, JEANSH-H on a Mac: after a session is duplicated, and after a
  // tab before it closes (its page moves to another slot of the tab stack),
  // a trackpad scroll still moves the scrollback of a tmux pane.
  _test(
    'a trackpad scroll still works after a session is duplicated and after a '
    'tab before it closes',
    skip: Platform.isMacOS ? null : "a Mac trackpad, through CoreGraphics",
    (tester) async {
      await _realPointer(() async {
        await _launch(tester);
        final first = await _localShell(tester, tmux: true);
        _run(first, 'echo first-tab');
        final close = find.byWidgetPredicate(
          (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
        );
        final tabs = find.byWidgetPredicate(
          (w) =>
              w is Tooltip &&
              ((w.message ?? '').startsWith('Close ') ||
                  w.message == 'Reconnect'),
        );
        final before = tabs.evaluate().length;
        final chip = find
            .ancestor(of: close.first, matching: find.byType(InkWell))
            .first;
        await tester.tapAt(
          tester.getCenter(chip),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, 'Duplicate session');
        await _until(
          tester,
          () => tabs.evaluate().length == before + 1,
          'a duplicated shell',
        );
        await tester.pump(const Duration(seconds: 2));

        Future<void> scrolls(String when) async {
          // The shown one, the focused: a hidden tab's terminal is not built.
          final view = find
              .byType(TerminalView)
              .evaluate()
              .map((e) => e.widget as TerminalView)
              .firstWhere((t) => t.focusNode?.hasFocus ?? false);
          _run(view, 'seq 1 400');
          await _until(
            tester,
            () => _text(view).any((line) => line.trim() == '400'),
            'seq to print 400 lines ($when)',
          );
          final scroll = tester.state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(TerminalView),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          scroll.position.jumpTo(scroll.position.maxScrollExtent - 600);
          await tester.pump();
          final from = scroll.position.pixels;
          await _trackpad(
            tester,
            tester.getRect(find.byType(TerminalView)).center,
          );
          expect(
            scroll.position.pixels,
            isNot(from),
            reason: 'the scrollback did not move $when, from $from',
          );
        }

        await scrolls('after Duplicate session');
        // The first tab, the one before the shell on show, closes.
        await tester.tap(close.first);
        await tester.pump(const Duration(seconds: 1));
        await scrolls('after the tab before it closed');
        await _closeTabs(tester);
      });
    },
  );

  // #154 Mac 3: a Markdown file with many Mermaid blocks, opened in the
  // editor, draws every diagram it shows and never an error box (the grey area
  // a release build's ErrorWidget was, with 27 of them in a web view each).
  _test(
    'a Markdown file with thirty Mermaid blocks draws them with no error box',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      final dir = _shortScratch();
      final fences = StringBuffer('# Diagrams\n');
      for (var i = 1; i <= 30; i++) {
        fences.write(
          '\n\nBlock $i\n\n```mermaid\ngraph LR\n  A$i --> B$i\n```\n',
        );
      }
      final file = File('${dir.path}/many.md')
        ..writeAsStringSync(fences.toString());
      await _launch(tester);
      final view = await _localShell(tester);
      _run(view, 'jeansh ${file.path}');
      await _until(
        tester,
        () => find.byType(FileEditorPage).evaluate().isNotEmpty,
        'the Markdown file to open',
      );
      await _until(
        tester,
        () => find.byType(MermaidCanvas).evaluate().isNotEmpty,
        'a diagram to be drawn',
      );
      final scrollable = find
          .descendant(
            of: find.byType(FileEditorPage),
            matching: find.byType(Scrollable),
          )
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      var seen = 0;
      final errors = <String>[];
      for (var at = 0.0; ; at += 500) {
        position.jumpTo(at.clamp(0, position.maxScrollExtent));
        await tester.pump(const Duration(milliseconds: 250));
        seen = seen < find.byType(MermaidCanvas).evaluate().length
            ? find.byType(MermaidCanvas).evaluate().length
            : seen;
        if (find.byType(ErrorWidget).evaluate().isNotEmpty) {
          errors.add('at $at');
        }
        if (at >= position.maxScrollExtent) break;
      }
      expect(errors, isEmpty, reason: 'an error box drew $errors');
      expect(tester.takeException(), isNull);
      expect(seen, greaterThan(1), reason: 'only $seen diagrams were drawn');
      debugPrint('many mermaid: up to $seen diagrams at once, no error box');
      await _closeTabs(tester);
    },
  );
  // The user's real case (#395, path-links-local): Claude Code shows a dropped
  // file's path with its spaces bare, `…/message (48).txt`, so the first word
  // is no file; the host is asked about the longer names, longest first. A
  // Ctrl+click on the first word of such a line opens the file; the escaped
  // form still does; a bare path naming nothing says "Not found" and opens no
  // tab. Plain shell and tmux pane both.
  for (final tmux in [false, true]) {
    _test(
      'a path printed with bare spaces opens the file the host has, '
      '${tmux ? 'in a tmux pane' : 'in a plain shell'}',
      skip: Platform.isWindows
          ? _powershell
          : tmux && Process.runSync('which', ['tmux']).exitCode != 0
          ? 'no tmux on this machine'
          : null,
      (tester) async {
        final dir = _scratch();
        final d = dir.path;
        File('$d/message (48).txt').writeAsStringSync('bare one\n');
        File('$d/memo (12).txt').writeAsStringSync('escaped one\n');
        File('$d/list.txt').writeAsStringSync(
          'see $d/message (48).txt\n'
          'see $d/memo\\ \\(12\\).txt\n'
          'see $d/ghost note (3).txt\n',
        );
        await _launch(tester);
        final view = await _localShell(tester, tmux: tmux);
        _run(view, 'cat $d/list.txt');
        final lines = view.terminal.buffer.lines;
        int rowWhere(bool Function(String) test) {
          for (var i = 0; i < lines.length; i++) {
            if (test(lines[i].getText())) return i;
          }
          return -1;
        }

        await _until(
          tester,
          () => rowWhere((l) => l.contains('ghost note (3).txt')) >= 0,
          'the list to be drawn',
        );
        Offset cell(int col, int row) {
          final render = tester
              .state<TerminalViewState>(find.byType(TerminalView))
              .renderTerminal;
          return render.localToGlobal(
            render.getOffset(CellOffset(col, row)) +
                Offset(render.cellSize.width / 2, render.lineHeight / 2),
          );
        }

        int tabs() => find
            .byWidgetPredicate(
              (w) =>
                  w is Tooltip &&
                  (w.message ?? '').startsWith('Close ') &&
                  (w.message ?? '').contains(' · '),
            )
            .evaluate()
            .length;
        Future<void> ctrlClickWord(String text, int inside) async {
          final row = rowWhere((l) => l.contains(text));
          final col = lines[row].getText().indexOf(text) + inside;
          await tester.sendKeyDownEvent(_linkKey);
          await tester.tapAt(cell(col, row), kind: PointerDeviceKind.mouse);
          await tester.sendKeyUpEvent(_linkKey);
          await tester.pump(const Duration(milliseconds: 300));
        }

        Future<void> backToShell() async {
          await tester.tap(find.text('Local shell').first);
          await tester.pump(const Duration(milliseconds: 500));
          await _until(
            tester,
            () => find.byType(TerminalView).hitTestable().evaluate().isNotEmpty,
            'the shell tab to show again',
          );
        }

        // Negative first: a bare path naming nothing opens no tab and says so.
        await ctrlClickWord('$d/ghost', 4);
        await _until(
          tester,
          () => find.textContaining('Not found').evaluate().isNotEmpty,
          'the missing path to be said "Not found"',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
        await tester.pump();
        expect(tabs(), 0, reason: 'a path that is no file opened a tab');

        await _until(
          tester,
          () => find.byType(TuiToastCard).evaluate().isEmpty,
          'the toast to go',
          timeout: const Duration(seconds: 20),
        );
        // Positive: the bare path, on its first word.
        await ctrlClickWord('$d/message', 4);
        await _until(
          tester,
          () => tabs() == 1,
          'Ctrl+click on the bare-space path to open its file',
        );
        await backToShell();

        // And the escaped form still opens its own.
        await ctrlClickWord('$d/memo', 4);
        await _until(
          tester,
          () => tabs() == 2,
          'Ctrl+click on the escaped path to open its file',
        );
        await _closeTabs(tester);
      },
    );
  }

  // #131, then #333: a terminal selection holding Mermaid is shown as a
  // diagram from the right-click menu. A flowchart is drawn natively, so it
  // is offered on every desktop; a pie only Mermaid in a web view draws, so
  // it is offered only where there is one, the Mac, whose dialog shows its
  // source and Open in Mermaid. Real OS input: the drag and the right-click
  // go through xdotool or CoreGraphics.
  _test(
    'a selection holding Mermaid is shown as a diagram, drawn natively',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      await _launch(tester);
      final view = await _localShell(tester);
      final script = File('${_scratch().path}/diagram.sh')
        ..writeAsStringSync(
          "printf '  \\140\\140\\140mermaid\\n  graph TD\\n    A --> B\\n"
          "  \\140\\140\\140\\n'\n"
          "printf '  \\140\\140\\140mermaid\\n  pie title Pets\\n"
          "    Dogs : 3\\n  \\140\\140\\140\\n'\n",
        );
      _run(view, 'sh ${script.path}');

      final lines = view.terminal.buffer.lines;
      // The fence opening the block whose first line starts with [kind].
      int open(String kind) {
        for (var i = lines.length - 4; i >= 0; i--) {
          if (lines[i].getText().trim() == '```mermaid' &&
              lines[i + 1].getText().trim().startsWith(kind) &&
              lines[i + 3].getText().trim() == '```') {
            return i;
          }
        }
        return -1;
      }

      await _until(
        tester,
        () => open('graph TD') >= 0 && open('pie') >= 0,
        'the two mermaid blocks to be drawn',
      );

      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      Offset cell(int col, int row) => render.localToGlobal(
        render.getOffset(CellOffset(col, row)) +
            Offset(render.cellSize.width / 2, render.lineHeight / 2),
      );
      // The block at [at] selected with a real drag, and the menu opened on
      // it with a real right-click.
      Future<void> menuOn(int at) async {
        await _realPointer(() async {
          final from = cell(0, at);
          await _osMouse(tester, [
            'move ${from.dx} ${from.dy}',
            'down',
            'sleep 60',
            for (final (col, row) in [
              (6, at + 1),
              (10, at + 2),
              (5, at + 3),
            ]) ...[
              'move ${cell(col, row).dx} ${cell(col, row).dy}',
              'sleep 60',
            ],
            'up',
          ]);
          await _until(
            tester,
            () => find.byType(TuiToastCard).evaluate().isEmpty,
            'the toasts to go',
          );
          await _realRightClick(tester, cell(4, at + 1));
        });
        await _until(
          tester,
          () => _label('Copy').evaluate().isNotEmpty,
          'the menu to open',
        );
      }

      // The flowchart: offered, and drawn natively in the dialog.
      await menuOn(open('graph TD'));
      expect(
        _label('Show as diagram'),
        findsOneWidget,
        reason: 'a flowchart is drawn natively, yet Show as diagram is missing',
      );
      await _pick(tester, 'Show as diagram');
      await _until(
        tester,
        () => find.byType(MermaidBlock).evaluate().isNotEmpty,
        'the diagram dialog',
      );
      expect(
        tester.widget<MermaidBlock>(find.byType(MermaidBlock)).source,
        'graph TD\n  A --> B\n',
      );
      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(find.byType(MermaidCanvas), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(MermaidCanvas)).label,
        startsWith('Flowchart: A, B'),
      );
      semantics.dispose();
      expect(find.byType(MermaidView), findsNothing);
      expect(find.textContaining('not drawn natively'), findsNothing);
      debugPrint(
        '✅ terminal: graph TD selected, Show as diagram drew it natively',
      );
      await _grab(tester, 'desktop-mermaid-terminal-flowchart');
      await tester.tap(find.text('CLOSE'));
      await _until(
        tester,
        () => find.byType(MermaidBlock).evaluate().isEmpty,
        'the dialog to close',
      );

      // The pie: no native drawing. With no web view it is not offered at
      // all; on the Mac it is, and shows its source.
      await menuOn(open('pie'));
      if (!hasWebView) {
        expect(
          _label('Show as diagram'),
          findsNothing,
          reason: 'a pie with no web view to draw it was offered',
        );
        debugPrint('✅ terminal: a pie selection offers no Show as diagram');
        await _escape(tester);
      } else {
        await _pick(tester, 'Show as diagram');
        await _until(
          tester,
          () => find.byType(MermaidBlock).evaluate().isNotEmpty,
          'the diagram dialog',
        );
        expect(find.byType(MermaidCanvas), findsNothing);
        expect(find.text('pie is not drawn natively'), findsOneWidget);
        expect(_label('Open in Mermaid'), findsOneWidget);
        debugPrint(
          '✅ terminal: a pie shows its source and Open in Mermaid, no canvas',
        );
        await _grab(tester, 'desktop-mermaid-terminal-pie');
        await tester.tap(find.text('CLOSE'));
        await tester.pump(const Duration(milliseconds: 600));
      }
      await _closeTabs(tester);
    },
  );

  // #9 and the tab half of #11. Duplicate session on a Local shell's tab
  // opened nothing and said "That host is no longer saved": openHost looked
  // every id up among the saved hosts, and `local` never is one. A mouse has
  // no long press, so on a desktop the tab's menu is a right-click away.
  _test('a right-click on a Local shell tab duplicates it', (tester) async {
    await _launch(tester);
    await _localShell(tester);
    // Counted rather than assumed one: the tests before this left Local
    // tabs, which come back with each launch.
    // A tab reads whatever title its shell gives itself, so tabs are found
    // by their close button, "Close <title>" — "Reconnect" once its shell
    // has ended. Counted on the strip rather than by terminals, which a
    // restored tab builds and swaps as it reconnects.
    final close = find.byWidgetPredicate(
      (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
    );
    final tabs = find.byWidgetPredicate(
      (w) =>
          w is Tooltip &&
          ((w.message ?? '').startsWith('Close ') || w.message == 'Reconnect'),
    );
    final before = tabs.evaluate().length;
    int logged(String line) => line.allMatches(appLog.current).length;
    final dups = logged('action tab duplicate');

    // Right-clicked on the chip that holds a close button. Any Local tab
    // duplicates the same way.
    final chip = find
        .ancestor(of: close.first, matching: find.byType(InkWell))
        .first;
    await tester.tapAt(
      tester.getCenter(chip),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await _pick(tester, 'Duplicate session');
    await _until(
      tester,
      () => tabs.evaluate().length == before + 1,
      'a second Local shell',
    );
    expect(find.textContaining('no longer saved'), findsNothing);
    // #223: the action is in the log once, by a word or two, and the menu
    // that was open before it logged none.
    expect(logged('action tab duplicate'), dups + 1);
    await _closeTabs(tester);
  });

  // #469. Duplicate session opens the same folder and runs the program again,
  // behind a question the first time. A Local shell in tmux, on a tmux server
  // of the run's own: Linux, and a Mac on CI. The program is a python that
  // sleeps, with a folder holding a space and a quoted argument, so what is
  // typed is the full command line, and ps and the process's own folder say
  // what really ran where. Real clicks; the test types nothing into the copy.
  final dupSkip = Platform.isWindows
      ? 'a Windows Local shell is PowerShell, with no tmux'
      : Platform.isMacOS && Platform.environment['CI'] != 'true'
      ? "off CI a Mac's tmux server is its user's own"
      : null;

  Future<({Directory dir, String tag, TerminalView view})> dupStart(
    WidgetTester tester, {
    bool tmux = true,
  }) async {
    final tag = 'dup${DateTime.now().millisecondsSinceEpoch % 1000000}';
    final root = _shortScratch();
    final dir = Directory('${root.path}/a b')..createSync();
    addTearDown(() async {
      await Process.run('pkill', ['-f', '--', '--flag-$tag']);
      root.deleteSync(recursive: true);
    });
    await duplicateTab.choose(DuplicateTabMode.run);
    for (final each in duplicateTrust.trustedPrograms) {
      await duplicateTrust.removeProgram(each);
    }
    for (final host in duplicateTrust.trustedHosts.keys.toList()) {
      await duplicateTrust.removeHost(host);
    }
    await _launch(tester);
    final view = await _localShell(tester, tmux: tmux);
    _run(
      view,
      "cd '${dir.path}' && python3 -c 'import time; time.sleep(999)' "
      '--flag-$tag',
    );
    await _until(
      tester,
      () async => (await dupPids(tag)).length == 1,
      'the program to run in the first tab',
    );
    return (dir: dir, tag: tag, view: view);
  }

  Future<void> dupRightClick(WidgetTester tester) async {
    final close = find.byWidgetPredicate(
      (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
    );
    await tester.tapAt(
      tester.getCenter(
        find.ancestor(of: close.first, matching: find.byType(InkWell)).first,
      ),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await _pick(tester, 'Duplicate session');
  }

  Future<void> dupDialog(WidgetTester tester) => _until(
    tester,
    () => _label('Run it in the new tab?').evaluate().isNotEmpty,
    'the question before the program runs again',
  );

  Finder dupTabs() => find.byWidgetPredicate(
    (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
  );

  // Settings by its chord, over a tab: Home's button is not on screen.
  Future<void> dupSettingsChord(WidgetTester tester) async {
    final key = Platform.isMacOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(key);
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await tester.sendKeyUpEvent(key);
    await tester.pump(const Duration(milliseconds: 800));
  }

  TerminalView dupFocused() => find
      .byType(TerminalView)
      .evaluate()
      .map((e) => e.widget as TerminalView)
      .firstWhere((v) => v.focusNode?.hasFocus ?? false);

  _test(
    'duplicate run: the question shows the folder and the command, Trust runs '
    'it in the same folder, and the next time asks nothing',
    skip: dupSkip,
    (tester) async {
      final d = await dupStart(tester);
      await dupRightClick(tester);
      await dupDialog(tester);
      expect(
        find.textContaining(d.dir.path),
        findsWidgets,
        reason: 'the question names the folder',
      );
      final field = find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(EditableText),
      );
      // A Mac's python re-executes itself as Python.app's binary, so argv[0]
      // there is that path, which is what the kernel holds and so what is
      // offered.
      final shown = tester.widget<EditableText>(field).controller.text;
      if (shown.isEmpty) {
        debugPrint(
          'dialog: ${find.descendant(of: find.byType(TuiDialog), matching: find.byType(Text)).evaluate().map((e) => (e.widget as Text).data).toList()}',
        );
        debugPrint(
          'log: ${appLog.current.split('\n').where((l) => l.contains('uplicate') || l.contains('oreground')).toList()}',
        );
      }
      final tail = "python3 -c 'import time; time.sleep(999)' --flag-${d.tag}";
      expect(
        shown == tail ||
            (Platform.isMacOS &&
                shown.endsWith(
                  " -c 'import time; time.sleep(999)' --flag-${d.tag}",
                )),
        isTrue,
        reason: 'the full command line, quoted: $shown',
      );
      await tester.tap(_label('Trust'));
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 2,
        'the program to run a second time',
      );
      final pids = await dupPids(d.tag);
      final want = d.dir.resolveSymbolicLinksSync();
      for (final pid in pids) {
        expect(await dupCwd(pid), want, reason: 'pid $pid folder');
      }
      final args = [for (final pid in pids) await dupArgs(pid)];
      expect(args[0], args[1], reason: 'the same arguments');
      // Trusted: no question, another instance.
      await dupRightClick(tester);
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 3,
        'the program to run a third time with no question',
      );
      expect(_label('Run it in the new tab?'), findsNothing);
      await _closeTabs(tester);
    },
  );

  // A Local shell with no tmux: the kernel's own process list, so the same
  // exact command and no plain-copy fallback.
  _test(
    'duplicate run: a Local shell without tmux asks with the exact command, '
    'and Trust runs it in the same folder',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no tmux'
        : null,
    (tester) async {
      final d = await dupStart(tester, tmux: false);
      await dupRightClick(tester);
      await dupDialog(tester);
      final field = find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(EditableText),
      );
      // A Mac's python re-executes itself as Python.app's binary, so argv[0]
      // there is that path, which is what the kernel holds and so what is
      // offered.
      final shown = tester.widget<EditableText>(field).controller.text;
      if (shown.isEmpty) {
        debugPrint(
          'dialog: ${find.descendant(of: find.byType(TuiDialog), matching: find.byType(Text)).evaluate().map((e) => (e.widget as Text).data).toList()}',
        );
        debugPrint(
          'log: ${appLog.current.split('\n').where((l) => l.contains('uplicate') || l.contains('oreground')).toList()}',
        );
      }
      final tail = "python3 -c 'import time; time.sleep(999)' --flag-${d.tag}";
      expect(
        shown == tail ||
            (Platform.isMacOS &&
                shown.endsWith(
                  " -c 'import time; time.sleep(999)' --flag-${d.tag}",
                )),
        isTrue,
        reason: 'the full command line, quoted: $shown',
      );
      expect(_label('Trust'), findsOneWidget, reason: 'Trust is offered');
      await tester.tap(_label('Trust'));
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 2,
        'the program to run a second time',
      );
      final want = d.dir.resolveSymbolicLinksSync();
      for (final pid in await dupPids(d.tag)) {
        expect(await dupCwd(pid), want, reason: 'pid $pid folder');
      }
      await dupRightClick(tester);
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 3,
        'the program to run a third time with no question',
      );
      expect(_label('Run it in the new tab?'), findsNothing);
      await _closeTabs(tester);
    },
  );

  _test(
    'duplicate run: Settings lists what is trusted, and Remove makes the '
    'next duplicate ask again',
    skip: dupSkip,
    (tester) async {
      final d = await dupStart(tester);
      await dupRightClick(tester);
      await dupDialog(tester);
      await tester.tap(_label('Trust'));
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 2,
        'the program to run a second time',
      );
      await settingsSection.choose('tabs');
      await dupSettingsChord(tester);
      await _until(
        tester,
        () => find.byType(SettingsPage).evaluate().isNotEmpty,
        'Settings to open',
      );
      await tester.pump(const Duration(milliseconds: 600));
      final entry = find.textContaining(' in ${d.dir.resolveSymbolicLinksSync()}');
      await tester.scrollUntilVisible(
        entry,
        300,
        scrollable: _settingsScroll('tabs'),
      );
      expect(entry, findsOneWidget, reason: 'the trusted entry is listed');
      await tester.tap(_label('Remove'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(entry, findsNothing, reason: 'Remove took the entry off');
      await dupSettingsChord(tester);
      await _until(
        tester,
        () => find.byType(SettingsPage).evaluate().isEmpty,
        'Settings to close',
      );
      await dupRightClick(tester);
      await dupDialog(tester);
      await tester.tap(_label('Cancel'));
      await tester.pump(const Duration(milliseconds: 600));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(
        (await dupPids(d.tag)).length,
        2,
        reason: 'Cancel ran the program again',
      );
      await _closeTabs(tester);
    },
  );

  _test(
    'duplicate run: Just open the folder runs nothing, Empty asks nothing and '
    'opens no folder',
    skip: dupSkip,
    (tester) async {
      final d = await dupStart(tester);
      await dupRightClick(tester);
      await dupDialog(tester);
      await tester.tap(_label('Just open the folder'));
      await _until(
        tester,
        () => dupTabs().evaluate().length == 2,
        'a second tab',
      );
      await tester.pump(const Duration(seconds: 1));
      final out = File('${d.dir.parent.path}/pwd.txt');
      _run(dupFocused(), 'pwd -P > ${out.path}');
      await _until(
        tester,
        () => out.existsSync() && out.readAsStringSync().trim().isNotEmpty,
        'the new tab to say where it is',
      );
      expect(
        out.readAsStringSync().trim(),
        d.dir.resolveSymbolicLinksSync(),
        reason: 'Just open the folder: the folder',
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(
        (await dupPids(d.tag)).length,
        1,
        reason: 'Just open the folder ran the program',
      );
      // Empty: no question, a fresh shell in the default folder.
      await duplicateTab.choose(DuplicateTabMode.empty);
      out.deleteSync();
      await dupRightClick(tester);
      await _until(
        tester,
        () => dupTabs().evaluate().length == 3,
        'a third tab with no question',
      );
      expect(_label('Run it in the new tab?'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      _run(dupFocused(), 'pwd -P > ${out.path}');
      await _until(
        tester,
        () => out.existsSync() && out.readAsStringSync().trim().isNotEmpty,
        'the Empty tab to say where it is',
      );
      expect(
        out.readAsStringSync().trim(),
        isNot(d.dir.resolveSymbolicLinksSync()),
        reason: 'Empty opened the source folder',
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(
        (await dupPids(d.tag)).length,
        1,
        reason: 'Empty ran the program',
      );
      await _closeTabs(tester);
    },
  );

  // #469 on an SSH host: the job's own sshd, a tmux tab, the program on the
  // host read from /proc. Linux, where the job starts the sshd.
  final dupSshSkip = !Platform.isLinux
      ? "the job's own sshd is the Linux job's"
      : (Platform.environment['SSH_USER'] ?? '').isEmpty ||
            (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
      ? "needs the job's own sshd and its throwaway user"
      : null;

  Future<({Directory dir, Directory root, String tag, String program})>
  dupSshStart(WidgetTester tester, {bool claude = false}) async {
    final tag = 'dup${DateTime.now().millisecondsSinceEpoch % 1000000}';
    final root = _shortScratch();
    final dir = Directory('${root.path}/a b')..createSync();
    File('${dir.path}/sleeper.py').writeAsStringSync(
      'import time\ntime.sleep(999)\n',
    );
    // A program named claude: a link to python, so argv[0] is its name.
    final bin = Directory('${root.path}/bin')..createSync();
    Link('${bin.path}/claude').createSync(
      (await Process.run('which', ['python3'])).stdout.toString().trim(),
    );
    // The sshd's throwaway user must reach it: createTemp is 0700.
    await Process.run('chmod', ['-R', 'a+rX', root.path]);
    addTearDown(() async {
      await Process.run('pkill', ['-f', '--', '--flag-$tag']);
      root.deleteSync(recursive: true);
    });
    await duplicateTab.choose(DuplicateTabMode.run);
    for (final each in duplicateTrust.trustedPrograms) {
      await duplicateTrust.removeProgram(each);
    }
    for (final host in duplicateTrust.trustedHosts.keys.toList()) {
      await duplicateTrust.removeHost(host);
    }
    final view = await _sshTab(
      tester,
      id: 'e2e-ssh-dup',
      label: 'e2e dup sshd',
      tmux: true,
    );
    final program = claude ? '${bin.path}/claude' : 'python3';
    final line = claude
        ? "cd '${dir.path}' && ${bin.path}/claude '${dir.path}/sleeper.py' "
              '--resume abc123 --flag-$tag'
        : "cd '${dir.path}' && python3 -c 'import time; time.sleep(999)' "
              '--flag-$tag';
    _run(view, line);
    await _until(
      tester,
      () async => (await dupPids(tag)).length == 1,
      'the program to run on the host',
    );
    return (dir: dir, root: root, tag: tag, program: program);
  }

  // ---- #483: installing jeansh-agent on a host -------------------------------
  // The job builds the real agent three times (AGENT_BIN_NEW is the app's own
  // version, JEANSH_VERSION, AGENT_BIN_OLD an older one, AGENT_BIN_NEWER a
  // newer one) and the app is built with JEANSH_AGENT_BASE pointing at the
  // loopback server this test starts. ensureAgent is called on a connected SSH
  // session of the job's own sshd; the app has no screen that calls it yet.
  final agentSkip = !Platform.isLinux
      ? "the job's own sshd is the Linux job's"
      : (Platform.environment['SSH_USER'] ?? '').isEmpty ||
            (Platform.environment['AGENT_BIN_NEW'] ?? '').isEmpty ||
            (Platform.environment['AGENT_BIN_OLD'] ?? '').isEmpty ||
            (Platform.environment['AGENT_BIN_NEWER'] ?? '').isEmpty
      ? 'needs the job\'s sshd and the three built agents'
      : null;
  const agentHostId = 'e2e-ssh-agent';
  const agentHostName = 'e2e agent sshd';
  const agentHome = '/home/e2e';
  const agentDir = '$agentHome/.local/share/jeansh';

  Future<String> agentSh(String command) async {
    final r = await Process.run('sudo', [
      '-n',
      '-u',
      'e2e',
      'sh',
      '-c',
      command,
    ]);
    return '${r.stdout}${r.stderr}'.trim();
  }

  ({
    Future<HttpServer> server,
    List<String> requests,
    void Function(bool) tamper,
  })
  agentFiles() {
    final requests = <String>[];
    var tampered = false;
    final real = File(Platform.environment['AGENT_BIN_NEW']!).readAsBytesSync();
    final sum = sha256.convert(real).toString();
    final sums = '$sum  jeansh-agent-linux-amd64\n';
    final server = HttpServer.bind('127.0.0.1', 8483).then((s) {
      s.listen((request) async {
        final name = request.uri.pathSegments.isEmpty
            ? ''
            : request.uri.pathSegments.last;
        requests.add('${request.method} $name');
        List<int>? body;
        if (name == 'jeansh-agent.SHA256SUMS') {
          body = utf8.encode(sums);
        } else if (name == 'jeansh-agent-linux-amd64') {
          body = [...real];
          // Same length, one byte different: the hash is what refuses it.
          if (tampered) body[body.length ~/ 2] ^= 0xff;
        }
        if (body == null) {
          request.response.statusCode = 404;
        } else {
          request.response.contentLength = body.length;
          if (request.method != 'HEAD') request.response.add(body);
        }
        await request.response.close();
      });
      return s;
    });
    return (
      server: server,
      requests: requests,
      tamper: (v) => tampered = v,
    );
  }

  Future<
    ({
      LiveSession session,
      BuildContext ctx,
      String key,
      List<String> requests,
      void Function(bool) tamper,
    })
  >
  agentStart(WidgetTester tester, {bool noDownloader = false}) async {
    final files = agentFiles();
    final server = await files.server;
    addTearDown(() => server.close(force: true));
    await agentSh('rm -rf $agentDir');
    addTearDown(() => agentSh('rm -rf $agentDir'));
    if (noDownloader) {
      // Neither curl nor wget on the sshd's PATH, so the host cannot fetch.
      for (final tool in ['curl', 'wget']) {
        final path = (await Process.run('which', [tool])).stdout
            .toString()
            .trim();
        if (path.isEmpty) continue;
        await Process.run('sudo', ['-n', 'mv', path, '$path.e2e-off']);
        addTearDown(
          () => Process.run('sudo', ['-n', 'mv', '$path.e2e-off', path]),
        );
      }
    }
    await _sshTab(tester, id: agentHostId, label: agentHostName);
    final shell = find.byType(TabsShell);
    final session = tester
        .widget<TabsShell>(shell)
        .sessions
        .sessionsFor(agentHostId)
        .first;
    final pins = await KnownHostStore().pinsFor(session.host);
    final key = agentTrustKey(
      username: session.host.username,
      address: session.host.host,
      port: session.host.port,
      fingerprints: [for (final p in pins) p.fingerprint],
    )!;
    // A clean slate for this host: no yes saved, no Not now remembered.
    await agentConsent.accept(key);
    await agentConsent.forget(key);
    return (
      session: session,
      ctx: tester.element(shell),
      key: key,
      requests: files.requests,
      tamper: files.tamper,
    );
  }

  /// ensureAgent started, its answer kept where the test can poll it.
  ({Future<void> started, AgentInstall? Function() result}) agentRun(
    LiveSession session,
    BuildContext ctx,
  ) {
    AgentInstall? answer;
    final started = ensureAgent(session, ctx: ctx).then((r) => answer = r);
    return (started: started, result: () => answer);
  }

  Future<void> agentPlace(String source, String name) async {
    await agentSh(
      'mkdir -p $agentDir && cp $source $agentDir/$name && '
      'chmod 700 $agentDir/$name',
    );
  }

  Finder agentDialog() => _label('Install jeansh-agent on $agentHostName?');

  _test(
    'agent install: the question names the place and the release, and Install '
    'puts a 0700 agent on the host that reports the release version',
    skip: agentSkip,
    (tester) async {
      final a = await agentStart(tester);
      final run = agentRun(a.session, a.ctx);
      await _until(
        tester,
        () => agentDialog().evaluate().isNotEmpty,
        'the question before the first install',
        timeout: const Duration(seconds: 40),
      );
      expect(_textHas('~/.local/share/jeansh/'), findsWidgets);
      expect(_textHas('No sudo'), findsWidgets);
      expect(_textHas('github.com/triasbrata/sshbox/releases'), findsWidgets);
      // Nothing is on the host while it asks.
      expect(await agentSh('[ -e $agentDir/jeansh-agent ] && echo there'), '');
      await tester.tap(_label('Install'));
      await _until(
        tester,
        () => run.result() != null,
        'the install to finish',
        timeout: const Duration(seconds: 90),
      );
      final r = run.result()!;
      expect(r.status, AgentStatus.installed, reason: '${r.message}');
      expect(r.version, '1.2.3');
      expect(
        await agentSh('$agentDir/jeansh-agent version'),
        contains('"version":"1.2.3"'),
      );
      expect(await agentSh('stat -c %a $agentDir/jeansh-agent'), '700');
      expect(a.requests, contains('GET jeansh-agent.SHA256SUMS'));
    },
  );

  _test(
    'agent install: Not now writes nothing on the host, and asking again in '
    'the same run shows no question',
    skip: agentSkip,
    (tester) async {
      final a = await agentStart(tester);
      final first = agentRun(a.session, a.ctx);
      await _until(
        tester,
        () => agentDialog().evaluate().isNotEmpty,
        'the question',
        timeout: const Duration(seconds: 40),
      );
      await tester.tap(_label('Not now'));
      await _until(
        tester,
        () => first.result() != null,
        'the answer to Not now',
      );
      expect(first.result()!.status, AgentStatus.declined);
      expect(await agentSh('[ -e $agentDir ] && echo there'), '');
      a.requests.clear();
      final again = agentRun(a.session, a.ctx);
      await _until(
        tester,
        () => again.result() != null,
        'the second ask to answer by itself',
        timeout: const Duration(seconds: 40),
      );
      expect(again.result()!.status, AgentStatus.declined);
      expect(agentDialog().evaluate(), isEmpty, reason: 'no second question');
      expect(await agentSh('[ -e $agentDir ] && echo there'), '');
      expect(a.requests, isEmpty, reason: 'nothing fetched');
    },
  );

  for (final noDownloader in [false, true]) {
    _test(
      'agent install: a tampered binary is refused and not installed '
      '(${noDownloader ? 'no curl or wget, over SFTP' : 'the host downloads'})',
      skip: agentSkip,
      (tester) async {
        final a = await agentStart(tester, noDownloader: noDownloader);
        await agentConsent.accept(a.key);
        a.tamper(true);
        final run = agentRun(a.session, a.ctx);
        await _until(
          tester,
          () => run.result() != null,
          'the refusal',
          timeout: const Duration(seconds: 90),
        );
        final r = run.result()!;
        expect(r.status, AgentStatus.failed);
        expect(r.message, contains('did not match its checksum'));
        expect(
          await agentSh('ls $agentDir 2>/dev/null'),
          '',
          reason: 'no binary and no temp file left',
        );
        await agentConsent.forget(a.key);
      },
    );
  }

  _test(
    'agent install: with no curl or wget the SFTP path installs the real binary',
    skip: agentSkip,
    (tester) async {
      final a = await agentStart(tester, noDownloader: true);
      await agentConsent.accept(a.key);
      final run = agentRun(a.session, a.ctx);
      await _until(
        tester,
        () => run.result() != null,
        'the install over SFTP',
        timeout: const Duration(seconds: 90),
      );
      final r = run.result()!;
      expect(r.status, AgentStatus.installed, reason: '${r.message}');
      expect(
        appLog.current,
        contains('agent install: sftp path said installed'),
      );
      expect(
        await agentSh('$agentDir/jeansh-agent version'),
        contains('"version":"1.2.3"'),
      );
      await agentConsent.forget(a.key);
    },
  );

  _test(
    'agent install: an older agent is updated without a question and with a '
    'toast, and a newer one is left alone with nothing fetched',
    skip: agentSkip,
    (tester) async {
      final a = await agentStart(tester);
      await agentPlace(Platform.environment['AGENT_BIN_OLD']!, 'jeansh-agent');
      expect(
        await agentSh('$agentDir/jeansh-agent version'),
        contains('"version":"1.0.0"'),
      );
      final up = agentRun(a.session, a.ctx);
      await _until(
        tester,
        () => up.result() != null,
        'the update to finish',
        timeout: const Duration(seconds: 90),
      );
      expect(agentDialog().evaluate(), isEmpty, reason: 'updates ask nothing');
      expect(up.result()!.status, AgentStatus.installed);
      expect(up.result()!.updated, isTrue);
      await _until(
        tester,
        () => _textHas(
          'jeansh-agent updated to 1.2.3 on $agentHostName',
        ).evaluate().isNotEmpty,
        'the update toast',
      );
      expect(
        await agentSh('$agentDir/jeansh-agent version'),
        contains('"version":"1.2.3"'),
      );

      await agentPlace(
        Platform.environment['AGENT_BIN_NEWER']!,
        'jeansh-agent',
      );
      a.requests.clear();
      final keep = agentRun(a.session, a.ctx);
      await _until(
        tester,
        () => keep.result() != null,
        'the newer agent to be left alone',
        timeout: const Duration(seconds: 40),
      );
      expect(keep.result()!.status, AgentStatus.installed);
      expect(keep.result()!.updated, isFalse);
      expect(keep.result()!.version, '9.0.0');
      expect(
        await agentSh('$agentDir/jeansh-agent version'),
        contains('"version":"9.0.0"'),
      );
      expect(a.requests, isEmpty, reason: 'nothing fetched for a newer agent');
    },
  );

  // ---- #488 + #490: Agent mode ---------------------------------------------
  // The job's own sshd with the real jeansh-agent (built from agent/ and served
  // as the release, as the install tests above do) and agent/internal/fakeclaude
  // as `claude` on the host's PATH; JEANSH_AGENT_IDLE=3s and FAKE_CLAUDE_STATE
  // reach every channel through the sshd's SetEnv. The runner opens no window
  // through the test harness, so every test but the last answers
  // "sshbox/windows supported" with false and the app does what a phone does:
  // the Agent window is a page over Home, which a WidgetTester can drive. The
  // last test is the one that asks for a real second window.
  final adeSkip = !Platform.isLinux
      ? "the job's own sshd is the Linux job's"
      : (Platform.environment['SSH_USER'] ?? '').isEmpty ||
            (Platform.environment['AGENT_BIN_NEW'] ?? '').isEmpty ||
            (Platform.environment['ADE_FAKE_CLAUDE'] ?? '').isEmpty
      ? "needs the job's sshd, the built agent and the fake claude"
      : null;
  const adeHostId = 'e2e-ade';
  const adeLabel = 'e2e ade';
  const adeHome = '/home/e2e';
  const adeState = '$adeHome/fakestate';
  const adeWsDir = '$adeHome/.local/share/jeansh/workspaces';

  Future<String> adeSh(String command) => agentSh(command);

  /// What a host starts every test from: no agents, no tmux, no helper, no
  /// workspaces, no transcripts, and the two folders the projects use.
  Future<void> adeReset() async {
    await adeSh(
      'env -u TMUX_TMPDIR tmux kill-server 2>/dev/null; '
      'pkill -x jeansh-agent 2>/dev/null; pkill -x claude 2>/dev/null; '
      'rm -rf $adeHome/.local/share/jeansh $adeHome/.local/state/jeansh '
      '$adeHome/.claude/projects $adeState $adeHome/work $adeHome/other; '
      'mkdir -p $adeState $adeHome/work/alpha $adeHome/other/beta; true',
    );
  }

  Future<HostProfile> adeSaveHost(
    String id,
    String label, {
    required bool agentMode,
  }) async {
    final secrets = KeystoreSecretStore();
    final hosts = HostRepository(secrets);
    await secrets.write(
      SecretKeys.password(id),
      Platform.environment['SSH_PASSWORD']!,
    );
    final host = HostProfile(
      id: id,
      label: label,
      host: '127.0.0.1',
      username: Platform.environment['SSH_USER']!,
      agentMode: agentMode,
    );
    await hosts.upsert(host);
    addTearDown(() => hosts.delete(id));
    return host;
  }

  /// No yes saved and no "Not now" remembered for the host, as a first visit.
  Future<void> adeForgetConsent(HostProfile host) async {
    final pins = await KnownHostStore().pinsFor(host);
    final key = agentTrustKey(
      username: host.username,
      address: host.host,
      port: host.port,
      fingerprints: [for (final p in pins) p.fingerprint],
    );
    if (key == null) return;
    await agentConsent.accept(key);
    await agentConsent.forget(key);
  }

  /// The app started with one window, on a wide screen, at Home.
  Future<void> adeLaunch(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('sshbox/windows'),
      (call) async => call.method == 'supported' ? false : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('sshbox/windows'),
        null,
      ),
    );
    await _launch(tester);
    await _closeTabs(tester);
  }

  /// The app quit and opened again over the same data: the whole tree goes
  /// first, since a second runApp of the same app keeps the first one's state.
  Future<void> adeRestart(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 500));
    await adeLaunch(tester);
  }

  Finder adeConsent() => _label('Install jeansh-agent on $adeLabel?');
  Finder adeWorkspaceView() => find.byType(AgentWorkspaceView);
  Finder adeKeyed(String prefix) => find.byWidgetPredicate(
    (w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith(prefix),
  );
  Finder adeTabs() => adeKeyed('agent-tab-');

  /// The host's card tapped, the host key trusted, up to the consent question
  /// or, where it was given before, the workspaces.
  Future<void> adeTapCard(WidgetTester tester, String label) async {
    await tester.tap(_homeCard(label));
    await _until(
      tester,
      () {
        if (_label('Trust').evaluate().isNotEmpty) {
          tester.tap(_label('Trust'));
          return false;
        }
        return adeConsent().evaluate().isNotEmpty ||
            adeWorkspaceView().evaluate().isNotEmpty;
      },
      'the consent question or the workspaces',
      timeout: const Duration(seconds: 70),
    );
  }

  /// The question answered Install, and the workspaces up.
  Future<void> adeInstall(WidgetTester tester) async {
    if (adeConsent().evaluate().isNotEmpty) {
      await tester.tap(_label('Install'));
    }
    await _until(
      tester,
      () => adeWorkspaceView().evaluate().isNotEmpty,
      'the workspaces after the install',
      timeout: const Duration(seconds: 90),
    );
    await _until(
      tester,
      () =>
          find.byKey(const ValueKey('new-workspace')).evaluate().isNotEmpty,
      'the workspace rail',
    );
  }

  Future<void> adeFill(
    WidgetTester tester,
    String name,
    String folder,
  ) async {
    final fields = find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(TextField),
    );
    await _until(
      tester,
      () => fields.evaluate().length >= 2,
      'the name and folder dialog',
    );
    await tester.enterText(fields.at(0), name);
    await tester.enterText(fields.at(1), folder);
    await tester.pump();
  }

  Future<void> adeNewWorkspace(
    WidgetTester tester,
    String name,
    String folder,
  ) async {
    await tester.tap(find.byKey(const ValueKey('new-workspace')));
    await tester.pump(const Duration(milliseconds: 400));
    await adeFill(tester, name, folder);
    await tester.tap(_label('Create'));
    await _until(
      tester,
      () => adeTabs().evaluate().isNotEmpty,
      'the workspace with its first agent',
      timeout: const Duration(seconds: 40),
    );
  }

  Future<void> adeSend(WidgetTester tester, String text) async {
    // The box that sits in the row of the Send button: with a peek open a
    // second Message box may be in the tree.
    final box = find.byWidgetPredicate(
      (w) => w is TuiInput && w.hint.startsWith('Message'),
    );
    await _until(
      tester,
      () => box.evaluate().isNotEmpty,
      "the agent's message box",
      timeout: const Duration(seconds: 40),
    );
    final send = _label('Send').last;
    final row = find
        .ancestor(
          of: send,
          matching: find.byWidgetPredicate(
            (w) => w is Row && w.children.any((c) => c is Expanded),
          ),
        )
        .first;
    final input = find.descendant(
      of: row,
      matching: find.byType(EditableText),
    );
    // Focus the box first: with a peek open something else may hold it, and
    // enterText types into whichever field holds the keyboard.
    await tester.tap(input);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(input, text);
    await tester.pump();
    await tester.tap(send, warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 300));
    if (tester.widget<EditableText>(input).controller.text == text) {
      debugPrint('ADE send: the tap did not send, submitting from the field');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  Future<void> adeAnswer(WidgetTester tester, String text) async {
    try {
      await _until(
        tester,
        () => _textHas(text).evaluate().isNotEmpty,
        '"$text" in the conversation',
        timeout: const Duration(seconds: 40),
      );
    } catch (_) {
      debugPrint(
        'ADE agents: ${await adeSh('$adeHome/.local/share/jeansh/jeansh-agent list')}',
      );
      debugPrint(
        'ADE fake: ${await adeSh('ls -la $adeState; cat $adeState/*.txt 2>&1 | tail -5; ps -u e2e -o pid,args | cut -c1-120')}',
      );
      rethrow;
    }
  }

  /// The one workspace's file on the host, as the agent keeps it.
  Future<Map<String, dynamic>> adeWsFile() async {
    final out = await adeSh('cat $adeWsDir/*.json');
    return jsonDecode(out) as Map<String, dynamic>;
  }

  Iterable<Map<String, dynamic>> adeAgents(Map<String, dynamic> ws) => [
    for (final p in (ws['projects'] as List).cast<Map<String, dynamic>>())
      for (final t in (p['tabs'] as List? ?? const []).cast<Map<String, dynamic>>())
        {...t, 'project': p['id'], 'path': p['path']},
  ];

  /// A host with the agent installed, a workspace "alpha" on a folder, and
  /// "hello" answered: what most tests begin from.
  Future<HostProfile> adeStart(
    WidgetTester tester, {
    String message = 'hello',
    String? prep,
  }) async {
    final files = agentFiles();
    final server = await files.server;
    addTearDown(() => server.close(force: true));
    await adeReset();
    addTearDown(adeReset);
    if (prep != null) await adeSh(prep);
    final host = await adeSaveHost(adeHostId, adeLabel, agentMode: true);
    await adeForgetConsent(host);
    await adeLaunch(tester);
    await adeTapCard(tester, adeLabel);
    await adeInstall(tester);
    await adeNewWorkspace(tester, 'alpha', '$adeHome/work/alpha');
    await adeSend(tester, message);
    await adeAnswer(tester, 'echo: $message');
    return host;
  }

  /// A Claude Code transcript for an agent's session, as claude writes one:
  /// the fake claude writes none, and the search reads these.
  Future<void> adeTranscript(
    String session,
    List<({String role, String uuid, Object content})> lines,
  ) async {
    final body = StringBuffer();
    for (final l in lines) {
      body.writeln(
        jsonEncode({
          'type': l.role,
          'uuid': l.uuid,
          'timestamp': '2026-12-11T10:00:00.000Z',
          'message': {'role': l.role, 'content': l.content},
        }),
      );
    }
    final tmp = File('/tmp/ade-$session.jsonl')..writeAsStringSync('$body');
    await Process.run('chmod', ['a+r', tmp.path]);
    await adeSh(
      'mkdir -p $adeHome/.claude/projects/e2e && '
      'cp ${tmp.path} $adeHome/.claude/projects/e2e/$session.jsonl',
    );
    tmp.deleteSync();
  }

  Finder adeStatus(String text) => find.textContaining(text);

  // ---- #494: the File and Git panel ----------------------------------------
  const adeAlpha = '$adeHome/work/alpha';
  const adeGitPrep =
      'cd $adeAlpha && git init -q -b main && '
      "printf 'one\\ntwo\\nthree\\n' > base.txt && git add base.txt && "
      'git -c user.name=e2e -c user.email=e2e@example.com commit -q -m init';

  Finder adePanel() => find.byKey(const ValueKey('agent-panel'));

  /// Text inside the right panel only: the conversation repeats what is sent.
  Finder inPanel(String text) => find.descendant(
    of: adePanel(),
    matching: find.textContaining(text, findRichText: true),
  );

  Future<void> adeKeys(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool shift = false,
  }) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> adeWait(
    WidgetTester tester,
    Finder f,
    String what, {
    int seconds = 30,
  }) => _until(
    tester,
    () => f.evaluate().isNotEmpty,
    what,
    timeout: Duration(seconds: seconds),
  );

  /// An agent's chip by what its semantics say: "<name>, <state>".
  Finder adeChip(String endsWith) => find.byWidgetPredicate(
    (w) => w is Semantics && (w.properties.label ?? '').endsWith(endsWith),
  );

  _test(
    'agent mode: Not now installs nothing and says so, and a host with the '
    'switch off opens as a normal tab',
    skip: adeSkip,
    (tester) async {
      final files = agentFiles();
      final server = await files.server;
      addTearDown(() => server.close(force: true));
      await adeReset();
      addTearDown(adeReset);
      final host = await adeSaveHost(adeHostId, adeLabel, agentMode: true);
      await adeSaveHost('e2e-ade-plain', 'e2e plain', agentMode: false);
      await adeForgetConsent(host);
      await adeLaunch(tester);
      await adeTapCard(tester, adeLabel);
      expect(adeConsent(), findsOneWidget);
      expect(_textHas('~/.local/share/jeansh/'), findsWidgets);
      await tester.tap(_label('Not now'));
      await _until(
        tester,
        () => _textHas('Nothing was installed on $adeLabel').evaluate().isNotEmpty,
        'the notice that nothing was installed',
      );
      expect(adeWorkspaceView(), findsNothing);
      expect(
        await adeSh('ls $adeHome/.local/share/jeansh 2>/dev/null'),
        '',
        reason: 'no jeansh-agent file, no workspaces',
      );
      await tester.tap(_label('Close window'));
      await tester.pump(const Duration(seconds: 1));
      // The switch off: a tab, no Agent mode page, no second window.
      final views = ui.PlatformDispatcher.instance.views.length;
      await tester.tap(_homeCard('e2e plain'));
      await _until(
        tester,
        () {
          if (_label('Trust').evaluate().isNotEmpty) {
            tester.tap(_label('Trust'));
            return false;
          }
          return find.byType(TerminalView).evaluate().isNotEmpty;
        },
        'the plain host to open a terminal tab',
        timeout: const Duration(seconds: 70),
      );
      expect(adeWorkspaceView(), findsNothing);
      expect(adeConsent(), findsNothing);
      expect(ui.PlatformDispatcher.instance.views.length, views);
    },
  );

  _test(
    'agent mode: Install opens the rail; a new workspace has a project and '
    'an agent, its file on the host is v2 with the session, "hello" is '
    'echoed, and a second project narrows the agents',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      final ws = await adeWsFile();
      expect(ws['v'], 2);
      final agents = adeAgents(ws).toList();
      expect(agents.single['name'], 'main');
      expect(agents.single['path'], '$adeHome/work/alpha');
      expect(
        '${agents.single['session']}',
        isNotEmpty,
        reason: 'the session id is kept after the first message',
      );
      expect(
        await adeSh('ls $adeHome/.local/share/jeansh/jeansh-agent'),
        endsWith('jeansh-agent'),
      );

      // A project outside the first one's parent, with an agent of its own.
      await tester.tap(adeKeyed('new-project-'));
      await tester.pump(const Duration(milliseconds: 400));
      await adeFill(tester, 'beta', '$adeHome/other/beta');
      await tester.tap(_label('Add project'));
      await _until(
        tester,
        () => adeKeyed('project-').evaluate().length == 2,
        'the second project in the rail',
      );
      await tester.tap(adeKeyed('project-').last);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'second',
      );
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => adeTabs().evaluate().isNotEmpty,
        "the second project's agent",
      );
      // The project picked: only its agents.
      await tester.tap(adeKeyed('project-').first);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('main'), findsWidgets);
      expect(find.text('second'), findsNothing);
      await tester.tap(adeKeyed('project-').last);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('second'), findsWidgets);
      expect(find.text('main'), findsNothing);
      // The workspace picked: every agent, labelled project · agent.
      await tester.tap(adeKeyed('workspace-'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('alpha · main'), findsWidgets);
      expect(find.text('beta · second'), findsWidgets);
    },
  );

  _test(
    'agent mode: a permission card shows on a second instance, one Allow '
    'closes the other with "Answered on", and the host got one answer',
    skip: adeSkip,
    (tester) async {
      final host = await adeStart(tester);
      await adeSend(tester, 'ASK');
      final card = adeKeyed('permission-');
      await _until(
        tester,
        () => card.evaluate().isNotEmpty,
        'the permission card',
        timeout: const Duration(seconds: 40),
      );
      expect(adeStatus('Permission needed'), findsWidgets);
      // The second instance: its own connection, on top of the first.
      final shell = tester.widget<TabsShell>(
        find.byType(TabsShell, skipOffstage: false),
      );
      final navigator = Navigator.of(tester.element(adeWorkspaceView()));
      unawaited(
        navigator.push(
          PageRouteBuilder<void>(
            opaque: true,
            pageBuilder: (page, _, _) => AgentWindowPage(
              host: host,
              sessions: shell.sessions,
              secrets: KeystoreSecretStore(),
              onClose: () => Navigator.of(page).maybePop(),
            ),
          ),
        ),
      );
      await _until(
        tester,
        () {
          if (_label('Trust').evaluate().isNotEmpty) {
            tester.tap(_label('Trust'));
            return false;
          }
          return find
                  .byWidgetPredicate(
                    (w) =>
                        w.key is ValueKey<String> &&
                        (w.key! as ValueKey<String>).value.startsWith(
                          'permission-',
                        ),
                    skipOffstage: false,
                  )
                  .evaluate()
                  .length ==
              2;
        },
        'the same card on the second instance',
        timeout: const Duration(seconds: 70),
      );
      expect(
        adeKeyed('permission-').evaluate().length,
        1,
        reason: 'only the top instance is on show',
      );
      expect(
        find
            .byWidgetPredicate(
              (w) =>
                  w.key is ValueKey<String> &&
                  (w.key! as ValueKey<String>).value.startsWith('permission-'),
              skipOffstage: false,
            )
            .evaluate()
            .length,
        2,
        reason: 'one card on each instance',
      );
      await tester.tap(_label('Allow'));
      await _until(
        tester,
        () => find.textContaining('Answered on', skipOffstage: false)
            .evaluate()
            .isNotEmpty,
        'the first instance to close its card with "Answered on"',
      );
      expect(adeStatus('Allowed'), findsWidgets);
      expect(
        await adeSh('grep -c . $adeState/responses.log'),
        '1',
        reason: 'exactly one answer reached claude',
      );
    },
  );

  _test(
    'agent mode: after the app is started again the workspaces and the '
    'conversation are the same, read from the host',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      // Quit and open again: a new app over the same data.
      await adeRestart(tester);
      await adeTapCard(tester, adeLabel);
      await adeInstall(tester);
      await _until(
        tester,
        () => adeKeyed('workspace-').evaluate().isNotEmpty,
        'the workspace again',
      );
      expect(find.byKey(const ValueKey('new-workspace')), findsOneWidget);
      await adeAnswer(tester, 'echo: hello');
    },
  );

  _test(
    'agent mode: an idle agent shows sleeping, and a message gives waking '
    'and then the answer',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      await _until(
        tester,
        () => adeStatus('Sleeping. A message wakes it.').evaluate().isNotEmpty,
        'the agent to sleep after 3 s idle',
        timeout: const Duration(seconds: 30),
      );
      expect(
        await adeSh('pgrep -u e2e -x claude | wc -l'),
        '0',
        reason: 'a sleeping agent has no claude process',
      );
      await adeSend(tester, 'again');
      var woke = false;
      final until = DateTime.now().add(const Duration(seconds: 40));
      while (DateTime.now().isBefore(until) &&
          _textHas('echo: again').evaluate().isEmpty) {
        if (adeStatus('Waking up').evaluate().isNotEmpty) woke = true;
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(_textHas('echo: again'), findsWidgets);
      debugPrint('ADE waking text seen before the answer: $woke');
      expect(
        await adeSh('pgrep -u e2e -x claude | wc -l'),
        isNot('0'),
        reason: 'the message started claude again',
      );
    },
  );

  _test(
    'agent mode: the terminal runs on the host in tmux ade_<ws>_<project>_<n>, '
    'is one per project, and outlives the window',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      const tmux = 'env -u TMUX_TMPDIR tmux';
      await _until(
        tester,
        () => find.byType(TerminalView).evaluate().isNotEmpty,
        'the terminal',
      );
      final view = tester.widget<TerminalView>(find.byType(TerminalView).first);
      await _until(
        tester,
        () => _text(view).join('\n').trim().isNotEmpty,
        'the terminal to show a prompt',
        timeout: const Duration(seconds: 40),
      );
      _run(view, 'echo hi-from-ade');
      await _until(
        tester,
        () => RegExp(
          '^hi-from-ade',
          multiLine: true,
        ).hasMatch(_text(view).join('\n')),
        'the command to run on the host',
      );
      expect(
        await adeSh('$tmux ls'),
        matches(RegExp(r'^ade_alpha_[a-z0-9-]+_1:', multiLine: true)),
        reason: 'the session is the project\'s first terminal',
      );
      expect(find.byKey(const ValueKey('terminal-tab-1')), findsOneWidget);
      // A second agent of the same project: the same terminal, its content
      // still there, and no second tmux session.
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'zed',
      );
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => adeTabs().evaluate().length == 2,
        'the second agent',
      );
      await tester.pump(const Duration(seconds: 2));
      expect(
        RegExp('^hi-from-ade', multiLine: true)
            .hasMatch(_text(view).join('\n')),
        isTrue,
        reason: 'the project\'s terminal was replaced by the other agent',
      );
      expect(
        await adeSh('$tmux ls | grep -c ^ade_'),
        '1',
        reason: 'a second agent of one project made a second terminal',
      );
      final dock = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey &&
            '${(w.key as ValueKey).value}'.startsWith('terminal-dock-'),
      );
      final first = (tester.widget(dock).key as ValueKey).value;
      // An agent of another project has a terminal of its own.
      await tester.tap(adeKeyed('new-project-'));
      await tester.pump(const Duration(milliseconds: 400));
      await adeFill(tester, 'beta', '$adeHome/other/beta');
      await tester.tap(_label('Add project'));
      await _until(
        tester,
        () => adeKeyed('project-').evaluate().length == 2,
        'the second project',
      );
      await tester.tap(adeKeyed('project-').last);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'bee',
      );
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => find.byKey(ValueKey(first)).evaluate().isEmpty &&
            dock.evaluate().isNotEmpty,
        'the other project\'s terminal dock',
      );
      for (var i = 0; i < 40; i++) {
        if (await adeSh('$tmux ls | grep -c ^ade_') == '2') break;
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(
        await adeSh('$tmux ls | grep -c ^ade_'),
        '2',
        reason: 'the other project has its own tmux session',
      );
      await tester.tap(find.byTooltip('Close'));
      await tester.pump(const Duration(seconds: 2));
      expect(adeWorkspaceView(), findsNothing);
      expect(
        await adeSh('$tmux ls'),
        matches(RegExp(r'^ade_', multiLine: true)),
        reason: 'the tmux session outlives the window',
      );
      expect(
        await adeSh('pgrep -u e2e -x jeansh-agent | wc -l'),
        isNot('0'),
        reason: 'the agent keeps running',
      );
    },
  );

  _test(
    'agent mode: the terminal folds with Ctrl+J, maximizes with Ctrl+Shift+J '
    'leaving a bar to bring the conversation back, and a new tab makes a '
    'second session',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      const tmux = 'env -u TMUX_TMPDIR tmux';
      final fold = find.byKey(const ValueKey('terminal-fold'));
      expect(
        find.descendant(of: fold, matching: find.text('▾')),
        findsOneWidget,
      );
      await adeKeys(tester, LogicalKeyboardKey.keyJ);
      expect(
        find.descendant(of: fold, matching: find.text('▸')),
        findsOneWidget,
        reason: 'Ctrl+J did not fold the terminal',
      );
      await adeKeys(tester, LogicalKeyboardKey.keyJ);
      expect(
        find.descendant(of: fold, matching: find.text('▾')),
        findsOneWidget,
        reason: 'Ctrl+J did not unfold it',
      );
      expect(find.byKey(const ValueKey('conversation-bar')), findsNothing);
      await adeKeys(tester, LogicalKeyboardKey.keyJ, shift: true);
      await adeWait(
        tester,
        find.byKey(const ValueKey('conversation-bar')),
        'the bar over the maximized terminal',
      );
      await tester.tap(_label('Show conversation'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byKey(const ValueKey('conversation-bar')), findsNothing);
      // A new terminal is a new tab and a second session.
      await tester.tap(find.byKey(const ValueKey('terminal-add')));
      await adeWait(
        tester,
        find.byKey(const ValueKey('terminal-tab-2')),
        'the second terminal tab',
      );
      for (var i = 0; i < 40; i++) {
        if (await adeSh('$tmux ls | grep -c ^ade_') == '2') break;
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(await adeSh('$tmux ls | grep -c ^ade_'), '2');
      expect(
        await adeSh('$tmux ls'),
        matches(RegExp(r'^ade_alpha_[a-z0-9-]+_2:', multiLine: true)),
      );
    },
  );

  _test(
    'agent mode: Move tabs to the side gives WORKSPACES and AGENTS with a '
    'divider, and the split and the side are kept after a restart',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      expect(adeStatus('AGENTS'), findsNothing);
      // The agent tab's menu no longer offers it: Settings does.
      await tester.tap(adeTabs().first, buttons: kSecondaryMouseButton);
      await tester.pump(const Duration(milliseconds: 500));
      expect(_label('Move tabs to the side'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await adeWait(tester, _label('Tabs'), 'Settings');
      await tester.tap(_label('Tabs').first);
      await tester.pump(const Duration(milliseconds: 500));
      await adeWait(tester, _label('Side'), 'Agent tabs: Side');
      await tester.tap(_label('Side'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 600));
      await _until(
        tester,
        () => adeStatus('AGENTS').evaluate().isNotEmpty,
        'the AGENTS section',
      );
      expect(adeStatus('WORKSPACES'), findsOneWidget);
      final handle = find.byKey(const ValueKey('agent-split-handle'));
      expect(handle, findsOneWidget);
      final before = tester.getCenter(handle).dy;
      await tester.drag(handle, const Offset(0, -120));
      await tester.pump(const Duration(seconds: 1));
      final moved = tester.getCenter(handle).dy;
      expect(moved, lessThan(before - 40), reason: 'the divider was dragged');
      // Quit and open again.
      await adeRestart(tester);
      await adeTapCard(tester, adeLabel);
      await adeInstall(tester);
      await _until(
        tester,
        () => adeStatus('AGENTS').evaluate().isNotEmpty,
        'the side layout again',
      );
      expect(
        tester.getCenter(find.byKey(const ValueKey('agent-split-handle'))).dy,
        closeTo(moved, 4),
        reason: 'the split is where it was left',
      );
    },
  );

  _test(
    'agent mode: Ctrl+P lists recent agents, finds a word from a message and '
    'scrolls to it, shows a stopped hit with Start and starts nothing, keeps '
    'a sleeping one asleep, and finds nothing in tool output',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, message: 'hello wombat');
      final ws = await adeWsFile();
      final main = adeAgents(ws).single;
      await adeTranscript('${main['session']}', [
        (role: 'user', uuid: 'u-1', content: 'hello wombat'),
        (
          role: 'assistant',
          uuid: 'u-2',
          content: [
            {'type': 'text', 'text': 'echo: hello wombat'},
          ],
        ),
        (
          role: 'user',
          uuid: 'u-3',
          content: [
            {'type': 'tool_result', 'content': 'quokka only in tool output'},
          ],
        ),
      ]);

      // A second agent that is stopped by its own exit.
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'zed',
      );
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => adeTabs().evaluate().length == 2,
        'the second agent',
      );
      await adeSend(tester, 'EXIT3 giraffe');
      try {
        await _until(
          tester,
          () => adeChip('zed, stopped').evaluate().isNotEmpty,
          'zed to show as stopped',
          timeout: const Duration(seconds: 40),
        );
      } catch (_) {
        debugPrint(
          'ADE chips: ${[
            for (final w in find.byWidgetPredicate((w) => w is Semantics && (w.properties.label ?? '').contains(', ')).evaluate().map((e) => e.widget as Semantics)) w.properties.label,
          ]}',
        );
        debugPrint(
          'ADE list: ${await adeSh('$adeHome/.local/share/jeansh/jeansh-agent list')}',
        );
        rethrow;
      }
      final zed = adeAgents(await adeWsFile()).firstWhere((a) => a['name'] == 'zed');
      await adeTranscript('${zed['session']}', [
        (role: 'user', uuid: 'z-1', content: 'EXIT3 giraffe'),
      ]);
      // Zed is on show; main goes to sleep behind it.
      await _until(
        tester,
        () => adeChip('main, sleeping').evaluate().isNotEmpty,
        'main to sleep',
        timeout: const Duration(seconds: 30),
      );

      // Opened again, the agents are dormant: a stopped one then offers Start.
      // (Ctrl+P with the stopped agent on show is its own test below.)
      await adeRestart(tester);
      await adeTapCard(tester, adeLabel);
      await adeInstall(tester);
      await _until(
        tester,
        () => adeTabs().evaluate().length == 2,
        'both agents again',
      );
      await _until(
        tester,
        () => adeChip('zed, stopped').evaluate().isNotEmpty,
        'zed stopped on the host',
        timeout: const Duration(seconds: 30),
      );

      Future<void> palette() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _until(
          tester,
          () => find.byKey(const ValueKey('palette-field')).evaluate().isNotEmpty,
          'the palette',
        );
      }

      Future<void> search(String word) async {
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('palette-field')),
            matching: find.byType(EditableText),
          ),
          word,
        );
        await tester.pump(const Duration(milliseconds: 300));
      }

      Future<void> pick() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 500));
      }

      // Empty: the recent list.
      await palette();
      expect(adeStatus('RECENT'), findsOneWidget);
      expect(find.byKey(const ValueKey('palette-row-0')), findsOneWidget);
      // A word only in tool output: no hit.
      await search('quokka');
      await _until(
        tester,
        () => adeStatus('No match.').evaluate().isNotEmpty,
        'no match for a word only in tool output',
        timeout: const Duration(seconds: 20),
      );
      // A word from a message: a row, and picking it opens main at it.
      await search('wombat');
      await _until(
        tester,
        () => find.byKey(const ValueKey('palette-row-0')).evaluate().isNotEmpty &&
            adeStatus('No match.').evaluate().isEmpty,
        'a hit for wombat',
        timeout: const Duration(seconds: 20),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('palette-row-0')),
          matching: find.textContaining('wombat', findRichText: true),
        ),
        findsWidgets,
      );
      await pick();
      await _until(
        tester,
        () => _textHas('hello wombat').evaluate().isNotEmpty,
        'the message found, on show',
        timeout: const Duration(seconds: 30),
      );
      // Opened asleep, it stays asleep.
      await tester.pump(const Duration(seconds: 4));
      expect(
        adeChip('main, sleeping'),
        findsWidgets,
        reason: 'a sleeping agent opened from a search is not woken',
      );

      // A stopped agent: Start, and nothing started.
      await palette();
      await search('giraffe');
      await _until(
        tester,
        () => find.byKey(const ValueKey('palette-row-0')).evaluate().isNotEmpty &&
            adeStatus('No match.').evaluate().isEmpty,
        'a hit for giraffe',
        timeout: const Duration(seconds: 20),
      );
      await pick();
      await _until(
        tester,
        () => _label('Start zed').evaluate().isNotEmpty,
        'Start zed for the stopped agent',
      );
      await tester.pump(const Duration(seconds: 3));
      expect(_label('Start zed'), findsOneWidget);
      expect(adeStatus('Starting zed'), findsNothing);
      expect(
        adeChip('zed, stopped'),
        findsWidgets,
        reason: 'nothing started it',
      );
    },
  );

  _test(
    'agent mode: Ctrl+P still opens the palette after the agent that had the '
    'focus has stopped',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'zed',
      );
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => adeTabs().evaluate().length == 2,
        'the second agent',
      );
      await adeSend(tester, 'EXIT3 giraffe');
      await _until(
        tester,
        () => adeChip('zed, stopped').evaluate().isNotEmpty,
        'zed to show as stopped',
        timeout: const Duration(seconds: 40),
      );
      // Nothing in the page holds the focus now, as after a click on blank
      // space: it falls to the route's own scope.
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        FocusManager.instance.primaryFocus,
        isA<FocusScopeNode>(),
        reason: 'the focus is not on a scope, so this proves nothing',
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _until(
        tester,
        () => find.byKey(const ValueKey('palette-field')).evaluate().isNotEmpty,
        'Ctrl+P to open the palette with the stopped agent on show',
      );
      expect(adeStatus('RECENT'), findsOneWidget);
      // Closed with Escape, the focus is the route's own scope: Ctrl+P again.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _until(
        tester,
        () => find.byKey(const ValueKey('palette-field')).evaluate().isEmpty,
        'Escape to close the palette',
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _until(
        tester,
        () => find.byKey(const ValueKey('palette-field')).evaluate().isNotEmpty,
        'Ctrl+P to open the palette again after Escape',
      );
    },
  );

  _test(
    'agent mode: an agent made with Accept edits keeps it in the workspace '
    'file and is started with --permission-mode acceptEdits after a reopen',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'edits',
      );
      await tester.tap(_label('Accept edits').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => adeTabs().evaluate().length == 2,
        'the second agent',
      );
      final made = adeAgents(await adeWsFile()).firstWhere(
        (a) => a['name'] == 'edits',
      );
      expect(made['permission'], 'acceptEdits');
      // Neither agent has the flag by default: main's file has none.
      final plain = adeAgents(await adeWsFile()).firstWhere(
        (a) => a['name'] == 'main',
      );
      expect(plain['permission'], isNull);
      // Quit and open again; a message to the sleeping agent starts claude.
      await adeRestart(tester);
      await adeTapCard(tester, adeLabel);
      await adeInstall(tester);
      await _until(
        tester,
        () => adeTabs().evaluate().length == 2,
        'both agents again',
      );
      await adeSh('pkill -x claude; rm -f $adeState/args.txt');
      await tester.tap(adeTabs().last);
      await tester.pump(const Duration(milliseconds: 500));
      await adeSend(tester, 'wake up');
      await adeAnswer(tester, 'echo: wake up');
      final args = await adeSh('cat $adeState/args.txt');
      expect(
        args,
        matches(RegExp(r'--permission-mode\nacceptEdits')),
        reason: 'claude was started with the permission mode',
      );
    },
  );

  // #507: the composer's chips change what the agent runs with, through the
  // relay: a live control request for the mode, the model and the effort,
  // kept in the agent's meta; Bypass, which Claude takes only in a process
  // started with it, asks first and restarts Claude with --resume.
  _test(
    'agent mode: the mode, model and effort chips change the agent through the '
    'relay, and Bypass asks first and restarts Claude with --resume',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester);
      await adeSend(tester, 'remember pineapple');
      await adeAnswer(tester, 'echo: remember pineapple');
      final modeChip = find.byKey(const ValueKey('mode-chip'));
      final infoChip = find.byKey(const ValueKey('info-chip'));
      String mode() => tester
          .widget<Text>(
            find.descendant(of: modeChip, matching: find.byType(Text)),
          )
          .data!;
      Future<String> meta() => adeSh(
        'cat $adeHome/.local/state/jeansh/agents/*/*/meta.json',
      );
      Future<String> controls() =>
          adeSh('cat $adeState/controls.log 2>/dev/null; true');
      Future<void> choose(Finder chip, String id, {String? row}) async {
        await tester.tap(chip);
        await tester.pump(const Duration(milliseconds: 500));
        if (row != null) {
          await tester.tap(find.byKey(ValueKey('detail-$row')));
          await tester.pump(const Duration(milliseconds: 500));
        }
        await tester.tap(find.byKey(ValueKey('choice-$id')));
        await tester.pump(const Duration(milliseconds: 500));
      }

      await adeWait(tester, modeChip, "the mode chip, once Claude's init is in");
      expect(mode(), 'Manual');

      // A live change: Claude gets one request, says so, and the relay keeps it.
      await choose(modeChip, 'plan');
      await _until(tester, () => mode() == 'Plan', 'the chip to say Plan');
      expect(await controls(), contains('"mode":"plan"'));
      expect(await meta(), matches(RegExp(r'"permission_mode":\s*"plan"')));

      // The model and the effort, from the info chip's details.
      await choose(infoChip, 'haiku', row: 'Model');
      await choose(infoChip, 'high', row: 'Effort');
      await _until(
        tester,
        () => find.text('high').evaluate().isNotEmpty,
        'the effort on the chip',
      );
      final kept = await meta();
      expect(kept, matches(RegExp(r'"model":\s*"haiku"')));
      expect(kept, matches(RegExp(r'"effort":\s*"high"')));
      expect(await controls(), contains('"effortLevel":"high"'));

      // Bypass: Cancel changes nothing and sends nothing.
      final before = (await controls()).trim().split('\n').length;
      await tester.tap(modeChip);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byKey(const ValueKey('choice-bypass')));
      await tester.pump(const Duration(milliseconds: 500));
      await adeWait(
        tester,
        find.text('TURN ON BYPASS?'),
        'the Bypass confirm',
      );
      await tester.tap(find.text('CANCEL'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(mode(), 'Plan');
      expect((await controls()).trim().split('\n').length, before);
      expect(await meta(), matches(RegExp(r'"permission_mode":\s*"plan"')));

      // And turning it on restarts Claude with the flag, on the same session.
      await adeSh('rm -f $adeState/args.txt');
      await tester.tap(modeChip);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byKey(const ValueKey('choice-bypass')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('TURN ON BYPASS'));
      await _until(tester, () => mode() == 'Bypass', 'the chip to say Bypass');
      await _until(
        tester,
        () => true,
        'a beat',
        timeout: const Duration(seconds: 2),
      );
      await adeSend(tester, 'RECALL');
      await adeAnswer(tester, 'remember pineapple | RECALL');
      final args = await adeSh('cat $adeState/args.txt');
      expect(args, matches(RegExp(r'--permission-mode\nbypassPermissions')));
      expect(args, contains('--resume'));
      expect(args, matches(RegExp(r'--effort\nhigh')));
    },
  );

  _test(
    'agent mode: a file the agent wrote is listed as changed with its lines, a '
    'refused write lists nothing, and the peek shows the change and the whole '
    'file',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, prep: adeGitPrep);
      await adeSend(tester, 'WRITE notes.txt alpha|beta|gamma');
      await adeAnswer(tester, 'wrote notes.txt');
      final row = find.byKey(const ValueKey('changed-$adeAlpha/notes.txt'));
      await adeWait(tester, row, 'Changed by the agent to list notes.txt');
      expect(
        find.descendant(of: row, matching: find.text('+3')),
        findsOneWidget,
        reason: 'three lines added',
      );
      // A refused write changed nothing: not listed, not on the host.
      await adeSend(tester, 'REFUSE blocked.txt');
      await adeAnswer(tester, 'refused blocked.txt');
      expect(
        find.byKey(const ValueKey('changed-$adeAlpha/blocked.txt')),
        findsNothing,
      );
      expect(await adeSh('test -e $adeAlpha/blocked.txt && echo yes; true'), '');
      // The peek opens on Agent changes, and Full file reads the host.
      await tester.tap(row);
      await adeWait(tester, _label('Agent changes'), 'the peek');
      expect(inPanel('alpha'), findsWidgets, reason: 'the change shows');
      await tester.tap(_label('Full file'));
      await adeWait(
        tester,
        inPanel('gamma'),
        'the whole file in the peek',
      );
    },
  );

  _test(
    'agent mode: a git project shows its branch, a changed and a new file, a '
    'click opens the diff, and a folder that is no repository has no Git '
    'section',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, prep: adeGitPrep);
      await adeSh(
        "cd $adeAlpha && printf 'one\\nTWO\\nthree\\n' > base.txt && "
        'echo fresh > fresh.txt',
      );
      await adeWait(tester, find.byKey(const ValueKey('section-git')), 'GIT');
      await tester.tap(find.byTooltip('Refresh'));
      await adeWait(
        tester,
        find.byKey(const ValueKey('git-base.txt')),
        'the changed file in GIT',
      );
      await adeWait(
        tester,
        find.byKey(const ValueKey('git-fresh.txt')),
        'the new file in GIT',
      );
      expect(inPanel('main'), findsWidgets, reason: 'the branch');
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('git-fresh.txt')),
          matching: find.text('new'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('git-base.txt')),
          matching: find.text('M'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('git-base.txt')));
      await adeWait(
        tester,
        find.byKey(const ValueKey('peek-diff')),
        'the diff against HEAD',
      );
      expect(inPanel('TWO'), findsWidgets, reason: 'the new line');
      // A project whose folder is no repository: files only.
      await tester.tap(adeKeyed('new-project-'));
      await tester.pump(const Duration(milliseconds: 400));
      await adeFill(tester, 'beta', '$adeHome/other/beta');
      await tester.tap(_label('Add project'));
      await _until(
        tester,
        () => adeKeyed('project-').evaluate().length == 2,
        'the second project in the rail',
      );
      await tester.tap(adeKeyed('project-').last);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byTooltip('New agent').last);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find
            .descendant(
              of: find.byType(TuiDialog),
              matching: find.byType(TextField),
            )
            .first,
        'plain',
      );
      await tester.tap(_label('Add agent'));
      await _until(
        tester,
        () => adeChip('plain, sleeping').evaluate().isNotEmpty ||
            adeChip('plain, running').evaluate().isNotEmpty ||
            adeChip('plain, not started').evaluate().isNotEmpty,
        'the plain folder\'s agent',
      );
      await adeWait(
        tester,
        find.byKey(const ValueKey('section-file')),
        'the file section of the plain folder',
      );
      expect(find.byKey(const ValueKey('section-git')), findsNothing);
    },
  );

  _test(
    'agent mode: a file peeked at that the agent changes again says so, and '
    'Reload shows the new content',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, prep: adeGitPrep);
      await adeSend(tester, 'WRITE notes.txt first-body');
      await adeAnswer(tester, 'wrote notes.txt');
      final row = find.byKey(const ValueKey('changed-$adeAlpha/notes.txt'));
      await adeWait(tester, row, 'notes.txt as changed');
      await tester.tap(row);
      await adeWait(tester, _label('Full file'), 'the peek');
      await tester.tap(_label('Full file'));
      await adeWait(tester, inPanel('first-body'), 'the file read');
      expect(find.byKey(const ValueKey('peek-banner')), findsNothing);
      await adeWait(
        tester,
        adeChip('main, sleeping'),
        'the agent to sleep before the next message',
      );
      await tester.pump(const Duration(seconds: 1));
      await adeSend(tester, 'EDIT notes.txt first-body second-body');
      await adeAnswer(tester, 'edited notes.txt');
      await adeWait(
        tester,
        find.byKey(const ValueKey('peek-banner')),
        'the banner',
      );
      expect(inPanel('Changed by the agent · reload'), findsOneWidget);
      expect(inPanel('second-body'), findsNothing, reason: 'not yet shown');
      await tester.tap(_label('Reload'));
      await adeWait(tester, inPanel('second-body'), 'the new content');
      expect(find.byKey(const ValueKey('peek-banner')), findsNothing);
      expect(inPanel('first-body'), findsNothing);
    },
  );

  _test(
    'agent mode: a path in the agent\'s answer is a link that peeks at it, '
    'and a URL is not',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, prep: adeGitPrep);
      await adeSh("printf 'l1\\nl2\\nl3\\nl4\\n' > $adeAlpha/linkme.txt");
      await adeSend(tester, 'SAY linkme.txt:3');
      await _until(
        tester,
        () =>
            find
                .textContaining('linkme.txt:3', findRichText: true)
                .evaluate()
                .length >=
            2,
        'the answer with the path',
      );
      await tester.tap(
        find.textContaining('linkme.txt:3', findRichText: true).last,
      );
      await adeWait(
        tester,
        find.byKey(const ValueKey('peek-tab-file:$adeAlpha/linkme.txt')),
        'the peek of the path',
      );
      await adeWait(tester, inPanel('l4'), 'the file read in the peek');
      await adeWait(
        tester,
        adeChip('main, sleeping'),
        'the agent to sleep before the next message',
      );
      await tester.pump(const Duration(seconds: 1));
      await adeSend(tester, 'SAY https://example.com/readme.txt');
      await adeAnswer(tester, 'https://example.com/readme.txt');
      await tester.tap(
        find.textContaining('example.com/readme.txt', findRichText: true).last,
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.byWidgetPredicate(
          (w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('peek-tab-'),
        ),
        findsOneWidget,
        reason: 'a URL opened a peek beside the path\'s',
      );
    },
  );

  _test(
    'agent mode: Open full makes one file tab beside the agents, saving writes '
    'the host, and opening the same file again selects that tab',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, prep: adeGitPrep);
      await adeSend(tester, 'WRITE notes.txt original-text');
      await adeAnswer(tester, 'wrote notes.txt');
      final row = find.byKey(const ValueKey('changed-$adeAlpha/notes.txt'));
      await adeWait(tester, row, 'notes.txt as changed');
      await tester.tap(row);
      await adeWait(tester, _label('Open full'), 'the peek');
      final tab = find.byKey(const ValueKey('file-tab-$adeAlpha/notes.txt'));
      expect(tab, findsNothing);
      await tester.tap(_label('Open full'));
      await adeWait(tester, tab, 'the file tab');
      await _until(
        tester,
        () =>
            find.byType(FileEditorPage).evaluate().length == 1 &&
            find.byType(CodeEditor).evaluate().length == 1,
        'the editor in the tab',
      );
      await tester.pump(const Duration(seconds: 1));
      final code = tester.widget<CodeEditor>(find.byType(CodeEditor));
      expect(code.controller!.text, contains('original-text'));
      code.controller!.text = 'saved-from-the-tab\n';
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byTooltip('Save to host'));
      await _until(
        tester,
        () => true,
        'the save',
        timeout: const Duration(seconds: 2),
      );
      var onHost = '';
      for (var i = 0; i < 20 && !onHost.contains('saved-from-the-tab'); i++) {
        await tester.pump(const Duration(milliseconds: 500));
        onHost = await adeSh('cat $adeAlpha/notes.txt');
      }
      expect(onHost, contains('saved-from-the-tab'), reason: 'the host file');
      // The agent's tab again, the peek again, Open full again: one tab.
      await tester.tap(adeTabs().first);
      await tester.pump(const Duration(milliseconds: 600));
      await adeWait(tester, _label('Open full'), 'the peek again');
      await tester.tap(_label('Open full'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        find.byWidgetPredicate(
          (w) => w.key is ValueKey && '${(w.key as ValueKey).value}'.startsWith('file-tab-'),
        ),
        findsOneWidget,
        reason: 'a second tab for the same file',
      );
      expect(find.byType(FileEditorPage), findsOneWidget);
    },
  );

  _test(
    'agent mode: Ctrl+Shift+B folds the panel to a rail with badges, the Git '
    'icon brings it back on Git, it expands to half the window, and the '
    'state and the divider survive a restart',
    skip: adeSkip,
    (tester) async {
      await adeStart(tester, prep: adeGitPrep);
      await adeSend(tester, 'WRITE notes.txt alpha');
      await adeAnswer(tester, 'wrote notes.txt');
      await adeWait(
        tester,
        find.byKey(const ValueKey('git-notes.txt')),
        'the new file in GIT after the turn',
      );
      // Plain Ctrl+B is not ours.
      await adeKeys(tester, LogicalKeyboardKey.keyB);
      expect(adePanel(), findsOneWidget, reason: 'Ctrl+B folded the panel');
      await adeKeys(tester, LogicalKeyboardKey.keyB, shift: true);
      final rail = find.byKey(const ValueKey('agent-panel-rail'));
      await adeWait(tester, rail, 'the rail');
      expect(adePanel(), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('rail-file')),
          matching: find.text('1'),
        ),
        findsOneWidget,
        reason: 'one changed file as the File badge',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('rail-git')),
          matching: find.text('1'),
        ),
        findsOneWidget,
        reason: 'one changed file as the Git badge',
      );
      await tester.tap(find.byKey(const ValueKey('rail-git')));
      await adeWait(tester, adePanel(), 'the panel back');
      expect(
        find.byKey(const ValueKey('git-notes.txt')),
        findsOneWidget,
        reason: 'the Git section is open',
      );
      // Expanded: half the window.
      final screen =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      final normal = tester.getSize(adePanel()).width;
      await tester.tap(find.byKey(const ValueKey('panel-expand')));
      await tester.pump(const Duration(milliseconds: 600));
      final wide = tester.getSize(adePanel()).width;
      expect(wide, closeTo(screen * 0.5, 2));
      expect(wide, greaterThan(normal + 50));
      // The divider between the two sections, dragged.
      final gitTop = tester.getTopLeft(find.byKey(const ValueKey('section-git'))).dy;
      await tester.drag(
        find.byKey(const ValueKey('agent-panel-split')),
        const Offset(0, -80),
      );
      await tester.pump(const Duration(milliseconds: 600));
      final moved = tester.getTopLeft(find.byKey(const ValueKey('section-git'))).dy;
      expect(moved, lessThan(gitTop - 40), reason: 'the divider did not move');
      await adeRestart(tester);
      await adeTapCard(tester, adeLabel);
      await adeInstall(tester);
      await adeWait(tester, adePanel(), 'the panel after the restart');
      await adeWait(
        tester,
        find.byKey(const ValueKey('section-git')),
        'the sections after the restart',
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        tester.getSize(adePanel()).width,
        closeTo(screen * 0.5, 2),
        reason: 'expanded was not kept',
      );
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('section-git'))).dy,
        closeTo(moved, 3),
        reason: 'the divider was not kept',
      );
    },
  );

  _test(
    'agent mode: tapping an Agent mode host opens a second window, and a '
    'host with the switch off does not',
    skip: adeSkip,
    (tester) async {
      final files = agentFiles();
      final server = await files.server;
      addTearDown(() => server.close(force: true));
      await adeReset();
      addTearDown(adeReset);
      final host = await adeSaveHost(adeHostId, adeLabel, agentMode: true);
      await adeForgetConsent(host);
      // No mock here: the runner answers whether it opens windows.
      await _launch(tester);
      await _closeTabs(tester);
      final before = ui.PlatformDispatcher.instance.views.length;
      await tester.tap(_homeCard(adeLabel));
      await _until(
        tester,
        () => ui.PlatformDispatcher.instance.views.length == before + 1,
        'a second window for the Agent mode host',
        timeout: const Duration(seconds: 30),
      );
    },
  );

  _test(
    'duplicate run: on an SSH host the question shows the exact command, '
    'Trust runs it in the same folder, and the next asks nothing',
    skip: dupSshSkip,
    (tester) async {
      final d = await dupSshStart(tester);
      await dupRightClick(tester);
      await dupDialog(tester);
      final field = find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(EditableText),
      );
      expect(
        tester.widget<EditableText>(field).controller.text,
        "python3 -c 'import time; time.sleep(999)' --flag-${d.tag}",
        reason: 'the exact command line, as /proc holds it',
      );
      expect(_label('Trust'), findsOneWidget, reason: 'Trust is offered');
      await tester.tap(_label('Trust'));
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 2,
        'the program to run a second time on the host',
      );
      final pids = await dupPids(d.tag);
      for (final pid in pids) {
        expect(await dupCwd(pid), d.dir.path, reason: 'pid $pid folder');
      }
      final args = [for (final pid in pids) await dupArgs(pid)];
      expect(args[0], args[1], reason: 'the same arguments');
      await dupRightClick(tester);
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 3,
        'the program to run a third time with no question',
      );
      expect(_label('Run it in the new tab?'), findsNothing);
      await _closeTabs(tester);
    },
  );

  _test(
    'duplicate run: on an SSH host a claude started with --resume runs again '
    'without it, and says so',
    skip: dupSshSkip,
    (tester) async {
      final d = await dupSshStart(tester, claude: true);
      await dupRightClick(tester);
      await dupDialog(tester);
      final field = find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(EditableText),
      );
      final shown = tester.widget<EditableText>(field).controller.text;
      expect(shown, contains('claude'), reason: 'the command: $shown');
      expect(shown, isNot(contains('--resume')), reason: 'the command: $shown');
      expect(shown, isNot(contains('abc123')), reason: 'the command: $shown');
      expect(
        find.textContaining('without --resume'),
        findsWidgets,
        reason: 'the question says what was left off',
      );
      await tester.tap(_label('Run once'));
      await _until(
        tester,
        () => find.textContaining('without --resume').evaluate().isNotEmpty,
        'a toast saying --resume was left off',
        timeout: const Duration(seconds: 6),
      );
      await _until(
        tester,
        () async => (await dupPids(d.tag)).length == 2,
        'the claude stand-in to run a second time',
      );
      final args = [for (final pid in await dupPids(d.tag)) await dupArgs(pid)];
      expect(
        args.where((a) => a.contains('--resume')).length,
        1,
        reason: 'only the source keeps --resume: $args',
      );
      await _closeTabs(tester);
    },
  );

  _test(
    'duplicate run: on an SSH host, Empty asks nothing and runs nothing',
    skip: dupSshSkip,
    (tester) async {
      final d = await dupSshStart(tester);
      await duplicateTab.choose(DuplicateTabMode.empty);
      await dupRightClick(tester);
      await _until(
        tester,
        () => dupTabs().evaluate().length == 2,
        'a second tab with no question',
      );
      expect(_label('Run it in the new tab?'), findsNothing);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(
        (await dupPids(d.tag)).length,
        1,
        reason: 'Empty ran the program',
      );
      await _closeTabs(tester);
    },
  );

  // #476. Split pane on an SSH tmux tab whose connection has dropped
  // reconnects the tab and then splits through tmux, never a new session in a
  // group beside a dead one. The job's own sshd, a tmux tab; the connection
  // is dropped by killing the sshd's session processes for the throwaway
  // user, which leaves its tmux server running. Linux.
  Future<List<String>> splitPanes() async {
    final user = Platform.environment['SSH_USER']!;
    final listed = await Process.run('sudo', [
      '-n',
      '-u',
      user,
      'env',
      '-u',
      'TMUX_TMPDIR',
      'tmux',
      'list-panes',
      '-a',
      '-F',
      '#{session_name} #{window_id} #{pane_id}',
    ]);
    debugPrint(
      'tmux list-panes: ${listed.exitCode} '
      '${'${listed.stdout}'.trim().replaceAll('\n', ' | ')} ${listed.stderr}',
    );
    return '${listed.stdout}'
        .split('\n')
        .where((l) => l.startsWith('sshbox-'))
        .toList();
  }

  /// The throwaway user's tmux server gone, so a test sees only its own
  /// session.
  Future<void> splitClean() async {
    final user = Platform.environment['SSH_USER']!;
    await Process.run('sudo', [
      '-n',
      '-u',
      user,
      'env',
      '-u',
      'TMUX_TMPDIR',
      'tmux',
      'kill-server',
    ]);
  }

  Future<void> splitDrop(WidgetTester tester) async {
    final user = Platform.environment['SSH_USER']!;
    // Bracketed so the pattern does not match this command's own line.
    debugPrint('before: ${(await Process.run('ps', ['-u', user, '-o', 'pid,args'])).stdout}');
    final killed = await Process.run('sudo', [
      '-n',
      'pkill',
      '-KILL',
      '-f',
      // OpenSSH 9.8 and later name the process sshd-session, older ones sshd.
      '[s]shd(-session)?: $user',
    ]);
    debugPrint('pkill: ${killed.exitCode} ${killed.stderr}');
    await tester.pump(const Duration(seconds: 3));
    debugPrint('after: ${(await Process.run('ps', ['-u', user, '-o', 'pid,args'])).stdout}');
    debugPrint('tooltips: ${find.byType(Tooltip).evaluate().map((e) => (e.widget as Tooltip).message).toList()}');
    await _until(
      tester,
      () => find
          .byWidgetPredicate((w) => w is Tooltip && w.message == 'Reconnect')
          .evaluate()
          .isNotEmpty,
      'the dropped tab to offer Reconnect',
      timeout: const Duration(seconds: 40),
    );
  }

  Future<void> splitChipMenu(WidgetTester tester) async {
    // Inside the pane, where the split items are.
    await tester.tapAt(
      tester.getCenter(find.byType(TerminalView).first),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await _until(
      tester,
      () => _label('Open a new session beside').evaluate().isNotEmpty ||
          _label('Split pane vertically').evaluate().isNotEmpty ||
          _label('Reconnect and split vertically').evaluate().isNotEmpty,
      "the tab's menu to offer a split",
    );
    await tester.pump(const Duration(milliseconds: 500));
  }

  _test(
    'split reconnect: a dropped SSH tmux tab offers Reconnect and split, and '
    'splits through tmux once it is back',
    skip: dupSshSkip,
    (tester) async {
      await splitClean();
      addTearDown(splitClean);
      await _sshTab(
        tester,
        id: 'e2e-ssh-split',
        label: 'e2e split sshd',
        tmux: true,
      );
      await _until(
        tester,
        () async => (await splitPanes()).length == 1,
        'one pane in the tab\'s tmux session',
      );
      await splitDrop(tester);
      await splitChipMenu(tester);
      expect(_label('Reconnect and split vertically'), findsOneWidget);
      expect(_label('Reconnect and split horizontally'), findsOneWidget);
      expect(_label('Split pane vertically'), findsNothing);
      expect(_label('Split pane horizontally'), findsNothing);
      expect(_label('Open a new session beside'), findsNothing);
      expect(_label('Open a new session below'), findsNothing);
      await tester.tap(_label('Reconnect and split vertically'));
      try {
        await _until(tester, () async {
          final panes = await splitPanes();
          return panes.length == 2 &&
              panes.map((l) => l.split(' ')[1]).toSet().length == 1;
        }, 'two panes in one window after the reconnect');
      } on TestFailure {
        final all = appLog.current.split('\n');
        final rest = all.where((l) => !l.contains('tmux list-panes')).toList();
        debugPrint('split log: ${rest.sublist(rest.length > 40 ? rest.length - 40 : 0)}');
        debugPrint(
          'texts: ${find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().where((t) => t.length > 8).toList()}',
        );
        // Does a plain split work now, the tab being connected?
        await splitChipMenu(tester);
        debugPrint('menu now: ${_label('Split pane vertically').evaluate().isNotEmpty ? 'plain split offered' : 'no plain split'}');
        if (_label('Split pane vertically').evaluate().isNotEmpty) {
          await tester.tap(_label('Split pane vertically'));
          await tester.pump(const Duration(seconds: 3));
          debugPrint('after a plain split: ${(await splitPanes()).length} panes');
        }
        rethrow;
      }
      expect(find.byTooltip('Tab group'), findsNothing, reason: 'a group');
      expect(
        dupTabs().evaluate().length,
        1,
        reason: 'a second tab was opened',
      );
      await _closeTabs(tester);
    },
  );

  _test(
    'split reconnect: with sshd stopped the split says it did not reconnect '
    'and opens nothing',
    skip: dupSshSkip,
    (tester) async {
      await splitClean();
      addTearDown(splitClean);
      await _sshTab(
        tester,
        id: 'e2e-ssh-split',
        label: 'e2e split sshd',
        tmux: true,
      );
      await _until(
        tester,
        () async => (await splitPanes()).length == 1,
        'one pane in the tab\'s tmux session',
      );
      await splitDrop(tester);
      await Process.run('sudo', ['-n', 'systemctl', 'stop', 'ssh']);
      addTearDown(
        () => Process.run('sudo', ['-n', 'systemctl', 'start', 'ssh']),
      );
      final panesBefore = (await splitPanes()).length;
      await splitChipMenu(tester);
      await tester.tap(_label('Reconnect and split vertically'));
      // The connect sheet gives up on its own once the host refuses; Close
      // it if it waits for a hand.
      await _until(tester, () {
        if (_label('Close').evaluate().isNotEmpty &&
            find.textContaining('Not split').evaluate().isEmpty) {
          tester.tap(_label('Close').first);
        }
        return find.textContaining('Not split').evaluate().isNotEmpty;
      }, 'the toast saying nothing was split', timeout: const Duration(seconds: 60));
      expect(
        find.textContaining('Not split: the tab did not reconnect'),
        findsOneWidget,
      );
      expect(
        (await splitPanes()).length,
        panesBefore,
        reason: 'a pane was made or lost',
      );
      expect(find.byTooltip('Tab group'), findsNothing, reason: 'a group');
      expect(
        find
            .byWidgetPredicate(
              (w) =>
                  w is Tooltip &&
                  (w.message == 'Reconnect' ||
                      (w.message ?? '').startsWith('Close ')),
            )
            .evaluate()
            .length,
        1,
        reason: 'a tab was opened',
      );
      await _closeTabs(tester);
    },
  );

  _test(
    'split reconnect: a connected host with tmux off opens a new session '
    'beside, in a group',
    skip: dupSshSkip,
    (tester) async {
      await _sshTab(
        tester,
        id: 'e2e-ssh-split-plain',
        label: 'e2e plain sshd',
      );
      await splitChipMenu(tester);
      expect(_label('Open a new session beside'), findsOneWidget);
      expect(_label('Split pane vertically'), findsNothing);
      await tester.tap(_label('Open a new session beside'));
      await _until(
        tester,
        () =>
            find.byTooltip('Tab group').evaluate().isNotEmpty ||
            find.byTooltip('Close split').evaluate().isNotEmpty,
        'a group of two sessions',
        timeout: const Duration(seconds: 60),
      );
      await _closeTabs(tester);
    },
  );

  // #451. A split is one chip on the strip, and each pane's buttons rest as
  // one faint icon that opens under the real pointer. Real OS input: the
  // pointer is moved and clicked by xdotool, CoreGraphics or the Win32 mouse.
  Future<void> splitOfThree(WidgetTester tester) async {
    final lone = find.byWidgetPredicate(
      (w) =>
          w is Tooltip &&
          (w.message ?? '').startsWith('Close ') &&
          w.message != 'Close split' &&
          w.message != 'Close pane',
    );
    Future<void> groupLoneWithAnother() async {
      // The pane's own menu, as the right-click test above does it.
      await tester.tapAt(
        tester.getCenter(find.byType(TerminalView).first),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await _pick(tester, 'Move into a group…');
      await _until(
        tester,
        () =>
            _kind('SimpleDialogOption', 'TuiSheetOption').evaluate().isNotEmpty,
        'the tabs to group with',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(_kind('SimpleDialogOption', 'TuiSheetOption').first);
      await tester.pumpAndSettle();
    }

    await _localShell(tester);
    for (var i = 0; i < 2; i++) {
      await _until(
        tester,
        () => _label('Duplicate session').evaluate().isEmpty,
        'the last menu to close',
      );
      await tester.pump(const Duration(milliseconds: 300));
      final before = lone.evaluate().length;
      await tester.tapAt(
        tester.getCenter(
          find.ancestor(of: lone.first, matching: find.byType(InkWell)).first,
        ),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await _pick(tester, 'Duplicate session');
      await _until(
        tester,
        () => lone.evaluate().length > before,
        'another tab',
      );
    }
    expect(lone.evaluate().length, 3);
    await groupLoneWithAnother();
    await _until(
      tester,
      () => find.byTooltip('Tab group').evaluate().isNotEmpty,
      'a first group',
    );
    expect(
      lone.evaluate().length,
      1,
      reason:
          'one tab left on its own: ${find.byType(Tooltip).evaluate().map((e) => (e.widget as Tooltip).message).toList()} groups ${find.byTooltip('Tab group').evaluate().length} terminals ${find.byType(TerminalView).evaluate().length}',
    );
    // The lone tab shown, its own pane's menu moves it into the group.
    await tester.tap(
      find.ancestor(of: lone.first, matching: find.byType(InkWell)).first,
    );
    await tester.pumpAndSettle();
    await _until(
      tester,
      () => find.byType(TerminalView).evaluate().length == 1,
      'the lone tab on show',
    );
    await tester.tapAt(
      tester.getCenter(find.byType(TerminalView)),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await _pick(tester, 'Move into a group…');
    await _until(
      tester,
      () => _kind('SimpleDialogOption', 'TuiSheetOption').evaluate().isNotEmpty,
      'the group to move into',
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(_kind('SimpleDialogOption', 'TuiSheetOption').first);
    await tester.pumpAndSettle();
    await _until(
      tester,
      () => find.byType(TerminalView).evaluate().length == 3,
      'three panes in one split',
    );
  }

  _test(
    'a split of three is one chip, and a pane keeps one faint icon until '
    'the pointer comes',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      await _launch(tester);
      await splitOfThree(tester);

      // 1. One chip. Negative: no chip of its own for a member.
      expect(find.byTooltip('Tab group'), findsOneWidget);
      expect(find.byKey(const ValueKey('split close')), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Tooltip &&
              (w.message ?? '').startsWith('Close ') &&
              w.message != 'Close split' &&
              w.message != 'Close pane',
        ),
        findsNothing,
        reason: 'a member of the split has a chip and a × of its own',
      );

      // 2. At rest: the faint icon on each pane and no handle, no ×.
      final panes = find.byType(PaneChrome);
      expect(
        find.byKey(const ValueKey('pane chrome toggle')),
        findsNWidgets(3),
      );
      expect(find.byKey(const ValueKey('pane handle')), findsNothing);
      expect(find.byKey(const ValueKey('pane close')), findsNothing);

      Offset corner(int i) {
        final r = tester.getRect(panes.at(i));
        return Offset(r.right - 12, r.top + 12);
      }

      // Hovered, one pane shows both its buttons, the others stay faint.
      await _osMouse(tester, ['move ${corner(0).dx} ${corner(0).dy}']);
      await _until(
        tester,
        () => find.byKey(const ValueKey('pane close')).evaluate().isNotEmpty,
        "the pane's buttons under the pointer",
      );
      expect(find.byKey(const ValueKey('pane handle')), findsOneWidget);
      expect(find.byKey(const ValueKey('pane close')), findsOneWidget);

      // Moved off, they fold again after the grace.
      final away = tester.getCenter(panes.at(1));
      await _osMouse(tester, ['move ${away.dx} ${away.dy}', 'sleep 900']);
      await _until(
        tester,
        () => find.byKey(const ValueKey('pane close')).evaluate().isEmpty,
        'the buttons to fold away',
      );
      expect(find.byKey(const ValueKey('pane handle')), findsNothing);
      expect(
        find.byKey(const ValueKey('pane chrome toggle')),
        findsNWidgets(3),
      );

      // 3. The pane's ×, really clicked, closes that pane alone.
      await _osMouse(tester, ['move ${corner(2).dx} ${corner(2).dy}']);
      await _until(
        tester,
        () => find.byKey(const ValueKey('pane close')).evaluate().isNotEmpty,
        "the third pane's buttons",
      );
      final x = tester.getCenter(find.byKey(const ValueKey('pane close')));
      await _osMouse(tester, [
        'move ${x.dx} ${x.dy}',
        'sleep 100',
        'down',
        'sleep 40',
        'up',
      ]);
      await _until(
        tester,
        () => find.byType(TerminalView).evaluate().length == 2,
        'the pane to close, the others staying',
      );
      expect(find.byTooltip('Tab group'), findsOneWidget);

      // A chip part's own ×, shown under the pointer, closes only that pane.
      expect(find.byKey(const ValueKey('split part close')), findsNothing);
      final whole = tester.getCenter(find.byKey(const ValueKey('split close')));
      await _osMouse(tester, ['move ${whole.dx - 45} ${whole.dy}']);
      await _until(
        tester,
        () => find
            .byKey(const ValueKey('split part close'))
            .evaluate()
            .isNotEmpty,
        "a part's ×",
      );
      final part = tester.getCenter(
        find.byKey(const ValueKey('split part close')),
      );
      await _osMouse(tester, [
        'move ${part.dx} ${part.dy}',
        'sleep 100',
        'down',
        'sleep 40',
        'up',
      ]);
      await _until(
        tester,
        () => find.byTooltip('Tab group').evaluate().isEmpty,
        'the split to dissolve around the one pane left',
      );
      expect(find.byType(TerminalView), findsOneWidget);
      binding.shouldPropagateDevicePointerEvents = false;
      await _closeTabs(tester);
    },
  );

  _test(
    "a split chip's × closes the whole split",
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      await _launch(tester);
      await splitOfThree(tester);
      final whole = tester.getCenter(find.byKey(const ValueKey('split close')));
      await _osMouse(tester, [
        'move ${whole.dx} ${whole.dy}',
        'sleep 100',
        'down',
        'sleep 40',
        'up',
      ]);
      await _until(
        tester,
        () =>
            find.byType(TerminalView).evaluate().isEmpty &&
            find.byTooltip('Tab group').evaluate().isEmpty,
        'every pane of the split to close',
      );
      binding.shouldPropagateDevicePointerEvents = false;
    },
  );

  // #34, Linux: a host saved with a password has it in the desktop's Secret
  // Service, found by libsecret's own tool as another program would find it.
  // flutter_secure_storage_linux keeps every key in one secret, a JSON map under
  // the attribute account=<application id>.secureStorage. A 2x2 through the real
  // host editor: a password typed is in the map under sshbox.password.<id>,
  // and the host saved with none adds no such key (negative). Mutation: a
  // store that never writes the password fails the first.
  _test(
    'a saved host\'s password is in the desktop\'s Secret Service, and a host '
    'saved with none adds no entry',
    skip: !Platform.isLinux
        ? 'the Secret Service is the Linux desktop\'s'
        : Process.runSync('sh', ['-c', 'command -v secret-tool']).exitCode != 0
        ? 'secret-tool (libsecret-tools) is not installed'
        : null,
    (tester) async {
      Future<Map<String, dynamic>> stored() async {
        final r = await Process.run('secret-tool', [
          'lookup',
          'account',
          'cloud.brata.terminal.secureStorage',
        ]);
        if (r.exitCode != 0 || '${r.stdout}'.trim().isEmpty) return const {};
        return jsonDecode('${r.stdout}') as Map<String, dynamic>;
      }

      Iterable<MapEntry<String, dynamic>> passwords(Map<String, dynamic> m) =>
          m.entries.where((e) => e.key.startsWith('sshbox.password.'));

      Future<void> saveHost(String label, {String password = ''}) async {
        await tester.tap(_label('Add'));
        await tester.pump(const Duration(milliseconds: 600));
        await _pick(tester, 'Host');
        final plain = find.byWidgetPredicate(
          (w) => w is EditableText && !w.obscureText,
        );
        await _until(
          tester,
          () => plain.evaluate().length >= 4,
          'the host editor\'s fields',
        );
        // Label, Host, Port, Username: the editor's first four.
        await tester.enterText(plain.at(0), label);
        await tester.enterText(plain.at(1), '127.0.0.1');
        await tester.enterText(plain.at(3), 'e2e');
        if (password.isNotEmpty) {
          final hidden = find.byWidgetPredicate(
            (w) => w is EditableText && w.obscureText,
          );
          await tester.ensureVisible(hidden.first);
          await tester.enterText(hidden.first, password);
        }
        // The editor's own Save, in its header: the one under the form can
        // sit beneath the page's end.
        await tester.tap(_label('Save'));
        await _until(
          tester,
          () => _label(label).evaluate().isNotEmpty,
          'the saved host to be on Home',
        );
      }

      await _launch(tester);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final secret = 'pw-$stamp-sentinel';
      final before = passwords(await stored()).length;

      await saveHost('with-$stamp', password: secret);
      await _until(
        tester,
        () async => passwords(await stored()).any((e) => e.value == secret),
        'the typed password to be in the Secret Service',
      );
      expect(
        passwords(await stored()).where((e) => e.value == secret),
        hasLength(1),
        reason: 'the password is not held once, as typed',
      );
      final withOne = passwords(await stored()).length;
      expect(withOne, before + 1);

      // Negative: no password typed, no entry made.
      await saveHost('without-$stamp');
      await tester.pump(const Duration(seconds: 2));
      expect(
        passwords(await stored()).length,
        withOne,
        reason: 'a host saved with no password made an entry',
      );
    },
  );

  // #434, Linux: Set up a key on a connected SSH tab, as a person does it.
  // Right-click the tab, Edit session…, Set up a key instead, Generate: the
  // panel shows the ssh-ed25519 line and its SHA256 fingerprint; Install on this
  // host puts the line in the host's ~/.ssh/authorized_keys (the job's own sshd,
  // StrictModes on, the directory and file made loose beforehand so sshd would
  // refuse them as they are): ~/.ssh comes out 0700 and the file 0600, Test
  // signs in with the key alone, Save keeps it, and with the password gone the
  // host still connects. The negatives: installing again says the host already
  // trusts the key and the file is as it was; two passphrases that differ make
  // no key; the Home card's Edit has no Set up a key instead and its key panel
  // no Install. Mutations: the dedupe off gives a second line; no chmod leaves
  // sshd refusing the key at Test.
  _test(
    'a key made in Edit session is installed on the host, tested, saved and '
    'signs in alone',
    skip: !Platform.isLinux
        ? 'the private sshd and its authorized_keys are the Linux job\'s'
        : Platform.environment['CI'] != 'true' ||
              (Platform.environment['SSH_USER'] ?? '').isEmpty ||
              (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
        ? 'needs the job\'s own sshd and its throwaway user'
        : null,
    (tester) async {
      final user = Platform.environment['SSH_USER']!;
      Future<String> asUser(String script) async {
        final r = await Process.run('sudo', [
          '-H',
          '-u',
          user,
          'sh',
          '-c',
          script,
        ]);
        expect(r.exitCode, 0, reason: '$script: ${r.stderr}');
        return '${r.stdout}'.trim();
      }

      // Loose, as a careless setup leaves them: sshd's StrictModes refuses a
      // world-writable authorized_keys and directory.
      await asUser(
        r'rm -rf "$HOME/.ssh"; mkdir -m 777 "$HOME/.ssh"; '
        r': > "$HOME/.ssh/authorized_keys"; chmod 666 "$HOME/.ssh/authorized_keys"',
      );
      addTearDown(() => asUser(r'rm -rf "$HOME/.ssh"'));
      const id = 'e2e-keygen';
      final secrets = KeystoreSecretStore();
      final view = await _sshTab(tester, id: id, label: 'e2e keygen');
      expect(view.terminal.buffer.lines.length, greaterThan(0));

      Future<void> editSession() async {
        // Edit session… is in the terminal pane's own menu, a right-click in it.
        await tester.tapAt(
          tester.getCenter(find.byType(TerminalView).first),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, 'Edit session…');
        await _until(
          tester,
          () => _label('Sign-in').evaluate().isNotEmpty,
          "the session's editor",
        );
      }

      Future<void> toast(String text) => _until(
        tester,
        () => find.textContaining(text).evaluate().isNotEmpty,
        'a toast saying "$text"',
        timeout: const Duration(seconds: 30),
      );

      await editSession();
      // The connected tab offers the key; nothing is made yet.
      expect(_label('Install on this host'), findsNothing);
      await tester.ensureVisible(_label('Set up a key instead'));
      await tester.tap(_label('Set up a key instead'));
      await _until(
        tester,
        () => _label('Generate').evaluate().isNotEmpty,
        'the key generator',
      );

      // Negative: two passphrases that differ make no key.
      final fields = find.byWidgetPredicate(
        (w) => w is EditableText && w.obscureText,
      );
      await _until(
        tester,
        () => fields.evaluate().length >= 2,
        'the passphrase fields',
      );
      await tester.enterText(fields.at(0), 'one');
      await tester.enterText(fields.at(1), 'two');
      await tester.tap(_label('Generate'));
      await _until(
        tester,
        () => find
            .textContaining('The two passphrases differ')
            .evaluate()
            .isNotEmpty,
        'the passphrase mismatch to be said',
      );
      expect(find.byKey(const ValueKey('public-key-line')), findsNothing);
      await tester.enterText(fields.at(0), '');
      await tester.enterText(fields.at(1), '');

      // Positive: Ed25519 is the default.
      await tester.tap(_label('Generate'));
      final lineFinder = find.byKey(const ValueKey('public-key-line'));
      await _until(
        tester,
        () => lineFinder.evaluate().isNotEmpty,
        'the public key panel',
        timeout: const Duration(seconds: 60),
      );
      String panelLine() =>
          (lineFinder.evaluate().first.widget as dynamic).data as String;
      final line = panelLine();
      expect(line, startsWith('ssh-ed25519 '));
      final fingerprint =
          (find
                          .byKey(const ValueKey('public-key-fingerprint'))
                          .evaluate()
                          .first
                          .widget
                      as dynamic)
                  .data
              as String;
      expect(fingerprint, startsWith('SHA256:'));

      await tester.ensureVisible(_label('Install on this host'));
      await tester.tap(_label('Install on this host'));
      await toast('Key added');
      expect(
        await asUser(r'stat -c "%a" "$HOME/.ssh" "$HOME/.ssh/authorized_keys"'),
        '700\n600',
        reason: '~/.ssh and authorized_keys were not put right',
      );
      final keys = await asUser(r'cat "$HOME/.ssh/authorized_keys"');
      expect(keys.split('\n').where((l) => l == line), hasLength(1));

      // The offer to prove it: Test signs in with the key alone.
      await _until(
        tester,
        () => _label('Test').evaluate().isNotEmpty,
        'the offer to test the key',
        timeout: const Duration(seconds: 30),
      );
      await tester.tap(_label('Test'));
      await toast('Signed in with the key');

      // Negative: installing again changes nothing.
      final before = await asUser(r'sha256sum "$HOME/.ssh/authorized_keys"');
      await tester.ensureVisible(_label('Install on this host'));
      await tester.tap(_label('Install on this host'));
      await toast('already trusts that key');
      expect(await asUser(r'sha256sum "$HOME/.ssh/authorized_keys"'), before);
      // The second offer to test is not wanted.
      await _until(
        tester,
        () => _label('Cancel').evaluate().isNotEmpty,
        'the second offer',
      );
      await tester.tap(_label('Cancel'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(panelLine(), line, reason: 'a key was made anew');

      // Save keeps the key, and with the password gone the host still opens.
      await tester.ensureVisible(_label('Save'));
      await tester.tap(_label('Save'));
      await _until(
        tester,
        () => _label('Save').evaluate().isEmpty,
        'the editor to close',
      );
      await secrets.write(SecretKeys.password(id), null);
      await _closeTabs(tester);
      await tester.tap(_homeCard('e2e keygen'));
      TerminalView? shown() => find
          .byType(TerminalView)
          .evaluate()
          .map((e) => e.widget as TerminalView)
          .where((v) => v.focusNode?.hasFocus ?? false)
          .firstOrNull;
      await _until(
        tester,
        () {
          if (_label('Trust').evaluate().isNotEmpty) {
            tester.tap(_label('Trust'));
            return false;
          }
          final v = shown();
          return v != null && _text(v).isNotEmpty;
        },
        'the host to connect with the key alone',
        timeout: const Duration(seconds: 70),
      );

      // Negative: from Home's own Edit there is no connection to install on.
      await _closeTabs(tester);
      await tester.tapAt(
        tester.getCenter(_homeCard('e2e keygen')),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await _pick(tester, 'Edit');
      await _until(
        tester,
        () => _label('Generate key').evaluate().isNotEmpty,
        "Home's editor",
      );
      expect(_label('Set up a key instead'), findsNothing);
      await tester.ensureVisible(_label('Generate key'));
      await tester.tap(_label('Generate key'));
      await _until(
        tester,
        () => _label('Generate').evaluate().isNotEmpty,
        'the generator',
      );
      await tester.tap(_label('Generate'));
      await _until(
        tester,
        () => lineFinder.evaluate().isNotEmpty,
        "Home's key panel",
        timeout: const Duration(seconds: 60),
      );
      expect(_label('Copy public key'), findsOneWidget);
      expect(_label('Install on this host'), findsNothing);
    },
  );

  // #431 L2: CSI 21 t asks a terminal to report its window title, and the reply
  // goes to the program as input, so a title a program set with OSC 2 comes back
  // as keystrokes (xterm's old title-injection hole). The terminal no longer
  // answers it; CSI 18 t, the text-area size, still does. A 2x2 in a Local shell
  // with the tty raw and a program reading what the terminal sends: after a title
  // is set and 21 t asked, nothing is read (the title is not typed), and after
  // 18 t the size report is read. Mutation: the 21 t reply restored.
  _test(
    'CSI 21 t is not answered, so a window title is never typed back, and CSI '
    '18 t still reports the size',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      await _launch(tester);
      final view = await _localShell(tester);
      final dir = _shortScratch();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final title = 'TITLE-$stamp-INJECT';
      final read21 = File('${dir.path}/r21');
      final read18 = File('${dir.path}/r18');
      final done = File('${dir.path}/done');
      // perl's alarm stands for timeout, which macOS does not have.
      // Raw and silent, so what the terminal sends back lands in a file and
      // nothing else does. A reply comes a frame or so after the request (a
      // first try that read at once saw the title come back in the NEXT read),
      // so it is waited for before reading what is there.
      _run(
        view,
        "stty raw -echo; printf '\\033]2;$title\\007'; "
        "printf '\\033[21t'; sleep 2; perl -e 'alarm 1; exec q(cat)' > ${read21.path}; "
        "printf '\\033[18t'; sleep 2; perl -e 'alarm 1; exec q(cat)' > ${read18.path}; "
        'stty sane; : > ${done.path}',
      );
      await _until(
        tester,
        () => done.existsSync(),
        'the shell to have asked and listened twice',
        timeout: const Duration(seconds: 40),
      );
      final got21 = read21.readAsBytesSync();
      final got18 = utf8.decode(read18.readAsBytesSync(), allowMalformed: true);
      expect(
        utf8.decode(got21, allowMalformed: true),
        isNot(contains(title)),
        reason: 'the window title was typed back as input',
      );
      expect(got21, isEmpty, reason: 'CSI 21 t was answered');
      expect(
        RegExp(r'\x1b\[8;\d+;\d+t').hasMatch(got18),
        isTrue,
        reason: 'CSI 18 t was not answered with the size: ${jsonEncode(got18)}',
      );
      await _closeTabs(tester);
    },
  );

  // #431 M1: an unsaved edit of a host's file is a copy of what may be a
  // secret (.env, authorized_keys), so it is kept in the Secret Service, one
  // secret a host, and never in plain preferences; a host's deletion purges it.
  // A 2x2 on a Local shell's file tab: a file opened and not touched keeps no
  // draft (negative), an edit makes one in the Secret Service two seconds on
  // and none in preferences (positive), and the edit undone removes it. And a
  // saved host: its draft is gone with the host, another host's stays.
  // Mutations: a copy of the draft also written to preferences fails the
  // positive; a host purge that leaves the draft fails the last.
  _test(
    'an unsaved edit is a draft in the Secret Service and never in '
    'preferences, and a host\'s deletion removes its drafts',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      final secrets = KeystoreSecretStore();
      Future<String> held(String hostId) async =>
          await secrets.read(SecretKeys.drafts(hostId)) ?? '';
      Future<List<String>> plainDrafts() async => [
        for (final k in (await SharedPreferences.getInstance()).getKeys())
          if (k.startsWith(DraftStore.legacyPrefix)) k,
      ];

      final k = await _EditorSave.start(tester, 'draft-test.txt');
      // Negative: opened and not touched, no draft however long it waits.
      await tester.pump(const Duration(seconds: 4));
      expect(await held('local'), isNot(contains(k.name)));

      // Positive: an edit is a draft in the Secret Service.
      k.code().controller!.text = k.edited;
      await tester.pump(const Duration(milliseconds: 300));
      await _until(
        tester,
        () async => (await held('local')).contains(_EditorSave.mark),
        'the edit to be kept as a draft in the Secret Service',
        timeout: const Duration(seconds: 30),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(await plainDrafts(), isEmpty, reason: 'a draft in preferences');
      expect(
        prefs.getKeys().any(
          (key) => '${prefs.get(key)}'.contains(_EditorSave.mark),
        ),
        isFalse,
        reason: 'the edit is in plain preferences',
      );

      // The edit undone: the draft goes.
      k.code().controller!.text = k.initial;
      await tester.pump(const Duration(milliseconds: 300));
      await _until(
        tester,
        () async => !(await held('local')).contains(_EditorSave.mark),
        'an undone edit to leave no draft',
        timeout: const Duration(seconds: 30),
      );
      await _closeTabs(tester);

      // A host's deletion removes its drafts, and only its own.
      final hosts = HostRepository(secrets);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final gone = 'e2e-draft-gone-$stamp';
      final kept = 'e2e-draft-kept-$stamp';
      for (final id in [gone, kept]) {
        await hosts.upsert(
          HostProfile(id: id, label: id, host: '127.0.0.1', username: 'x'),
        );
        await DraftStore.shared.write('$id:/etc/x', (
          text: 'draft-of-$id',
          modified: 1,
          size: 12,
        ));
      }
      addTearDown(() => hosts.delete(kept));
      expect(await held(gone), contains('draft-of-$gone'));
      await hosts.delete(gone);
      expect(await held(gone), isEmpty, reason: 'the draft outlived its host');
      expect(await held(kept), contains('draft-of-$kept'));
    },
  );

  // #431 L6: Known hosts imports a pasted known_hosts, and a deleted host
  // offers to forget its key. Against the job's own sshd, under the name
  // `localhost` so no other test's pin of 127.0.0.1 is touched. A 2x2:
  //  - the sshd's own key imported (from ssh-keyscan) lets a saved host connect
  //    with no Trust prompt (positive);
  //  - a different key imported for the address makes the host ask Replace key,
  //    and no terminal opens (negative), and a different key imported over the
  //    right one replaces nothing: the host still connects with no prompt;
  //  - deleting the host asks "Forget its host key too?": Keep leaves the pin,
  //    Forget removes it.
  // Mutation: an import that overwrites a pinned key fails the second half.
  _test(
    'known_hosts import pins what it says, never overwrites a pin, and a '
    'deleted host offers to forget its key',
    skip: !Platform.isLinux
        ? 'ssh-keyscan and the job\'s own sshd are the Linux job\'s'
        : Platform.environment['CI'] != 'true' ||
              (Platform.environment['SSH_USER'] ?? '').isEmpty ||
              (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
        ? 'needs the job\'s own sshd and its throwaway user'
        : null,
    (tester) async {
      final user = Platform.environment['SSH_USER']!;
      final password = Platform.environment['SSH_PASSWORD']!;
      const address = 'localhost';
      final store = KnownHostStore();
      final secrets = KeystoreSecretStore();
      final hosts = HostRepository(secrets);

      // The sshd's own key, and one that is not.
      final scan = await Process.run('ssh-keyscan', ['-t', 'ed25519', '127.0.0.1']);
      final real = '${scan.stdout}'
          .split('\n')
          .where((l) => l.trim().isNotEmpty && !l.startsWith('#'))
          .map((l) => l.trim().split(RegExp(r'\s+')))
          .firstWhere((p) => p.length >= 3 && p[1] == 'ssh-ed25519')[2];
      final dir = _scratch();
      final made = await Process.run('ssh-keygen', [
        '-q', '-t', 'ed25519', '-N', '', '-f', '${dir.path}/other', //
      ]);
      expect(made.exitCode, 0, reason: 'ssh-keygen: ${made.stderr}');
      final wrong = File('${dir.path}/other.pub').readAsStringSync().trim().split(' ')[1];
      expect(wrong, isNot(real));
      String line(String key) => '$address ssh-ed25519 $key';

      await store.forget(address, 22);
      addTearDown(() => store.forget(address, 22));
      const id = 'e2e-known-import';
      Future<void> saveHost() async {
        await secrets.write(SecretKeys.password(id), password);
        await hosts.upsert(
          HostProfile(id: id, label: 'e2e known', host: address, username: user),
        );
      }

      addTearDown(() => hosts.delete(id));
      await saveHost();
      await _launch(tester);
      await _closeTabs(tester);

      // Home's Known hosts, Import, pasted, and the dialog that answers.
      Future<String> importText(String text) async {
        await tester.tap(find.byTooltip('Known hosts'));
        await _until(
          tester,
          () => find.byTooltip('Import known_hosts').evaluate().isNotEmpty,
          'the Known hosts page',
        );
        await tester.pump(const Duration(milliseconds: 800));
        await tester.tap(find.byTooltip('Import known_hosts'));
        final field = find.byType(EditableText);
        await _until(tester, () => field.evaluate().isNotEmpty, 'the import box');
        await tester.enterText(field.last, text);
        await tester.tap(_label('Import'));
        await _until(
          tester,
          () => _label('Done').evaluate().isNotEmpty,
          'the import to say what it did',
        );
        final said = find
            .descendant(of: find.byType(TuiDialog), matching: find.byType(Text))
            .evaluate()
            .map((e) => (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText() ?? '')
            .join(' | ');
        await tester.tap(_label('Done'));
        await tester.pump(const Duration(milliseconds: 600));
        await tester.tap(find.byTooltip('Back'));
        await _until(
          tester,
          () => find.byTooltip('Known hosts').evaluate().isNotEmpty,
          'Home again',
        );
        return said;
      }

      Future<String?> pinned() => store.pinnedKey(address, 22, keyType: 'ssh-ed25519');

      // Negative: the wrong key pinned, the host asks to Replace it and opens
      // no terminal.
      expect(await importText(line(wrong)), contains('1 key pinned'));
      expect(await pinned(), isNotNull);
      await tester.tap(_homeCard('e2e known'));
      await _until(
        tester,
        () => _label('Replace key').evaluate().isNotEmpty,
        'the host to ask about its changed key',
        timeout: const Duration(seconds: 60),
      );
      expect(_label('Trust'), findsNothing);
      // The sheet scrolls, and its button can lie below a 720 px window when
      // the fingerprints wrap.
      await tester.ensureVisible(_label('Cancel'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(_label('Cancel'));
      await tester.pump(const Duration(seconds: 1));
      await _closeTabs(tester);

      // An import never replaces the pin: the right key over the wrong one
      // says so and pins nothing.
      final over = await importText(line(real));
      expect(over, contains('Not replaced'));
      await store.forget(address, 22);

      // Positive: the sshd's own key pinned by an import, no Trust prompt.
      expect(await importText(line(real)), contains('1 key pinned'));
      Future<void> connectsWithoutAsking() async {
        await tester.tap(_homeCard('e2e known'));
        TerminalView? shown() => find
            .byType(TerminalView)
            .evaluate()
            .map((e) => e.widget as TerminalView)
            .where((v) => v.focusNode?.hasFocus ?? false)
            .firstOrNull;
        await _until(
          tester,
          () {
            expect(_label('Trust'), findsNothing, reason: 'it asked to trust');
            expect(_label('Replace key'), findsNothing);
            final v = shown();
            return v != null && _text(v).isNotEmpty;
          },
          'the host to connect with its imported key',
          timeout: const Duration(seconds: 70),
        );
        await _closeTabs(tester);
      }

      await connectsWithoutAsking();

      // Negative: a different key imported over it replaces nothing.
      expect(await importText(line(wrong)), contains('Not replaced'));
      await connectsWithoutAsking();

      // Deleting the host asks about its key: Keep leaves the pin.
      Future<void> deleteHost(String answer) async {
        await tester.tapAt(
          tester.getCenter(_homeCard('e2e known')),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, 'Delete');
        await _until(
          tester,
          () => find.textContaining('Every open session for this host').evaluate().isNotEmpty,
          'the delete confirmation',
        );
        await tester.pump(const Duration(milliseconds: 800));
        await tester.tap(
          find.descendant(of: find.byType(TuiDialog), matching: _label('Delete')),
        );
        await _until(
          tester,
          () => find.textContaining('Forget its host key too?').evaluate().isNotEmpty,
          'the offer to forget the key',
        );
        await tester.tap(_label(answer));
        await tester.pump(const Duration(seconds: 1));
      }

      await deleteHost('Keep');
      expect(await pinned(), isNotNull, reason: 'Keep forgot the key');
      // The host again, through the editor (Home reads its list as it opens).
      await tester.tap(_label('Add'));
      await tester.pump(const Duration(milliseconds: 600));
      await _pick(tester, 'Host');
      final plain = find.byWidgetPredicate(
        (w) => w is EditableText && !w.obscureText,
      );
      await _until(tester, () => plain.evaluate().length >= 4, 'the host editor');
      await tester.enterText(plain.at(0), 'e2e known');
      await tester.enterText(plain.at(1), address);
      await tester.enterText(plain.at(3), user);
      await tester.tap(_label('Save'));
      await _until(
        tester,
        () => _homeCard('e2e known').evaluate().isNotEmpty,
        'the host to be on Home again',
      );
      await deleteHost('Forget');
      expect(await pinned(), isNull, reason: 'Forget kept the key');
    },
  );

  // #223 part 2: a tap on one of the app's own controls is a line with a
  // fixed name and where it was, and no name a host or a user chose.
  _test('a tap on a control is logged by its fixed name, never a host label', (
    tester,
  ) async {
    await _launch(tester);
    int logged(String line) => line.allMatches(appLog.current).length;
    final adds = logged('tap Add (home)');
    final cards = logged('tap button (home)');
    await tester.tap(_label('Add'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(logged('tap Add (home)'), adds + 1);
    // Closed again with a second tap: one more, still the fixed name.
    await tester.tap(_label('Add'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(logged('tap Add (home)'), adds + 2);
    // Opening the Local shell by its card puts its title nowhere in the log.
    await _localShell(tester);
    expect(appLog.current, isNot(contains('tap Local shell')));
    expect(logged('tap button (home)'), cards);
    await _closeTabs(tester);
  });

  // #87 and #132: a right-click in a tab's page opens the tab's own menu
  // there, in a terminal iTerm2's pane menu with the tab's items in it. It
  // opens even over a program reading the mouse, which hears nothing of it;
  // Shift+right-click is the program's. In a group the pane clicked takes
  // focus and opens its own menu, Take out of group among it.
  _test(
    'a right-click in a terminal opens its menu, even over a program that '
    'reads the mouse, and Shift+right-click reaches the program',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      await _launch(tester);
      await _localShell(tester);
      final tabs = find.byWidgetPredicate(
        (w) =>
            w is Tooltip &&
            ((w.message ?? '').startsWith('Close ') ||
                w.message == 'Reconnect'),
      );
      final before = tabs.evaluate().length;

      // The terminals on screen: two in a group, one otherwise.
      List<TerminalView> shown() => find
          .byType(TerminalView)
          .evaluate()
          .map((element) => element.widget as TerminalView)
          .toList();
      TerminalView focused() =>
          shown().firstWhere((each) => each.focusNode?.hasFocus ?? false);
      // Found by its focus node, which the page keeps: the widget itself is
      // built anew as the shell draws.
      Future<void> rightClick(TerminalView view) => tester.tapAt(
        tester.getCenter(
          find.byWidgetPredicate(
            (w) => w is TerminalView && w.focusNode == view.focusNode,
          ),
        ),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      Future<void> menuWith(String item) async {
        await _until(
          tester,
          () => find.text(item).evaluate().isNotEmpty,
          'the menu to offer $item',
        );
        await tester.pump(const Duration(milliseconds: 600));
      }

      // #132: the same click as the OS sends it, Shift and all.
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      // A failure here must not leave it on for the next test.
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      Future<void> realClick(TerminalView view, {bool shift = false}) =>
          _realRightClick(
            tester,
            tester.getCenter(
              find.byWidgetPredicate(
                (w) => w is TerminalView && w.focusNode == view.focusNode,
              ),
            ),
            shift: shift,
          );

      // iTerm2's pane menu, in its order: New tab first, the clipboard,
      // then the session's own.
      await realClick(focused());
      await menuWith('Paste');
      final newTab = tester.getTopLeft(find.text('New tab…')).dy;
      final paste = tester.getTopLeft(find.text('Paste')).dy;
      final duplicate = tester.getTopLeft(find.text('Duplicate session')).dy;
      expect(
        newTab < paste && paste < duplicate,
        isTrue,
        reason: 'New tab…, Paste and Duplicate session, in that order',
      );
      await _pick(tester, 'Duplicate session');
      await _until(
        tester,
        () => tabs.evaluate().length == before + 1,
        'a second Local shell',
      );
      // Its shell up and its prompt drawn before anything is typed: the tab
      // exists as soon as it is duplicated, but its pty is wired a moment
      // later, and a command typed in between is dropped without a trace
      // (the Mac run's terminal held a bare prompt and no command).
      await _until(tester, () {
        final now = shown().where((e) => e.focusNode?.hasFocus ?? false);
        return now.isNotEmpty && _text(now.first).isNotEmpty;
      }, 'the second shell to draw its prompt');

      // A program reading the mouse: a plain right-click still opens the
      // menu and the program hears nothing of it; Shift+right-click is the
      // program's, reaching it as xterm's ESC [ M. It records what it reads
      // until told to stop.
      final dir = _scratch();
      final got = File('${dir.path}/got');
      final ready = File('${dir.path}/ready');
      final stop = File('${dir.path}/stop');
      final script = File('${dir.path}/mouse.sh')
        ..writeAsStringSync(
          "printf '\\033[?1000h'\n"
          'stty raw -echo\n'
          'touch ${ready.path}\n'
          // From the terminal by name: a background job of a
          // non-interactive sh reads /dev/null otherwise.
          'dd bs=1 count=6 of=${got.path} </dev/tty 2>/dev/null &\n'
          'while [ ! -e ${stop.path} ]; do sleep 0.2; done\n'
          'kill \$! 2>/dev/null\n'
          'stty sane\n'
          "printf '\\033[?1000l'\n"
          'echo mouse-done\n',
        );
      final view = focused();
      _run(view, 'sh ${script.path}');
      try {
        await _until(tester, ready.existsSync, 'the program to read the mouse');
      } on TestFailure {
        debugPrint('The terminal holds:\n${_text(view).join('\n')}');
        rethrow;
      }
      await tester.pump(const Duration(milliseconds: 300));

      await realClick(view);
      await menuWith('Paste');
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        got.existsSync() ? got.readAsBytesSync() : const <int>[],
        isEmpty,
        reason: 'the program heard the right-click that opened the menu',
      );
      // Escape shuts it, and the focus goes back to the terminal.
      await _escape(tester);
      await _until(
        tester,
        () => find.text('Paste').evaluate().isEmpty,
        'Escape to close the terminal\'s menu',
      );

      await realClick(view, shift: true);
      await _until(
        tester,
        () => got.existsSync() && got.lengthSync() >= 3,
        'Shift+right-click to reach the program',
      );
      expect(got.readAsBytesSync().take(4), [0x1b, 0x5b, 0x4d, 0x22]);
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        find.text('Paste'),
        findsNothing,
        reason: 'a menu opened for a Shift+right-click meant for the program',
      );

      stop.createSync();
      await _until(
        tester,
        () => _text(focused()).any((line) => line.contains('mouse-done')),
        'the program to finish',
      );

      // The two in a group: the pane that is not focused, right-clicked,
      // takes focus and opens its own menu.
      await rightClick(focused());
      await _pick(tester, 'Move into a group…');
      await _until(
        tester,
        () =>
            _kind('SimpleDialogOption', 'TuiSheetOption').evaluate().isNotEmpty,
        'the tabs to group with',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(_kind('SimpleDialogOption', 'TuiSheetOption').first);
      await _until(
        tester,
        () => shown().length == 2,
        'the two shells side by side',
      );
      final other = shown().firstWhere(
        (each) => !(each.focusNode?.hasFocus ?? false),
      );
      await rightClick(other);
      await menuWith('Take out of group');
      // The menu keeps the keys, so Escape closes it and the focus goes back
      // to the pane the click moved it to.
      await _escape(tester);
      await _until(
        tester,
        () => find.text('Take out of group').evaluate().isEmpty,
        'Escape to close the menu: it did not hold the keys',
      );
      // Given back as the menu's route finishes going, which on a slow
      // runner is after its items are gone: waited for, and a focus that
      // never comes back is named.
      try {
        await _until(
          tester,
          () => other.focusNode?.hasFocus ?? false,
          'the focus to come back to the pane the menu opened for',
          timeout: const Duration(seconds: 5),
        );
      } on TestFailure {
        debugPrint('Focus is on ${FocusManager.instance.primaryFocus}');
        rethrow;
      }
      // And a menu opened on the pane, focused by now, stays open: counted
      // from when it is on screen, which on a slow runner is past the first
      // 100 ms — showMenuAt waits out a frame, and the route builds in the
      // next one.
      await rightClick(other);
      await _until(
        tester,
        () => find.text('Take out of group').evaluate().isNotEmpty,
        'the focused pane\'s menu to open',
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          find.text('Take out of group'),
          findsOneWidget,
          reason: 'the menu closed by itself ${(i + 1) * 100} ms after opening',
        );
      }
      await _escape(tester);

      await _closeTabs(tester);
      // In the body: the binding checks it is back before any tear-down runs.
      binding.shouldPropagateDevicePointerEvents = false;
    },
  );

  // #3: a diff opens split on a wide page, as GitHub's does — old on the
  // left, new on the right, a changed line level with the line that replaced
  // it; a narrow one stacks them. This window is past the 900 dp where split
  // begins, so the check is that the two sit on one row, side by side.
  _test(
    'a diff on a wide page opens split, the old line beside the new',
    skip: Platform.isWindows
        ? 'the repository is made under HOME for a POSIX login shell to find; '
              'a Windows Local shell is PowerShell, with no HOME'
        : null,
    (tester) async {
      // Where a Local shell's Git panel looks: the login home, a folder or
      // two down. Made for this test and gone after it.
      final repo = Directory(Platform.environment['HOME']!)
          .createTempSync('jeansh-e2e-repo-');
      addTearDown(() => repo.deleteSync(recursive: true));
      Future<void> git(List<String> args) async {
        final done = await Process.run('git', ['-C', repo.path, ...args]);
        expect(done.exitCode, 0, reason: '${done.stderr}');
      }

      final file = File('${repo.path}/e2e.txt');
      await git(['init', '-q']);
      file.writeAsStringSync('first\nbefore-e2e\nlast\n');
      await git(['add', 'e2e.txt']);
      await git([
        '-c', 'user.name=e2e', '-c', 'user.email=e2e@example.invalid', //
        'commit', '-q', '-m', 'e2e',
      ]);
      file.writeAsStringSync('first\nafter-e2e\nlast\n');

      await _launch(tester);
      await _localShell(tester);
      await _gitPanelOn(tester, repo);
      await _until(
        tester,
        () => find.textContaining('e2e.txt').evaluate().isNotEmpty,
        'the changed file under Changes',
      );
      await tester.tap(find.textContaining('e2e.txt').first);

      final before = find.textContaining('before-e2e', findRichText: true);
      final after = find.textContaining('after-e2e', findRichText: true);
      await _until(
        tester,
        () => before.evaluate().isNotEmpty && after.evaluate().isNotEmpty,
        'the diff',
      );
      final old = tester.getCenter(before.first);
      final now = tester.getCenter(after.first);
      // Split from 900 dp of page. This Linux window is past it; a Mac's
      // starts narrower, where unified is right, so the page's own width
      // says which to expect, and both are held to it.
      final wide = tester.getSize(find.byType(GitDiffPage)).width >= 900;
      if (wide) {
        expect(
          find.byTooltip('Unified view'),
          findsOneWidget,
          reason: 'a wide page did not open split',
        );
        expect(
          old.dy,
          closeTo(now.dy, 1),
          reason: 'the changed line is not level with what replaced it',
        );
        expect(
          old.dx,
          lessThan(now.dx),
          reason: 'the old line is not on the left',
        );
      } else {
        expect(
          find.byTooltip('Split view'),
          findsOneWidget,
          reason: 'a narrow page did not open unified',
        );
        expect(
          old.dy,
          lessThan(now.dy),
          reason: 'the old line is not above the new',
        );
      }
      await _closeTabs(tester);
    },
  );

  // #128: the Git panel switches branch, from the branch in its header,
  // after a dialog naming both, and the header follows — the files on disk
  // with it.
  _test(
    'the Git panel switches branch from its header, and the header follows',
    skip: Platform.isWindows
        ? 'the repository is made under HOME for a POSIX login shell to find; '
              'a Windows Local shell is PowerShell, with no HOME'
        : null,
    (tester) async {
      final repo = Directory(Platform.environment['HOME']!)
          .createTempSync('jeansh-e2e-repo-');
      addTearDown(() => repo.deleteSync(recursive: true));
      Future<String> git(List<String> args) async {
        final done = await Process.run('git', ['-C', repo.path, ...args]);
        expect(done.exitCode, 0, reason: '${done.stderr}');
        return '${done.stdout}'.trim();
      }

      await git(['init', '-q']);
      await git([
        '-c', 'user.name=e2e', '-c', 'user.email=e2e@example.invalid', //
        'commit', '-q', '--allow-empty', '-m', 'e2e',
      ]);
      await git(['branch', 'e2e-other']);
      final first = await git(['rev-parse', '--abbrev-ref', 'HEAD']);

      // Another repository, picked and read first: picking this test's own
      // after it is what left the header naming the decoy's branch, which
      // the home's ~/.nvm did on a runner only when its read won the race.
      final decoy = Directory(Platform.environment['HOME']!)
          .createTempSync('jeansh-e2e-decoy-');
      addTearDown(() => decoy.deleteSync(recursive: true));
      for (final args in [
        ['init', '-q', '-b', 'e2e-decoy'],
        [
          '-c', 'user.name=e2e', '-c', 'user.email=e2e@example.invalid', //
          'commit', '-q', '--allow-empty', '-m', 'e2e',
        ],
      ]) {
        final done = await Process.run('git', ['-C', decoy.path, ...args]);
        expect(done.exitCode, 0, reason: '${done.stderr}');
      }

      await _launch(tester);
      await _localShell(tester);
      await _gitPanelOn(tester, decoy);
      await _until(
        tester,
        () => find.text('e2e-decoy').evaluate().isNotEmpty,
        "the decoy's branch in the header",
      );
      await _pickRepo(tester, repo);
      await _until(
        tester,
        () => find.byTooltip('Switch branch').evaluate().isNotEmpty,
        'the branch in the header',
      );
      expect(find.text(first), findsWidgets);
      expect(
        find.text('e2e-decoy'),
        findsNothing,
        reason: 'the header still names the last repository picked',
      );
      // Every toast gone first: toasts sit over every menu, and the header's
      // opens at the top of the window, where they are.
      await _until(
        tester,
        () => find.byType(TuiToastCard).evaluate().isEmpty,
        'the toasts to go',
      );
      await tester.tap(find.byTooltip('Switch branch'));
      // Waited out, as every menu here is: a tap while it slides in is lost.
      await _pick(tester, 'Switch to e2e-other');
      await _until(
        tester,
        () =>
            find.text('Switch from $first to e2e-other?').evaluate().isNotEmpty,
        'the dialog naming both branches',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(
        find.descendant(
          of: find.byType(TuiDialog),
          matching: find.bySemanticsLabel('Switch'),
        ),
      );
      await _until(
        tester,
        () => find.text('e2e-other').evaluate().isNotEmpty,
        'the header to name the branch switched to',
      );
      expect(
        await git(['rev-parse', '--abbrev-ref', 'HEAD']),
        'e2e-other',
        reason: 'the header changed but the checkout did not',
      );
      await _closeTabs(tester);
    },
  );

  // #127: a Local shell's files drawer reads this machine's own disk, rooted
  // at the login home, as a host's reads it over SFTP.
  _test(
    "a Local shell's files drawer shows what is in the home",
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, whose Windows paths the tree '
              'does not hold'
        : null,
    (tester) async {
      // A digit first, so it sorts ahead of every other folder in a home
      // with many and is drawn without a scroll.
      final dir = Directory(Platform.environment['HOME']!)
          .createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final name = 'made-by-the-e2e-${dir.path.hashCode}.txt';
      File('${dir.path}/$name').writeAsStringSync('hello from the e2e\n');

      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Browse files'));
      final folder = find.text(dir.path.split('/').last);
      await _until(
        tester,
        () => folder.evaluate().isNotEmpty,
        "the drawer to list the test's folder in the home",
      );
      await _tapInWindow(tester, folder, "the drawer's folder row");
      await _until(
        tester,
        () => find.text(name).evaluate().isNotEmpty,
        "the drawer to show the test's file in it",
      );
      await _closeTabs(tester);
    },
  );

  // #136: Download saves through the desktop's own save dialog, and Open
  // opens what it saved. file_picker's save failed on every desktop: on a Mac
  // refused for a sandbox entitlement this unsandboxed app lacks, on Linux
  // the XDG portal or nothing. The dialog is outside Flutter, so it is
  // answered as a person would: System Events' keys on a Mac, xdotool on
  // Linux, SendKeys on Windows.
  //
  // On a Mac and Linux from a Local shell's files drawer. A Windows Local
  // shell is PowerShell, whose drawer the tree cannot hold, so there the
  // drawer's own downloadFile is called over the same LocalFileBrowser.
  _test(
    'Download saves through the save dialog, Open opens it, a cancel leaves '
    'nothing',
    skip: Platform.environment['CI'] != 'true'
        ? "off CI the save dialog and the app Open starts are the user's own"
        : null,
    (tester) async {
      // Linux, when tools/e2e_desktop.sh is asked for a bus with no XDG
      // portal: none offered or running before the save or after it, the
      // case file_picker, the portal or nothing, could not save in at all.
      Future<void> noPortal(String when) async {
        if (!Platform.isLinux) return;
        if (Platform.environment['JEANSH_E2E_NO_PORTAL'] == null) return;
        for (final method in ['ListNames', 'ListActivatableNames']) {
          final names = await Process.run('dbus-send', [
            '--session',
            '--print-reply',
            '--dest=org.freedesktop.DBus',
            '/org/freedesktop/DBus',
            'org.freedesktop.DBus.$method',
          ]);
          expect(names.exitCode, 0, reason: 'dbus-send: ${names.stderr}');
          expect(
            '${names.stdout}',
            isNot(contains('portal')),
            reason: '$method names an XDG portal $when',
          );
        }
      }

      await noPortal('before the save');
      final dir = Directory(
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE']!,
      ).createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final name = 'download-by-the-e2e-${dir.path.hashCode}.txt';
      const body = 'saved through the dialog\n';
      final source = File('${dir.path}/$name')..writeAsStringSync(body);
      // Where Linux and Windows are told to save; a Mac saves where its
      // panel opens, read back from the transfer.
      final out = _scratch();
      final target = '${out.path}${Platform.pathSeparator}$name';

      // Before the launch, so the desktop's own idea of who opens text is
      // read with the stand-in already in it.
      final opened = await _opener();
      await _launch(tester);
      Future<void> download() async {
        if (Platform.isWindows) {
          final context = tester.element(find.byTooltip('Settings'));
          unawaited(
            downloadFile(
              context,
              LocalFileBrowser(
                process: (command) => Process.start('cmd', ['/c', command]),
                windows: true,
              ),
              source.path.replaceAll(r'\', '/'),
              host: 'Local shell',
              onTransfer: (_) {},
            ),
          );
          return;
        }
        final file = find.text(name);
        if (file.evaluate().isEmpty) {
          await _localShell(tester);
          await tester.tap(find.byTooltip('Browse files'));
          final folder = find.text(dir.path.split('/').last);
          await _until(
            tester,
            () => folder.evaluate().isNotEmpty,
            "the drawer to list the test's folder in the home",
          );
          // The drawer slides in: tapped while it does, the folder is still
          // off the window's edge and the tap lands nowhere.
          await tester.pump(const Duration(milliseconds: 600));
          await tester.tap(folder);
          await _until(
            tester,
            () => file.evaluate().isNotEmpty,
            "the drawer to show the test's file in it",
          );
        }
        await tester.tapAt(
          tester.getCenter(file),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, 'Download');
      }

      // Downloads, answers the dialog by [save] or cancelling it, and hands
      // back the transfer once it has ended.
      Future<Transfer> run({required bool save}) async {
        final before = transfers.items.length;
        await download();
        ProcessResult? answer;
        unawaited(
          _answerSaveDialog(save ? target : null).then((r) => answer = r),
        );
        Transfer? transfer() {
          final mine = transfers.items
              .take(transfers.items.length - before)
              .where((t) => t.name == name);
          return mine.isEmpty ? null : mine.first;
        }

        await _until(
          tester,
          () =>
              (transfer() != null &&
                  transfer()!.state != TransferState.running) ||
              (answer != null && answer!.exitCode != 0),
          'the download to end',
          timeout: const Duration(seconds: 90),
        );
        // A download that failed says why first: the dialog it never showed
        // is only the consequence.
        final ended = transfer();
        if (ended != null && ended.state == TransferState.failed) {
          fail('the download failed: ${ended.error}');
        }
        await _until(tester, () => answer != null, 'the dialog answered');
        expect(
          answer!.exitCode,
          0,
          reason: 'the save dialog: ${answer!.stdout} ${answer!.stderr}',
        );
        return transfer()!;
      }

      final saved = await run(save: true);
      expect(
        saved.state,
        TransferState.done,
        reason: 'the download did not save: ${saved.error}',
      );
      final kept = File(Uri.parse(saved.saved!).toFilePath());
      addTearDown(() {
        if (kept.existsSync()) kept.deleteSync();
      });
      // The same file, not the same spelling: Windows' temp folder may be
      // named by its 8.3 short name, RUNNER~1 for runneradmin.
      if (!Platform.isMacOS) {
        expect(FileSystemEntity.identicalSync(kept.path, target), isTrue);
      }
      expect(kept.readAsStringSync(), body);
      await noPortal('after the save');
      // Marked as from the internet, as Windows reads it, so a host's .bat
      // or .exe is not run unwarned.
      if (Platform.isWindows) {
        final zone = await Process.run(
          'powershell',
          [
            '-NoProfile',
            '-Command',
            r'Get-Content -LiteralPath $env:JEANSH_SAVED -Stream Zone.Identifier',
          ],
          environment: {'JEANSH_SAVED': kept.path},
        );
        expect(zone.stdout, contains('ZoneId=3'), reason: '${zone.stderr}');
      }

      // Open: the file handed to whatever this desktop opens text with.
      expect(await openDownload(saved.saved!, name), isTrue);
      await opened(kept.path);

      // Cancelled: nothing saved, and the transfer says so.
      kept.deleteSync();
      final cancelled = await run(save: false);
      expect(cancelled.state, TransferState.cancelled);
      expect(kept.existsSync(), isFalse, reason: 'a cancel saved the file');
      await tester.pump(const Duration(seconds: 2));
      await _closeTabs(tester);
    },
  );

  // #271: Download as zip and Download folder on a folder in the files
  // drawer, over the real Local shell's own browser. The zip is made by the
  // machine's real `zip`, so its flags (-y, -nw) are run, which the unit
  // tests' stand-ins could not. The folder picker is the one thing put in
  // place of the OS: the zip's save dialog is answered by xdotool as in the
  // download test, the folder dialog is answered by a stand-in here.
  _test(
    'a folder downloads as a zip and as its tree, a link is never followed '
    'and nothing is left behind',
    skip: !Platform.isLinux || Platform.environment['CI'] != 'true'
        ? 'real zip, the save dialog and the temp folder are Linux CI only'
        : null,
    (tester) async {
      final tools = await Process.run('sh', [
        '-c',
        'command -v zip && command -v unzip',
      ]);
      expect(tools.exitCode, 0, reason: 'this runner has no zip or unzip');
      final picker = _PickFolder.install();
      final home = Platform.environment['HOME']!;
      final dir = Directory(home).createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final src = Directory('${dir.path}/dev')..createSync();
      const spaced = "a b's.txt";
      final spacedBytes = List<int>.generate(5000, (i) => i % 251);
      File('${src.path}/$spaced').writeAsBytesSync(spacedBytes);
      File('${src.path}/plain.txt').writeAsStringSync('plain\n');
      // What a link in the folder points at, outside it.
      final secret = 'SECRET-${dir.path.hashCode}';
      final outside = File('${dir.path}/outside-secret.txt')
        ..writeAsStringSync(secret);
      final outsideDir = Directory('${dir.path}/outside-dir')..createSync();
      File('${outsideDir.path}/inner-secret.txt').writeAsStringSync(secret);
      Link('${src.path}/escape.txt').createSync(outside.path);
      Link('${src.path}/escape-dir').createSync(outsideDir.path);

      expect(_zipTemps(), isEmpty, reason: 'a leftover from before this test');

      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Browse files'));
      final folder = find.text(dir.path.split('/').last);
      await _until(
        tester,
        () => folder.evaluate().isNotEmpty,
        "the drawer to list the test's folder in the home",
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(folder);
      final dev = find.text('dev');
      await _until(
        tester,
        () => dev.evaluate().isNotEmpty,
        'the drawer to show the folder to download',
      );
      Future<void> menu(String item) async {
        await tester.tapAt(
          tester.getCenter(dev),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, item);
      }

      Future<Transfer> ended(String name, Set<Transfer> before) async {
        Transfer? mine() => transfers.items
            .where((t) => t.name == name && !before.contains(t))
            .firstOrNull;
        await _until(
          tester,
          () => mine() != null && mine()!.state != TransferState.running,
          'the transfer $name to end',
          timeout: const Duration(seconds: 90),
        );
        return mine()!;
      }

      // 1. Zip. The archive lands where the dialog was told, and is the
      // folder's, links kept as links.
      final out = _scratch();
      final zipTarget = '${out.path}/dev.zip';
      var before = transfers.items.toSet();
      ProcessResult? answer;
      await menu('Download as zip');
      unawaited(_answerSaveDialog(zipTarget).then((r) => answer = r));
      final zipped = await ended('dev.zip', before);
      if (zipped.state == TransferState.failed) {
        fail('the zip failed: ${zipped.error}');
      }
      await _until(tester, () => answer != null, 'the dialog answered');
      expect(answer!.exitCode, 0, reason: '${answer!.stdout}${answer!.stderr}');
      expect(zipped.state, TransferState.done);
      expect(
        FileSystemEntity.identicalSync(
          Uri.parse(zipped.saved!).toFilePath(),
          zipTarget,
        ),
        isTrue,
      );
      final listing = await Process.run('unzip', ['-Z1', zipTarget]);
      expect(listing.exitCode, 0, reason: '${listing.stderr}');
      final entries = '${listing.stdout}'
          .split('\n')
          .where((l) => l.isNotEmpty)
          .map((l) => l.endsWith('/') ? l.substring(0, l.length - 1) : l)
          .toSet();
      expect(entries, {
        'dev',
        'dev/$spaced',
        'dev/plain.txt',
        'dev/escape.txt',
        'dev/escape-dir',
      });
      // Absent: what the links point at, which -y keeps from the archive.
      expect(
        entries.where((e) => e.contains('inner-secret')),
        isEmpty,
        reason: 'the zip walked into a linked folder',
      );
      final everything = await Process.run('unzip', [
        '-p',
        zipTarget,
      ], stdoutEncoding: null);
      expect(
        latin1.decode(everything.stdout as List<int>),
        isNot(contains(secret)),
        reason: 'the zip carries the content of what a link points at',
      );
      final unpacked = _scratch();
      final unzip = await Process.run('unzip', [
        '-q',
        zipTarget,
        '-d',
        unpacked.path,
      ]);
      expect(unzip.exitCode, 0, reason: '${unzip.stderr}');
      expect(
        File('${unpacked.path}/dev/$spaced').readAsBytesSync(),
        spacedBytes,
      );
      expect(
        File('${unpacked.path}/dev/plain.txt').readAsStringSync(),
        'plain\n',
      );
      expect(
        FileSystemEntity.typeSync(
          '${unpacked.path}/dev/escape.txt',
          followLinks: false,
        ),
        FileSystemEntityType.link,
        reason: 'a link comes out as a link, not as the file it names',
      );
      expect(_zipTemps(), isEmpty, reason: 'the zip left its folder behind');
      expect(out.listSync().map((e) => e.path.split('/').last), [
        'dev.zip',
      ], reason: 'the save folder holds more than the archive');

      // 2. Plain: the tree, byte for byte, with the links skipped and said.
      final target = _scratch();
      picker.directory = target.path;
      before = transfers.items.toSet();
      await menu('Download folder');
      final plain = await ended('dev', before);
      expect(picker.asked, 1, reason: 'the folder picker was not asked');
      expect(plain.state, TransferState.done, reason: '${plain.error}');
      expect(plain.note, '2 files, 0 failed, 2 skipped');
      expect(File('${target.path}/dev/$spaced').readAsBytesSync(), spacedBytes);
      expect(
        File('${target.path}/dev/plain.txt').readAsStringSync(),
        'plain\n',
      );
      expect(
        Directory('${target.path}/dev')
            .listSync()
            .map((e) => e.path.split('/').last)
            .toSet(),
        {spaced, 'plain.txt'},
        reason: 'the tree holds something besides its two files',
      );
      for (final name in ['escape.txt', 'escape-dir']) {
        expect(
          FileSystemEntity.typeSync(
            '${target.path}/dev/$name',
            followLinks: false,
          ),
          FileSystemEntityType.notFound,
          reason: '$name, a link, was downloaded',
        );
      }
      for (final e in target.listSync(recursive: true).whereType<File>()) {
        expect(
          e.readAsStringSync(encoding: latin1),
          isNot(contains(secret)),
          reason: '${e.path} holds what a link points at',
        );
      }
      expect(target.listSync().map((e) => e.path.split('/').last), [
        'dev',
      ], reason: 'a .jeansh-part-* was left in the target');
      // The end dialog names what was skipped, and no failure.
      await _until(
        tester,
        () => find
            .textContaining('Skipped, never followed')
            .evaluate()
            .isNotEmpty,
        'the end dialog to list what was skipped',
      );
      expect(find.textContaining('escape.txt'), findsWidgets);
      expect(find.textContaining('Failed:'), findsNothing);
      await tester.tap(_label('OK'));
      await tester.pump(const Duration(seconds: 1));
      await _closeTabs(tester);
    },
  );

  // #271, the negatives: a host with no archiver offers the plain download
  // and makes no zip, and a cancel while compressing leaves nothing on the
  // host. The drawer is the real FileBrowserPage over a real
  // LocalFileBrowser, started with the environment the test chooses.
  _test(
    'a host with no zip tool offers Plain download, and a cancel while '
    'compressing leaves no folder and no process',
    skip: !Platform.isLinux || Platform.environment['CI'] != 'true'
        ? 'real zip, and the temp folder, are Linux CI only'
        : null,
    (tester) async {
      final picker = _PickFolder.install();
      final home = Platform.environment['HOME']!;
      final dir = Directory(home).createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final small = Directory('${dir.path}/dev')..createSync();
      File('${small.path}/one.txt').writeAsStringSync('one\n');
      File('${small.path}/two words.txt').writeAsStringSync('two\n');
      // A PATH with nothing in it, so no zip, 7z, bsdtar or tar is found;
      // sh's own builtins still run the probe.
      final empty = _scratch();
      Future<Process> noTools(String c) => Process.start(
        '/bin/sh',
        ['-c', c],
        environment: {'PATH': empty.path, 'HOME': empty.path},
        includeParentEnvironment: false,
      );
      Future<Process> real(String c) =>
          Process.start('/bin/sh', ['-c', c], workingDirectory: home);

      await _launch(tester);
      final navigator = Navigator.of(
        tester.element(find.byTooltip('Settings')),
        rootNavigator: true,
      );
      Future<void> openDrawer(
        Future<Process> Function(String) process,
        String title,
        String root,
      ) async {
        unawaited(
          navigator.push(
            PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => FileBrowserPage(
                browser: LocalFileBrowser(
                  process: process,
                  home: () async => home,
                ),
                title: title,
                initialRoot: root,
              ),
            ),
          ),
        );
        await _until(
          tester,
          () => find.textContaining(title).evaluate().isNotEmpty,
          'the files page of $title',
        );
      }

      Future<void> menu(String row, String item) async {
        final target = find.text(row);
        await _until(
          tester,
          () => target.evaluate().isNotEmpty,
          'the page to list $row',
        );
        await tester.tapAt(
          tester.getCenter(target),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, item);
      }

      // 3a. No tool: the dialog, no zip row and no save dialog, and Plain
      // download goes to the folder picker and brings the tree.
      final out = _scratch();
      picker.directory = out.path;
      var before = transfers.items.toSet();
      await openDrawer(noTools, 'no-tool host', dir.path);
      await menu('dev', 'Download as zip');
      await _until(
        tester,
        () => find
            .textContaining('No zip tool on no-tool host')
            .evaluate()
            .isNotEmpty,
        'the dialog that says the host has no zip tool',
      );
      expect(
        transfers.items.where((t) => !before.contains(t)),
        isEmpty,
        reason: 'a zip row exists for a host with no tool',
      );
      expect(picker.asked, 0, reason: 'the folder picker opened too soon');
      expect(picker.saveAsked, 0, reason: 'a save dialog opened with no zip');
      await tester.tap(_label('Plain download'));
      Transfer? plain() => transfers.items
          .where((t) => !before.contains(t) && t.name == 'dev')
          .firstOrNull;
      await _until(
        tester,
        () => plain() != null && plain()!.state != TransferState.running,
        'the plain download to end',
        timeout: const Duration(seconds: 60),
      );
      expect(picker.asked, 1);
      expect(plain()!.state, TransferState.done, reason: '${plain()!.error}');
      expect(File('${out.path}/dev/one.txt').readAsStringSync(), 'one\n');
      expect(File('${out.path}/dev/two words.txt').readAsStringSync(), 'two\n');
      expect(
        transfers.items.where(
          (t) => !before.contains(t) && t.name == 'dev.zip',
        ),
        isEmpty,
        reason: 'a zip row appeared for a host with no zip tool',
      );
      expect(picker.saveAsked, 0);
      navigator.pop();
      await tester.pump(const Duration(seconds: 1));

      // 3b. Cancel while compressing a big folder.
      final big = Directory('${dir.path}/big')..createSync();
      for (var i = 0; i < 3; i++) {
        final made = await Process.run('dd', [
          'if=/dev/urandom',
          'of=${big.path}/chunk$i.bin',
          'bs=1M',
          'count=100',
        ]);
        expect(made.exitCode, 0, reason: '${made.stderr}');
      }
      Future<bool> zipRunning() async =>
          (await Process.run('pgrep', ['-f', r'jeansh-zip\.'])).exitCode == 0;
      expect(_zipTemps(), isEmpty);
      expect(await zipRunning(), isFalse);
      before = transfers.items.toSet();
      await openDrawer(real, 'real host', dir.path);
      await menu('big', 'Download as zip');
      Transfer? zipping() => transfers.items
          .where((t) => !before.contains(t) && t.name == 'big.zip')
          .firstOrNull;
      await _until(
        tester,
        () => zipping()?.phase?.startsWith('Compressing') ?? false,
        'the row to say Compressing',
      );
      // The precondition that makes the rest mean something: the host has
      // its folder and its zip running before the cancel.
      await _until(
        tester,
        () async => _zipTemps().isNotEmpty && await zipRunning(),
        'the host to have its archive folder and a zip process',
      );
      expect(zipping()!.state, TransferState.running);
      transfers.cancel(zipping()!);
      await _until(
        tester,
        () => zipping()!.state != TransferState.running,
        'the cancelled transfer to end',
        timeout: const Duration(seconds: 30),
      );
      expect(zipping()!.state, TransferState.cancelled);
      // The host is clean, given a moment for the shell's trap to run.
      await _until(
        tester,
        () async => _zipTemps().isEmpty && !await zipRunning(),
        'the host to hold no jeansh-zip folder and no zip process',
      );
      expect(_zipTemps(), isEmpty, reason: 'the cancel left a folder');
      expect(await zipRunning(), isFalse, reason: 'a zip process outlived it');
      expect(picker.saveAsked, 0, reason: 'a cancel reached the save dialog');
      navigator.pop();
      await tester.pump(const Duration(seconds: 1));
      await _closeTabs(tester);
    },
  );

  // #335, H3: a temp folder named with a slash at its end, as macOS names
  // $TMPDIR. The archive script printed a path holding //, which was refused:
  // Download as zip failed on every Mac Local shell and left its archive
  // behind. The drawer is the real FileBrowserPage over a real
  // LocalFileBrowser whose TMPDIR the test sets, so the case is the same on
  // any runner; the save is answered through the OS's own dialog.
  _test(
    'Download as zip works where TMPDIR ends in a slash, and a cancel there '
    'leaves nothing',
    skip: Platform.isWindows || Platform.environment['CI'] != 'true'
        ? "a real zip and sh under a TMPDIR of the test's own are macOS and "
              'Linux CI only'
        : null,
    (tester) async {
      final home = Platform.environment['HOME']!;
      final dir = Directory(home).createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final src = Directory('${dir.path}/dev')..createSync();
      File('${src.path}/a b.txt').writeAsStringSync('slash\n');
      // Big enough to be cancelled while it compresses, and made before the
      // page lists the folder.
      final big = Directory('${dir.path}/big')..createSync();
      for (var i = 0; i < 3; i++) {
        final made = await Process.run('dd', [
          'if=/dev/urandom',
          'of=${big.path}/chunk$i.bin',
          'bs=1048576',
          'count=100',
        ]);
        expect(made.exitCode, 0, reason: '${made.stderr}');
      }
      final tmp = _scratch();
      List<String> leftovers() => tmp
          .listSync()
          .map((e) => e.path.split('/').last)
          .where((n) => n.startsWith('jeansh-zip.'))
          .toList();
      // The real environment, but for TMPDIR, given a slash at its end.
      Future<Process> slashed(String c) => Process.start(
        '/bin/sh',
        ['-c', c],
        workingDirectory: home,
        environment: {...Platform.environment, 'TMPDIR': '${tmp.path}/'},
        includeParentEnvironment: false,
      );
      debugPrint('TMPDIR for the host: ${tmp.path}/');

      await _launch(tester);
      final navigator = Navigator.of(
        tester.element(find.byTooltip('Settings')),
        rootNavigator: true,
      );
      unawaited(
        navigator.push(
          PageRouteBuilder<void>(
            pageBuilder: (_, _, _) => FileBrowserPage(
              browser: LocalFileBrowser(
                process: slashed,
                home: () async => home,
              ),
              title: 'slashed host',
              initialRoot: dir.path,
            ),
          ),
        ),
      );
      Future<void> menu(String row, String item) async {
        final target = find.text(row);
        await _until(
          tester,
          () => target.evaluate().isNotEmpty,
          'the page to list $row',
        );
        await tester.tapAt(
          tester.getCenter(target),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, item);
      }

      Transfer? mine(String name, Set<Transfer> before) => transfers.items
          .where((t) => !before.contains(t) && t.name == name)
          .firstOrNull;

      // (+) The zip is made, saved and listed, and nothing stays in TMPDIR.
      final out = _scratch();
      var before = transfers.items.toSet();
      ProcessResult? answer;
      await menu('dev', 'Download as zip');
      unawaited(
        _answerSaveDialog('${out.path}/dev.zip').then((r) => answer = r),
      );
      await _until(
        tester,
        () =>
            mine('dev.zip', before) != null &&
            mine('dev.zip', before)!.state != TransferState.running,
        'the zip to end',
        timeout: const Duration(seconds: 90),
      );
      final zipped = mine('dev.zip', before)!;
      if (zipped.state != TransferState.done) {
        fail('❌ zip under a slashed TMPDIR: ${zipped.state} ${zipped.error}');
      }
      await _until(tester, () => answer != null, 'the dialog answered');
      final saved = Uri.parse(zipped.saved!).toFilePath();
      addTearDown(() {
        if (File(saved).existsSync()) File(saved).deleteSync();
      });
      final listing = await Process.run('unzip', ['-Z1', saved]);
      expect(listing.exitCode, 0, reason: '${listing.stderr}');
      expect('${listing.stdout}', contains('dev/a b.txt'));
      await _until(
        tester,
        () => leftovers().isEmpty,
        'TMPDIR to hold no jeansh-zip folder',
      );
      expect(find.textContaining('made no archive'), findsNothing);
      debugPrint('✅ zip under a slashed TMPDIR: saved, listed, no leftover');

      // (−) A cancel while compressing: no file, no folder, no process.
      Future<bool> zipRunning() async =>
          (await Process.run('pgrep', ['-f', r'jeansh-zip\.'])).exitCode == 0;
      before = transfers.items.toSet();
      await menu('big', 'Download as zip');
      await _until(
        tester,
        () =>
            mine('big.zip', before)?.phase?.startsWith('Compressing') ?? false,
        'the row to say Compressing',
      );
      await _until(
        tester,
        () async => leftovers().isNotEmpty && await zipRunning(),
        'the host to have its archive folder and a zip process',
      );
      transfers.cancel(mine('big.zip', before)!);
      await _until(
        tester,
        () => mine('big.zip', before)!.state != TransferState.running,
        'the cancelled transfer to end',
        timeout: const Duration(seconds: 30),
      );
      expect(mine('big.zip', before)!.state, TransferState.cancelled);
      await _until(
        tester,
        () async => leftovers().isEmpty && !await zipRunning(),
        'TMPDIR to hold no jeansh-zip folder and no zip process',
      );
      expect(find.textContaining('made no archive'), findsNothing);
      debugPrint('✅ cancel under a slashed TMPDIR: nothing left');
      navigator.pop();
      await tester.pump(const Duration(seconds: 1));
      await _closeTabs(tester);
    },
  );

  // #335, M6: names that differ only in case, and on Windows a name with a
  // colon, written into a real case-folding volume (APFS, NTFS). The host is
  // held in memory, since such a pair cannot be made on this machine; the
  // download writes to the real disk through the real page, a right-click
  // and the menu.
  // Each case a test of its own, from a fresh launch, so the first
  // case's page, toast and dialog are gone before the second.
  for (final pair in [true, false]) {
    _test(
      pair
          ? 'Download folder skips a name this computer would fold onto '
                'another, and saves the rest'
          : 'Download folder with no name to fold saves every file',
      skip: !Platform.isMacOS && !Platform.isWindows
          ? 'names fold onto each other on macOS and Windows only'
          : null,
      (tester) async {
        final picker = _PickFolder.install();
        await _launch(tester);
        final navigator = Navigator.of(
          tester.element(find.byTooltip('Settings')),
          rootNavigator: true,
        );
        Future<void> run(_MemoryHost host, String out) async {
          picker.directory = out;
          unawaited(
            navigator.push(
              PageRouteBuilder<void>(
                pageBuilder: (_, _, _) => FileBrowserPage(
                  browser: host,
                  title: 'memory host',
                  initialRoot: '/home/me',
                ),
              ),
            ),
          );
          final dev = find.text('dev');
          await _until(
            tester,
            () => dev.evaluate().isNotEmpty,
            'the page to list dev',
          );
          // A toast from the run before lies over the top rows, and the page
          // slides in: both gone before the right-click.
          await _until(
            tester,
            () => find.byType(TuiToastCard).evaluate().isEmpty,
            'the last toast to go',
            timeout: const Duration(seconds: 30),
          );
          await tester.pump(const Duration(milliseconds: 600));
          final before = transfers.items.toSet();
          await tester.tapAt(
            tester.getCenter(dev.last),
            kind: PointerDeviceKind.mouse,
            buttons: kSecondaryMouseButton,
          );
          await _pick(tester, 'Download folder');
          await _until(
            tester,
            () => transfers.items.any(
              (t) =>
                  !before.contains(t) &&
                  t.name == 'dev' &&
                  t.state != TransferState.running,
            ),
            'the folder download to end',
            timeout: const Duration(seconds: 60),
          );
          await tester.pump(const Duration(seconds: 1));
        }

        final sep = Platform.pathSeparator;
        List<String> names(String dir) =>
            Directory(dir)
                .listSync()
                .map((e) => e.path.split(sep).last)
                .toList()
              ..sort();
        if (pair) {
          // (+) README and readme, and on Windows notes:v2.
          final out = _scratch();
          await run(
            _MemoryHost({
              'README': [1, 1],
              'readme': [2, 2, 2],
              if (Platform.isWindows) 'notes:v2': [3],
            }),
            out.path,
          );
          final dev = '${out.path}${sep}dev';
          if (Platform.isWindows) {
            // Every stream of everything in the folder, as NTFS has them: a
            // notes:v2 written as named would be stream v2 of a file notes.
            final streams = await Process.run(
              'powershell',
              [
                '-NoProfile',
                '-Command',
                r'Get-ChildItem -LiteralPath $env:JEANSH_DIR -Force | '
                    r'ForEach-Object { Get-Item -LiteralPath $_.FullName -Stream * } '
                    r'| ForEach-Object { "$($_.FileName)|$($_.Stream)" }',
              ],
              environment: {'JEANSH_DIR': dev},
            );
            final lines = '${streams.stdout}'
                .split('\n')
                .map((l) => l.trim())
                .where((l) => l.isNotEmpty)
                .map((l) => l.split(sep).last)
                .toList();
            debugPrint('streams in dev: $lines');
            expect(streams.exitCode, 0, reason: '${streams.stderr}');
            expect(
              // The file itself, and the mark every download gets on Windows.
              lines.where(
                (l) =>
                    !l.endsWith(r'|:$DATA') && !l.endsWith('|Zone.Identifier'),
              ),
              isEmpty,
              reason: '❌ notes:v2 was written into a stream: $lines',
            );
            expect(
              File('$dev${sep}notes').existsSync(),
              isFalse,
              reason: '❌ notes:v2 made a file notes: $lines',
            );
            debugPrint('✅ notes:v2 skipped: no file notes and no stream v2');
          }
          expect(File('$dev${sep}README').readAsBytesSync(), [
            1,
            1,
          ], reason: '❌ readme was written over README');
          expect(names(dev), [
            'README',
          ], reason: '❌ the folder holds ${names(dev)}');
          await _until(
            tester,
            () => find
                .textContaining(
                  'readme (would overwrite README on this computer)',
                )
                .evaluate()
                .isNotEmpty,
            'the end dialog to name the skipped readme',
          );
          if (Platform.isWindows) {
            expect(
              find.textContaining(
                'notes:v2 (a character Windows does not allow)',
              ),
              findsOneWidget,
            );
          }
          expect(find.text('Saved dev'), findsNothing);
          debugPrint('✅ a folded pair: README kept, readme skipped and named');
          await tester.tap(_label('OK'));
          await tester.pump(const Duration(seconds: 1));
        } else {
          // (−) No pair: every file comes down and nothing is skipped.
          final plain = _scratch();
          await run(
            _MemoryHost({
              'README': [1, 1],
              'other.txt': [4],
            }),
            plain.path,
          );
          expect(names('${plain.path}${sep}dev'), ['README', 'other.txt']);
          expect(find.textContaining('would overwrite'), findsNothing);
          expect(find.textContaining('Windows does not allow'), findsNothing);
          // The toast is gone within a second; the row says the same.
          final row = transfers.items.firstWhere((t) => t.name == 'dev');
          expect(row.state, TransferState.done, reason: '${row.error}');
          expect(row.note, '2 files', reason: '❌ not every file came down');
          debugPrint('✅ no pair: every file saved, nothing skipped');
        }
        navigator.popUntil((route) => route.isFirst);
        await tester.pump(const Duration(seconds: 1));
        await _closeTabs(tester);
      },
    );
  }

  // #272, every desktop: the site an HTML file is served from. Over real
  // sockets: its folder's files to a request that is right, and a refusal to
  // `..`, a wrong token, another Host and a link, and nothing listening once
  // it is closed. The same class a tab and the outside dialog serve with.
  _test('an HTML file is served to its own folder, to this machine, and only '
      'while it is open', (tester) async {
    final dir = Directory(
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE']!,
    ).createTempSync('0-jeansh-e2e-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // Creating a link on Windows needs a privilege a runner may not have.
    final made = _htmlSite(dir, link: !Platform.isWindows);
    final browser = Platform.isWindows
        ? LocalFileBrowser(
            process: (command) => Process.start('cmd', ['/c', command]),
            windows: true,
          )
        : LocalFileBrowser(
            process: (command) => Process.start('/bin/sh', ['-c', command]),
            home: () async => dir.path,
          );
    final site = await HtmlSite.start(
      browser: browser,
      htmlPath: made.page.replaceAll(r'\', '/'),
    );
    var closed = false;
    addTearDown(() async {
      if (!closed) await site.close();
    });
    await _assertSiteConfined(
      site.url,
      secret: made.secret,
      link: !Platform.isWindows,
    );
    final port = site.url.port;
    await site.close();
    closed = true;
    await expectLater(
      Socket.connect('127.0.0.1', port, timeout: const Duration(seconds: 5)),
      throwsA(isA<SocketException>()),
      reason: 'the port still answers after the site was closed',
    );
  });

  // #272, Linux: no web view, so Open in browser tab hands the page to the
  // machine's browser, with the dialog, and no tab opens. The browser is the
  // run's own stand-in, a handler for http that notes the address it is
  // given (CI only: elsewhere the machine's own browser would open).
  _test(
    'Open in browser tab on Linux opens outside Jeansh, serves the page to '
    'its folder alone, and stops serving at Done',
    skip: !Platform.isLinux
        ? 'a Mac has a web tab, and a Windows Local shell has no drawer'
        : Platform.environment['CI'] != 'true'
        ? "off CI the machine's own browser would open"
        : null,
    (tester) async {
      final data = Platform.environment['XDG_DATA_HOME']!;
      final opened = File('$data/e2e-opened-html')
        ..writeAsStringSync('', flush: true);
      final browser = File('$data/e2e-html-browser')
        ..writeAsStringSync(
          '#!/bin/sh\nprintf "%s\\n" "\$1" >> \'${opened.path}\'\n',
        );
      Process.runSync('chmod', ['755', browser.path]);
      Directory('$data/applications').createSync(recursive: true);
      File('$data/applications/e2e-html-browser.desktop').writeAsStringSync(
        '[Desktop Entry]\nType=Application\nName=e2e html browser\n'
        'NoDisplay=true\nExec=${browser.path} %u\n'
        'MimeType=x-scheme-handler/http;x-scheme-handler/https;\n',
      );
      File('$data/applications/mimeapps.list').writeAsStringSync(
        '[Default Applications]\n'
        'x-scheme-handler/http=e2e-html-browser.desktop\n'
        'x-scheme-handler/https=e2e-html-browser.desktop\n',
      );
      final dir = Directory(Platform.environment['HOME']!)
          .createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final made = _htmlSite(dir, link: true);

      await _launch(tester);
      await _drawerAtSite(tester, dir);
      await _selectInDrawer(tester, 'page.html');
      await tester.tap(find.byTooltip('Open in browser tab'));
      final dialog = find.byWidgetPredicate(
        (w) =>
            w is Text &&
            (w.data ?? '').toLowerCase().contains('opens outside jeansh'),
      );
      await _until(
        tester,
        () => dialog.evaluate().isNotEmpty,
        'the dialog that says the page opens outside Jeansh',
      );
      // The launcher was handed this site's address, and only it.
      final address = RegExp(
        r'^http://127\.0\.0\.1:(\d+)/([0-9a-f]{32})/page\.html$',
      );
      await _until(
        tester,
        () => opened.readAsStringSync().trim().isNotEmpty,
        'the browser to be handed the page',
      );
      final given = opened.readAsStringSync().trim().split('\n');
      expect(given, hasLength(1));
      expect(
        address.hasMatch(given.single),
        isTrue,
        reason: 'the launcher got ${given.single}',
      );
      // Absent: a tab of Jeansh's own.
      expect(find.byType(WebPage), findsNothing, reason: 'a web tab opened');
      await _assertSiteConfined(
        Uri.parse(given.single),
        secret: made.secret,
        link: true,
      );
      final port = Uri.parse(given.single).port;
      await tester.tap(_label('Done'));
      await _until(tester, () async {
        try {
          final s = await Socket.connect(
            '127.0.0.1',
            port,
            timeout: const Duration(seconds: 2),
          );
          s.destroy();
          return false;
        } on SocketException {
          return true;
        }
      }, 'the port to refuse connections after Done');
      // Popped by Done (the port refused above only once it had been); the
      // route is gone once its closing animation has run.
      await _until(
        tester,
        () => dialog.evaluate().isEmpty,
        "the dialog to close after Done",
      );
      await _closeTabs(tester);
    },
  );

  // #272, macOS: a web tab, drawn by WKWebView, runs the page's script from
  // the file beside it (it sets the page's title, which names the tab), and a
  // text file has no such button's effect: no tab.
  _test(
    'Open in browser tab on a Mac opens a tab that runs the page, and a text '
    'file gets none',
    skip: !Platform.isMacOS
        ? 'only the Mac draws a web tab here: Linux has none, and a Windows '
              'Local shell has no drawer'
        : null,
    (tester) async {
      final dir = Directory(Platform.environment['HOME']!)
          .createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      _htmlSite(dir, link: true);
      await _launch(tester);
      await _drawerAtSite(tester, dir);

      // A text file: the button does nothing.
      await _selectInDrawer(tester, 'note.txt');
      await tester.tap(find.byTooltip('Open in browser tab'));
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(WebPage), findsNothing, reason: 'a .txt got a tab');

      // The page: a tab, and its script ran.
      await _selectInDrawer(tester, 'page.html');
      await tester.tap(find.byTooltip('Open in browser tab'));
      await _until(
        tester,
        () => find.byType(WebPage).evaluate().isNotEmpty,
        'a web tab for the page',
      );
      // Two steps, so a failure says which: the web view finishing the load
      // (its Stop button, drawn while it loads, goes), and then the title.
      await _until(
        tester,
        () => find.byTooltip('Stop').evaluate().isEmpty,
        'the web view to finish loading the page (Stop is drawn while it loads)',
        timeout: const Duration(seconds: 60),
      );
      await _until(
        tester,
        () => find.textContaining('Jeansh e2e js ran').evaluate().isNotEmpty,
        "the tab to carry the title the page's script set",
        timeout: const Duration(seconds: 60),
      );
      expect(
        find.textContaining('js did not run'),
        findsNothing,
        reason: "the page's script did not run",
      );
      await _closeTabs(tester);
    },
  );
  // #276: keys typed before a tab's shell is connected are held and sent, not
  // dropped. A Local shell is duplicated and the new tab typed into the moment
  // it is on the strip: a typed line and a pasted one, both of which must
  // reach the shell, in order, once each. The race is real on a Mac, whose
  // login shell is slow to start; Linux may be quick enough not to show it.
  _test(
    'what is typed into a tab the moment it opens reaches its shell, in '
    'order and once',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      await _launch(tester);
      await _localShell(tester);
      final out = File('${_scratch().path}/out');
      final r = DateTime.now().millisecondsSinceEpoch;
      await _duplicateAndTypeAtOnce(tester, out, 'early-$r', 'pasted-$r');
      await _expectLines(tester, out, ['early-$r', 'pasted-$r']);
      await _closeTabs(tester);
    },
  );

  // #276, the same in a Local tmux tab: attached is not yet knowing the
  // panes, and what arrives between is held for the focused pane.
  _test(
    'what is typed into a tmux tab the moment it opens lands in its pane once',
    skip: Platform.isWindows
        ? _powershell
        : Platform.isMacOS && Platform.environment['CI'] != 'true'
        ? "off CI a Mac's tmux server is its user's own"
        : null,
    (tester) async {
      addTearDown(_killSshboxTmux);
      await _launch(tester);
      await _localShell(tester, tmux: true);
      final out = File('${_scratch().path}/out');
      final r = DateTime.now().millisecondsSinceEpoch;
      await _duplicateAndTypeAtOnce(tester, out, 'early-$r', 'pasted-$r');
      await _expectLines(tester, out, ['early-$r', 'pasted-$r']);
      await _closeTabs(tester);
    },
  );

  // #276, the other way: a shell that never starts. What was typed while it
  // connected is said not to have been sent, once, and a later successful
  // connect types none of it. A real TerminalPage over a session whose
  // transport is a stand-in that refuses, since a real tab of an SSH host
  // does not exist until it is connected.
  _test(
    'what is typed while a shell fails to start is said lost, and never '
    'typed into a later connect',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      final secrets = KeystoreSecretStore();
      final gate = Completer<void>();
      final failing = _EarlyHost(gate, refuse: true);
      final working = _EarlyHost(Completer<void>()..complete());
      var next = failing;
      final session = LiveSession(
        host: const HostProfile(
          id: 'e2e-early-input',
          label: 'early',
          host: '127.0.0.1',
          username: 'e2e',
        ),
        transport: (_, _) => next,
      );
      addTearDown(session.dispose);
      await _launch(tester);
      final navigator = Navigator.of(
        tester.element(find.byTooltip('Settings')),
        rootNavigator: true,
      );
      unawaited(
        navigator.push(
          PageRouteBuilder<void>(
            pageBuilder: (_, _, _) => TerminalPage(
              session: session,
              secrets: secrets,
              onOpenFile: (path, {line}) {},
              onOpenWeb: (_) {},
              onOpenChat: () {},
              onOpenGit: () {},
              onOpenDiff: (_) {},
              onSaveFileRoot: (_) async {},
            ),
          ),
        ),
      );
      await _until(
        tester,
        () => find.byType(TerminalPage).evaluate().isNotEmpty,
        'the terminal page',
      );
      final connecting = session.connect(secrets: secrets);
      await tester.pump(const Duration(milliseconds: 300));
      final r = DateTime.now().millisecondsSinceEpoch;
      session.terminal.textInput('lost-$r');
      session.terminal.keyInput(TerminalKey.enter);
      expect(failing.sent, isEmpty, reason: 'written before there was a shell');
      gate.complete();
      await connecting;
      expect(session.isConnected, isFalse);

      // The toast is up about a second: watched every frame.
      var toasted = false;
      for (var i = 0; i < 100 && !toasted; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        toasted = find
            .textContaining('What you typed was not sent')
            .evaluate()
            .isNotEmpty;
      }
      expect(toasted, isTrue, reason: 'no toast said the typing was lost');
      expect(failing.sent, isEmpty);

      // A later connect that works types none of it; typing now goes in.
      next = working;
      await session.connect(secrets: secrets);
      expect(session.isConnected, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(working.sent, isEmpty, reason: 'the old typing was replayed');
      session.terminal.textInput('after-$r');
      expect(working.sent.join(), 'after-$r');
      navigator.pop();
      await tester.pump(const Duration(seconds: 1));
    },
  );
  // #351: scrollback held packed. 3200 lines of colour, bold, underline, a
  // background and wide characters go through a real Local shell's pty; once
  // they have left the viewport the buffer holds them packed (read off
  // without unpacking any). A twin terminal that packs nothing is given the
  // same output and is the truth, cell by cell: character, width, both
  // colours, attributes. Positive: every old line is the twin's, a mouse
  // selection across old lines copies their text, and the buffer really did
  // hold them packed. Negative: the viewport's rows, never packed, look the
  // same after the view was taken to the top and back, and are not packed.
  // Mutation: a pack that writes no colour or attributes (line.dart).
  _test(
    'scrollback held packed keeps its colours, attributes and wide '
    'characters, and the bottom rows never change',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      const count = 3200;
      await _launch(tester);
      final view = await _localShell(tester);
      final file = _packedFile(count, '');
      await _catPacked(tester, view, file, count);

      final terminal = view.terminal;
      final lines = terminal.buffer.lines;
      final packed = _packedCount(terminal);
      debugPrint(
        'packed scrollback: $packed of ${lines.length} lines packed, '
        'viewport ${terminal.viewHeight} rows',
      );
      expect(
        packed,
        greaterThan(lines.length - terminal.viewHeight - 100),
        reason: 'scrollback was not held packed: $packed of ${lines.length}',
      );
      for (var i = lines.length - terminal.viewHeight; i < lines.length; i++) {
        expect(lines[i].isPacked, isFalse, reason: 'viewport row $i is packed');
      }
      final bottom = _viewportLook(terminal);

      final twin = _Twin(count, '', terminal.viewWidth, terminal.viewHeight);
      final diff = _packedAgainstTwin(
        terminal,
        twin.terminal,
        count - 20,
        terminal.viewWidth,
      );
      expect(
        diff,
        isNull,
        reason: 'a packed line differs from the unpacked twin: $diff',
      );
      debugPrint(
        'packed scrollback: all ${count - 20} old lines equal the twin',
      );

      // To the top, as a scroll does, and what is drawn there.
      final scrollable = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(TerminalView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      scrollable.position.jumpTo(scrollable.position.minScrollExtent);
      await tester.pump(const Duration(milliseconds: 500));
      expect(scrollable.position.pixels, 0, reason: 'not scrolled to the top');

      final first = _rowOfLine(terminal, 0);
      expect(first, greaterThanOrEqualTo(0));
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      Offset cell(int col, int row) => render.localToGlobal(
        render.getOffset(CellOffset(col, row)) +
            Offset(render.cellSize.width / 2, render.lineHeight / 2),
      );
      await Clipboard.setData(const ClipboardData(text: 'untouched'));
      final mouse = await tester.startGesture(
        cell(0, first),
        kind: PointerDeviceKind.mouse,
      );
      // Down the old lines, then along the last one to the end of its text:
      // "line 4 日本語 bold" is 18 cells.
      for (var row = first + 1; row <= first + 4; row++) {
        await mouse.moveTo(cell(0, row));
        await tester.pump();
      }
      for (var col = 1; col < 18; col++) {
        await mouse.moveTo(cell(col, first + 4));
        await tester.pump();
      }
      await mouse.up();
      String? copied;
      await _until(
        tester,
        () async => (copied = await _clipboard()) != 'untouched',
        'the selection of old lines to be copied',
      );
      expect(
        copied,
        [for (var n = 0; n < 5; n++) _packedText(n, '')].join('\n'),
        reason: 'a selection across old lines did not copy their text',
      );

      // And back down: the bottom rows as they were, never packed.
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pump(const Duration(milliseconds: 500));
      expect(
        _viewportLook(terminal),
        bottom,
        reason: 'the visible bottom rows changed after a trip to the top',
      );
      for (var i = lines.length - terminal.viewHeight; i < lines.length; i++) {
        expect(lines[i].isPacked, isFalse, reason: 'viewport row $i is packed');
      }
      await _closeTabs(tester);
    },
  );

  // #351, step b: long scrollback re-wrapped by a real window resize. 3200
  // lines of 120 cells wrap on either width; the window is made narrower, so
  // the terminal has fewer columns, then wider than it began, and each time
  // every old line is the twin's, which is resized the same, cell by cell,
  // with the scrollback packed again after each reflow. Negative: the lines
  // do not change when nothing resizes (the first check, before it).
  _test(
    'long packed scrollback re-wraps as it did when the window is made '
    'narrower, then wider',
    skip: Platform.isLinux ? null : 'a window is resized here through xdotool',
    (tester) async {
      const count = 3200;
      final pad = 'x' * 100;
      await _launch(tester);
      final view = await _localShell(tester);
      await _catPacked(tester, view, _packedFile(count, pad), count);
      final terminal = view.terminal;
      final cols = terminal.viewWidth;
      final rows = terminal.viewHeight;
      final twin = _Twin(count, pad, cols, rows);

      String? same(int width) =>
          _packedAgainstTwin(terminal, twin.terminal, count - 40, width);
      expect(same(cols), isNull, reason: 'before any resize, at $cols columns');

      final window = await _window();
      final rect = await _windowRect();
      addTearDown(
        () => _xdo([
          'windowsize',
          '--sync',
          window,
          '${rect.width.round()}',
          '${rect.height.round()}',
        ]),
      );
      Future<void> resizeTo(double width) async {
        await _xdo([
          'windowsize',
          '--sync',
          window,
          '${width.round()}',
          '${rect.height.round()}',
        ]);
        await _until(
          tester,
          () => terminal.viewWidth != cols || width >= rect.width,
          "the terminal to take the window's new width",
        );
        await tester.pump(const Duration(seconds: 1));
      }

      await resizeTo(rect.width * 0.6);
      final narrow = terminal.viewWidth;
      expect(narrow, lessThan(cols), reason: 'the window did not narrow');
      twin.resize(narrow, terminal.viewHeight);
      debugPrint(
        'packed scrollback: narrowed $cols -> $narrow columns, '
        '${_packedCount(terminal)} of ${terminal.buffer.lines.length} packed',
      );
      expect(
        _packedCount(terminal),
        greaterThan(terminal.buffer.lines.length ~/ 2),
        reason: 'a reflow left the scrollback unpacked',
      );
      expect(same(narrow), isNull, reason: 'narrow, at $narrow columns');

      await resizeTo(rect.width * 1.3);
      final wide = terminal.viewWidth;
      expect(wide, greaterThan(cols), reason: 'the window did not widen');
      twin.resize(wide, terminal.viewHeight);
      expect(same(wide), isNull, reason: 'wide, at $wide columns');
      debugPrint(
        'packed scrollback: re-wrapped at $narrow and $wide columns, '
        'equal to the twin',
      );
      await _closeTabs(tester);
    },
  );

  // #351, step c: a tmux tab's attach fill. 300 lines are written in a tmux
  // pane, the tab is cut and reconnected, and the new terminal is drawn from
  // tmux's capture: the history is there, with its colours, as the twin
  // reads it, and the scrollback in it is held packed.
  _test(
    'a reattached tmux tab still shows its history, in colour, packed',
    skip: Platform.isLinux
        ? null
        : "tmux on the run's private server is the Linux run's",
    (tester) async {
      const count = 300;
      addTearDown(_killSshboxTmux);
      await _launch(tester);
      var view = await _localShell(tester, tmux: true);
      await _catPacked(tester, view, _packedFile(count, ''), count);
      view = await _reattach(tester, view);
      final terminal = view.terminal;
      // The tail only, so nothing old is read, and so unpacked, before the
      // packed ones are counted.
      final lastLine = RegExp('^line ${count - 1} ');
      await _until(tester, () {
        final lines = terminal.buffer.lines;
        for (var i = lines.length - 1; i >= 0 && i > lines.length - 60; i--) {
          if (lastLine.hasMatch(lines[i].getText())) return true;
        }
        return false;
      }, 'the capture to bring back the last line');
      await tester.pump(const Duration(seconds: 1));
      final packed = _packedCount(terminal);
      final twin = _Twin(count, '', terminal.viewWidth, terminal.viewHeight);
      debugPrint(
        'packed scrollback: tmux fill $packed of '
        '${terminal.buffer.lines.length} lines packed',
      );
      if (packed <= 100) {
        // Which lines, as runs from the oldest: P packed, . not.
        final runs = StringBuffer();
        final all = terminal.buffer.lines;
        var from = 0;
        for (var i = 1; i <= all.length; i++) {
          if (i == all.length || all[i].isPacked != all[from].isPacked) {
            runs.write('${all[from].isPacked ? 'P' : '.'}${i - from} ');
            from = i;
          }
        }
        debugPrint(
          'PROBE unpacked fill: runs $runs, view ${terminal.viewWidth}x'
          '${terminal.viewHeight}, scrollBack ${terminal.buffer.scrollBack}',
        );
      }
      expect(
        packed,
        greaterThan(100),
        reason: 'the attach fill was not packed',
      );
      // The 18 cells of the shortest line's text: tmux's capture also draws
      // the blanks after it as spaces, which has nothing to do with packing.
      final diff = _packedAgainstTwin(terminal, twin.terminal, count - 20, 18);
      expect(
        diff,
        isNull,
        reason: 'the attach fill differs from the twin: $diff',
      );
      await _closeTabs(tester);
    },
  );

  // #274, 1: a picture pasted into a tmux tab after a reconnect. The tab's
  // terminal is rebuilt from a capture, which holds no modes, so its own
  // bracketed-paste flag is false however the program in the pane is set; the
  // path must be pasted through tmux, which brackets it from the pane's real
  // mode. 2x2 over the pane's mode, both after a reattach: a pane that asked
  // for bracketed paste reads the path bracketed (positive), and one that did
  // not reads it as typed, with no escape at all (negative).
  // Mutation: remove `tmux ||` in pastePath, which fails the bracketed case.
  for (final bracketed in [true, false]) {
    _test(
      'a picture pasted into a reattached tmux tab reaches a pane '
      '${bracketed ? 'that asked for bracketed paste, bracketed' : 'with no bracketed mode, as typed'}',
      skip: Platform.isLinux
          ? null
          : 'tmux on the run\'s private server and xclip are the Linux run\'s',
      (tester) async {
        final picture = File('${_scratch().path}/picture.png')
          ..writeAsBytesSync(_onePixelPng);
        await _putPicture(picture.path);
        addTearDown(_killSshboxTmux);
        await _launch(tester);
        var view = await _localShell(tester, tmux: true);
        final recorder = await _paneRecorder(
          tester,
          view,
          bracketed: bracketed,
        );
        view = await _reattach(tester, view);
        await _paste(tester);
        await _until(
          tester,
          () => recorder.got.existsSync() && recorder.got.lengthSync() > 0,
          'the pane to be sent the picture\'s path',
        );
        await tester.pump(const Duration(milliseconds: 1500));
        recorder.stop.createSync();
        final bytes = utf8.decode(
          recorder.got.readAsBytesSync(),
          allowMalformed: true,
        );
        final path = RegExp(r'/\S*/pasted-\d{8}-\d{6}[^ \x1b]*\.png')
            .firstMatch(bytes)
            ?.group(0);
        expect(path, isNotNull, reason: 'no path in ${jsonEncode(bytes)}');
        expect(
          bytes,
          bracketed ? '\x1b[200~$path \x1b[201~' : '$path ',
          reason: bracketed
              ? 'a pane that asked for bracketed paste was not sent one'
              : 'a pane with no bracketed mode was sent escapes',
        );
        if (!bracketed) {
          expect(bytes, isNot(contains('\x1b')));
        }
        expect(File(path!).readAsBytesSync(), _onePixelPng);
        await _closeTabs(tester);
      },
    );
  }

  // #274, 2: a multi-line text shared into a tmux tab. The terminal's own
  // flag says nothing there, so tmux is asked what runs in the pane: at a
  // shell the text is refused and put on the clipboard with a toast, and
  // nothing is typed (negative); into a program that is no shell it is
  // pasted whole and the clipboard is left alone (positive). The share is
  // queued where the Android share sheet queues it, and the page takes it
  // from there.
  _test(
    'a multi-line share into a tmux pane is refused at a shell and pasted '
    'whole into a program',
    skip: Platform.isLinux
        ? null
        : 'tmux on the run\'s private server and xclip are the Linux run\'s',
    (tester) async {
      addTearDown(_killSshboxTmux);
      await _launch(tester);
      final view = await _localShell(tester, tmux: true);
      final id = DateTime.now().millisecondsSinceEpoch;
      final text = 'echo SHARE_ONE_$id\necho SHARE_TWO_$id';
      final session = tester
          .widget<TerminalPage>(find.byType(TerminalPage))
          .session;
      Future<String> pane() async =>
          '${(await Process.run('tmux', ['capture-pane', '-p', '-J', '-S', '-100'])).stdout}';

      // At a shell.
      await _until(tester, () async {
        const shells = {'sh', 'bash', 'zsh', 'dash', 'fish'};
        return shells.contains((await _paneCommand()).replaceFirst('-', ''));
      }, 'the pane to be at a shell');
      await Clipboard.setData(const ClipboardData(text: 'sentinel-before'));
      // The toast is up for a second, and a frame on a loaded runner can take
      // that long (this test took 66 s instead of 9 in the runs that missed
      // it: 46140820222, 46150241312), so the widget is not what is read: the
      // app log records every toast as it is shown, by type and never its
      // text, and the share's refusal is the only warning here.
      int warnings() => 'toast warning'.allMatches(appLog.current).length;
      final warned = warnings();
      session.queueUploads([text]);
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (await _clipboard() != text) {
        if (DateTime.now().isAfter(end)) fail('the share was not refused');
        await tester.pump(const Duration(milliseconds: 30));
      }
      // The toast follows the clipboard write by a microtask or two.
      for (var i = 0; i < 100 && warnings() == warned; i++) {
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(warnings(), warned + 1, reason: 'no refusal toast was shown');
      expect(
        (await _clipboard()),
        text,
        reason: 'the text is not on the clipboard',
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        await pane(),
        isNot(contains('SHARE_ONE')),
        reason: 'a refused share was typed',
      );
      expect(_text(view).join('\n'), isNot(contains('SHARE_ONE')));
      await _until(
        tester,
        () => find.byType(TuiToastCard).evaluate().isEmpty,
        'the toast to go',
        timeout: const Duration(seconds: 30),
      );

      // Into a program that is not a shell: cat, with bracketed paste on.
      final got = File('${_scratch().path}/got');
      _run(view, "printf '\\033[?2004h'; stty raw -echo; cat > ${got.path}");
      await _until(
        tester,
        () async => await _paneCommand() == 'cat',
        'the pane to run cat',
      );
      await Clipboard.setData(const ClipboardData(text: 'sentinel-after'));
      final warnedAfter = warnings();
      session.queueUploads([text]);
      await _until(
        tester,
        () => got.existsSync() && got.lengthSync() > 0,
        'cat to be sent the text',
      );
      await tester.pump(const Duration(milliseconds: 1500));
      final bytes = utf8.decode(got.readAsBytesSync(), allowMalformed: true);
      expect(
        RegExp(
          '^\\x1b\\[200~echo SHARE_ONE_$id[\\r\\n]+echo SHARE_TWO_$id\\x1b\\[201~\$',
        ).hasMatch(bytes),
        isTrue,
        reason: 'not pasted whole: ${jsonEncode(bytes)}',
      );
      expect(find.textContaining('Not pasted'), findsNothing);
      expect(warnings(), warnedAfter, reason: 'a warning toast was shown');
      expect(
        await _clipboard(),
        'sentinel-after',
        reason: 'the clipboard was written',
      );
      await _closeTabs(tester);
    },
  );

  // #274, 3: the app log names a symbol key and buckets a paste's size.
  // The key bar is not drawn with keys on a desktop, so the real bar is
  // shown over the app and tapped. 2x2: the keys type their characters and
  // the log holds "symbol key" (positive), and none of those characters is
  // in the log's lines; a 12-character pasted "password" is in the log as a
  // bucket, and its length, 12, and its text are not.
  _test(
    'the app log names symbol keys and buckets a paste, with no character '
    'and no exact length in it',
    skip: Platform.isLinux ? null : 'xdotool and xclip drive the Linux build',
    (tester) async {
      const marker = 'e2e: start #274';
      List<String> lines() {
        inputLog.flush();
        final all = appLog.current
            .split('\n')
            .map((l) => l.split(' ').skip(2).join(' '))
            .toList();
        return all.sublist(all.lastIndexOf(marker) + 1);
      }

      await _launch(tester);
      await _localShell(tester);
      appLog.add(marker);

      // The key bar, with every key under test.
      final emitted = <String>[];
      final controller = KeyBarController();
      final barKey = GlobalKey(debugLabel: '#274 key bar');
      final navigator = Navigator.of(
        tester.element(find.byType(TerminalView).first),
        rootNavigator: true,
      );
      unawaited(
        navigator.push(
          PageRouteBuilder<void>(
            opaque: true,
            pageBuilder: (_, _, _) => ColoredBox(
              color: const Color(0xff000000),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: TerminalKeyBar(
                  key: barKey,
                  controller: controller,
                  terminal: Terminal(),
                  onEmit: emitted.add,
                  keys: const ['esc', 'ctrl', '-', '/', '|', '~', ':', '*'],
                ),
              ),
            ),
          ),
        ),
      );
      // This test's own bar, by key: any other TerminalKeyBar the app has
      // up (a terminal's own, under this page) is not the one tapped.
      final bar = find.byKey(barKey);
      Finder keyOf(String label) =>
          find.descendant(of: bar, matching: find.text(label));
      // Every label of every key bar, said when one never shows.
      String bars() =>
          '${find.byType(TerminalKeyBar).evaluate().length} bars, ours '
          '${bar.evaluate().length}: '
          '${find.descendant(of: find.byType(TerminalKeyBar), matching: find.byType(Text)).evaluate().map((e) => (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText()).join(' | ')}';
      // The route has to have finished arriving, and every key been built:
      // a bar is a ListView, which builds the keys it can see.
      for (final label in ['ESC', 'CTRL', '-', '/', '|', '~', ':', '*']) {
        try {
          await _until(tester, () async {
            await tester.pump(const Duration(milliseconds: 100));
            return keyOf(label).evaluate().length == 1;
          }, 'the key bar to show $label');
        } catch (_) {
          debugPrint('Key bars at the failure: ${bars()}');
          rethrow;
        }
      }
      await tester.pump(const Duration(milliseconds: 600));
      for (final key in ['ESC', 'CTRL', '-', '/', '|', '~', ':', '*']) {
        await tester.tap(keyOf(key));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.tap(keyOf('CTRL'));
      await tester.pump(const Duration(milliseconds: 100));
      navigator.pop();
      await tester.pump(const Duration(seconds: 1));

      const symbols = ['-', '/', '|', '~', ':', '*'];
      // Positive: the keys sent their characters, and the log names them.
      expect(emitted, ['\x1b', ...symbols]);
      final taps = lines().where((l) => l.startsWith('tap ')).toList();
      expect(
        taps.where((l) => l == 'tap symbol key (app)'),
        hasLength(6),
        reason: 'taps logged: $taps',
      );
      // ESC and CTRL still log by name.
      expect(taps, contains('tap ESC (app)'));
      expect(taps.where((l) => l == 'tap CTRL (app)'), hasLength(2));
      // Negative: none of the characters is in what the taps wrote.
      for (final line in taps) {
        for (final c in symbols) {
          expect(
            line.contains(c),
            isFalse,
            reason: 'a symbol key leaked "$c" into the log: $line',
          );
        }
      }

      // A 12-character "password", then 60 characters.
      Future<void> pasted(String text, String logged) async {
        final put = await Process.run('sh', [
          '-c',
          r'printf %s "$1" | xclip -selection clipboard -i >/dev/null 2>&1',
          'sh',
          text,
        ]);
        expect(put.exitCode, 0);
        await _paste(tester);
        await _until(
          tester,
          () => lines().contains('paste text $logged (terminal)'),
          'the paste to be logged as $logged',
        );
      }

      const password = 'zq7Kd9mWx2Lp';
      expect(password.length, 12);
      await pasted(password, '<50');
      await pasted('x' * 60, '<500');
      await tester.pump(const Duration(milliseconds: 900));
      final pastes = lines().where((l) => l.startsWith('paste ')).toList();
      expect(pastes, contains('paste text <50 (terminal)'));
      expect(pastes, contains('paste text <500 (terminal)'));
      for (final line in pastes) {
        expect(line, isNot(contains('12')), reason: 'the exact length: $line');
        expect(line, isNot(contains('60')), reason: 'the exact length: $line');
      }
      expect(appLog.current, isNot(contains(password)));
      await _closeTabs(tester);
    },
  );

  // #274, 4: holding Ctrl+= is one zoom step, and Ctrl+wheel over the tab
  // strip zooms and never scrolls it sideways. Real X input. The hold is
  // proved to have repeated (the app counts key repeats), or it would be a
  // single press; the strip is proved able to scroll (a Shift+wheel moves
  // it) and to overflow, or the negative would be vacuous.
  _test(
    'holding Ctrl+= zooms one step, and Ctrl+wheel over the tab strip zooms '
    'without scrolling it',
    skip: Platform.isLinux ? null : 'the keys and the wheel go through xdotool',
    (tester) async {
      addTearDown(() => uiTextSize.choose(1));
      await uiTextSize.choose(1);
      await _launch(tester);
      await tester.pump();
      await _xdo(['windowfocus', '--sync', await _window()]);

      var repeats = 0;
      bool count(KeyEvent event) {
        if (event is KeyRepeatEvent &&
            event.logicalKey == LogicalKeyboardKey.equal) {
          repeats++;
        }
        return false;
      }

      ServicesBinding.instance.keyboard.addHandler(count);
      try {
        await _xdo([
          'keydown', 'Control_L', 'keydown', 'equal', 'sleep', '2', //
          'keyup', 'equal', 'keyup', 'Control_L',
        ]);
        await tester.pump(const Duration(milliseconds: 500));
      } finally {
        ServicesBinding.instance.keyboard.removeHandler(count);
      }
      expect(
        repeats,
        greaterThan(2),
        reason: 'the held key never repeated, so this proves nothing',
      );
      expect(
        (uiTextSize.value * 100).round(),
        110,
        reason: 'holding Ctrl+= took more than one step ($repeats repeats)',
      );
      await uiTextSize.choose(1.5);
      await tester.pump();

      // Tabs enough for the strip to overflow at this size.
      await _localShell(tester);
      final close = find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
      );
      for (var i = 0; i < 5; i++) {
        // The last menu gone first: its closing item was still in the tree
        // when the next right-click opened another, and then vanished.
        await _until(
          tester,
          () => _label('Duplicate session').evaluate().isEmpty,
          'the last menu to close',
        );
        await tester.pump(const Duration(milliseconds: 300));
        final before = close.evaluate().length;
        await tester.tapAt(
          tester.getCenter(
            find
                .ancestor(of: close.first, matching: find.byType(InkWell))
                .first,
          ),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, 'Duplicate session');
        await _until(
          tester,
          () => close.evaluate().length > before,
          'another tab',
        );
      }
      ScrollableState? strip() => tester
          .stateList<ScrollableState>(find.byType(Scrollable))
          .where(
            (s) =>
                s.position.axis == Axis.horizontal &&
                s.position.maxScrollExtent > 0,
          )
          .firstOrNull;
      await _until(tester, () => strip() != null, 'the tab strip to overflow');
      final window = await _windowRect();
      final ratio = tester.view.devicePixelRatio;
      final frame = (window.width - tester.view.physicalSize.width) / 2;
      Future<void> wheelOverStrip(List<String> holding, String button) async {
        final box = strip()!.context.findRenderObject()! as RenderBox;
        final at = box.localToGlobal(box.size.center(Offset.zero));
        final x = (window.left + frame + at.dx * ratio).round();
        final y = (window.top + frame + at.dy * ratio).round();
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _realPointer(() async {
          await _xdo([
            'mousemove', '$x', '$y', 'sleep', '0.2', //
            for (final key in holding) ...['keydown', key],
            'click', button, 'sleep', '0.2', 'click', button, 'sleep', '0.2',
            for (final key in holding.reversed) ...['keyup', key],
          ]);
          await tester.pump(const Duration(milliseconds: 400));
        });
      }

      // The strip can scroll sideways: Shift+wheel moves it.
      strip()!.position.jumpTo(strip()!.position.maxScrollExtent / 2);
      await tester.pump();
      var from = strip()!.position.pixels;
      await wheelOverStrip(['Shift_L'], '5');
      await _until(
        tester,
        () => strip()!.position.pixels != from,
        'Shift+wheel to scroll the strip (the control for the negative)',
        timeout: const Duration(seconds: 5),
      );

      // Ctrl+wheel up zooms: 150% to 160%.
      await wheelOverStrip(['Control_L'], '4');
      await _until(
        tester,
        () => (uiTextSize.value * 100).round() == 160,
        'Ctrl+wheel up over the strip to zoom to 160%',
        timeout: const Duration(seconds: 5),
      );

      // At the largest size a zoom changes nothing in the layout, so the
      // strip's offset is the strip's alone: it must not move.
      await tester.pump(const Duration(seconds: 1));
      strip()!.position.jumpTo(strip()!.position.maxScrollExtent / 2);
      await tester.pump();
      from = strip()!.position.pixels;
      await wheelOverStrip(['Control_L'], '4');
      await tester.pump(const Duration(seconds: 1));
      expect((uiTextSize.value * 100).round(), 160);
      expect(
        strip()!.position.pixels,
        from,
        reason: 'Ctrl+wheel scrolled the tab strip sideways',
      );
      await _closeTabs(tester);
    },
  );
  // #127: chat in a Local shell runs Claude beside it as a process, found and
  // quoted as over an exec channel. Never this machine's own Claude: a
  // stand-in is put where the finder looks only where none is installed —
  // a runner — and taken away after.
  _test(
    'chat in a Local shell starts a session and shows its answer',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no sh for Claude'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      await _launch(tester);
      await _chatAnswered(tester);
      await _closeTabs(tester);
    },
  );

  // #249: chat's sidebar collapses to a rail of icons on a wide window:
  // the toggle, New chat, a space, then pinned, running and finished sessions
  // in that order. Real X clicks, against a stand-in whose `claude agents`
  // lists one of each, the finished one with a transcript to pick up.
  _test(
    "chat's sidebar collapses to a rail of icons, in order, and back",
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no sh for Claude'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      final home = Platform.environment['HOME']!;
      final config = '$home/.claude';
      const finished = '0e2e0000-0000-4000-8000-0000000000f1';
      Directory('$config/jobs').createSync(recursive: true);
      Directory('$config/projects/jeansh-e2e').createSync(recursive: true);
      File('$config/jobs/pins.json').writeAsStringSync('["e2e0pinn"]');
      File('$config/e2e-agents.json').writeAsStringSync(
        '[{"id":"e2e0pinn","sessionId":"0e2e0000-0000-4000-8000-0000000000a1",'
        '"name":"pin one","cwd":"$home","kind":"background","state":"done",'
        '"status":"idle","pid":4242,"startedAt":3},'
        '{"id":"e2e0runn","sessionId":"0e2e0000-0000-4000-8000-0000000000b1",'
        '"name":"run one","cwd":"$home","kind":"background","state":"done",'
        '"status":"idle","pid":4243,"startedAt":2},'
        '{"id":"e2e0fin1","sessionId":"$finished","name":"old one",'
        '"cwd":"$home","kind":"background","state":"done","startedAt":1}]',
      );
      File('$config/projects/jeansh-e2e/$finished.jsonl').writeAsStringSync(
        '{"type":"user","message":{"role":"user","content":'
        '"the finished one said this"}}\n',
      );
      addTearDown(() {
        for (final f in ['jobs/pins.json', 'e2e-agents.json']) {
          final file = File('$config/$f');
          if (file.existsSync()) file.deleteSync();
        }
      });
      Finder icon(String name) => find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').startsWith('$name, '),
      );
      Future<void> click(Finder at) => _realPointer(() async {
        final c = tester.getCenter(at);
        await _osMouse(tester, [
          'move ${c.dx} ${c.dy}',
          'down',
          'sleep 40',
          'up',
        ]);
      });
      final list = find.byType(TuiChatSessionList);

      await _launch(tester);
      // The sessions sit in a sidebar, and fold to a rail, from 840 dp wide.
      // A Mac's window opens 800 wide (MainMenu.xib), where the chat has the
      // drawer only; Linux's Xvfb window is 1280. So the Mac's is widened
      // for the test, as a person would drag it, and put back after.
      if (Platform.isMacOS) await _macWidenWindow(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Chat with Claude'));
      await _until(
        tester,
        () =>
            _composer.evaluate().isNotEmpty &&
            find.text('pin one').evaluate().isNotEmpty,
        'the chat, with its sessions listed',
      );
      expect(list, findsOneWidget);
      expect(find.byTooltip('Expand the sessions'), findsNothing);
      // The composer has no sessions button: the list's « and the rail's »
      // are the ways on a wide window, and the ⋮ menu adds no item for it.
      Future<void> noComposerButton() async {
        expect(find.byTooltip('Sessions on this host'), findsNothing);
        expect(find.byTooltip('Hide the sessions on this host'), findsNothing);
        final titles = find.text('Sessions on this host').evaluate().length;
        await click(find.byTooltip('Chat settings'));
        await _until(
          tester,
          () => find.text('Restart Claude').evaluate().isNotEmpty,
          'the ⋮ menu',
        );
        expect(
          find.text('Sessions on this host').evaluate().length,
          titles,
          reason: 'no "Sessions on this host" in a wide window\'s ⋮ menu',
        );
        // Closed as its route, picking nothing: an Escape sent here never
        // reached the menu under the real-input binding.
        Navigator.of(tester.element(find.text('Restart Claude'))).pop();
        await _until(
          tester,
          () => find.text('Restart Claude').evaluate().isEmpty,
          'the ⋮ menu to close',
        );
      }

      await noComposerButton();

      // Collapsed: the list is gone, the toggle is the first icon, and the
      // sessions follow in order, pinned, running, finished.
      await click(_collapse);
      await _until(tester, () => list.evaluate().isEmpty, 'the list to go');
      await noComposerButton();
      await _until(
        tester,
        () => icon('old one').evaluate().isNotEmpty,
        'the rail icons',
      );
      double y(Finder f) => tester.getTopLeft(f).dy;
      final order = [
        y(find.byTooltip('Expand the sessions')),
        y(find.byTooltip('New chat')),
        y(icon('pin one')),
        y(icon('run one')),
        y(icon('old one')),
      ];
      expect(
        [...order]..sort(),
        order,
        reason: 'toggle, new, pinned, running, finished',
      );
      expect(
        order[2] - order[1],
        greaterThan(36),
        reason: 'a space after New chat',
      );
      expect(find.text('the finished one said this'), findsNothing);

      // A click on the finished icon picks it up; the list stays collapsed.
      await click(icon('old one'));
      await _until(
        tester,
        () => find.text('the finished one said this').evaluate().isNotEmpty,
        'the finished session picked up from its icon',
      );
      expect(list, findsNothing);

      // New chat, with the rail collapsed, starts an empty one.
      await click(find.byTooltip('New chat'));
      await _until(
        tester,
        () => find.text('the finished one said this').evaluate().isEmpty,
        'a new, empty chat',
      );
      expect(list, findsNothing);
      expect(find.byTooltip('Expand the sessions'), findsOneWidget);

      // Expand brings the list back, and the rail's toggle goes.
      await click(find.byTooltip('Expand the sessions'));
      await _until(tester, () => list.evaluate().isNotEmpty, 'the list back');
      expect(find.byTooltip('Expand the sessions'), findsNothing);
      await _closeTabs(tester);
    },
  );

  // #507: the composer's two chips and what Claude reports. A finished
  // session is picked up, so the chat's own `claude -p --resume` runs: the
  // stand-in (_composerStandIn) reports the model and the mode it was started
  // with, a reply's usage, the five-hour and weekly limits and a result with
  // its cost, and answers `set_permission_mode` as 2.1.346 does. Real X
  // clicks and keys.
  _test(
    'composer: the mode chip, Shift+Tab, Bypass, the context %, a limit dot '
    'and a limit reached come from what Claude reports',
    skip: !Platform.isLinux
        ? 'the keys and clicks go through xdotool on this run\'s Xvfb'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor(_composerStandIn);
      final home = Platform.environment['HOME']!;
      final config = '$home/.claude';
      const finished = '0e2e0000-0000-4000-8000-0000000000f1';
      Directory('$config/projects/jeansh-e2e').createSync(recursive: true);
      File('$config/e2e-agents.json').writeAsStringSync(
        '[{"id":"e2e0fin1","sessionId":"$finished","name":"old one",'
        '"cwd":"$home","kind":"background","state":"done","startedAt":1}]',
      );
      File('$config/projects/jeansh-e2e/$finished.jsonl').writeAsStringSync(
        '{"type":"user","message":{"role":"user","content":'
        '"the finished one said this"}}\n',
      );
      final py = File('$home/.e2e-composer.py')
        ..writeAsStringSync(_composerStandInPy);
      final calls = File('$home/.e2e-composer-calls');
      if (calls.existsSync()) calls.deleteSync();
      final knobs = [
        for (final k in ['ctx', 'five', 'rejected'])
          File('$home/.e2e-composer-$k'),
      ];
      addTearDown(() {
        for (final f in [
          File('$config/e2e-agents.json'),
          py,
          calls,
          ...knobs,
        ]) {
          if (f.existsSync()) f.deleteSync();
        }
      });
      void set(String knob, String value) =>
          File('$home/.e2e-composer-$knob').writeAsStringSync(value);
      String log() => calls.existsSync() ? calls.readAsStringSync() : '';
      int count(String needle) => needle.allMatches(log()).length;

      Future<void> click(Finder at) => _realPointer(() async {
        final c = tester.getCenter(at);
        await _osMouse(tester, [
          'move ${c.dx} ${c.dy}',
          'down',
          'sleep 40',
          'up',
        ]);
      });
      Future<void> key(String chord) async {
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _xdo(['key', '--clearmodifiers', chord]);
        await tester.pump(const Duration(milliseconds: 300));
      }

      final modeChip = find.byKey(const ValueKey('mode-chip'));
      final infoChip = find.byKey(const ValueKey('info-chip'));
      String mode() => tester
          .widget<Text>(
            find.descendant(of: modeChip, matching: find.byType(Text)),
          )
          .data!;
      Finder limitDot() => find.byKey(const ValueKey('limit-dot'));
      TextField box() => tester.widget<TextField>(_composer);
      bool sendable() => tester
              .widget<IconButton>(
                find.ancestor(
                  of: find.byIcon(Icons.send),
                  matching: find.byType(IconButton),
                ),
              )
              .onPressed !=
          null;
      Future<void> say(String text) async {
        await tester.enterText(_composer, text);
        await tester.pump();
        await click(find.byTooltip('Send'));
      }

      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Chat with Claude'));
      await _until(
        tester,
        () =>
            _composer.evaluate().isNotEmpty &&
            find.text('old one').evaluate().isNotEmpty,
        'the chat, with its sessions listed',
      );
      await click(find.text('old one'));
      await _until(
        tester,
        () =>
            find.text('the finished one said this').evaluate().isNotEmpty &&
            find.text('Opus 5.5').evaluate().isNotEmpty,
        "the session picked up, the stand-in's init read",
      );

      // The mode as it was started with; nothing else reported yet, so no
      // ring, no dot and no effort, and nothing asked of Claude for a chip
      // nobody has opened.
      expect(mode(), 'Accept edits');
      expect(find.byType(ContextGauge), findsNothing);
      expect(limitDot(), findsNothing);
      expect(find.text('med'), findsNothing);
      expect(count('get_settings'), 0);
      // Opening the details asks which effort the session applies, once.
      await click(infoChip);
      await _until(
        tester,
        () => find.text('med').evaluate().isNotEmpty,
        'the effort the session applies, read from get_settings',
      );
      expect(count('get_settings'), 1);
      await _escape(tester);
      await _until(
        tester,
        () => find.text('claude-opus-5-5').evaluate().isEmpty,
        'the details to close',
      );

      // Shift+Tab goes to the next mode as a live request; a plain Tab sends
      // none.
      await click(_composer);
      await key('Tab');
      expect(count('set_permission_mode'), 0);
      // A plain Tab moved the focus on, as it does anywhere: back to the box.
      await click(_composer);
      await key('shift+Tab');
      await _until(
        tester,
        () => mode() == 'Plan',
        'Shift+Tab to take the chip to Plan',
      );
      expect(count('"mode":"plan"'), 1);
      expect(count('START '), 1, reason: 'no restart for a live change');

      // Bypass asks first: Cancel changes nothing at all.
      await click(modeChip);
      await _until(
        tester,
        () => find.byKey(const ValueKey('choice-bypass')).evaluate().isNotEmpty,
        'the mode list',
      );
      await click(find.byKey(const ValueKey('choice-bypass')));
      await _until(
        tester,
        () => find.text('TURN ON BYPASS?').evaluate().isNotEmpty,
        'the Bypass confirm',
      );
      await click(find.text('CANCEL'));
      await _until(
        tester,
        () => find.text('TURN ON BYPASS?').evaluate().isEmpty,
        'the confirm to close',
      );
      expect(mode(), 'Plan');
      expect(count('bypassPermissions'), 0);
      expect(count('START '), 1);

      // And turning it on restarts Claude with the flag, resuming.
      await click(modeChip);
      await _until(
        tester,
        () => find.byKey(const ValueKey('choice-bypass')).evaluate().isNotEmpty,
        'the mode list again',
      );
      await click(find.byKey(const ValueKey('choice-bypass')));
      await _until(
        tester,
        () => find.text('TURN ON BYPASS').evaluate().isNotEmpty,
        'the Bypass confirm again',
      );
      await click(find.text('TURN ON BYPASS'));
      await _until(
        tester,
        () => mode() == 'Bypass',
        'the restarted Claude to report Bypass',
      );
      expect(count('START '), 2);
      expect(
        RegExp(
          r'START .*--permission-mode bypassPermissions',
        ).hasMatch(log()),
        isTrue,
        reason: log(),
      );

      // A reply whose usage is 56,000 of 200,000: 28%, no dot.
      set('ctx', '56000');
      set('five', '0.28');
      await say('first');
      await _until(
        tester,
        () => find.text('28%').evaluate().isNotEmpty,
        'the context percentage from the reply\'s usage',
      );
      expect(limitDot(), findsNothing);
      expect(find.byKey(const ValueKey('context-full-bar')), findsNothing);
      // Open, and Send goes with some text in it.
      expect(box().enabled, isTrue);
      await tester.enterText(_composer, 'probe');
      await tester.pump();
      expect(sendable(), isTrue);
      await tester.enterText(_composer, '');
      await tester.pump();

      // 170,000 and the five-hour limit at 90%: the ring warns, a bar offers
      // Compact and a red dot shows.
      set('ctx', '170000');
      set('five', '0.9');
      await say('second');
      await _until(
        tester,
        () => find.text('85%').evaluate().isNotEmpty,
        '85% of the window',
      );
      await _until(
        tester,
        () => limitDot().evaluate().isNotEmpty,
        'the limit dot at 90%',
      );
      final p = TermulThemeData.of(tester.element(infoChip)).palette;
      expect(
        (tester.widget<Container>(limitDot()).decoration! as BoxDecoration)
            .color,
        p.red,
      );
      expect(
        find.text('Context 85% full · Compact frees space'),
        findsOneWidget,
      );
      // The details give the window with its reset in red.
      await click(infoChip);
      await _until(
        tester,
        () => find.text('5-hour limit').evaluate().isNotEmpty,
        'the details',
      );
      expect(find.text('90%'), findsOneWidget);
      expect(find.text(r'$0.42'), findsOneWidget);
      await _escape(tester);
      await _until(
        tester,
        () => find.text('5-hour limit').evaluate().isEmpty,
        'the details to close',
      );
      // Compact sends /compact to Claude.
      await click(find.text('COMPACT'));
      await _until(
        tester,
        () => log().contains('/compact'),
        '/compact to reach Claude',
      );

      // Its reply in, so the next knobs are for the next message alone.
      await _until(
        tester,
        () =>
            find
                .textContaining('Echo from the composer', findRichText: true)
                .evaluate()
                .length ==
            3,
        "the stand-in's answer to /compact",
      );

      // A limit reached shuts the box and says when it lifts.
      set('ctx', '56000');
      set('rejected', '1');
      set('five', '1.0');
      // The click on Compact took the focus off the box: back to it.
      await click(_composer);
      await tester.enterText(_composer, 'third');
      await tester.pump();
      await click(find.byTooltip('Send'));
      await tester.pump(const Duration(seconds: 2));
      await _until(
        tester,
        () => find
            .byWidgetPredicate(
              (w) =>
                  w is TextField &&
                  !(w.enabled ?? true) &&
                  RegExp(
                    r'^Limit resets in \d+m$',
                  ).hasMatch(w.decoration?.hintText ?? ''),
            )
            .evaluate()
            .isNotEmpty,
        'the box shut with "Limit resets in …"',
      );
      expect(box().enabled, isFalse);
      expect(find.textContaining('limit reached. Limit resets in'), findsOneWidget);
      await _closeTabs(tester);
    },
  );

  // #249, the other way: a narrow window has the drawer only, no rail.
  _test(
    "a narrow chat window has no sessions rail",
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no sh for Claude'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Chat with Claude'));
      await _until(
        tester,
        () => _composer.evaluate().isNotEmpty,
        'the chat tab to open',
      );
      tester.view.physicalSize = const Size(600, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpAndSettle(_settleStep);
      expect(find.byTooltip('Expand the sessions'), findsNothing);
      expect(_collapse, findsNothing);
      // No sessions button in the composer: the ⋮ menu's item opens the
      // drawer, which was shut before it.
      final list = find.byType(TuiChatSessionList);
      expect(find.byTooltip('Sessions on this host'), findsNothing);
      expect(find.byTooltip('Hide the sessions on this host'), findsNothing);
      expect(list, findsNothing);
      await tester.tap(find.byTooltip('Chat settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sessions on this host').last);
      await tester.pumpAndSettle(_settleStep);
      expect(list, findsOneWidget);
      // A drawer has no «, folding being a wide window's.
      expect(_collapse, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      await tester.pumpAndSettle(_settleStep);
      await _closeTabs(tester);
    },
  );

  // "tab di session chat ketika di click kanan ada menu untuk merge dengan tab
  // lain padahal ini nga bisa di merge": a chat tab's chip, right-clicked,
  // grouped with its Local shell, both shown as panes and the chat still
  // answering.
  _test(
    'a chat tab groups with its shell from a right-click',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no sh for Claude'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      await _launch(tester);
      await _chatAnswered(tester);
      final chip = find.textContaining('Claude').first;
      await tester.tapAt(
        tester.getCenter(chip),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      await _until(
        tester,
        () => find.text('Group with…').evaluate().isNotEmpty,
        "the chat tab's menu to offer Group with…",
      );
      await tester.tap(find.text('Group with…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Local shell').last);
      await tester.pumpAndSettle();
      await _until(
        tester,
        () =>
            find.byTooltip('Tab group').evaluate().isNotEmpty &&
            find.byType(TerminalView).evaluate().isNotEmpty &&
            _composer.evaluate().isNotEmpty,
        'the chat and its shell side by side in one group',
      );
      // The chat is the same one, its answer still there. (A second message
      // would go through claude attach, which the stand-in does not answer.)
      expect(_answer, findsOneWidget);
      await _closeTabs(tester);
    },
  );

  // The same report, as the user meant it: the right-click was on a session
  // in chat's sidebar, which is no tab and has no menu. A real right-click
  // there opens nothing, while one on the conversation still opens the tab's.
  _test(
    "a real right-click on a chat session is not the tab's",
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no sh for Claude'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      _standInClaudeFor();
      await _launch(tester);
      // Two tabs, so the tab's menu has a Group with… to offer.
      await _chatAnswered(tester);
      // The stand-in's own session, as `claude agents` lists it: in the
      // sidebar on a wide window, in the drawer the ⋮ menu opens otherwise.
      final row = find.text('e2e');
      await _showSessions(tester, row);
      await _until(
        tester,
        () => row.evaluate().isNotEmpty,
        "the stand-in's session in the sidebar",
      );

      await _realRightClick(tester, tester.getCenter(row.first));
      await tester.pumpAndSettle();
      expect(find.text('Group with…'), findsNothing);

      // The tab's menu is still there, from the chat's chip. (The answer's
      // text takes a right-click for its own Copy, as on main.)
      await _escape(tester);
      await _realRightClick(
        tester,
        tester.getCenter(find.textContaining('Claude').first),
      );
      await _until(
        tester,
        () => find.text('Group with…').evaluate().isNotEmpty,
        "the tab's menu, from the chat's chip",
      );
      await _escape(tester);
      binding.shouldPropagateDevicePointerEvents = false;
      await _closeTabs(tester);
    },
  );

  // Issue #133: "di chat size fontnya tidak mengikuti dari size font yang ada
  // di settings". The content size raised with Settings' own slider, and a
  // chat's answer and composer drawn at it.
  _test(
    'chat draws at the content size Settings sets',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no sh for Claude'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      addTearDown(() => terminalSettings.choose(size: 13));
      await terminalSettings.choose(size: 13);
      await _launch(tester);

      await _settings(tester, 'terminal');
      final page = _settingsScroll('terminal');
      await tester.scrollUntilVisible(
        _label('Content text size'),
        300,
        scrollable: page,
      );
      await tester.scrollUntilVisible(
        find.byType(TuiSlider).last,
        100,
        scrollable: page,
      );
      await tester.pumpAndSettle();
      await tester.drag(find.byType(TuiSlider).last, const Offset(3000, 0));
      await tester.pumpAndSettle();
      expect(terminalSettings.value.fontSize, maxFontSize);
      await _backHome(tester);

      await _chatAnswered(tester);
      await _shot(tester, 'desktop-chat-content-largest');
      double at13(Finder finder) =>
          MediaQuery.textScalerOf(tester.element(finder.first)).scale(13);
      expect(at13(_answer), closeTo(maxFontSize, 0.01), reason: 'the answer');
      expect(
        at13(_composer),
        closeTo(maxFontSize, 0.01),
        reason: 'the composer',
      );

      // #131, then #333: its mermaid fences are flowcharts, drawn natively
      // on every desktop, web view or none, never as their source.
      final diagrams = find.byType(MermaidCanvas);
      expect(diagrams, findsWidgets);
      expect(find.byType(MermaidView), findsNothing);
      expect(
        find.textContaining('E2E1 --> Done1', findRichText: true),
        findsNothing,
        reason: 'a diagram shown as its source',
      );
      expect(find.byTooltip('Copy diagram source'), findsWidgets);
      expect(find.byType(ErrorWidget), findsNothing);
      debugPrint(
        '✅ chat: ${diagrams.evaluate().length} mermaid fences drawn '
        'natively, none as source',
      );
      await _closeTabs(tester);
    },
  );

  // #141: the chat box as Discord's — typing on the keyboard while the box
  // has no focus types into it, once; Markdown is styled as it is typed and
  // drawn as Markdown once sent; a plain Enter is a new line and Ctrl+Enter
  // sends. Real keys, through X and GTK, as a person types them: that the
  // first key lands once, neither lost nor doubled, is the platform's to
  // show, which a widget test cannot.
  _test(
    'the chat box takes typing, draws Markdown, and sends on Ctrl+Enter',
    skip: !Platform.isLinux
        ? 'xdotool drives the Linux build only'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Chat with Claude'));
      final input = find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.prefixText == '❯ ',
      );
      await _until(
        tester,
        () => input.evaluate().isNotEmpty,
        'the chat tab to open, its version check passed',
      );
      TextField box() => tester.widget<TextField>(input);
      // On a desktop, a chat shown has its box focused.
      await _until(
        tester,
        () => box().focusNode!.hasFocus,
        'the box to take the focus as the chat is shown',
      );
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(box().focusNode!.hasFocus, isFalse);

      const typed = '**bold** and `code`';
      await _xdo(['windowfocus', '--sync', await _window()]);
      await _xdo(['type', '--delay', '60', typed]);
      await _until(
        tester,
        () => box().controller!.text.length >= typed.length,
        'what was typed to reach the box',
      );
      await tester.pump(const Duration(milliseconds: 500));
      // Every key once: the first, which moved the focus, neither lost nor
      // typed a second time.
      expect(box().controller!.text, typed);
      expect(box().focusNode!.hasFocus, isTrue);
      await _grab(tester, 'chat-composer-typing');

      // A plain Enter is a new line, and sends nothing.
      await _xdo(['key', 'Return']);
      await tester.pump(const Duration(milliseconds: 500));
      expect(box().controller!.text, '$typed\n');
      expect(find.byType(TuiChatBubble), findsNothing);

      await _xdo(['key', 'ctrl+Return']);
      await _until(
        tester,
        () => find
            .textContaining('Echo from the stand-in', findRichText: true)
            .evaluate()
            .isNotEmpty,
        "the stand-in's answer in the chat",
        timeout: const Duration(seconds: 40),
      );
      expect(box().controller!.text, isEmpty);
      // Drawn as Markdown: bold is bold, and no marker is left on screen.
      final spans = <TextSpan>[];
      for (final text in tester.widgetList<RichText>(
        find.descendant(
          of: find.byType(TuiChatBubble),
          matching: find.byType(RichText),
        ),
      )) {
        text.text.visitChildren((span) {
          if (span is TextSpan && span.text != null) spans.add(span);
          return true;
        });
      }
      expect(
        spans.any(
          (s) => s.text == 'bold' && s.style?.fontWeight == FontWeight.bold,
        ),
        isTrue,
        reason: 'the bubble draws **bold** bold: ${spans.map((s) => s.text)}',
      );
      expect(spans.any((s) => s.text!.contains('**')), isFalse);
      expect(spans.any((s) => s.text!.contains('`')), isFalse);
      await _grab(tester, 'chat-composer-sent');
      await _closeTabs(tester);
    },
  );

  // #18: where the machine has tmux, the Local shell runs in it, as a tmux
  // host's tabs do — an sshbox- session on the machine's own tmux server, a
  // tab that splits into panes, and the session ended by the tab's ✕.
  //
  // Linux, where tools/e2e_desktop.sh gives the run a tmux server of its own
  // through TMUX_TMPDIR, and a Mac on CI, a runner nobody else's tmux is on;
  // on a Mac someone uses this would open sessions on their own server.
  _test(
    'a Local shell runs in tmux where the machine has it',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, with no tmux'
        : Platform.isMacOS && Platform.environment['CI'] != 'true'
        ? "off CI a Mac's tmux server is its user's own"
        : null,
    (tester) async {
      Future<List<String>> sessions() async {
        final listed = await Process.run('tmux', [
          'list-sessions',
          '-F',
          '#{session_name}',
        ]);
        return '${listed.stdout}'
            .split('\n')
            .where((name) => name.startsWith('sshbox-'))
            .toList();
      }

      expect(await sessions(), isEmpty, reason: 'the run began with a session');
      await _launch(tester);
      await _localShell(tester, tmux: true);
      await _until(
        tester,
        () async => (await sessions()).length == 1,
        'an sshbox- session on the tmux server',
      );

      // A tmux tab's menu, which a plain shell's lacks, splits it.
      final close = find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
      );
      await tester.tapAt(
        tester.getCenter(
          find.ancestor(of: close.first, matching: find.byType(InkWell)).first,
        ),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await _pick(tester, 'Split right');
      await _until(tester, () async {
        final listed = await Process.run('tmux', [
          'list-panes',
          '-a',
          '-F',
          '#{pane_id}',
        ]);
        return '${listed.stdout}'.trim().split('\n').length == 2;
      }, 'tmux to split the session in two');
      await _until(
        tester,
        () => find.byType(TerminalView).evaluate().length == 2,
        'two panes side by side',
      );

      // #111: a mouse drags the border between them, and tmux itself, not
      // only the page, gives the left pane the room.
      Future<List<int>> widths() async {
        final listed = await Process.run('tmux', [
          'list-panes',
          '-a',
          '-F',
          '#{pane_left} #{pane_width}',
        ]);
        final panes = '${listed.stdout}'.trim().split('\n').map((line) {
          final [left, width] = line.split(' ').map(int.parse).toList();
          return (left, width);
        }).toList()..sort((a, b) => a.$1.compareTo(b.$1));
        return [for (final (_, width) in panes) width];
      }

      final before = await widths();
      final views =
          find
              .byType(TerminalView)
              .evaluate()
              .map((e) => tester.getRect(find.byWidget(e.widget)))
              .toList()
            ..sort((a, b) => a.left.compareTo(b.left));
      final gap = Offset(
        (views[0].right + views[1].left) / 2,
        views[0].center.dy,
      );
      final cell = views[0].width / before[0];
      final drag = await tester.startGesture(
        gap,
        kind: PointerDeviceKind.mouse,
      );
      for (var i = 0; i < 10; i++) {
        await drag.moveBy(Offset(cell, 0));
        await tester.pump(const Duration(milliseconds: 30));
      }
      await drag.up();
      await _until(tester, () async {
        final after = await widths();
        return after.length == 2 && after[0] >= before[0] + 5;
      }, 'tmux to widen the left pane after its border was dragged');

      await _closeTabs(tester);
      await _until(
        tester,
        () async => (await sessions()).isEmpty,
        "the session to end with its tab's ✕",
      );
    },
  );

  // #447. Closing a tmux tab and the reminder about many sessions, on a Local
  // shell in tmux against the run's private tmux server (tools/e2e_desktop.sh
  // gives Linux one through TMUX_TMPDIR): the setting that keeps the session,
  // every way to close, the reminder and its limit, and the Resume list's
  // End session. Each step prints a ✅ or ❌ line; a test fails at its end on
  // any ❌, so one log shows every step.
  const tmuxSkip =
      'a Local shell in tmux on the run\'s own tmux server, which '
      'tools/e2e_desktop.sh gives Linux alone';
  final tmuxOnly = Platform.isLinux ? null : tmuxSkip;

  Finder closeButtons() => find.byWidgetPredicate(
    (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
  );

  /// A right-click on Home's Local shell row and its Resume session… item,
  /// the list waited for.
  Future<void> openResume(WidgetTester tester) async {
    await tester.tapAt(
      tester.getCenter(_homeCard('Local shell')),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await _pick(tester, 'Resume session…');
    await _until(
      tester,
      () => _label('Resume a tmux session').evaluate().isNotEmpty,
      'the Resume list',
    );
    await tester.pump(const Duration(milliseconds: 600));
  }

  Future<String> theSshboxSession(WidgetTester tester) async {
    await _until(
      tester,
      () async => (await _sshboxNames()).length == 1,
      "the Local tab's sshbox- session",
    );
    return (await _sshboxNames()).single;
  }

  void report(List<String> failures, String step, bool ok, String what) {
    debugPrint('${ok ? '✅' : '❌'} tmux-close $step: $what');
    if (!ok) failures.add('$step: $what');
  }

  // Settings carries both controls and saves them: the select to Keep it
  // running, the limit field to a number, a bad number refused.
  _test(
    'tmux close: Settings saves Closing a tmux tab and the limit',
    skip: tmuxOnly,
    (tester) async {
      addTearDown(() => closeKeepsTmux.choose(false));
      addTearDown(() => tmuxSessionLimit.choose(5));
      await closeKeepsTmux.choose(false);
      await tmuxSessionLimit.choose(5);
      final failures = <String>[];
      await _launch(tester);
      await _settings(tester, 'tmux');
      final scroll = _settingsScroll('tmux');
      await tester.scrollUntilVisible(
        _label('Closing a tmux tab'),
        300,
        scrollable: scroll,
      );
      await tester.pump(const Duration(milliseconds: 300));
      report(
        failures,
        '0',
        closeKeepsTmux.value == false,
        'the default ends the session',
      );
      await tester.ensureVisible(_label('Keep it running'));
      await tester.tap(_label('Keep it running'));
      await tester.pump(const Duration(milliseconds: 500));
      report(
        failures,
        '0',
        closeKeepsTmux.value == true,
        'picking Keep it running sets it',
      );
      final prefs = await SharedPreferences.getInstance();
      report(
        failures,
        '0',
        prefs.getBool('sshbox.terminal.closeKeepsTmux') == true,
        'and saves it',
      );
      final field = find.widgetWithText(TextField, '5');
      await tester.scrollUntilVisible(field, 300, scrollable: scroll);
      report(
        failures,
        '0',
        field.evaluate().isNotEmpty,
        'the limit field reads the default, 5',
      );
      await tester.enterText(field, '2');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump(const Duration(milliseconds: 500));
      report(
        failures,
        '0',
        tmuxSessionLimit.value == 2,
        'a 2 in the field sets the limit',
      );
      final saved = (await SharedPreferences.getInstance()).getInt(
        'sshbox.terminal.tmuxSessionLimit',
      );
      report(failures, '0', saved == 2, 'and saves it');
      await tester.enterText(find.widgetWithText(TextField, '2'), 'abc');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump(const Duration(milliseconds: 500));
      report(
        failures,
        '0',
        tmuxSessionLimit.value == 2,
        'text that is no number leaves it at 2',
      );
      await _backHome(tester);
      expect(failures, isEmpty, reason: 'tmux close: ${failures.join('; ')}');
    },
  );

  // 1 and 2. ✕ with the setting on keeps the session and says so, Resume
  // lists it; ✕ with the default ends it and says nothing of the kind.
  _test(
    'tmux close: ✕ keeps the session on Keep it running and ends it by default',
    skip: tmuxOnly,
    (tester) async {
      addTearDown(_tmuxEnd);
      addTearDown(() => closeKeepsTmux.choose(false));
      addTearDown(() => tmuxSessionLimit.choose(5));
      await tmuxSessionLimit.choose(0);
      final failures = <String>[];
      await _launch(tester);

      // 1. Keep it running.
      await closeKeepsTmux.choose(true);
      await _localShell(tester, tmux: true);
      final kept = await theSshboxSession(tester);
      shownToasts.clear();
      await tester.tap(closeButtons().first);
      final toastSeen = await _toastSeen(
        tester,
        'Left $kept running on',
        orRecord: true,
      );
      if (!toastSeen) {
        debugPrint(
          'tmux-close: no toast; texts on screen: ${find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().toList()}',
        );
      }
      report(failures, '1', toastSeen, 'the toast says Left $kept running');
      await Future<void>.delayed(const Duration(seconds: 2));
      report(
        failures,
        '1',
        (await _tmuxNames()).contains(kept),
        'the session is still on the host',
      );
      report(
        failures,
        '1',
        closeButtons().evaluate().isEmpty,
        'and the tab is gone',
      );
      await openResume(tester);
      report(
        failures,
        '1',
        _label(kept).evaluate().isNotEmpty,
        'Resume session… lists it',
      );
      await _escape(tester);

      // 2. The default.
      await closeKeepsTmux.choose(false);
      await _localShell(tester, tmux: true);
      await _until(
        tester,
        () async => (await _sshboxNames()).length == 2,
        'a second sshbox- session',
      );
      final second = (await _sshboxNames()).firstWhere((n) => n != kept);
      await tester.tap(closeButtons().first);
      report(
        failures,
        '2',
        !await _toastSeen(tester, 'Left sshbox-'),
        'no Left … running toast',
      );
      var gone = false;
      for (var i = 0; i < 40 && !gone; i++) {
        gone = !(await _tmuxNames()).contains(second);
        if (!gone) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
      report(failures, '2', gone, 'the session ended with the tab');
      report(
        failures,
        '2',
        (await _tmuxNames()).contains(kept),
        'the one kept before is untouched',
      );
      expect(failures, isEmpty, reason: 'tmux close: ${failures.join('; ')}');
    },
  );

  // 3. The other ways to close: Ctrl+Shift+W and the pane menu's Close tab
  // keep it on Keep it running; Close and keep running keeps it on End the
  // session, and Close tab on End ends it.
  _test('tmux close: every way to close honours the setting', skip: tmuxOnly, (
    tester,
  ) async {
    addTearDown(_tmuxEnd);
    addTearDown(() => closeKeepsTmux.choose(false));
    addTearDown(() => tmuxSessionLimit.choose(5));
    await tmuxSessionLimit.choose(0);
    final failures = <String>[];
    await _launch(tester);
    final binding = IntegrationTestWidgetsFlutterBinding.instance;
    binding.shouldPropagateDevicePointerEvents = true;
    addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);

    Future<void> paneMenu(String item) async {
      final terminal = tester.getCenter(find.byType(TerminalView).first);
      await _realRightClick(tester, terminal);
      await _pick(tester, item);
    }

    Future<void> waitTabGone() => _until(
      tester,
      () => closeButtons().evaluate().isEmpty,
      'the tab to close',
    );
    Future<bool> stays(String name) async {
      await Future<void>.delayed(const Duration(seconds: 2));
      return (await _tmuxNames()).contains(name);
    }

    Future<String> open() async {
      final before = await _sshboxNames();
      await _localShell(tester, tmux: true);
      await _until(
        tester,
        () async => (await _sshboxNames()).length == before.length + 1,
        'a new sshbox- session',
      );
      return (await _sshboxNames()).firstWhere((n) => !before.contains(n));
    }

    // Keep it running: the keyboard, and the pane menu's Close tab.
    await closeKeepsTmux.choose(true);
    var name = await open();
    await _xdo(['windowfocus', '--sync', await _window()]);
    await _xdo(['key', 'ctrl+shift+w']);
    await waitTabGone();
    report(
      failures,
      '3a',
      await stays(name),
      'Ctrl+Shift+W leaves $name running on Keep it running',
    );
    name = await open();
    await paneMenu('Close tab');
    await waitTabGone();
    report(
      failures,
      '3b',
      await stays(name),
      "the pane menu's Close tab leaves $name running on Keep it running",
    );

    // End the session: Close and keep running keeps, Close tab ends.
    await closeKeepsTmux.choose(false);
    name = await open();
    await paneMenu('Close and keep running');
    await waitTabGone();
    report(
      failures,
      '3c',
      await stays(name),
      'Close and keep running keeps $name though the setting says End',
    );
    name = await open();
    await paneMenu('Close tab');
    await waitTabGone();
    await Future<void>.delayed(const Duration(seconds: 2));
    report(
      failures,
      '3d',
      !(await _tmuxNames()).contains(name),
      'Close tab ends $name on End the session',
    );
    await _xdo(['windowfocus', '--sync', await _window()]);
    name = await open();
    await _xdo(['key', 'ctrl+shift+w']);
    await waitTabGone();
    await Future<void>.delayed(const Duration(seconds: 2));
    report(
      failures,
      '3d',
      !(await _tmuxNames()).contains(name),
      'Ctrl+Shift+W ends $name on End the session',
    );
    binding.shouldPropagateDevicePointerEvents = false;
    expect(failures, isEmpty, reason: 'tmux close: ${failures.join('; ')}');
  });

  // 4 and 5. The reminder: over the limit it says so once per host per run,
  // Show them opens the list; at the limit, under it, or off it says nothing.
  _test(
    'tmux close: the reminder names the count once, and only over the limit',
    skip: tmuxOnly,
    (tester) async {
      addTearDown(_tmuxEnd);
      addTearDown(() => closeKeepsTmux.choose(false));
      addTearDown(() => tmuxSessionLimit.choose(5));
      await closeKeepsTmux.choose(false);
      final failures = <String>[];
      await _launch(tester);
      await _tmuxMake(['pre-a', 'pre-b']);

      // 5 first, so nothing has been said yet: off, then at the limit.
      LiveSession.resetReminders();
      await tmuxSessionLimit.choose(0);
      await _localShell(tester, tmux: true);
      await theSshboxSession(tester);
      report(
        failures,
        '5',
        !await _toastSeen(
          tester,
          'tmux sessions running',
          within: const Duration(seconds: 4),
        ),
        'a limit of 0 says nothing with 3 sessions',
      );
      LiveSession.resetReminders();
      await tmuxSessionLimit.choose(3);
      await _localShell(tester, tmux: true);
      await theSshboxSession(tester);
      report(
        failures,
        '5',
        !await _toastSeen(
          tester,
          'tmux sessions running',
          within: const Duration(seconds: 4),
        ),
        'a limit of 3 says nothing with 3 sessions',
      );

      // 4. Limit 2, 3 sessions: said, once.
      LiveSession.resetReminders();
      await tmuxSessionLimit.choose(2);
      await _localShell(tester, tmux: true);
      await theSshboxSession(tester);
      report(
        failures,
        '4',
        await _toastSeen(
          tester,
          'has 3 tmux sessions running',
          within: const Duration(seconds: 6),
        ),
        'a limit of 2 says "has 3 tmux sessions running"',
      );
      report(
        failures,
        '4',
        _label('Show them').evaluate().isNotEmpty,
        'with Show them',
      );
      await tester.tap(_label('Show them'));
      await _until(
        tester,
        () => _label('Resume a tmux session').evaluate().isNotEmpty,
        'Show them to open the Resume list',
      );
      await tester.pump(const Duration(milliseconds: 600));
      report(
        failures,
        '4',
        find.byType(ListTile).evaluate().length == 3,
        'the list has 3 rows (${find.byType(ListTile).evaluate().length})',
      );
      report(
        failures,
        '4',
        _label('pre-a').evaluate().isNotEmpty &&
            _label('pre-b').evaluate().isNotEmpty,
        'naming pre-a and pre-b',
      );
      await _escape(tester);
      // The same host again in this run: no second toast.
      await _closeTabs(tester);
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(_homeCard('Local shell'));
      await _until(
        tester,
        () => find.byType(TerminalView).evaluate().isNotEmpty,
        'the Local shell to open again',
      );
      report(
        failures,
        '4',
        !await _toastSeen(
          tester,
          'tmux sessions running',
          within: const Duration(seconds: 5),
        ),
        'reconnecting says nothing the second time',
      );
      await _closeTabs(tester);
      expect(failures, isEmpty, reason: 'tmux close: ${failures.join('; ')}');
    },
  );

  // 6. The Resume list's End session: Keep it leaves it, End session ends
  // that one only.
  _test(
    'tmux close: End session in the Resume list ends only the one picked',
    skip: tmuxOnly,
    (tester) async {
      addTearDown(_tmuxEnd);
      addTearDown(() => tmuxSessionLimit.choose(5));
      await tmuxSessionLimit.choose(0);
      final failures = <String>[];
      await _launch(tester);
      await localTmux.choose(on: true);
      await _closeTabs(tester);
      await _tmuxMake(['pre-a', 'pre-b', 'pre-c']);
      await openResume(tester);
      Finder endOf(String name) => find.descendant(
        of: find.ancestor(of: _label(name), matching: find.byType(ListTile)),
        matching: find.byTooltip('End session'),
      );
      final button = find.byWidgetPredicate(
        (w) => w is TuiButton && w.label.toLowerCase() == 'end session',
      );
      report(
        failures,
        '6',
        find.byType(ListTile).evaluate().length == 3,
        'three rows, each with ✕ (${endOf('pre-b').evaluate().length} on pre-b)',
      );

      // ✕ then Keep it.
      await tester.tap(endOf('pre-b'));
      await _until(
        tester,
        () => _label('Keep it').evaluate().isNotEmpty,
        'the confirm dialog',
      );
      report(
        failures,
        '6',
        _textHas('End the tmux session pre-b?').evaluate().isNotEmpty,
        'the dialog names pre-b',
      );
      await tester.tap(_label('Keep it'));
      await tester.pump(const Duration(milliseconds: 600));
      await Future<void>.delayed(const Duration(seconds: 2));
      var names = await _tmuxNames();
      report(
        failures,
        '6a',
        names.contains('pre-b') && names.length == 3,
        'Keep it leaves all three: $names',
      );
      report(
        failures,
        '6a',
        _label('Keep it').evaluate().isEmpty,
        'and the dialog is gone',
      );

      // ✕ then End session.
      await tester.tap(endOf('pre-b'));
      await _until(
        tester,
        () => button.evaluate().isNotEmpty,
        'the End session button',
      );
      await tester.tap(button);
      await tester.pump(const Duration(milliseconds: 600));
      var ended = false;
      for (var i = 0; i < 40 && !ended; i++) {
        ended = !(await _tmuxNames()).contains('pre-b');
        if (!ended) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
      names = await _tmuxNames();
      report(failures, '6b', ended, 'End session ended pre-b');
      report(
        failures,
        '6b',
        names.contains('pre-a') && names.contains('pre-c'),
        'pre-a and pre-c remain: $names',
      );
      await _until(
        tester,
        () => _label('pre-b').evaluate().isEmpty,
        'pre-b to leave the list',
      );
      report(
        failures,
        '6b',
        _label('pre-a').evaluate().isNotEmpty &&
            _label('pre-c').evaluate().isNotEmpty,
        'the list shows the other two',
      );
      await _escape(tester);
      expect(failures, isEmpty, reason: 'tmux close: ${failures.join('; ')}');
    },
  );

  // #15 and #19: a picture on the clipboard, pasted into a Local shell with
  // Ctrl+V, is copied on this machine and its path typed at the prompt, as an
  // upload's is over SSH — where it used to end in "This session cannot
  // transfer files" and type nothing. Read off the X11 clipboard by xclip,
  // as a Linux desktop without Wayland has it; copied into a folder only its
  // owner can enter, the file only its owner can read.
  //
  // On Linux the picture goes on Xvfb's clipboard with xclip, and on a Mac on
  // the pasteboard through AppleScript, then ⌘V. Off CI a Mac's pasteboard is
  // its user's own, so it is left alone there.
  _test(
    "a picture pasted into a Local shell is copied and its path typed",
    skip: _pictureSkip,
    (tester) async {
      // One transparent pixel: a real PNG, small enough to write out here.
      final png = base64.decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
        'CB0C8AAAAASUVORK5CYII=',
      );
      final picture = File('${_scratch().path}/picture.png')
        ..writeAsBytesSync(png);
      await _putPicture(picture.path);

      await _launch(tester);
      final view = await _localShell(tester);
      await _paste(tester);

      final typed = RegExp(r'(/\S*/pasted-\d{8}-\d{6}\.png)');
      String? path;
      await _until(tester, () {
        // Whole lines, rows a long path wrapped onto joined back: a Mac's
        // $TMPDIR is long enough to wrap.
        final lines = view.terminal.buffer.lines;
        final joined = <String>[];
        for (var i = 0; i < lines.length; i++) {
          final row = lines[i].getText().trimRight();
          if (lines[i].isWrapped && joined.isNotEmpty) {
            joined.last += row;
          } else {
            joined.add(row);
          }
        }
        for (final line in joined) {
          path = typed.firstMatch(line)?.group(1) ?? path;
        }
        return path != null;
      }, 'the path of the pasted picture at the prompt');

      final copy = File(path!);
      expect(copy.readAsBytesSync(), png, reason: 'not the picture pasted');
      String mode(FileSystemEntity entry) =>
          (entry.statSync().mode & 0x1ff).toRadixString(8);
      expect(mode(copy), '600', reason: 'others can read the picture');
      expect(mode(copy.parent), '700', reason: 'others can enter its folder');
      await _closeTabs(tester);
    },
  );

  // #67: a pasted picture's path goes in as a paste where the program asked
  // for bracketed paste, which is what Claude Code turns into [Image #N],
  // and typed where it did not: ESC[200~<path> ESC[201~, one space inside,
  // or <path> and a space.
  _test(
    'a pasted picture\'s path is bracketed when the program asks for it',
    skip: _pictureSkip,
    (tester) async {
      final png = base64.decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
        'CB0C8AAAAASUVORK5CYII=',
      );
      final picture = File('${_scratch().path}/picture.png')
        ..writeAsBytesSync(png);
      await _putPicture(picture.path);

      await _launch(tester);
      final view = await _localShell(tester);
      final pasted = RegExp(r'/\S*/pasted-\d{8}-\d{6}[^ \x1b]*\.png');
      for (final bracketed in [true, false]) {
        final got = await _record(tester, view, bracketed: bracketed);
        await _paste(tester);
        final bytes = await got.bytes('the pasted picture\'s path');
        final path = pasted.firstMatch(bytes)?.group(0);
        expect(
          path,
          isNotNull,
          reason: 'no picture path in ${jsonEncode(bytes)}',
        );
        expect(
          bytes,
          bracketed ? '\x1b[200~$path \x1b[201~' : '$path ',
          reason: bracketed ? 'not sent as a paste' : 'not typed as it was',
        );
        expect(File(path!).readAsBytesSync(), png);
      }
      await _closeTabs(tester);
    },
  );

  // #67: a file dragged from the desktop onto a Local shell pastes its own
  // path, escaped as iTerm2 escapes one — a backslash before every character
  // a shell reads — bracketed where the program asked for it, typed with a
  // space where it did not. A folder, here on this machine, is pasted the
  // same way; only a shell elsewhere refuses one, being unable to upload it.
  //
  // The drag is a real X drag-and-drop: a small GTK window offers the file,
  // and xdotool presses on it, moves onto Jeansh's terminal and lets go.
  _test(
    'a file or folder dropped on a Local shell pastes its escaped path',
    skip: !(Platform.isLinux || Platform.isMacOS)
        ? 'the drag is a real drag: X with xdotool and a GTK window, or a '
              "Mac's with CoreGraphics and an AppKit source"
        : Platform.environment['CI'] != 'true'
        ? "off CI it would drag with the user's own pointer"
        : null,
    (tester) async {
      final dir = _scratch();
      final file = File("${dir.path}/it's a shot (1).png")
        ..writeAsStringSync('png');
      final folder = Directory('${dir.path}/a folder')..createSync();
      String escaped(String path) => path.replaceAllMapped(
        RegExp(r'[^A-Za-z0-9._/-]'),
        (m) => '\\${m[0]}',
      );
      // Written out literally rather than through [escaped], so a change to
      // the rule the app and this test share cannot pass unnoticed.
      expect(escaped(file.path), endsWith(r"/it\'s\ a\ shot\ \(1\).png"));

      await _launch(tester);
      final view = await _localShell(tester);
      for (final (dropped, bracketed) in [
        (file.path, true),
        (folder.path, false),
      ]) {
        final got = await _record(tester, view, bracketed: bracketed);
        await _drag(tester, dropped, dir);
        final want = escaped(dropped);
        expect(
          await got.bytes(
            'the dropped path',
            length: bracketed ? want.length + 13 : want.length + 1,
          ),
          bracketed ? '\x1b[200~$want \x1b[201~' : '$want ',
        );
      }
      expect(find.textContaining('cannot be uploaded'), findsNothing);
      await _closeTabs(tester);
    },
  );

  // #146: files dropped from the file manager on a desktop chat. A picture
  // becomes a card above the box and its [Image #1] in it; since #217 a
  // folder, or a file that is no picture, dropped with it goes in as its
  // path on this machine instead of being refused. A real X drag, as the
  // terminal's above.
  _test(
    'a picture dropped on a chat becomes a card, a folder goes in as a path',
    skip: !Platform.isLinux
        ? 'the drag is a real X drag, made with xdotool and a GTK window'
        : Platform.environment['CI'] != 'true'
        ? "off CI it would drag with the user's own pointer"
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      final dir = _scratch();
      // A 1x1 PNG.
      final picture = File('${dir.path}/e2e-drop.png')
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8Dw'
            'HwAFBQIAX8jx0gAAAABJRU5ErkJggg==',
          ),
        );
      final folder = Directory('${dir.path}/e2e-folder')..createSync();
      final notes = File('${dir.path}/e2e-notes.txt')..writeAsStringSync('x');
      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Chat with Claude'));
      await _until(
        tester,
        () => _composer.evaluate().isNotEmpty,
        'the chat tab to open, its version check passed',
      );
      final cards = find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').startsWith('Remove '),
      );

      await _drag(tester, picture.path, dir, more: [folder.path]);
      await _until(
        tester,
        () => find.text('[Image #1] e2e-drop.png').evaluate().isNotEmpty,
        "the picture's card",
      );
      expect(cards, findsOneWidget, reason: 'one card, for the picture alone');
      String box() => tester.widget<TextField>(_composer).controller!.text;
      await _until(
        tester,
        () => box() == '[Image #1] ${folder.path} ',
        "the picture's token, then the folder's own path",
      );
      expect(find.textContaining('is not a picture'), findsNothing);
      await _shot(tester, 'desktop-chat-dropped-picture');

      await _drag(tester, notes.path, dir);
      await _until(
        tester,
        () => box() == '[Image #1] ${folder.path} ${notes.path} ',
        'the text file as a path after the folder',
      );
      expect(cards, findsOneWidget);
      await _closeTabs(tester);
    },
  );

  // #217: any file dragged into a chat goes in as a path. A Local shell's is
  // the file's own, nothing copied, with a space after; a picture is still a
  // card. A real X drag, as the terminal's and the picture's above.
  _test(
    'a file dropped on a Local shell chat goes in as its path',
    skip: !Platform.isLinux
        ? 'the drag is a real X drag, made with xdotool and a GTK window'
        : Platform.environment['CI'] != 'true'
        ? "off CI it would drag with the user's own pointer"
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      final dir = _scratch();
      final first = File('${dir.path}/e2e-first.txt')..writeAsStringSync('1');
      final second = File('${dir.path}/e2e-second.txt')..writeAsStringSync('2');
      final picture = File('${dir.path}/e2e-drop.png')
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8Dw'
            'HwAFBQIAX8jx0gAAAABJRU5ErkJggg==',
          ),
        );
      await _launch(tester);
      await _chatAnswered(tester);
      String box() => tester.widget<TextField>(_composer).controller!.text;
      // The message sent has emptied the box.
      expect(box(), '');

      await _drag(tester, first.path, dir);
      await _until(
        tester,
        () => box() == '${first.path} ',
        "the first file's own path and a space in the box",
      );
      await _drag(tester, second.path, dir);
      await _until(
        tester,
        () => box() == '${first.path} ${second.path} ',
        'the second path after the first',
      );
      debugPrint('STEP 1 PASS: the box holds "${box()}"');

      await _drag(tester, picture.path, dir);
      await _until(
        tester,
        () => find.text('[Image #1] e2e-drop.png').evaluate().isNotEmpty,
        "the picture's card",
      );
      expect(box(), contains('[Image #1]'));
      expect(box(), isNot(contains('e2e-drop.png')));
      debugPrint('STEP 2 PASS: a picture card, not a path: "${box()}"');
      await _closeTabs(tester);
    },
  );

  // #102, over SSH from Windows: a file dragged from Explorer onto an SSH tab
  // is uploaded (it shows in Transfers) and its path typed at the prompt.
  // The host is OpenSSH's server on the runner itself, its user throwaway.
  _test(
    'a file dropped on an SSH tab is uploaded, shows in Transfers, and its '
    'path is typed',
    skip: _winSshSkip,
    (tester) async {
      final view = await _winSshTab(tester);
      final dir = _scratch();
      final name = 'e2e-drop-$pid.txt';
      final file = File('${dir.path}/$name')
        ..writeAsStringSync('uploaded by the e2e');
      final before = transfers.items.length;
      await _drag(tester, file.path, dir);
      await _until(
        tester,
        () =>
            transfers.items.length > before &&
            transfers.items.every((t) => t.state != TransferState.running),
        'the upload to finish',
        timeout: const Duration(seconds: 40),
      );
      final mine = transfers.items
          .take(transfers.items.length - before)
          .toList();
      expect(mine, hasLength(1), reason: 'one transfer for the one file');
      expect(mine.single.name, endsWith(name));
      expect(mine.single.state, TransferState.done);
      // The drop's name carried its folder on Windows, so anything between
      // the clock prefix and the file's own name is allowed.
      final typed = RegExp('/tmp/\\S*${RegExp.escape(name)}');
      debugPrint('WINSSH the transfer is named ${mine.single.name}');
      try {
        await _until(
          tester,
          () => typed.hasMatch(_text(view).join()),
          'the uploaded path typed at the prompt',
          timeout: const Duration(seconds: 15),
        );
      } on TestFailure {
        debugPrint('WINSSH the terminal reads: ${_text(view).join(" | ")}');
        debugPrint(
          'WINSSH C:/tmp holds: '
          '${Directory("C:/tmp").listSync(recursive: true).map((e) => e.path).join(", ")}',
        );
        rethrow;
      }
      final remote = typed.firstMatch(_text(view).join())!.group(0)!;
      final held = Directory('C:/tmp')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith(name))
          .toList();
      expect(held, hasLength(1), reason: 'the file at $remote');
      expect(held.single.readAsStringSync(), 'uploaded by the e2e');
      debugPrint('WINSSH PASS: dropped file uploaded to $remote');
      await _closeTabs(tester);
    },
  );

  // #102, over SSH from Windows: Ctrl+V of a picture in an SSH tab uploads it
  // and types its path.
  _test(
    'a picture pasted into an SSH tab is uploaded and its path typed',
    skip: _winSshSkip,
    (tester) async {
      final png = base64.decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
        'CB0C8AAAAASUVORK5CYII=',
      );
      final picture = File('${_scratch().path}/picture.png')
        ..writeAsBytesSync(png);
      await _putPicture(picture.path);
      final view = await _winSshTab(tester);
      final before = transfers.items.length;
      await _paste(tester);
      await _until(
        tester,
        () =>
            transfers.items.length > before &&
            transfers.items.every((t) => t.state != TransferState.running),
        'the picture upload to finish',
        timeout: const Duration(seconds: 40),
      );
      final mine = transfers.items
          .take(transfers.items.length - before)
          .toList();
      expect(mine, hasLength(1));
      expect(mine.single.state, TransferState.done);
      final typed = RegExp(r'/tmp/\S*pasted-\d{8}-\d{6}\.png');
      await _until(
        tester,
        () => typed.hasMatch(_text(view).join()),
        'the picture path typed at the prompt',
      );
      final remote = typed.firstMatch(_text(view).join())!.group(0)!;
      // The clipboard hands the picture over as a bitmap, which the app
      // writes out as a PNG of its own: a PNG, not these very bytes.
      final held = File('C:$remote').readAsBytesSync();
      expect(held.take(8).toList(), png.take(8).toList());
      debugPrint('WINSSH PASS: pasted picture uploaded to $remote');
      await _closeTabs(tester);
    },
  );

  // #102, over SSH from Windows: where the program asked for bracketed paste,
  // as Claude Code does, the picture's path goes in as a paste, which Claude
  // Code turns into [Image #N]. The stand-in is a PowerShell script on the
  // host that asks for it and writes down every key it reads.
  _test(
    'a pasted picture\'s path is bracketed in an SSH tab when the program '
    'asks for it',
    skip: _winSshSkip,
    (tester) async {
      final png = base64.decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
        'CB0C8AAAAASUVORK5CYII=',
      );
      final dir = _scratch();
      final picture = File('${dir.path}/picture.png')..writeAsBytesSync(png);
      await _putPicture(picture.path);
      final view = await _winSshTab(tester);
      // Where the throwaway user can read and write, as C:/tmp is.
      final shared = Directory('C:/tmp').createTempSync('rec-');
      addTearDown(() => shared.deleteSync(recursive: true));
      final ready = File('${shared.path}/ready');
      final got = File('${shared.path}/got');
      final stop = File('${shared.path}/stop');
      final script = File('${shared.path}/record.ps1')
        ..writeAsStringSync(
          r'$e = [char]27; [Console]::Write("$e[?2004h")'
          '\n'
          "New-Item '${ready.path}' | Out-Null\n"
          r"$got = ''"
          '\n'
          "while (-not (Test-Path '${stop.path}')) {\n"
          '  if ([Console]::KeyAvailable) {\n'
          r'    $k = [Console]::ReadKey($true)'
          '\n'
          r'    $got += $k.KeyChar'
          '\n'
          "    [IO.File]::WriteAllText('${got.path}', \$got)\n"
          '  } else { Start-Sleep -Milliseconds 50 }\n'
          '}\n'
          r'[Console]::Write("$e[?2004l")'
          '\n',
        );
      _run(
        view,
        'powershell -NoProfile -ExecutionPolicy Bypass -File "${script.path}"',
      );
      try {
        await _until(
          tester,
          ready.existsSync,
          'the stand-in to start reading',
          timeout: const Duration(seconds: 40),
        );
      } on TestFailure {
        debugPrint('WINSSH the terminal reads: ${_text(view).join(" | ")}');
        rethrow;
      }
      await tester.pump(const Duration(milliseconds: 500));
      expect(view.terminal.bracketedPasteMode, isTrue);
      // What the app sends the host, taken off the terminal itself: what the
      // host's console then makes of it is not the app's.
      final sent = StringBuffer();
      final before = view.terminal.onOutput;
      view.terminal.onOutput = (data) {
        sent.write(data);
        before?.call(data);
      };
      addTearDown(() => view.terminal.onOutput = before);
      await _paste(tester);
      final pasted = RegExp(
        r'\x1b\[200~(/tmp/\S*pasted-\d{8}-\d{6}\.png) \x1b\[201~',
      );
      try {
        await _until(
          tester,
          () => pasted.hasMatch(sent.toString()),
          'the pasted picture\'s path, bracketed, sent to the host',
          timeout: const Duration(seconds: 40),
        );
      } on TestFailure {
        debugPrint('WINSSH the app sent ${jsonEncode(sent.toString())}');
        rethrow;
      }
      stop.createSync();
      String read() => got.existsSync() ? got.readAsStringSync() : '';
      debugPrint(
        'WINSSH PASS: the app sent ${jsonEncode(sent.toString())}; the '
        "stand-in's console gave it ${jsonEncode(read())}",
      );
      await _closeTabs(tester);
    },
  );

  // #433, on a desktop: with the app lock on and "Lock after leaving the app"
  // at Immediately, minimizing the window and bringing it back shows the lock
  // screen; while it shows, Ctrl+, (Settings), Ctrl+Shift+W (close) and
  // Ctrl+Shift+N (new window) do nothing; the PIN typed with real keys opens
  // the app again, where Ctrl+, opens Settings. Under openbox, which the
  // test starts for itself: a window cannot be minimized without a manager.
  _test(
    'the app lock: leaving the app locks it, and no chord acts while it is '
    'locked',
    skip: !Platform.isLinux
        ? 'real X keys and a window manager'
        : Process.runSync('sh', ['-c', 'command -v openbox']).exitCode != 0
        ? 'minimizing wants a window manager, and openbox is not installed'
        : null,
    (tester) async {
      await _launch(tester);
      final id = await _window();
      final wm = await Process.start('openbox', []);
      addTearDown(wm.kill);
      await _windowManagerReady(tester);

      await appLock.enable('1234');
      addTearDown(() async {
        if (appLock.enabled) await appLock.disable('1234');
      });
      expect(appLock.locked, isFalse, reason: 'turning it on locks nothing');
      final lockScreen = find.byKey(const ValueKey('app-lock-screen'));
      expect(lockScreen, findsNothing);

      // Leave the app, and come back.
      await _xdo(['windowminimize', id]);
      await tester.pump(const Duration(seconds: 2));
      await _xdo(['windowactivate', id]);
      await _until(
        tester,
        () => lockScreen.evaluate().isNotEmpty,
        'the lock screen after the window came back',
        timeout: const Duration(seconds: 20),
      );
      debugPrint('LOCK PASS: minimize and restore locked the app');

      // Locked: no chord acts.
      final views = ui.PlatformDispatcher.instance.views.length;
      for (final chord in ['ctrl+comma', 'ctrl+shift+w', 'ctrl+shift+n']) {
        await _xdo(['windowfocus', '--sync', id]);
        await _xdo(['key', '--clearmodifiers', chord]);
        await tester.pump(const Duration(seconds: 2));
        expect(
          lockScreen,
          findsOneWidget,
          reason: '$chord went round the lock',
        );
        // Offstage counts: the app under the lock is kept, hidden.
        expect(
          find.byType(SettingsPage, skipOffstage: false),
          findsNothing,
          reason: chord,
        );
        expect(
          ui.PlatformDispatcher.instance.views.length,
          views,
          reason: '$chord opened or closed a window',
        );
      }
      debugPrint('LOCK PASS: no chord acted while locked');

      // The PIN, typed.
      final pinField = find.descendant(
        of: lockScreen,
        matching: find.byType(TextField),
      );
      await tester.tap(pinField.first);
      await tester.pump(const Duration(milliseconds: 500));
      await _xdo(['windowfocus', '--sync', id]);
      await _xdo(['type', '--delay', '60', '1234']);
      await tester.pump(const Duration(milliseconds: 500));
      debugPrint(
        'LOCK the field holds ${tester.widget<TextField>(pinField.first).controller?.text.length} characters',
      );
      await _xdo(['key', '--clearmodifiers', 'Return']);
      await tester.pump(const Duration(seconds: 2));
      if (appLock.locked) {
        debugPrint('LOCK Return did not unlock; tapping Unlock');
        await tester.tap(_label('Unlock'));
      }
      await _until(
        tester,
        () => lockScreen.evaluate().isEmpty && !appLock.locked,
        'the PIN to open the app',
      );
      // Unlocked, the same chord does its work.
      await _xdo(['windowfocus', '--sync', id]);
      await _xdo(['key', '--clearmodifiers', 'ctrl+comma']);
      await _until(
        tester,
        () => find.byType(SettingsPage).evaluate().isNotEmpty,
        'Ctrl+, to open Settings once unlocked',
      );
      debugPrint('LOCK PASS: unlocked by the typed PIN, Ctrl+, opens Settings');
    },
  );

  // #433, on a Mac: with the app lock on, clicking another app covers Jeansh
  // with its name alone (key app-lock-cover) and coming back takes it off;
  // with "Hide content" off there is no cover. The other app is Finder,
  // brought to the front through System Events, and Jeansh brought back the
  // same way.
  _test(
    'the app lock cover: another app in front covers it, hide off covers '
    'nothing',
    skip: Platform.isMacOS
        ? null
        : 'the cover is what a Mac shows as it is left',
    (tester) async {
      Future<void> osa(String script) async {
        final r = await Process.run('osascript', ['-e', script]);
        expect(r.exitCode, 0, reason: 'osascript: ${r.stderr}');
      }

      await _launch(tester);
      await appLock.enable('1234');
      addTearDown(() async {
        await appLock.setHideContent(true);
        if (appLock.enabled) await appLock.disable('1234');
      });
      final cover = find.byKey(const ValueKey('app-lock-cover'));
      expect(cover, findsNothing);

      Future<void> front(String app) => osa(
        'tell application "System Events" to set frontmost of process '
        '"$app" to true',
      );

      // Another app in front: covered.
      await osa('tell application "Finder" to activate');
      await _until(
        tester,
        () => cover.evaluate().isNotEmpty,
        'the cover once Finder is in front',
        timeout: const Duration(seconds: 20),
      );
      debugPrint('COVER PASS: Finder in front covers the app');

      // Back: gone.
      await front('Jeansh');
      await _until(
        tester,
        () => cover.evaluate().isEmpty,
        'the cover to go when Jeansh is back in front',
        timeout: const Duration(seconds: 20),
      );
      debugPrint('COVER PASS: back in front, the cover goes');

      // Hide content off: nothing covers it.
      await appLock.setHideContent(false);
      await osa('tell application "Finder" to activate');
      await tester.pump(const Duration(seconds: 4));
      expect(cover, findsNothing, reason: 'hide off, yet a cover');
      await front('Jeansh');
      await tester.pump(const Duration(seconds: 1));
      debugPrint('COVER PASS: hide off, no cover');
    },
  );

  // #432: a program on the host writing to the clipboard (OSC 52) asks first.
  // Ask, the default, names the host and the size and never the text, and the
  // clipboard is untouched until Allow; Deny keeps what was there; "Always for
  // this host" makes the next copy silent; Never shows no dialog at all.
  _test(
    'a program\'s clipboard write asks first, and the answer decides',
    skip: Platform.isLinux ? null : 'the Local shell here is a POSIX one',
    (tester) async {
      Future<void> reset() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('sshbox.terminal.clipboardWriteHosts');
        await prefs.remove('sshbox.terminal.clipboardWrite');
        await clipboardWrite.load();
      }

      await reset();
      addTearDown(reset);
      expect(clipboardWrite.value, ClipboardWrite.ask, reason: 'the default');

      await _launch(tester);
      final view = await _localShell(tester);
      Future<String?> clip() async =>
          (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      Future<void> put(String text) =>
          Clipboard.setData(ClipboardData(text: text));
      void copy(String text) =>
          _run(view, "printf '\\033]52;c;%s\\a' \"\$(printf $text | base64)\"");
      final dialog = find.ancestor(
        of: _textHas('Copy to the clipboard?'),
        matching: find.byType(TuiDialog),
      );
      Future<void> asked(String size) => _until(
        tester,
        () => _textHas('Copy to the clipboard?').evaluate().isNotEmpty,
        'the question before the copy of $size',
      );

      // Allow.
      await put('before');
      copy('hello');
      await asked('5 bytes');
      expect(
        find.descendant(of: dialog, matching: _textHas('5 bytes')),
        findsWidgets,
        reason: 'the size',
      );
      expect(
        find.descendant(of: dialog, matching: _textHas('Local shell')),
        findsWidgets,
        reason: 'the host',
      );
      expect(
        find.descendant(of: dialog, matching: _textHas('hello')),
        findsNothing,
        reason: 'never the text',
      );
      await tester.pump(const Duration(seconds: 1));
      expect(await clip(), 'before', reason: 'untouched until Allow');
      await tester.tap(_label('Allow'));
      await _until(
        tester,
        () => _textHas('Copy to the clipboard?').evaluate().isEmpty,
        'the dialog to go',
      );
      await tester.runAsync(() async {
        for (var i = 0; i < 50 && await clip() != 'hello'; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(await clip(), 'hello', reason: 'Allow copies');

      // Deny.
      await put('before');
      copy('second');
      await asked('second');
      await tester.tap(_label('Deny'));
      await tester.pump(const Duration(seconds: 2));
      expect(_textHas('Copy to the clipboard?'), findsNothing);
      expect(await clip(), 'before', reason: 'Deny keeps the old value');

      // Always for this host: this copy goes, and the next asks nothing.
      copy('third');
      await asked('third');
      await tester.tap(_label('Always for this host'));
      await tester.runAsync(() async {
        for (var i = 0; i < 50 && await clip() != 'third'; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(await clip(), 'third');
      expect(clipboardWrite.trustedHosts, isNotEmpty);
      await put('before');
      copy('fourth');
      await tester.runAsync(() async {
        for (var i = 0; i < 50 && await clip() != 'fourth'; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(await clip(), 'fourth', reason: 'the trusted host copies');
      await tester.pump(const Duration(seconds: 1));
      expect(_textHas('Copy to the clipboard?'), findsNothing);

      // Never: no dialog, no copy, whatever was trusted.
      await clipboardWrite.choose(ClipboardWrite.never);
      await put('before');
      copy('fifth');
      await tester.pump(const Duration(seconds: 3));
      expect(_textHas('Copy to the clipboard?'), findsNothing);
      expect(await clip(), 'before', reason: 'Never copies nothing');
      debugPrint('CLIP PASS: ask, allow, deny, always, never');
      await _closeTabs(tester);
    },
  );

  // #435: keyboard-interactive. The server asks for the password, which the
  // host has saved and answers, then for a verification code, which the
  // person types into a Sign in sheet that shows it as typed.
  _test(
    'keyboard-interactive: the code is asked at a Sign in sheet, typed, and a '
    'shell opens that runs a command',
    skip: _twoFaSkip,
    (tester) async {
      final code = Platform.environment['SSH_2FA_CODE']!;
      final password = Platform.environment['SSH_2FA_PASSWORD']!;
      await _twoFaConnect(tester);
      expect(
        find.descendant(
          of: find.byType(AuthPromptForm),
          matching: _said('Verification code'),
        ),
        findsWidgets,
        reason: 'the question the sheet asks',
      );
      expect(
        find.descendant(
          of: find.byType(AuthPromptForm),
          matching: _said('Password'),
        ),
        findsNothing,
        reason: 'the saved password answered its own round',
      );
      expect(_signInField, findsOneWidget);
      expect(
        tester.widget<TextField>(_signInField).obscureText,
        isFalse,
        reason: 'a code is shown as it is typed',
      );
      await _xType(tester, code);
      TerminalView? view() => find
          .byType(TerminalView)
          .evaluate()
          .map((e) => e.widget as TerminalView)
          .where((v) => v.focusNode?.hasFocus ?? false)
          .firstOrNull;
      await _until(
        tester,
        () {
          final shown = view();
          return shown != null && _text(shown).isNotEmpty;
        },
        'the shell after the code',
        timeout: const Duration(seconds: 40),
      );
      _run(view()!, r'echo twofa-$((6*7))');
      await _until(
        tester,
        () => _text(view()!).any((l) => l.trim() == 'twofa-42'),
        'the command to run in the signed-in shell',
      );
      // Neither the code nor the password is kept anywhere the app writes.
      expect(appLog.current, isNot(contains(code)));
      expect(appLog.current, isNot(contains(password)));
      final secrets = KeystoreSecretStore();
      for (final key in SecretKeys.allFor('e2e-2fa')) {
        expect(await secrets.read(key), isNot(code), reason: key);
      }
      debugPrint('2FA PASS: signed in with a typed code, a command ran');
      await _closeTabs(tester);
    },
  );

  // #432: a new tmux host records nothing of its panes unless asked to. The
  // editor shows "Keep a record of each pane" off, saying the record holds
  // what the pane shows for up to 7 days; the host, after the shell runs, has
  // no record file; and the same host saved with the switch on has one.
  // The host is the job's own sshd, its user throwaway; the record is looked
  // for as that user's, through sudo.
  _test(
    'a new tmux host keeps no pane record unless it is switched on',
    skip: !Platform.isLinux
        ? 'the host is the Linux job\'s own sshd'
        : Platform.environment['CI'] != 'true' ||
              (Platform.environment['SSH_USER'] ?? '').isEmpty ||
              (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
        ? "needs the job's own sshd and its throwaway user"
        : null,
    (tester) async {
      final user = Platform.environment['SSH_USER']!;
      final password = Platform.environment['SSH_PASSWORD']!;
      final records = '/home/$user/.local/state/jeansh/records';
      Future<bool> recorded() async =>
          (await Process.run('sudo', ['-n', 'test', '-e', records])).exitCode ==
          0;
      Future<void> forget() => Process.run('sudo', [
        '-n',
        'rm',
        '-rf',
        '/home/$user/.local/state/jeansh',
      ]);
      await forget();
      addTearDown(forget);

      await _launch(tester);
      await _closeTabs(tester);

      // Saves a host through the editor; [record] taps the record switch.
      Future<void> saveHost(String label, {required bool record}) async {
        await tester.tap(_label('Add'));
        await tester.pump(const Duration(milliseconds: 600));
        await _pick(tester, 'Host');
        final plain = find.byWidgetPredicate(
          (w) => w is EditableText && !w.obscureText,
        );
        await _until(
          tester,
          () => plain.evaluate().length >= 4,
          'the host editor\'s fields',
        );
        await tester.enterText(plain.at(0), label);
        await tester.enterText(plain.at(1), '127.0.0.1');
        await tester.enterText(plain.at(3), user);
        final hidden = find.byWidgetPredicate(
          (w) => w is EditableText && w.obscureText,
        );
        await tester.ensureVisible(hidden.first);
        await tester.enterText(hidden.first, password);
        final recordSwitch = find.byWidgetPredicate(
          (w) => w is TuiSwitch && w.label == 'Keep a record of each pane',
        );
        final tmuxSwitch = find.byWidgetPredicate(
          (w) => w is TuiSwitch && w.label == 'Use tmux',
        );
        await _until(
          tester,
          () => tmuxSwitch.evaluate().isNotEmpty,
          'the Use tmux switch',
        );
        // tmux off by default: turn it on, and the record's switch follows.
        for (var i = 0; i < 4 && recordSwitch.evaluate().isEmpty; i++) {
          await _tapSwitch(tester, tmuxSwitch);
        }
        debugPrint(
          'REC switches: ${find.byType(TuiSwitch).evaluate().map((e) => "${(e.widget as TuiSwitch).label}=${(e.widget as TuiSwitch).value}").join(" | ")}',
        );
        await tester.ensureVisible(recordSwitch);
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          tester.widget<TuiSwitch>(recordSwitch).value,
          isFalse,
          reason: 'a new host records its panes by default',
        );
        expect(
          tester.widget<TuiSwitch>(recordSwitch).hint,
          contains('7 days'),
          reason: 'the hint says how long the record is kept',
        );
        if (record) {
          await _tapSwitch(tester, recordSwitch);
          expect(tester.widget<TuiSwitch>(recordSwitch).value, isTrue);
        }
        await tester.tap(_label('Save'));
        await _until(
          tester,
          () => _label(label).evaluate().isNotEmpty,
          'the saved host to be on Home',
        );
      }

      Future<void> connectAndRun(String label, String marker) async {
        await tester.tap(_homeCard(label));
        await _until(
          tester,
          () {
            if (_label('Trust').evaluate().isNotEmpty) {
              tester.tap(_label('Trust'));
            }
            return find
                .byType(TerminalView)
                .evaluate()
                .map((e) => e.widget as TerminalView)
                .any((v) => v.focusNode?.hasFocus ?? false);
          },
          'the tmux tab to open',
          timeout: const Duration(seconds: 60),
        );
        final view = find
            .byType(TerminalView)
            .evaluate()
            .map((e) => e.widget as TerminalView)
            .firstWhere((v) => v.focusNode?.hasFocus ?? false);
        await _until(
          tester,
          () => _text(view).isNotEmpty,
          'the tmux shell to draw',
          timeout: const Duration(seconds: 40),
        );
        await tester.pump(const Duration(seconds: 3));
        _run(view, 'echo $marker');
        await _until(
          tester,
          () => _text(view).any((l) => l.trim() == marker),
          'the command to run in tmux',
        );
        await tester.pump(const Duration(seconds: 3));
      }

      // Off, the default: nothing is written on the host.
      await saveHost('rec-off', record: false);
      await connectAndRun('rec-off', 'recoff-ok');
      expect(await recorded(), isFalse, reason: 'a record was written');
      await _closeTabs(tester);

      // On: the same host, switched on, writes one.
      await saveHost('rec-on', record: true);
      await connectAndRun('rec-on', 'recon-ok');
      await _until(
        tester,
        () async => await recorded(),
        'the pane record to appear on the host',
      );
      debugPrint('REC PASS: off writes nothing, on writes a record');
      await _closeTabs(tester);
    },
  );

  // #435: a wrong code is refused: the sheet asks again or the sign-in is
  // rejected, and in neither case is there a shell; Cancel then ends it
  // with "Sign-in cancelled." and no tab.
  _test(
    'keyboard-interactive: a wrong code opens no shell and Cancel gives up',
    skip: _twoFaSkip,
    (tester) async {
      await _twoFaConnect(tester);
      await _xType(tester, '00000000');
      final rejected = _said('Authentication rejected');
      await _until(
        tester,
        () =>
            rejected.evaluate().isNotEmpty ||
            (find.byType(AuthPromptForm).evaluate().isNotEmpty &&
                tester
                    .widget<TextField>(_signInField)
                    .controller!
                    .text
                    .isEmpty),
        'the wrong code to be refused',
        timeout: const Duration(seconds: 40),
      );
      expect(_signInHasTerminal, isFalse, reason: 'a wrong code got a shell');
      if (find.byType(AuthPromptForm).evaluate().isNotEmpty) {
        debugPrint('2FA the sheet asked again after the wrong code');
        debugPrint('2FA Cancel buttons: ${_signInCancel.evaluate().length}');
        await tester.tap(_signInCancel.first);
        await tester.pump(const Duration(milliseconds: 500));
        await _until(
          tester,
          () => _said('Sign-in cancelled').evaluate().isNotEmpty,
          'Sign-in cancelled.',
        );
      } else {
        debugPrint('2FA the sign-in was rejected after the wrong code');
      }
      expect(_signInHasTerminal, isFalse, reason: 'a shell opened');
      debugPrint('2FA PASS: a wrong code opened no shell');
      await _closeTabs(tester);
    },
  );

  // #435: Cancel on the first question ends the sign-in at once.
  _test(
    'keyboard-interactive: Cancel at the sheet says Sign-in cancelled and opens '
    'no tab',
    skip: _twoFaSkip,
    (tester) async {
      await _twoFaConnect(tester);
      debugPrint('2FA Cancel buttons: ${_signInCancel.evaluate().length}');
      // One Cancel ends the sign-in. A sheet still in its closing animation
      // is the same one; a server that asks again makes a new one.
      final first = find
          .byType(AuthPromptForm)
          .evaluate()
          .map((e) => identityHashCode(e.widget))
          .toSet();
      await tester.tap(_signInCancel.first);
      final later = <int>{};
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(milliseconds: 500));
        later.addAll(
          find
              .byType(AuthPromptForm)
              .evaluate()
              .map((e) => identityHashCode(e.widget)),
        );
      }
      final again = later.difference(first);
      debugPrint('2FA new sheets after the one Cancel: ${again.length}');
      expect(
        again,
        isEmpty,
        reason: 'one Cancel ends the sign-in; the sheet came back',
      );
      expect(find.byType(AuthPromptForm), findsNothing);
      await _until(
        tester,
        () => _said('Sign-in cancelled').evaluate().isNotEmpty,
        'Sign-in cancelled.',
      );
      expect(_signInHasTerminal, isFalse, reason: 'a tab opened');
      debugPrint('2FA PASS: Cancel gave up, no tab');
      await _closeTabs(tester);
    },
  );

  // #217, over SSH: the file is uploaded first, shows in Transfers, and the
  // box gets its path on the host; a folder cannot be uploaded and says so.
  // The host is the job's own sshd (e2e.yml), its user throwaway, with a
  // stand-in Claude in that user's home for chat's version check.
  _test(
    'a file dropped on an SSH host chat is uploaded, a folder refused',
    skip: !Platform.isLinux
        ? 'the drag is a real X drag, made with xdotool and a GTK window'
        : Platform.environment['CI'] != 'true' ||
              (Platform.environment['SSH_USER'] ?? '').isEmpty ||
              (Platform.environment['SSH_PASSWORD'] ?? '').isEmpty
        ? "needs the job's own sshd and its throwaway user"
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      final user = Platform.environment['SSH_USER']!;
      final password = Platform.environment['SSH_PASSWORD']!;
      // The stand-in in the sshd user's home; `sudo -u` because that user is
      // not this one. Removed after.
      final bin = '/home/$user/.local/bin/claude';
      Future<void> sudo(List<String> args, {String? stdin}) async {
        final p = await Process.start('sudo', args);
        if (stdin != null) p.stdin.write(stdin);
        await p.stdin.close();
        await p.stdout.drain<void>();
        expect(await p.exitCode, 0, reason: 'sudo $args');
      }

      await sudo(['-u', user, 'mkdir', '-p', '/home/$user/.local/bin']);
      await sudo(['-u', user, 'tee', bin], stdin: _standInClaude);
      await sudo(['chmod', '755', bin]);
      final remoteName = 'e2e-drop-$pid.txt';
      addTearDown(() async {
        // The upload is named with a clock prefix, so two files of one name
        // cannot overwrite each other at /tmp.
        await sudo(['sh', '-c', 'rm -f /tmp/*-$remoteName']);
        await sudo(['rm', '-f', bin]);
        await sudo(['rm', '-rf', '/home/$user/.claude']);
      });

      final secrets = KeystoreSecretStore();
      final hosts = HostRepository(secrets);
      const id = 'e2e-ssh-drop';
      // A locked keyring waits for a prompt nobody sees: say so, not hang.
      await secrets
          .write(SecretKeys.password(id), password)
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () => fail('the keyring never took the password'),
          );
      await hosts.upsert(
        HostProfile(
          id: id,
          label: 'e2e sshd',
          host: '127.0.0.1',
          username: user,
        ),
      );
      addTearDown(() => hosts.delete(id));

      final dir = _scratch();
      final file = File('${dir.path}/$remoteName')
        ..writeAsStringSync('uploaded by the e2e');
      final folder = Directory('${dir.path}/e2e-folder')..createSync();

      await _launch(tester);
      await _closeTabs(tester);
      await tester.tap(_homeCard('e2e sshd'));
      // The first connection of a run asks to trust the host key; one after
      // an earlier test of the shard finds it already trusted.
      await _until(
        tester,
        () {
          if (_label('Trust').evaluate().isNotEmpty) {
            tester.tap(_label('Trust'));
            return false;
          }
          return find.byTooltip('Chat with Claude').evaluate().isNotEmpty;
        },
        'the SSH tab, connected',
        timeout: const Duration(seconds: 60),
      );
      await tester.tap(find.byTooltip('Chat with Claude'));
      await _until(
        tester,
        () => _composer.evaluate().isNotEmpty,
        'the chat tab to open, its version check passed',
        timeout: const Duration(seconds: 40),
      );
      String box() => tester.widget<TextField>(_composer).controller!.text;

      final before = transfers.items.length;
      await _drag(tester, file.path, dir);
      await _until(
        tester,
        () =>
            RegExp('^/tmp/\\d+-${RegExp.escape(remoteName)} \$')
                .hasMatch(box()),
        'the uploaded path and a space in the box',
        timeout: const Duration(seconds: 30),
      );
      // Where it went, named with a clock prefix: that very path is read back.
      final remotePath = box().trim();
      final mine = transfers.items
          .take(transfers.items.length - before)
          .toList();
      expect(mine, hasLength(1), reason: 'one transfer for the one file');
      expect(mine.single.name, remoteName);
      expect(mine.single.state, TransferState.done);
      final read = await Process.run('sudo', ['cat', remotePath]);
      expect(read.stdout, 'uploaded by the e2e');
      debugPrint(
        'STEP 3 PASS: Transfers ran ${mine.single.name} (${mine.single.state}), '
        'the box holds "${box()}"',
      );

      await _drag(tester, folder.path, dir);
      await _until(
        tester,
        () => find
            .descendant(
              of: find.byType(TuiToastCard),
              matching: find.textContaining(
                'A folder cannot be uploaded',
                findRichText: true,
              ),
            )
            .evaluate()
            .isNotEmpty,
        'the folder refused, saying it cannot be uploaded',
      );
      expect(box(), '$remotePath ', reason: 'the folder added no path');
      expect(transfers.items.length, before + 1);
      debugPrint('STEP 4 PASS: "A folder cannot be uploaded" toast');
      await _closeTabs(tester);
    },
  );

  // #14: a desktop's terminal can use a font the machine has, not only the
  // five the app bundles — listed from the machine itself, monospaced ones
  // marked, used by name. Menlo on a Mac, which every Mac has; on Linux the
  // first monospaced family fontconfig lists that the app does not bundle.
  _test("the terminal takes a font installed on the machine", (tester) async {
    final bundled = terminalFonts.map((font) => font.family).toSet();
    final String family;
    if (Platform.isMacOS) {
      family = 'Menlo';
    } else if (Platform.isWindows) {
      // Listed through GDI, and marked monospaced by its FIXED_PITCH.
      family = 'Consolas';
    } else {
      final listed = await Process.run('fc-list', [':spacing=mono', 'family']);
      final mono =
          LineSplitter.split('${listed.stdout}')
              .map((line) => line.split(',').first.trim())
              .where((name) => name.isNotEmpty && !bundled.contains(name))
              .toList()
            ..sort();
      // DejaVu Sans Mono where it is there, which on Ubuntu it is.
      family = mono.contains('DejaVu Sans Mono')
          ? 'DejaVu Sans Mono'
          : mono.first;
    }

    await _launch(tester);
    await _settings(tester, 'terminal');
    // Not findRichText: that would match the Text.rich and the RichText it
    // draws with, twice over.
    final row = find.textContaining('Installed on this computer');
    await tester.scrollUntilVisible(
      row,
      300,
      scrollable: _settingsScroll('terminal'),
    );
    await _until(
      tester,
      () => find
          .textContaining('families, monospaced first')
          .evaluate()
          .isNotEmpty,
      "this computer's fonts to be listed",
    );
    // Built is not on screen: a list builds a little past its edge.
    await tester.ensureVisible(row);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(row);
    await _until(
      tester,
      () => _label('Installed fonts').evaluate().isNotEmpty,
      'the font picker',
    );
    // Settings' own fields are behind the dialog.
    final picker = _kind('AlertDialog', 'TuiDialog');
    await tester.enterText(
      find.descendant(of: picker, matching: find.byType(TextField)),
      family,
    );
    await tester.pump(const Duration(milliseconds: 300));
    final entry = find.descendant(
      of: picker,
      matching: find.widgetWithText(InkWell, family),
    );
    expect(
      find.descendant(of: entry, matching: find.text('monospaced')),
      findsOneWidget,
      reason: '$family is not marked monospaced',
    );
    await tester.tap(entry);
    await _until(
      tester,
      () => find.textContaining('on this computer').evaluate().isNotEmpty,
      'Settings to show the font chosen',
    );

    // The picker closing still holds a barrier over the page, which takes
    // a tap on Back as its own.
    await tester.pump(const Duration(milliseconds: 600));
    await _backHome(tester);
    final view = await _localShell(tester);
    expect(
      view.textStyle.fontFamily,
      family,
      reason: 'the terminal does not draw in the font chosen',
    );
    await _closeTabs(tester);
  });

  // #8, the desktop updater, as far as it goes before anything is replaced: a
  // newer release is offered, downloaded, and kept only when its SHA-256 is
  // the feed's — Restart to update is offered then — while a download whose
  // hash is not is refused and deleted. Restart itself would swap the running
  // bundle, so it is not pressed.
  //
  // Only in a build made for it: the host, the version and a feed on this
  // machine are baked in with --dart-define, which e2e.yml's Linux job
  // passes, and a download lands in the user's Downloads — a runner's, then,
  // not a machine someone uses.
  _test(
    'an update is kept only when its hash is the release\'s',
    skip: updateHost.isEmpty ? 'this build has no update host baked in' : null,
    (tester) async {
      final build = utf8.encode('not a real build, only bytes to be checked');
      const name = 'jeansh-e2e-update.tar.gz';
      // Where the app puts it: Downloads, or the home where there is none.
      final kept = File('${downloadsFolder().path}/$name');
      addTearDown(() {
        if (kept.existsSync()) kept.deleteSync();
      });
      var digest = '${sha256.convert(build)}';
      // The build's second half waits for this, so the download can be
      // closed on while it runs (#116).
      final rest = Completer<void>();
      // Launched first: the app looks for an update itself as it starts,
      // and that one should find nothing to offer over this test.
      await _launch(tester);
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        Uri.parse(updateHost).port,
      );
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        switch (request.uri.path) {
          case '/latest.json':
            response.write(
              jsonEncode({
                'version': '9.9.9',
                'build': 999,
                'platforms': {
                  updatePlatform: {
                    'path': 'desktop/$updatePlatform/$name',
                    'size': build.length,
                    'sha256': digest,
                  },
                },
              }),
            );
          case final path when path.endsWith('/$name'):
            response.contentLength = build.length;
            response.add(build.sublist(0, build.length ~/ 2));
            await response.flush();
            await rest.future;
            response.add(build.sublist(build.length ~/ 2));
          default:
            response.statusCode = HttpStatus.notFound;
        }
        unawaited(response.close());
      });

      // Asked from Settings, opening it first when it is not open.
      final check = _label('Check for updates');
      Future<void> askSettings() async {
        if (check.evaluate().isEmpty) {
          await _settings(tester, 'updates');
          await tester.scrollUntilVisible(
            check,
            300,
            scrollable: _settingsScroll('updates'),
          );
        }
        await tester.ensureVisible(check);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(check);
      }

      // The app's own look at startup can reach this feed too, if it asked
      // after the feed came up, and offer the release by itself: that offer is
      // as good as the one Settings gives, so a moment is given for it and it
      // is taken if it comes.
      final offer = find.text('Jeansh 9.9.9 is out');
      final end = DateTime.now().add(const Duration(seconds: 3));
      while (offer.evaluate().isEmpty && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }
      if (offer.evaluate().isEmpty) await askSettings();
      await _pick(tester, 'Download');
      await _until(
        tester,
        () => find.text('Downloading Jeansh 9.9.9').evaluate().isNotEmpty,
        'the download to start',
      );

      // #116: a click outside the dialog while it downloads puts the
      // download in the background rather than cancelling it, and Settings
      // shows it going on, then Restart to update.
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tapAt(const Offset(4, 4));
      await tester.pump(const Duration(milliseconds: 600));
      await _until(
        tester,
        () => find.text('Downloading Jeansh 9.9.9').evaluate().isEmpty,
        'the dialog to close after a click outside it',
      );
      final going = find.text('Jeansh 9.9.9 is downloading');
      if (check.evaluate().isEmpty) await _settings(tester, 'updates');
      await tester.scrollUntilVisible(
        going,
        300,
        scrollable: _settingsScroll('updates'),
      );
      expect(going, findsOneWidget);
      expect(_label('Cancel'), findsOneWidget);
      rest.complete();
      await _until(
        tester,
        () => _label('Restart to update').evaluate().isNotEmpty,
        'Settings to offer Restart to update once the download is checked',
      );
      expect(
        find.text('Jeansh 9.9.9 is downloaded and checked.'),
        findsOneWidget,
      );
      expect(kept.readAsBytesSync(), build);
      kept.deleteSync();

      // A build whose hash is not the release's: refused, and nothing kept.
      digest = '0' * 64;
      await tester.pump(const Duration(milliseconds: 600));
      await askSettings();
      await _pick(tester, 'Download');
      await _until(
        tester,
        () => find
            .textContaining('is not the file the release describes')
            .evaluate()
            .isNotEmpty,
        'a download of the wrong file to be refused',
      );
      expect(_label('Restart to update'), findsNothing);
      expect(kept.existsSync(), isFalse, reason: 'the wrong file was kept');
      expect(File('${kept.path}.part').existsSync(), isFalse);
    },
  );

  // #65: a newer release is said where the user will see it — the daily
  // check offers it, and once put off it stays marked on Home and in
  // Settings — and Help checks on demand, answering up to date when it is,
  // which clears the mark.
  //
  // Help is the Mac's Jeansh menu, outside Flutter and clicked through System
  // Events, and on Linux and Windows the ⋯ beside the window's buttons
  // (#117): see _menuCheckForUpdates.
  _test(
    'Help checks for updates, and a newer release stays marked until a '
    'check finds none',
    skip: updateHost.isEmpty ? 'this build has no update host baked in' : null,
    (tester) async {
      // The build's own version, 1.0.0+1 in e2e.yml, is current; 9.9.8 is out.
      var latest = (version: '9.9.8', build: 998);
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        Uri.parse(updateHost).port,
      );
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        final response = request.response;
        if (request.uri.path == '/latest.json') {
          response.write(
            jsonEncode({
              'version': latest.version,
              'build': latest.build,
              'platforms': {
                updatePlatform: {
                  'path': 'desktop/$updatePlatform/jeansh.tar.gz',
                  'size': 1,
                  'sha256': '0' * 64,
                },
              },
            }),
          );
        } else {
          response.statusCode = HttpStatus.notFound;
        }
        unawaited(response.close());
      });

      // Today's check is due again, and nothing is marked yet: an earlier
      // test's check leaves both behind in this one process.
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(Updater.checkedKey);
      updateAvailable.value = null;

      await _launch(tester);
      await _until(
        tester,
        () => find.text('Jeansh 9.9.8 is out').evaluate().isNotEmpty,
        'the daily check to offer the newer release',
      );
      await _pick(tester, 'Not now');
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        _label('Update 9.9.8'),
        findsOneWidget,
        reason: 'Home does not mark a release that was put off',
      );

      await _settings(tester, 'updates');
      final available = _label('Jeansh 9.9.8 is available');
      await tester.scrollUntilVisible(
        available,
        300,
        scrollable: _settingsScroll('updates'),
      );
      expect(available, findsOneWidget);
      await _backHome(tester);

      Future<void> helpCheck() => _menuCheckForUpdates(tester);

      await helpCheck();
      await _until(
        tester,
        () => find.text('Jeansh 9.9.8 is out').evaluate().isNotEmpty,
        'Help › Check for updates… to offer the newer release',
      );
      await _pick(tester, 'Not now');
      await tester.pump(const Duration(milliseconds: 600));
      expect(_label('Update 9.9.8'), findsOneWidget);

      // Nothing newer any more: the menu says so, and the mark goes.
      latest = (version: '1.0.0', build: 1);
      await helpCheck();
      await _until(
        tester,
        () => find.text('Jeansh is up to date').evaluate().isNotEmpty,
        'Help › Check for updates… to say Jeansh is up to date',
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        _label('Update 9.9.8'),
        findsNothing,
        reason: 'the mark outlived a check that found nothing newer',
      );
    },
  );

  // #20: Settings' Open links with picks the key a click holds to open a link
  // in the terminal — Ctrl or Alt on Linux — and only that key opens one.
  // Picked Alt here: an Alt+click on a link a program printed hands it to the
  // machine's browser, and a Ctrl+click opens nothing.
  //
  // The browser is this desktop's own stand-in: a handler for http and https,
  // put in the run's data folder, that notes each address it is given. On CI
  // alone — on a machine someone uses, their own browser choice, which the
  // desktop reads first, would open a real window instead.
  _test(
    'a link opens with the key Settings names, and not the other',
    skip: !Platform.isLinux
        ? 'the stand-in browser is registered through XDG mime handlers, '
              'which only Linux reads'
        : Platform.environment['CI'] != 'true'
        ? "off CI the machine's own browser would open"
        : null,
    (tester) async {
      final data = Platform.environment['XDG_DATA_HOME']!;
      final opened = File('$data/e2e-opened-links');
      final browser = File('$data/e2e-browser')
        ..writeAsStringSync(
          '#!/bin/sh\nprintf "%s\\n" "\$1" >> \'${opened.path}\'\n',
        );
      Process.runSync('chmod', ['755', browser.path]);
      Directory('$data/applications').createSync(recursive: true);
      File('$data/applications/e2e-browser.desktop').writeAsStringSync(
        '[Desktop Entry]\nType=Application\nName=e2e browser\nNoDisplay=true\n'
        'Exec=${browser.path} %u\n'
        'MimeType=x-scheme-handler/http;x-scheme-handler/https;\n',
      );
      File('$data/applications/mimeapps.list').writeAsStringSync(
        '[Default Applications]\n'
        'x-scheme-handler/http=e2e-browser.desktop\n'
        'x-scheme-handler/https=e2e-browser.desktop\n',
      );
      const url = 'https://example.invalid/e2e-link';

      await _launch(tester);
      await _settings(tester, 'keyboard');
      final choice = _kind(
        'SegmentedButton<LinkModifier>',
        'TuiSelect<LinkModifier>',
      );
      await tester.scrollUntilVisible(
        choice,
        300,
        scrollable: _settingsScroll('keyboard'),
      );
      await tester.ensureVisible(choice);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.descendant(of: choice, matching: _label('Alt')));
      await _until(
        tester,
        () => find.textContaining('Hold Alt and click').evaluate().isNotEmpty,
        'Settings to say Alt opens links',
      );
      await _backHome(tester);

      // A link as a program prints one, OSC 8: its label, its address hidden.
      final view = await _localShell(tester);
      final script = File('${_scratch().path}/link.sh')
        ..writeAsStringSync(
          "printf '\\033]8;;$url\\033\\\\open me\\033]8;;\\033\\\\\\n'\n",
        );
      _run(view, 'sh ${script.path}');
      final lines = view.terminal.buffer.lines;
      var row = -1;
      await _until(tester, () {
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].getText().startsWith('open me')) row = i;
        }
        return row >= 0;
      }, 'the link to be printed');
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      final label = render.localToGlobal(
        render.getOffset(CellOffset(2, row)) +
            Offset(render.cellSize.width / 2, render.lineHeight / 2),
      );
      Future<void> clickWith(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(key);
        await tester.tapAt(label, kind: PointerDeviceKind.mouse);
        await tester.sendKeyUpEvent(key);
        await tester.pump(const Duration(milliseconds: 300));
      }

      // Not the key that was not picked.
      await clickWith(LogicalKeyboardKey.controlLeft);
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(opened.existsSync(), isFalse, reason: 'Ctrl+click opened it');

      await clickWith(LogicalKeyboardKey.altLeft);
      await _until(
        tester,
        () => opened.existsSync() && opened.readAsStringSync().contains(url),
        'Alt+click to hand the link to the browser',
      );
      await _closeTabs(tester);
    },
  );

  // #218, desktop: `jeansh <file>` in a Local shell opens a file tab, and
  // what is not a regular file, or a forged request, opens nothing.
  _test(
    'jeansh <file> opens a file tab, and refusals open none',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, which has no sh script'
        : null,
    (tester) async {
      final dir = _scratch();
      final file = File('${dir.path}/e2e-open.txt')
        ..writeAsStringSync('hello from jeansh\n');
      final folder = Directory('${dir.path}/a-folder')..createSync();
      final forged = File('${dir.path}/forged.txt')
        ..writeAsStringSync(
          '\x1b]7733;open;not-the-secret;'
          '${DateTime.now().millisecondsSinceEpoch ~/ 1000};'
          '00112233445566ff;${base64.encode(utf8.encode(file.path))}\x07',
        );
      await _launch(tester);
      final view = await _localShell(tester);
      int tabs() => find.byType(FileEditorPage).evaluate().length;
      Future<void> says(String text) => _until(
        tester,
        () => _text(view).any((l) => l.contains(text)),
        'the terminal to say "$text"',
      );

      // Negative: nothing opens, each says why.
      _run(view, 'jeansh ${dir.path}/missing');
      await says('no such file');
      _run(view, 'jeansh ${folder.path}');
      await says('is a folder');
      _run(view, 'jeansh /dev/zero');
      await says('is not a regular file');
      _run(view, 'cat ${forged.path}');
      await _until(
        tester,
        () => find
            .textContaining('A jeansh request was refused')
            .evaluate()
            .isNotEmpty,
        'the forged request to be refused',
      );
      await tester.pump(const Duration(seconds: 1));
      expect(tabs(), 0, reason: 'a refused request opened a file tab');

      // Positive: one tab, and the same file again opens no second.
      _run(view, 'jeansh ${file.path}');
      await _until(
        tester,
        () => tabs() == 1,
        'jeansh <file> to open a file tab',
      );
      _run(view, 'jeansh ${file.path}');
      await tester.pump(const Duration(seconds: 3));
      expect(tabs(), 1, reason: 'the same file opened a second tab');
      await _closeTabs(tester);
    },
  );

  // #218's switch: Settings writes ~/.local/bin/jeansh, mode 755, only when
  // it is turned on.
  _test(
    'Settings adds the jeansh command to ~/.local/bin only when on',
    skip: Platform.isWindows ? 'no such switch on Windows' : null,
    (tester) async {
      final target = File('${Platform.environment['HOME']}/.local/bin/jeansh');
      void gone() {
        if (target.existsSync()) target.deleteSync();
      }

      gone();
      addTearDown(() async {
        await localOpenCommand.choose(false);
        gone();
      });
      await localOpenCommand.choose(false);
      gone();
      await _launch(tester);
      await _settings(tester, 'terminal');
      final label = find.text('Add the jeansh command to this computer');
      await tester.scrollUntilVisible(
        label,
        300,
        scrollable: _settingsScroll('terminal'),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(target.existsSync(), isFalse, reason: 'written with it off');

      // The switch itself: its label text is not a tap target.
      await tester.tap(
        find.descendant(
          of: find.ancestor(of: label, matching: find.byType(TuiSwitch)),
          matching: find.byType(GestureDetector),
        ),
      );
      await _until(
        tester,
        () => target.existsSync(),
        '~/.local/bin/jeansh to be written',
      );
      // Read in Dart: macOS's stat takes no -c.
      expect(target.statSync().mode & 0x1ff, 0x1ed, reason: 'not mode 755');
      expect(target.readAsStringSync(), contains('jeansh-open: installed'));
      await _backHome(tester);
    },
  );

  // #283, the key reaching the app at all: Settings opened by its button,
  // then Ctrl+, from Home with no terminal anywhere. The events the app
  // sees are printed, so a log shows what X made of the chord.
  _test(
    'Ctrl+, closes Settings opened by its button, and the app hears the chord',
    skip: Platform.isLinux
        ? null
        : 'the keys go through xdotool on this run\'s Xvfb',
    (tester) async {
      final removeLog = _logKeys('Home');
      addTearDown(removeLog);
      await _launch(tester);
      await _settings(tester);
      await _xdo(['windowfocus', '--sync', await _window()]);
      await _xdo(['key', '--clearmodifiers', 'ctrl+comma']);
      // A pop takes several frames on a runner: polled, not read once.
      await _until(
        tester,
        () =>
            find.byType(SettingsPage, skipOffstage: false).evaluate().isEmpty &&
            _homeCard('Local shell').evaluate().isNotEmpty,
        'Ctrl+, to close Settings opened by its button, back on Home',
        timeout: const Duration(seconds: 8),
      );
    },
  );

  // #283: Ctrl+, toggles Settings, through X as a person presses it. A 2x2:
  // pressed with Settings closed it opens, with it showing it closes (from
  // the page, from a sub-page, and with a text field focused); a bare comma
  // and Super+comma open nothing, and the comma reaches the shell. Each step
  // reads the opposite outcome as well: Settings gone means the terminal is
  // there, scrolled as it was; Settings up means the terminal is not.
  _test(
    'Ctrl+, opens Settings and a second press closes it, wherever in '
    'Settings it is pressed; a bare comma and Super+comma open nothing',
    skip: Platform.isLinux
        ? null
        : 'the keys go through xdotool on this run\'s Xvfb',
    (tester) async {
      addTearDown(_logKeys('terminal'));
      await _launch(tester);
      // A font an earlier test picked is saved, and Settings then names it
      // where this test looks for "Installed on this computer…".
      await terminalSettings.choose(family: terminalFonts.first.family);
      final view = await _localShell(tester);
      // A program that shows what reached it: ^[ for an escape, no more.
      _run(view, 'seq 1 300; cat -v');
      await _until(
        tester,
        () => _text(view).any((l) => l.trim() == '300'),
        'seq to finish',
      );

      Future<void> keys(String chord) async {
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _xdo(['key', '--clearmodifiers', chord]);
        await tester.pump(const Duration(milliseconds: 200));
      }

      final header = find.byType(SettingsPage);
      final anySettings = find.byType(SettingsPage, skipOffstage: false);
      // This tab's terminal, by its Terminal: Settings draws one of its own
      // as a font sample.
      final terminal = find.byWidgetPredicate(
        (w) => w is TerminalView && identical(w.terminal, view.terminal),
      );
      const slow = Duration(seconds: 8);
      // A push or a pop takes several frames on a runner, so each outcome
      // is waited for, then asserted with its opposite.
      Future<void> settingsUp(String when) async {
        await _until(
          tester,
          () => header.evaluate().length == 1 && terminal.evaluate().isEmpty,
          '$when: Settings up and the terminal covered',
          timeout: slow,
        );
        expect(header, findsOneWidget, reason: '$when: Settings is not up');
        expect(terminal, findsNothing, reason: '$when: the terminal shows');
      }

      Future<void> terminalBack(String when) async {
        await _until(
          tester,
          () =>
              terminal.evaluate().length == 1 && anySettings.evaluate().isEmpty,
          '$when: the terminal back and Settings gone',
          timeout: slow,
        );
        expect(terminal, findsOneWidget, reason: '$when: no terminal');
        expect(anySettings, findsNothing, reason: '$when: Settings is there');
      }

      // A key that must open nothing: Settings is watched for as long as an
      // opening is waited for, and never appears.
      Future<void> opensNothing(String chord, String what) async {
        await keys(chord);
        final end = DateTime.now().add(slow);
        while (DateTime.now().isBefore(end)) {
          expect(anySettings, findsNothing, reason: '$what opened Settings');
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      // Scrolled up a few lines; the line at the top of the view.
      ScrollPosition position() => tester
          .state<ScrollableState>(
            find
                .descendant(of: terminal, matching: find.byType(Scrollable))
                .first,
          )
          .position;
      String top() {
        final now = (terminal.evaluate().first.widget as TerminalView).terminal;
        final lines = now.buffer.lines;
        final p = position();
        final cell = p.maxScrollExtent / (lines.length - now.viewHeight);
        return lines[(p.pixels / cell).round()].getText().trim();
      }

      position().jumpTo(position().maxScrollExtent - 200);
      await tester.pump(const Duration(milliseconds: 300));
      final scrolled = position().pixels;
      expect(scrolled, lessThan(position().maxScrollExtent));
      final topBefore = top();

      // 1: Ctrl+, opens it, the shell hears nothing of it, and a second
      // press brings the terminal back as it was.
      await keys('ctrl+comma');
      await settingsUp('Ctrl+, from the terminal');
      await keys('ctrl+comma');
      await terminalBack('the second Ctrl+,');
      expect(position().pixels, scrolled, reason: 'scrollback moved');
      expect(top(), topBefore, reason: 'another line is at the top');
      final shown = terminal.evaluate().first.widget as TerminalView;
      expect(
        _text(shown).any((l) => l.trim() == '1'),
        isTrue,
        reason: 'line 1 is gone from the scrollback',
      );
      expect(
        _text(shown).where((l) => l.contains(',') || l.contains('^[[44;')),
        isEmpty,
        reason: 'the shell received the chord',
      );
      // No second Settings: one press more opens exactly one, and one more
      // closes it.
      await keys('ctrl+comma');
      await settingsUp('a third press');
      expect(header, findsOneWidget, reason: 'not exactly one Settings');
      await keys('ctrl+comma');
      await terminalBack('after a third and fourth press');

      // 2: from a sub-page, one press goes back to the terminal.
      await settingsSection.choose('keyboard');
      await keys('ctrl+comma');
      await settingsUp('before the sub-page');
      final row = _label('Key bar');
      // A section's own scroll, waited for.
      Future<Finder> settingsList(String section) async {
        await _until(
          tester,
          () => _settingsScroll(section).evaluate().isNotEmpty,
          "Settings' list to be in the tree",
          timeout: slow,
        );
        return _settingsScroll(section);
      }

      await tester.scrollUntilVisible(
        row,
        300,
        scrollable: await settingsList('keyboard'),
      );
      await tester.ensureVisible(row);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(row);
      await _until(
        tester,
        () => _label('Add key').evaluate().isNotEmpty,
        'the Key bar page',
      );
      await tester.pump(const Duration(milliseconds: 600));
      await keys('ctrl+comma');
      await terminalBack('Ctrl+, on the Key bar page');
      await _until(
        tester,
        () => _label('Add key').evaluate().isEmpty,
        'the Key bar page to be gone with Settings',
        timeout: slow,
      );
      expect(
        _label('Add key'),
        findsNothing,
        reason: 'the Key bar page is still up',
      );

      // 3: with a text field focused, in a dialog over Settings, it closes
      // both and the comma is typed nowhere.
      await settingsSection.choose('terminal');
      await keys('ctrl+comma');
      await settingsUp('before the font picker');
      final fonts = find.textContaining('Installed on this computer');
      final fontList = await settingsList('terminal');
      // From the top, in case Settings opens where it was left.
      tester.state<ScrollableState>(fontList).position.jumpTo(0);
      await tester.pump(const Duration(milliseconds: 300));
      try {
        await tester.scrollUntilVisible(fonts, 300, scrollable: fontList);
      } catch (_) {
        final texts = find
            .byType(Text)
            .evaluate()
            .map((e) => (e.widget as Text).data)
            .whereType<String>()
            .take(80)
            .join(' | ');
        debugPrint('Font row not found; Settings shows: $texts');
        rethrow;
      }
      await _until(
        tester,
        () => find
            .textContaining('families, monospaced first')
            .evaluate()
            .isNotEmpty,
        "this computer's fonts to be listed",
      );
      await tester.ensureVisible(fonts);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(fonts);
      await _until(
        tester,
        () => _label('Installed fonts').evaluate().isNotEmpty,
        'the font picker',
      );
      await tester.pump(const Duration(milliseconds: 600));
      final picker = _kind('AlertDialog', 'TuiDialog');
      final field = find.descendant(
        of: picker,
        matching: find.byType(TextField),
      );
      final controller = tester.widget<TextField>(field).controller!;
      // The opposite: a bare comma goes into the field, so the field is the
      // one that would have taken the chord's.
      await keys('comma');
      expect(controller.text, ',', reason: 'the field was not taking keys');
      controller.clear();
      var typedComma = false;
      controller.addListener(
        () => typedComma = typedComma || controller.text.contains(','),
      );
      await keys('ctrl+comma');
      await terminalBack('Ctrl+, with the font filter focused');
      await _until(
        tester,
        () => picker.evaluate().isEmpty,
        'the font picker to close with Settings',
        timeout: slow,
      );
      expect(typedComma, isFalse, reason: 'the chord typed a comma');

      // 4: the negatives, on the terminal: a bare comma reaches the shell
      // and opens nothing; Super+comma opens nothing.
      await tester.tap(terminal);
      await tester.pump(const Duration(milliseconds: 300));
      await opensNothing('comma', 'a bare comma');
      final live = terminal.evaluate().first.widget as TerminalView;
      await _until(
        tester,
        () => _text(live).any((l) => l.trim() == ','),
        'the comma to reach the shell',
      );
      await opensNothing('super+comma', 'Super+comma');
      expect(terminal, findsOneWidget, reason: 'the terminal went');
      await keys('ctrl+c');
      await _closeTabs(tester);
    },
  );

  // #216: the UI text size from the keyboard, the wheel and the in-frame Help
  // menu, as a person would, through X: Ctrl with = − 0 steps it 10% at a
  // time and back to 100%, Ctrl+wheel over the UI grows it and over a
  // terminal leaves it, and Ctrl+Shift+− still reaches a program as ^_.
  _test(
    'Ctrl with = − 0, Ctrl+wheel and Help zoom the UI text, never a terminal',
    skip: Platform.isLinux
        ? null
        : 'the keys and the wheel go through xdotool on this run\'s Xvfb',
    (tester) async {
      addTearDown(() => uiTextSize.choose(1));
      await _launch(tester);
      await uiTextSize.choose(1);
      await tester.pump();

      Future<void> keys(String chord) async {
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _xdo(['key', '--clearmodifiers', chord]);
        await tester.pump(const Duration(milliseconds: 400));
      }

      Future<void> sizeIs(int percent, String what) => _until(
        tester,
        () => (uiTextSize.value * 100).round() == percent,
        '$what: the UI text size to be $percent% '
        '(it is ${(uiTextSize.value * 100).round()}%)',
        timeout: const Duration(seconds: 5),
      );

      // 1 and 2: the keys.
      await keys('ctrl+equal');
      await keys('ctrl+equal');
      await sizeIs(120, 'Ctrl+= twice');
      expect(
        find.textContaining('UI text size 120%'),
        findsWidgets,
        reason: 'no toast with the size',
      );
      await _settings(tester, 'terminal');
      final slider = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Set the UI text size',
      );
      await tester.scrollUntilVisible(
        slider,
        300,
        scrollable: _settingsScroll('terminal'),
      );
      expect(find.text('120%'), findsOneWidget, reason: 'Settings disagrees');
      await _backHome(tester);
      await keys('ctrl+minus');
      await sizeIs(110, 'Ctrl+−');
      await keys('ctrl+0');
      await sizeIs(100, 'Ctrl+0');

      // Where a point of the app is on the X screen.
      final window = await _windowRect();
      final ratio = tester.view.devicePixelRatio;
      final frame = (window.width - tester.view.physicalSize.width) / 2;
      Future<void> ctrlWheelUp(Offset at) async {
        final x = (window.left + frame + at.dx * ratio).round();
        final y = (window.top + frame + at.dy * ratio).round();
        await _xdo(['windowfocus', '--sync', await _window()]);
        // The real pointer, which flutter_test drops unless let through.
        await _realPointer(() async {
          await _xdo([
            'mousemove', '$x', '$y', 'sleep', '0.2', //
            'keydown', 'Control_L', 'click', '4', 'sleep', '0.2', 'click', '4',
            'sleep', '0.2', 'keyup', 'Control_L',
          ]);
          await tester.pump(const Duration(milliseconds: 400));
        });
      }

      // 3: the wheel over Home grows it; over a terminal it does not.
      final home = tester.view.physicalSize / ratio;
      await ctrlWheelUp(Offset(home.width / 2, home.height * 0.6));
      await _until(
        tester,
        () => uiTextSize.value > 1.001,
        'Ctrl+wheel up over Home to grow the UI text',
        timeout: const Duration(seconds: 5),
      );
      await uiTextSize.choose(1);
      await tester.pump();

      // Over a long list, Settings', Ctrl+wheel zooms and leaves where the
      // list was; a plain wheel would have scrolled it.
      await _settings(tester, 'terminal');
      final list = _settingsScroll('terminal');
      await tester.drag(list, const Offset(0, -200));
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(list).position;
      final before = position.pixels;
      expect(before, greaterThan(0), reason: 'Settings did not scroll at all');
      await ctrlWheelUp(tester.getCenter(list));
      await _until(
        tester,
        () => uiTextSize.value > 1.001,
        'Ctrl+wheel up over Settings to grow the UI text',
        timeout: const Duration(seconds: 5),
      );
      expect(
        position.pixels,
        before,
        reason: 'Ctrl+wheel scrolled Settings as well as zooming',
      );
      await uiTextSize.choose(1);
      await tester.pump();
      await _backHome(tester);

      final view = await _localShell(tester);
      final terminal = tester.getCenter(find.byWidget(view));
      await ctrlWheelUp(terminal);
      await tester.pump(const Duration(seconds: 1));
      expect(
        (uiTextSize.value * 100).round(),
        100,
        reason: 'Ctrl+wheel over the terminal zoomed the UI',
      );

      // 4: Ctrl+Shift+− reaches the program, as ^_.
      _run(view, 'cat -v');
      await tester.pump(const Duration(seconds: 1));
      await keys('ctrl+shift+minus');
      await keys('Return');
      final lines = view.terminal.buffer.lines;
      await _until(tester, () {
        for (var i = 0; i < lines.length; i++) {
          if (lines[i].getText().contains('^_')) return true;
        }
        return false;
      }, 'cat -v to print ^_ for Ctrl+Shift+−');
      expect((uiTextSize.value * 100).round(), 100);
      await keys('ctrl+c');

      // 5: Help's Zoom in, Zoom out and Actual size.
      // Each time with the last menu gone, so a tap never lands on one
      // still fading out.
      Future<void> help(String item, int percent) async {
        await _until(
          tester,
          () => _label('Actual size').evaluate().isEmpty,
          'the Help menu to be closed',
        );
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(_named('Help'));
        await _pick(tester, item);
        await sizeIs(percent, 'Help › $item');
      }

      await help('Zoom in', 110);
      await help('Zoom in', 120);
      await help('Zoom out', 110);
      await help('Actual size', 100);
      await _closeTabs(tester);
    },
  );

  // #216, the other negative: a Ctrl+wheel over a picture zooms the picture
  // and leaves the UI text size alone. Positive pair: the UI wheel test above.
  _test(
    'Ctrl+wheel over an image tab leaves the UI text size unchanged',
    skip: Platform.isLinux ? null : 'the wheel goes through xdotool on Xvfb',
    (tester) async {
      addTearDown(() => uiTextSize.choose(1));
      final dir = Directory(Platform.environment['HOME']!)
          .createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      const name = 'e2e-zoom.png';
      File('${dir.path}/$name').writeAsBytesSync(
        base64.decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
          'CB0C8AAAAASUVORK5CYII=',
        ),
      );
      await _launch(tester);
      await uiTextSize.choose(1);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Browse files'));
      final folder = find.text(dir.path.split('/').last);
      await _until(
        tester,
        () => folder.evaluate().isNotEmpty,
        "the drawer to list the test's folder",
      );
      await _tapInWindow(tester, folder, "the drawer's folder row");
      await _until(
        tester,
        () => find.text(name).evaluate().isNotEmpty,
        'the drawer to show the picture',
      );
      await tester.tap(find.text(name));
      await _until(
        tester,
        () => find.byType(InteractiveViewer).evaluate().isNotEmpty,
        'the picture to open in a tab',
      );
      final window = await _windowRect();
      final ratio = tester.view.devicePixelRatio;
      final frame = (window.width - tester.view.physicalSize.width) / 2;
      final at = tester.getCenter(find.byType(InteractiveViewer));
      await _xdo(['windowfocus', '--sync', await _window()]);
      // That the wheel arrived at all, or "unchanged" below proves nothing.
      var wheels = 0;
      void heard(PointerEvent e) => e is PointerScrollEvent ? wheels++ : null;
      GestureBinding.instance.pointerRouter.addGlobalRoute(heard);
      addTearDown(
        () => GestureBinding.instance.pointerRouter.removeGlobalRoute(heard),
      );
      await _realPointer(() async {
        await _xdo([
          'mousemove',
          '${(window.left + frame + at.dx * ratio).round()}',
          '${(window.top + frame + at.dy * ratio).round()}',
          'sleep',
          '0.2',
          'keydown',
          'Control_L',
          'click',
          '4',
          'sleep',
          '0.2',
          'click',
          '4',
          'sleep',
          '0.2',
          'keyup',
          'Control_L',
        ]);
        await tester.pump(const Duration(milliseconds: 400));
      });
      expect(wheels, greaterThan(0), reason: 'no wheel reached the app');
      await tester.pump(const Duration(seconds: 1));
      expect(
        (uiTextSize.value * 100).round(),
        100,
        reason: 'Ctrl+wheel over the picture zoomed the UI text',
      );
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await _closeTabs(tester);
    },
  );

  // #350: the picture cache is capped at 32 MB and 100 images where Flutter's
  // own is 100 MB and 1000. 150 pictures of 400x400, 640 KB decoded each, are
  // run through the app's real image cache from files on disk. Positive: the
  // cache holds pictures, some tens of them (so it is on, which a cap of 0
  // would break) and no more than 100 images or 32 MB (so it is capped, which
  // the default breaks, holding all 150, 96 MB). Negative:
  // one of the first, long since pushed out, still opens in the image tab and
  // draws, decoded again. A cap of 0 bytes draws the same and so fails the
  // first, which is the only thing a flicker could be read from here.
  // Mutation: imageCacheBytes of 0.
  _test(
    'the picture cache holds pictures, within 32 MB and 100 images, and one '
    'pushed out still draws',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      const total = 150;
      const bytes = 32 * 1024 * 1024;
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(
        const Rect.fromLTWH(0, 0, 400, 400),
        Paint()..color = const Color(0xFF3366CC),
      );
      final drawn = await recorder.endRecording().toImage(400, 400);
      final png = (await drawn.toByteData(format: ui.ImageByteFormat.png))!;
      final dir = Directory(Platform.environment['HOME']!)
          .createTempSync('0-jeansh-e2e-');
      addTearDown(() => dir.deleteSync(recursive: true));
      String name(int i) => 'e2e-pic-${'$i'.padLeft(3, '0')}.png';
      for (var i = 0; i < total; i++) {
        File('${dir.path}/${name(i)}')
            .writeAsBytesSync(png.buffer.asUint8List());
      }

      await _launch(tester);
      final cache = PaintingBinding.instance.imageCache;
      debugPrint(
        'image cache limits: ${cache.maximumSize} images, '
        '${cache.maximumSizeBytes} bytes',
      );
      expect(cache.maximumSizeBytes, bytes, reason: 'the cache is not capped');
      expect(cache.maximumSize, 100, reason: 'the cache is not capped');

      final context = tester.element(find.byType(Navigator).first);
      cache.clear();
      for (var i = 0; i < total; i++) {
        await tester.runAsync(
          () =>
              precacheImage(FileImage(File('${dir.path}/${name(i)}')), context),
        );
      }
      debugPrint(
        'image cache after $total pictures: ${cache.currentSize} images, '
        '${cache.currentSizeBytes} bytes',
      );
      expect(
        cache.currentSize,
        greaterThanOrEqualTo(20),
        reason: 'the cache kept almost nothing of $total pictures',
      );
      expect(cache.currentSize, lessThanOrEqualTo(100));
      expect(
        cache.currentSizeBytes,
        lessThanOrEqualTo(bytes),
        reason: 'the cache holds more than its cap of bytes',
      );
      expect(
        cache.containsKey(FileImage(File('${dir.path}/${name(0)}'))),
        isFalse,
        reason: 'the first picture is still held after $total others',
      );

      // The first of them, pushed out long ago, opened as a person opens one.
      await _localShell(tester);
      await tester.tap(find.byTooltip('Browse files'));
      final folder = find.text(dir.path.split('/').last);
      await _until(
        tester,
        () => folder.evaluate().isNotEmpty,
        "the drawer to list the test's folder",
      );
      // The drawer slides in from the right edge, and its rows exist before
      // they are on the screen: a tap on the row then lands outside the
      // window (Offset(828.5, 132.0) on a Mac, run 46007645811). Wait for
      // the row to be drawn inside it.
      await _tapInWindow(tester, folder, "the drawer's folder row");
      await _until(
        tester,
        () => find.text(name(0)).evaluate().isNotEmpty,
        'the drawer to show the first picture',
      );
      await tester.tap(find.text(name(0)));
      await _until(
        tester,
        () =>
            find.byType(InteractiveViewer).evaluate().isNotEmpty &&
            find
                .descendant(
                  of: find.byType(InteractiveViewer),
                  matching: find.byType(RawImage),
                )
                .evaluate()
                .any((e) => (e.widget as RawImage).image != null),
        'the picture to draw in its tab',
      );
      await _closeTabs(tester);
    },
  );

  // #187: Report a bug, after + in the strip. Its icon alone until a first
  // click slides "Report a bug" out, which folds back by itself after 4 s or
  // on a click elsewhere; a click on it then opens the report. CI's builds
  // carry no Sentry DSN, so the dialog says the log can't go, offers no
  // private route, and "Under my name" hands the browser a GitHub link that
  // holds what was written and none of the log. The browser is the link-key
  // test's stand-in, on CI alone for the same reason.
  _test(
    'Report a bug folds out on a click, opens on the next, and links no log',
    skip: !Platform.isLinux
        ? 'the stand-in browser is registered through XDG mime handlers, '
              'which only Linux reads'
        : Platform.environment['CI'] != 'true'
        ? "off CI the machine's own browser would open"
        : null,
    (tester) async {
      final data = Platform.environment['XDG_DATA_HOME']!;
      final opened = File('$data/e2e-opened-bug-links');
      final browser = File('$data/e2e-bug-browser')
        ..writeAsStringSync(
          '#!/bin/sh\nprintf "%s\\n" "\$1" >> \'${opened.path}\'\n',
        );
      Process.runSync('chmod', ['755', browser.path]);
      Directory('$data/applications').createSync(recursive: true);
      File('$data/applications/e2e-bug-browser.desktop').writeAsStringSync(
        '[Desktop Entry]\nType=Application\nName=e2e browser\nNoDisplay=true\n'
        'Exec=${browser.path} %u\n'
        'MimeType=x-scheme-handler/http;x-scheme-handler/https;\n',
      );
      File('$data/applications/mimeapps.list').writeAsStringSync(
        '[Default Applications]\n'
        'x-scheme-handler/http=e2e-bug-browser.desktop\n'
        'x-scheme-handler/https=e2e-bug-browser.desktop\n',
      );
      // A line of the log's own, which no link may carry.
      const marker = 'e2e-log-marker-7f3a';
      appLog.add(marker);

      await _launch(tester);
      final bug = find.byIcon(Icons.bug_report_outlined);
      final label = find.text('Report a bug');
      Future<void> settle() => tester.pump(const Duration(milliseconds: 400));

      // 1. Right after +, folded to its icon.
      expect(bug, findsOneWidget, reason: 'no bug icon in the strip');
      final plus = tester.getRect(
        find
            .byWidgetPredicate(
              (w) => w is Semantics && w.properties.label == 'New tab',
            )
            .first,
      );
      final icon = tester.getRect(bug);
      expect(
        icon.left >= plus.right - 1 && icon.left - plus.right < 48,
        isTrue,
        reason: 'the bug icon at $icon is not right after + at $plus',
      );
      expect(label, findsNothing, reason: 'the label showed before a click');

      // 2. One click: the label, and no dialog.
      await tester.tap(bug);
      await settle();
      expect(label, findsOneWidget, reason: 'a click did not show the label');
      expect(find.byType(TuiDialog), findsNothing, reason: 'a dialog opened');

      // 3. It folds back by itself, and on a click elsewhere.
      await _until(
        tester,
        () => label.evaluate().isEmpty,
        'the label to fold back by itself',
        timeout: const Duration(seconds: 8),
      );
      await tester.tap(bug);
      await settle();
      expect(label, findsOneWidget);
      final window = tester.view.physicalSize / tester.view.devicePixelRatio;
      await tester.tapAt(Offset(window.width / 2, window.height - 8));
      await settle();
      expect(label, findsNothing, reason: 'a click elsewhere left it out');

      // 4. Out, then on it: the report, with no log to attach in this build.
      await tester.tap(bug);
      await settle();
      await tester.tap(label);
      await _until(
        tester,
        () => find.byType(TuiDialog).evaluate().isNotEmpty,
        'the report to open',
      );
      expect(
        find.textContaining("can't be attached in this build"),
        findsOneWidget,
        reason: 'no word that the log cannot go',
      );
      expect(_label('Privately to the developer'), findsNothing);
      expect(_label('Under my name'), findsOneWidget);

      // 5. Under my name: a GitHub link with what was written, no log.
      await tester.enterText(
        find.descendant(
          of: find.byType(TuiDialog),
          matching: find.byType(TextField),
        ),
        'the e2e bug report',
      );
      await settle();
      await tester.tap(_label('Under my name'));
      await _until(
        tester,
        () =>
            opened.existsSync() && opened.readAsStringSync().trim().isNotEmpty,
        'the report link to reach the browser',
      );
      final link = Uri.parse(opened.readAsStringSync().trim().split('\n').last);
      final body = link.queryParameters['body'] ?? '';
      debugPrint('Report link: $link');
      expect(link.host, 'github.com');
      expect(link.path, '/triasbrata/sshbox/issues/new');
      expect(body, contains('the e2e bug report'));
      expect(body, contains('Jeansh '), reason: 'no version line');
      expect(body, isNot(contains(marker)), reason: 'the log is in the link');
      expect(body, isNot(contains('--- this run ---')));
      // No DSN in this build, so no event to name.
      expect(body, isNot(contains('Sentry event')));
      await _closeTabs(tester);
    },
  );

  // #126, with the real pointer. In a shell: a double click selects a word,
  // and selecting more after it — a longer drag, then a fresh one elsewhere
  // — copies each, a few times over, the user having seen it fail often and
  // not always.
  _test('after a double click on a word, a drag still selects more, and a '
      'fresh drag elsewhere too', (tester) async {
    await _realPointer(() async {
      await _launch(tester);
      final view = await _localShell(tester);
      // Quoted: PowerShell's echo puts each word on a line of its own.
      _run(view, "echo 'jeansh select me please'; echo 'second line here'");
      final lines = view.terminal.buffer.lines;
      int row(String text) {
        for (var i = lines.length - 1; i >= 0; i--) {
          if (lines[i].getText().startsWith(text)) return i;
        }
        return -1;
      }

      await _until(
        tester,
        () => row('second line here') >= 0,
        'the lines to be printed',
      );
      final first = row('jeansh select me please');
      final second = row('second line here');
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      String cell(int col, int line) {
        final at = render.localToGlobal(
          render.getOffset(CellOffset(col, line)) +
              Offset(render.cellSize.width / 2, render.lineHeight / 2),
        );
        return 'move ${at.dx} ${at.dy}';
      }

      Future<void> copies(List<String> steps, String text) async {
        await Clipboard.setData(const ClipboardData(text: 'untouched'));
        await _osMouse(tester, steps);
        await _until(
          tester,
          () async => await _clipboard() != 'untouched',
          'something to be copied, expecting "$text"',
        );
        expect(await _clipboard(), text);
      }

      List<String> drag(int from, int to, int line) => [
        cell(from, line),
        'down',
        // Held, as a hand does before it moves.
        'sleep 300',
        for (var col = from + 1; col <= to; col++) cell(col, line),
        'up',
      ];

      for (var round = 0; round < 3; round++) {
        await copies([
          cell(8, first),
          for (var i = 0; i < 2; i++) ...['down', 'sleep 30', 'up', 'sleep 60'],
          'sleep 400',
        ], 'select');
        await copies(drag(0, 22, first), 'jeansh select me please');
        await copies(drag(0, 10, second), 'second line');
      }
      await _closeTabs(tester);
    });
  });

  // The double click a Mac makes — the second press held, then dragged —
  // grows the word selection word by word, as Terminal.app's and iTerm2's do.
  // A trackpad's tap-to-click double tap and drag reaches Flutter as these
  // same mouse events: only scrolling and pinching arrive as pans. xterm2
  // dropped the word and selected characters from the press.
  _test('a double click held and dragged selects by words, and the next drag '
      'selects afresh', (tester) async {
    await _realPointer(() async {
      await _launch(tester);
      final view = await _localShell(tester);
      _run(view, "echo 'jeansh select me please'");
      final lines = view.terminal.buffer.lines;
      int row(String text) {
        for (var i = lines.length - 1; i >= 0; i--) {
          if (lines[i].getText().startsWith(text)) return i;
        }
        return -1;
      }

      await _until(
        tester,
        () => row('jeansh select me please') >= 0,
        'the line to be printed',
      );
      final line = row('jeansh select me please');
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      String cell(int col) {
        final at = render.localToGlobal(
          render.getOffset(CellOffset(col, line)) +
              Offset(render.cellSize.width / 2, render.lineHeight / 2),
        );
        return 'move ${at.dx} ${at.dy}';
      }

      Future<void> copies(List<String> steps, String text) async {
        await Clipboard.setData(const ClipboardData(text: 'untouched'));
        await _osMouse(tester, steps);
        await _until(
          tester,
          () async => await _clipboard() != 'untouched',
          'something to be copied, expecting "$text"',
        );
        expect(await _clipboard(), text);
      }

      // The second click held on "select", dragged right across " me": a
      // quick drag and a slow one.
      for (final hold in [0, 300]) {
        await copies([
          cell(8),
          'clickstate 1',
          'down',
          'sleep 30',
          'up',
          // About 400 ms from press to press on a Mac runner, past Flutter's
          // 300 ms for a touch and inside the 500 ms of a mouse.
          'sleep 200',
          'clickstate 2',
          'down',
          if (hold > 0) 'sleep $hold',
          for (var col = 9; col <= 15; col++) cell(col),
          'up',
          'clickstate 0',
        ], 'select me');
        // And leftwards, back across "jeansh".
        await copies([
          cell(8),
          'sleep 700',
          'clickstate 1',
          'down',
          'sleep 30',
          'up',
          // About 400 ms from press to press on a Mac runner, past Flutter's
          // 300 ms for a touch and inside the 500 ms of a mouse.
          'sleep 200',
          'clickstate 2',
          'down',
          if (hold > 0) 'sleep $hold',
          for (var col = 7; col >= 2; col--) cell(col),
          'up',
          'clickstate 0',
        ], 'jeansh select');
        // A plain drag after them is a fresh selection of characters.
        await copies([
          'sleep 700',
          cell(2),
          'down',
          'sleep 300',
          for (var col = 3; col <= 8; col++) cell(col),
          'up',
        ], 'ansh se');
      }
      await _closeTabs(tester);
    });
  });

  // #126: under a program that tracks the mouse — every mode on, as Claude
  // Code's fullscreen view asks — a drag is the program's, so it selects and
  // copies for itself: the press, the moves and the release, a double click
  // as two whole clicks, and never a press left without its release, which
  // used to leave Claude Code dragging. Shift+drag stays the terminal's own
  // selection and copies. The program here records what it is sent.
  _test(
    'a program tracking the mouse gets a drag and a double click whole, and '
    'Shift+drag still copies',
    skip: Platform.isWindows ? _powershell : null,
    (tester) async {
      await _realPointer(() async {
        await _launch(tester);
        final view = await _localShell(tester);
        _run(view, 'echo jeansh select me');
        final lines = view.terminal.buffer.lines;
        var row = -1;
        await _until(tester, () {
          for (var i = 0; i < lines.length; i++) {
            if (lines[i].getText().startsWith('jeansh select me')) row = i;
          }
          return row >= 0;
        }, 'the line to be printed');
        final got = await _record(tester, view, bracketed: false, mouse: true);

        final render = tester
            .state<TerminalViewState>(find.byType(TerminalView))
            .renderTerminal;
        String cell(int col) {
          final at = render.localToGlobal(
            render.getOffset(CellOffset(col, row)) +
                Offset(render.cellSize.width / 2, render.lineHeight / 2),
          );
          return 'move ${at.dx} ${at.dy}';
        }

        final drag = [
          cell(0),
          'down',
          'sleep 300',
          for (var col = 1; col <= 15; col++) cell(col),
          'up',
        ];
        await _osMouse(tester, drag);
        await _osMouse(tester, [
          cell(8),
          for (var i = 0; i < 2; i++) ...['down', 'sleep 30', 'up', 'sleep 60'],
          'sleep 400',
        ]);

        await Clipboard.setData(const ClipboardData(text: 'untouched'));
        await _hearing(() async {
          // Shift held past the release, as a hand holds it: the app may
          // hear a key before the pointer events sent ahead of it, and xterm2
          // reads Shift as the drag starts, not at the press.
          await _osMouse(tester, [
            'shiftdown',
            'sleep 200',
            ...drag,
            'sleep 500',
            'shiftup',
          ]);
          await _until(
            tester,
            () async => await _clipboard() != 'untouched',
            'Shift+drag to copy',
          );
        });
        expect(await _clipboard(), 'jeansh select me');

        final bytes = await got.bytes('the mouse');
        final said = bytes.replaceAll('\x1b', 'ESC');
        int count(String pattern) => RegExp(pattern).allMatches(bytes).length;
        // The drag's press and the double click's two, each with its release.
        expect(count(r'\x1b\[<0;\d+;\d+M'), 3, reason: said);
        expect(count(r'\x1b\[<0;\d+;\d+m'), 3, reason: said);
        expect(count(r'\x1b\[<32;\d+;\d+M'), greaterThan(0), reason: said);
        expect(
          bytes,
          matches(RegExp(r'\x1b\[<0;1;\d+M')),
          reason: 'a press where the drag began: $said',
        );

        await _closeTabs(tester);
      });
    },
  );

  // #126: on a Mac ⌘ is the link key as well as the copy key. Under the
  // kitty protocol, which Claude Code turns on, xterm2 sent a lone ⌘ to the
  // program as a key, and a key sent lets the selection go, so ⌘C copied
  // nothing. Selected with the real pointer and copied with real keys.
  _test(
    'on a Mac, ⌘C copies a selection under the kitty keyboard protocol',
    skip: Platform.isMacOS ? null : '⌘ is the link key on a Mac alone',
    (tester) async {
      await _realPointer(() async {
        await _launch(tester);
        final view = await _localShell(tester);
        _run(view, 'echo jeansh select me');
        final lines = view.terminal.buffer.lines;
        var row = -1;
        await _until(tester, () {
          for (var i = 0; i < lines.length; i++) {
            if (lines[i].getText().startsWith('jeansh select me')) row = i;
          }
          return row >= 0;
        }, 'the line to be printed');
        // Flags 1 and 4, Claude Code's.
        _run(view, r"printf '\033[>5u'");
        await _until(
          tester,
          () => view.terminal.kittyKeyboardMode == 5,
          'the kitty protocol to be on',
        );

        final render = tester
            .state<TerminalViewState>(find.byType(TerminalView))
            .renderTerminal;
        String cell(int col) {
          final at = render.localToGlobal(
            render.getOffset(CellOffset(col, row)) +
                Offset(render.cellSize.width / 2, render.lineHeight / 2),
          );
          return 'move ${at.dx} ${at.dy}';
        }

        await _osMouse(tester, [
          cell(0),
          'down',
          'sleep 300',
          for (var col = 1; col <= 15; col++) cell(col),
          'up',
        ]);
        // Copy on select has copied it already; ⌘C must copy it again.
        await Clipboard.setData(const ClipboardData(text: 'untouched'));
        await _hearing(() async {
          await _osMouse(tester, ['cmdc']);
          await _until(
            tester,
            () async => await _clipboard() != 'untouched',
            '⌘C to copy',
          );
        });
        expect(await _clipboard(), 'jeansh select me');

        _run(view, r"printf '\033[<u'");
        await _closeTabs(tester);
      });
    },
  );

  // #126: on a Mac a trackpad's two-finger scroll reaches Flutter as a pan,
  // never a wheel, and only the Cocoa embedder makes one from the system's
  // own phased scroll events. So the scroll is posted to this process as
  // AppKit would get it from a trackpad (see [_trackpad]): over a plain
  // shell's scrollback, and over a program reading the mouse after a click
  // on its bottom row, where Claude Code's prompt is — a pan's wheel events
  // went to that click's cell rather than the pointer's.
  _test(
    'a trackpad scroll moves the scrollback and reaches a program that reads '
    'the mouse at the pointer',
    skip: Platform.isMacOS
        ? null
        : "a phased trackpad scroll is posted through a Mac's CoreGraphics",
    (tester) async {
      await _realPointer(() async {
        await _launch(tester);
        final dir = _scratch();

        final view = await _localShell(tester);
        _run(view, 'seq 1 400');
        await _until(
          tester,
          () => _text(view).any((line) => line.trim() == '400'),
          'seq to print 400 lines',
        );
        final scroll = tester.state<ScrollableState>(
          find
              .descendant(
                of: find.byType(TerminalView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        // Off the bottom first, so a pan either way has room to move it.
        scroll.position.jumpTo(scroll.position.maxScrollExtent - 600);
        await tester.pump();
        final from = scroll.position.pixels;
        final box = tester.getRect(find.byType(TerminalView));
        await _trackpad(tester, box.center);
        expect(
          scroll.position.pixels,
          isNot(from),
          reason: 'the scrollback, from $from',
        );

        // writing what it is sent to a file a byte at a time: cat would hold it
        // in its buffer.
        // writing what it is sent to a file a byte at a time, as cat would buffer it.
        final got = File('${dir.path}/wheel');
        _run(
          view,
          r"printf '\033[?1049h\033[?1000h\033[?1006h'; stty raw -echo; "
          'dd bs=1 of=${got.path} 2>/dev/null',
        );
        await _until(
          tester,
          () => view.terminal.isUsingAltBuffer && got.existsSync(),
          'the program to take the mouse',
        );
        await tester.tapAt(Offset(box.center.dx, box.bottom - 12));
        await tester.pump(const Duration(milliseconds: 500));
        final render = tester
            .state<TerminalViewState>(find.byType(TerminalView))
            .renderTerminal;
        final cell = render.getCellOffset(render.globalToLocal(box.center));
        await _trackpad(tester, box.center);
        final wheel = RegExp(r'\x1b\[<6[45];(\d+);(\d+)M');
        await _until(
          tester,
          () => wheel.hasMatch(got.readAsStringSync()),
          'a wheel event to reach the program',
        );
        final at = {
          for (final m in wheel.allMatches(got.readAsStringSync()))
            '${m[1]};${m[2]}',
        };
        expect(at, {'${cell.x + 1};${cell.y + 1}'}, reason: 'the pointer cell');

        view.terminal.keyInput(TerminalKey.keyC, ctrl: true);
        await _closeTabs(tester);
      });
    },
  );

  // JEANSH-D ("cant scrolling to the terminal panel", 1.0.99 on a Mac): the
  // scrollback must move for a wheel and for a trackpad, in a plain shell and
  // in a tmux pane, and after a gesture the window never saw the end of —
  // ⌘+Tab mid-drag, a held double-click drag. Each is the 2x2: the scrollback
  // moves (positive), and nothing else does — the screen's text, the number of
  // lines and the clipboard stay as they were (negative). Reported, not gated;
  // reverting #211's "a new press ends a held gesture" is its mutation.
  const clicked = [
    ['plain shell, wheel', false, 'wheel', <String>[]],
    ['tmux pane, wheel', true, 'wheel', <String>[]],
    ['tmux pane, trackpad', true, 'trackpad', <String>[]],
    [
      'after ⌘+Tab mid-drag, then a click',
      false,
      'trackpad',
      ['down', 'move +40 +0', 'cmdtab', 'activate', 'forget', 'down', 'up'],
    ],
    [
      'after a right-click menu and Escape',
      false,
      'trackpad',
      ['rdown', 'sleep 40', 'rup', 'sleep 700', 'escape', 'sleep 300'],
    ],
    [
      'after a right-click menu and Escape, settled',
      false,
      'trackpad',
      ['rdown', 'sleep 40', 'rup', 'sleep 700', 'escape', 'sleep 300'],
    ],
    [
      'after ⌘= and ⌘− change the text size',
      false,
      'trackpad',
      ['cmdequal', 'cmdminus'],
    ],
    [
      'after a held double-click drag',
      false,
      'trackpad',
      [
        'clickstate 1', 'down', 'up', 'clickstate 2', 'down', //
        'move +60 +0', 'sleep 800', 'up', 'clickstate 0',
      ],
    ],
  ];
  for (final [name, tmux, how, before] in clicked) {
    _test(
      'the scrollback moves and nothing else does: $name',
      skip: Platform.isMacOS
          ? null
          : 'a Mac wheel and trackpad, through CoreGraphics',
      (tester) async {
        await _realPointer(() async {
          await _launch(tester);
          final view = await _localShell(tester, tmux: tmux as bool);
          _run(view, 'seq 1 400');
          await _until(
            tester,
            () => _text(view).any((line) => line.trim() == '400'),
            'seq to print 400 lines',
          );
          final scroll = tester.state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(TerminalView),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          final box = tester.getRect(find.byType(TerminalView));
          final c = box.center;
          String at(String step) {
            final [verb, dx, dy] = step.split(' ');
            return 'move ${c.dx + double.parse(dx)} ${c.dy + double.parse(dy)}';
          }

          await Clipboard.setData(const ClipboardData(text: 'untouched'));
          final steps = [
            'move ${c.dx} ${c.dy}',
            for (final step in before as List<String>)
              step.startsWith('move +') ? at(step) : step,
          ];
          final barriers = find.byType(ModalBarrier).evaluate().length;
          final escapeAt = steps.indexOf('escape');
          if (escapeAt < 0) {
            await _osMouse(tester, steps);
          } else {
            // The OS steps are not pumped while they go, so a menu the
            // right-click opens is not there yet when the next step is the
            // Escape: the click first, the frames, and then the key.
            await _osMouse(tester, steps.sublist(0, escapeAt));
            await tester.pump(const Duration(milliseconds: 800));
            expect(
              find.byType(ModalBarrier).evaluate().length,
              greaterThan(barriers),
              reason: 'the right-click opened no menu to close',
            );
            await _osMouse(tester, steps.sublist(escapeAt));
            await tester.pump(const Duration(milliseconds: 800));
            expect(
              find.byType(ModalBarrier).evaluate().length,
              barriers,
              reason: 'the Escape did not close the context menu',
            );
          }
          // #419: what is under the pointer, who has the focus and how many
          // routes and barriers there are, before the scroll and after it.
          void diagnose(String when) {
            if (!'$name'.contains('Escape')) return;
            final hit = HitTestResult();
            WidgetsBinding.instance.hitTestInView(hit, c, tester.view.viewId);
            final path = [
              for (final e in hit.path.take(10)) '${e.target.runtimeType}',
            ];
            final navigators = find.byType(Navigator).evaluate().toList();
            debugPrint(
              'DIAG $when ($name): hit ${path.join(' > ')}; '
              'navigators ${navigators.length}, '
              'first can pop ${navigators.isEmpty ? null : Navigator.of(navigators.first).canPop()}, '
              'modal barriers ${find.byType(ModalBarrier).evaluate().length}, '
              'primary focus ${FocusManager.instance.primaryFocus}',
            );
          }

          if ('$name'.contains('settled')) await tester.pumpAndSettle();
          diagnose('before the scroll');
          await Clipboard.setData(const ClipboardData(text: 'untouched'));
          scroll.position.jumpTo(scroll.position.maxScrollExtent - 600);
          await tester.pump();
          final from = scroll.position.pixels;
          final text = _text(view).join('\n');
          final lines = view.terminal.buffer.lines.length;

          if (how == 'wheel') {
            await _osMouse(tester, ['move ${c.dx} ${c.dy}', 'wheel 15']);
          } else {
            await _trackpad(tester, c);
          }
          diagnose('after the scroll');

          expect(
            scroll.position.pixels,
            isNot(from),
            reason: 'the scrollback, from $from ($name)',
          );
          expect(_text(view).join('\n'), text, reason: 'the screen ($name)');
          expect(view.terminal.buffer.lines.length, lines);
          expect(
            (await Clipboard.getData(Clipboard.kTextPlain))?.text,
            'untouched',
            reason: 'the clipboard ($name)',
          );
          await _closeTabs(tester);
        });
      },
    );
  }

  // #261: a tmux tab rebuilds its terminal from a capture when it attaches
  // again, and a capture holds text, not modes: a program that had turned the
  // mouse on stopped getting the wheel, which scrolled Jeansh's own scrollback
  // instead, until it said so again. Real X wheel events, before and after the
  // tab's tmux client is cut and the tab reconnected. 2x2: a program that
  // reads the mouse is sent the wheel both times (positive) and its
  // scrollback is not touched; a program that does not is sent nothing and
  // the scrollback moves (negative). Mutation: skip the mode replay in
  // TmuxSession._fill, which fails the first case after the reconnect.
  for (final mouse in [true, false]) {
    _test(
      'a tmux tab ${mouse ? 'keeps' : 'invents no'} mouse tracking across a '
      'reconnect: the wheel ${mouse ? 'reaches the program' : 'scrolls the '
                'scrollback'}',
      skip: Platform.isLinux ? null : 'the wheel goes through xdotool on Xvfb',
      (tester) async {
        await _launch(tester);
        final dir = _scratch();
        final got = File('${dir.path}/wheel');
        var view = await _localShell(tester, tmux: true);
        _run(
          view,
          mouse
              ? r"printf '\033[?1049h\033[?1000h\033[?1002h\033[?1006h'; "
                    'stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null'
              : 'seq 1 400; stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null',
        );
        await _until(
          tester,
          () =>
              got.existsSync() &&
              (!mouse ||
                  (view.terminal.isUsingAltBuffer &&
                      view.terminal.mouseMode != MouseMode.none)),
          'the program to start',
        );
        if (!mouse) {
          await _until(
            tester,
            () => _text(view).any((line) => line.trim() == '400'),
            'seq to print 400 lines',
          );
        }

        // A wheel up over the middle of the terminal, as a hand makes it.
        Future<void> wheel() async {
          final box = tester.getRect(find.byType(TerminalView).first);
          final window = await _windowRect();
          final ratio = tester.view.devicePixelRatio;
          final frame = (window.width - tester.view.physicalSize.width) / 2;
          final x = (window.left + frame + box.center.dx * ratio).round();
          final y = (window.top + frame + box.center.dy * ratio).round();
          await _xdo(['windowfocus', '--sync', await _window()]);
          await _realPointer(() async {
            await _xdo([
              'mousemove', '$x', '$y', 'sleep', '0.2', //
              'click', '--repeat', '4', '--delay', '80', '4',
            ]);
            await tester.pump(const Duration(milliseconds: 400));
          });
        }

        ScrollableState scroll() => tester.state<ScrollableState>(
          find
              .descendant(
                of: find.byType(TerminalView).first,
                matching: find.byType(Scrollable),
              )
              .first,
        );
        final wheelEvent = RegExp(r'\x1b\[<6[45];\d+;\d+M');
        // What reached the program, and where the scrollback is, after one.
        Future<void> check(String when) async {
          final heard = got.readAsStringSync().length;
          final from = scroll().position.pixels;
          await wheel();
          if (mouse) {
            await _until(
              tester,
              () =>
                  wheelEvent.hasMatch(got.readAsStringSync().substring(heard)),
              'an SGR wheel event to reach the program $when '
              '(it was sent ${got.readAsStringSync().substring(heard)})',
            );
          } else {
            expect(
              got.readAsStringSync().length,
              heard,
              reason: 'the wheel reached a program that never asked $when',
            );
            expect(
              scroll().position.pixels,
              isNot(from),
              reason: 'the scrollback did not move $when',
            );
          }
        }

        await check('before the reconnect');

        // The tab's tmux client dies, as a dropped connection takes it; the
        // session and its program stay. The tab goes to Reconnect.
        final clients = await Process.run('tmux', [
          'list-clients',
          '-F',
          '#{client_pid}',
        ]);
        for (final pid in '${clients.stdout}'.trim().split('\n')) {
          Process.killPid(int.parse(pid));
        }
        final reconnect = find.byWidgetPredicate(
          (w) => w is Tooltip && w.message == 'Reconnect',
        );
        await _until(
          tester,
          () => reconnect.evaluate().isNotEmpty,
          'the tab to offer Reconnect',
        );
        final before = view.terminal;
        await tester.tap(reconnect.first);
        // A new terminal, not the ended tab's old one, drawn from the capture.
        await _until(tester, () {
          final shown = find.byType(TerminalView).evaluate();
          if (shown.isEmpty) return false;
          final now = shown.first.widget as TerminalView;
          // The alternate screen of a program that drew nothing holds no text.
          return !identical(now.terminal, before) &&
              (mouse ? now.terminal.isUsingAltBuffer : _text(now).isNotEmpty);
        }, 'the tab to be rebuilt from the capture');
        await tester.pump(const Duration(seconds: 1));
        view =
            find.byType(TerminalView).evaluate().first.widget as TerminalView;
        if (mouse) {
          await _until(
            tester,
            () => view.terminal.isUsingAltBuffer,
            'the rebuilt terminal on the alternate screen',
          );
        }
        await check('after the reconnect');

        await _closeTabs(tester);
      },
    );
  }

  // Sentry JEANSH-G: in a tmux pane running Claude Code the wheel stopped
  // scrolling while PageUp still did. A right press is kept from a program
  // that reads the mouse while the menu has it, and a release that never came
  // kept it so — the wheel held from the program — until the next
  // right-click. A wheel over a terminal now also says in the app log where
  // it went. Real X wheel and right button. 2x2 over the program:
  //  wheel: reads the mouse (1003, SGR, alternate screen) -> the wheel reaches
  //         it as ESC[<64; and the log says "program as wheel" (positive).
  //  menu:  the same, after a right-click opened the pane's menu and Escape
  //         shut it -> still the program's.
  //  lost:  the same, after a right press whose release the app never heard
  //         -> still the program's, the hold given back by the wheel itself.
  //  shell: a plain shell reads no mouse -> nothing reaches it, the
  //         scrollback moves and the log says "scrollback" (negative).
  // X gives a press's release to the window that took the press whatever
  // happens meanwhile, so a lost one is made the way the app would see it:
  // the release is kept from the app by the test binding. Mutation: return at
  // once from _rightLost in terminal_page.dart, which fails the lost case.
  for (final kind in ['wheel', 'menu', 'lost', 'shell']) {
    final mouse = kind != 'shell';
    _test(
      'a wheel over a tmux pane ${switch (kind) {
        'wheel' => 'reaches a program that reads the mouse, and says so',
        'menu' => 'still reaches the program after the pane\'s menu',
        'lost' => 'still reaches the program after a right release was lost',
        _ => 'scrolls the scrollback of a shell, and says so',
      }}',
      skip: Platform.isLinux ? null : 'the wheel goes through xdotool on Xvfb',
      (tester) async {
        await _launch(tester);
        final dir = _scratch();
        final got = File('${dir.path}/wheel');
        final view = await _localShell(tester, tmux: true);
        _run(
          view,
          mouse
              ? r"printf '\033[?1049h\033[?1003h\033[?1006h'; "
                    'stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null'
              : 'seq 1 400; stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null',
        );
        await _until(
          tester,
          () =>
              got.existsSync() &&
              (!mouse ||
                  (view.terminal.isUsingAltBuffer &&
                      view.terminal.mouseMode != MouseMode.none)),
          'the program to start',
        );
        if (!mouse) {
          await _until(
            tester,
            () => _text(view).any((line) => line.trim() == '400'),
            'seq to print 400 lines',
          );
        }
        await tester.pump(const Duration(milliseconds: 300));

        // The middle of the terminal, in the display's own pixels.
        final box = tester.getRect(find.byType(TerminalView).first);
        final window = await _windowRect();
        final ratio = tester.view.devicePixelRatio;
        final frame = (window.width - tester.view.physicalSize.width) / 2;
        final x = (window.left + frame + box.center.dx * ratio).round();
        final y = (window.top + frame + box.center.dy * ratio).round();
        bool held() => view.controller!.suspendedPointerInputs;

        if (kind == 'menu') {
          await _realPointer(() async {
            await _realRightClick(tester, box.center);
            await _until(
              tester,
              () => find.text('Paste').evaluate().isNotEmpty,
              'a right-click to open the pane\'s menu',
            );
          });
          await _escape(tester);
          await _until(
            tester,
            () => find.text('Paste').evaluate().isEmpty,
            'Escape to close the pane\'s menu',
          );
        }
        if (kind == 'lost') {
          await _xdo(['windowfocus', '--sync', await _window()]);
          await _realPointer(() async {
            await _xdo(['mousemove', '$x', '$y', 'sleep', '0.2']);
            await tester.pump(const Duration(milliseconds: 200));
            await _xdo(['mousedown', '3', 'sleep', '0.2']);
            await tester.pump(const Duration(milliseconds: 200));
          });
          // The release, kept from the app, as a window that lost the
          // pointer loses it.
          await _xdo(['mouseup', '3', 'sleep', '0.3']);
          await tester.pump(const Duration(milliseconds: 300));
          expect(
            held(),
            isTrue,
            reason:
                'the right press was not kept from the program, so its '
                'lost release proves nothing',
          );
          expect(
            find.text('Paste'),
            findsNothing,
            reason: 'a menu opened with no release',
          );
        }
        // Motion, under 1003, may have come; a wheel event may not yet.
        final wheelEvent = RegExp(r'\x1b\[<6[45];\d+;\d+M');
        expect(
          wheelEvent.hasMatch(got.readAsStringSync()),
          isFalse,
          reason: 'a wheel event before the wheel',
        );

        int logged(String to) =>
            'scroll wheel → $to'.allMatches(appLog.current).length;
        const routes = [
          'program as wheel',
          'program as arrows',
          'scrollback',
          'held from the program',
        ];
        inputLog.flush();
        final before = {for (final to in routes) to: logged(to)};
        ScrollableState scroll() => tester.state<ScrollableState>(
          find
              .descendant(
                of: find.byType(TerminalView).first,
                matching: find.byType(Scrollable),
              )
              .first,
        );
        final from = scroll().position.pixels;

        // A wheel up as a hand makes it. In the lost case with no move
        // first, so nothing but the wheel tells the app the button is up.
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _realPointer(() async {
          if (kind != 'lost') {
            await _xdo(['mousemove', '$x', '$y', 'sleep', '0.2']);
          }
          await _xdo(['click', '--repeat', '4', '--delay', '80', '4']);
          await tester.pump(const Duration(milliseconds: 400));
        });
        Map<String, int> added() {
          inputLog.flush();
          return {for (final to in routes) to: logged(to) - before[to]!};
        }

        if (mouse) {
          await _until(
            tester,
            () => wheelEvent.hasMatch(got.readAsStringSync()),
            'an SGR wheel event to reach the program '
            '(it was sent ${jsonEncode(got.readAsStringSync())}, '
            'the log added ${added()})',
          );
          final log = added();
          expect(log['program as wheel'], greaterThan(0), reason: '$log');
          for (final to in routes.skip(1)) {
            expect(log[to], 0, reason: 'the wheel logged as $to: $log');
          }
          expect(held(), isFalse, reason: 'the wheel still held after it');
        } else {
          await tester.pump(const Duration(milliseconds: 600));
          expect(
            got.readAsStringSync(),
            isEmpty,
            reason: 'the wheel reached a shell that never asked',
          );
          expect(
            scroll().position.pixels,
            isNot(from),
            reason: 'the scrollback did not move',
          );
          final log = added();
          expect(log['scrollback'], greaterThan(0), reason: '$log');
          for (final to in routes.where((to) => to != 'scrollback')) {
            expect(log[to], 0, reason: 'the wheel logged as $to: $log');
          }
        }

        await _closeTabs(tester);
      },
    );
  }

  // Sentry JEANSH-H: Claude Code stopped scrolling with the wheel while
  // PageUp still worked, after tabs had opened and closed. xterm2 turns a
  // scroll into wheel events through a listener on its scroll view's
  // ScrollPosition; Flutter makes a new position when the view moves in the
  // tree — a tab page sliding a slot when a tab before it closes — and
  // xterm2 5.2.0 never moved that listener to it, so the wheel reached
  // nothing for as long as the terminal lived. The log's route still read
  // "program as wheel"; it now says how many reports left and where.
  // A second Local shell under tmux, the UI text size stepped up and down by
  // Ctrl+= and Ctrl+− as the report's log shows, then a real X wheel. 2x2:
  //  moved:  the program reads the mouse (1003, SGR, alternate screen) and
  //          the tab before it closes -> the wheel reaches it as ESC[<64;
  //          at a cell inside its pane, the log saying it was sent
  //          (positive; red under the mutation).
  //  stayed: the same with no tab closed -> the same.
  //  shell moved / shell stayed: a plain shell -> nothing reaches it, the
  //          scrollback moves, the log says "scrollback" (negative).
  // Mutation: third_party/xterm2's InfiniteScrollView `set position` back to
  // moving markNeedsLayout, which fails moved.
  for (final (mouse, moved) in [
    (true, true),
    (true, false),
    (false, true),
    (false, false),
  ]) {
    _test(
      'a wheel over a tmux pane '
      '${mouse ? 'reaches the program' : 'scrolls a shell\'s scrollback'} '
      '${moved ? 'after the tab before it closed' : 'with no tab closed'}, '
      'the UI text size changed on the way',
      skip: Platform.isLinux ? null : 'the wheel goes through xdotool on Xvfb',
      (tester) async {
        addTearDown(() => uiTextSize.choose(1));
        await _launch(tester);
        await uiTextSize.choose(1);
        final dir = _scratch();
        final got = File('${dir.path}/wheel');
        final first = await _localShell(tester, tmux: true);

        // A second shell, after the first on the strip.
        final close = find.byWidgetPredicate(
          (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
        );
        final before = close.evaluate().length;
        await tester.tapAt(
          tester.getCenter(
            find
                .ancestor(of: close.first, matching: find.byType(InkWell))
                .first,
          ),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await _pick(tester, 'Duplicate session');
        TerminalView? second() => find
            .byType(TerminalView)
            .evaluate()
            .map((element) => element.widget as TerminalView)
            .where(
              (each) =>
                  each.terminal != first.terminal &&
                  (each.focusNode?.hasFocus ?? false),
            )
            .firstOrNull;
        await _until(
          tester,
          () =>
              close.evaluate().length == before + 1 &&
              second() != null &&
              _text(second()!).isNotEmpty,
          'a second Local shell, shown and drawn',
        );
        final terminal = second()!.terminal;
        Finder view() => find.byWidgetPredicate(
          (w) => w is TerminalView && w.terminal == terminal,
        );
        _run(
          second()!,
          mouse
              ? r"printf '\033[?1049h\033[?1003h\033[?1006h'; "
                    'stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null'
              : 'seq 1 400; stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null',
        );
        await _until(
          tester,
          () =>
              got.existsSync() &&
              (!mouse ||
                  (terminal.isUsingAltBuffer &&
                      terminal.mouseMode != MouseMode.none)),
          'the program to start',
        );

        // The UI text size up and down by the keys, as in the report.
        Future<void> keys(String chord) async {
          await _xdo(['windowfocus', '--sync', await _window()]);
          await _xdo(['key', '--clearmodifiers', chord]);
          await tester.pump(const Duration(milliseconds: 300));
        }

        // Counted from a line of the test's own: the log keeps its last 1000
        // lines, so a count over all of it can stand still as lines go.
        const keysMark = 'e2e: JEANSH-H text size keys';
        appLog.add(keysMark);
        int sizes() {
          final all = appLog.current;
          return 'setting ui text size'
              .allMatches(all.substring(all.lastIndexOf(keysMark)))
              .length;
        }

        for (final chord in [
          'ctrl+equal',
          'ctrl+equal',
          'ctrl+equal',
          'ctrl+minus',
          'ctrl+minus',
          'ctrl+minus',
        ]) {
          await keys(chord);
        }
        await _until(
          tester,
          () => (uiTextSize.value * 100).round() == 100,
          'the UI text size back at 100%',
          timeout: const Duration(seconds: 5),
        );
        expect(
          sizes(),
          greaterThanOrEqualTo(6),
          reason: 'the keys never reached the UI text size',
        );

        if (moved) {
          // The first tab's own close button: the first on the strip.
          await tester.tap(close.first);
          await _until(
            tester,
            () =>
                close.evaluate().length == before &&
                view().evaluate().isNotEmpty,
            'the first tab to close and the second to show',
          );
        }
        await tester.pump(const Duration(milliseconds: 500));

        final wheelEvent = RegExp(r'\x1b\[<64;(\d+);(\d+)M');
        expect(
          wheelEvent.hasMatch(got.readAsStringSync()),
          isFalse,
          reason: 'a wheel event before the wheel',
        );
        ScrollableState scroll() => tester.state<ScrollableState>(
          find.descendant(of: view(), matching: find.byType(Scrollable)).first,
        );
        final from = scroll().position.pixels;
        inputLog.flush();
        // A line of the test's own to read the log from: the log keeps its
        // last 1000 lines, so an offset into it would drift.
        const mark = 'e2e: JEANSH-H wheel starts';
        appLog.add(mark);

        final box = tester.getRect(view());
        final window = await _windowRect();
        final ratio = tester.view.devicePixelRatio;
        final frame = (window.width - tester.view.physicalSize.width) / 2;
        final x = (window.left + frame + box.center.dx * ratio).round();
        final y = (window.top + frame + box.center.dy * ratio).round();
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _realPointer(() async {
          await _xdo(['mousemove', '$x', '$y', 'sleep', '0.2']);
          await _xdo(['click', '--repeat', '4', '--delay', '80', '4']);
          await tester.pump(const Duration(milliseconds: 400));
        });
        String logged() {
          inputLog.flush();
          final all = appLog.current;
          return all.substring(all.lastIndexOf(mark));
        }

        if (mouse) {
          await _until(
            tester,
            () => wheelEvent.hasMatch(got.readAsStringSync()),
            'an SGR wheel event to reach the program '
            '(it was sent ${jsonEncode(got.readAsStringSync())}, '
            'the log added ${jsonEncode(logged())})',
          );
          // Every report at a cell inside the pane tmux holds.
          for (final m in wheelEvent.allMatches(got.readAsStringSync())) {
            expect(int.parse(m[1]!), inInclusiveRange(1, terminal.viewWidth));
            expect(int.parse(m[2]!), inInclusiveRange(1, terminal.viewHeight));
          }
          expect(
            logged(),
            matches(
              RegExp(
                r'scroll wheel → program as wheel \(session \d+ pane %\d+, '
                r'grid \d+x\d+, tmux \d+x\d+\)( ×\d+)?, sent [1-9]\d* at '
                r'\d+;\d+',
              ),
            ),
          );
          expect(logged(), isNot(contains('differs from tmux')));
        } else {
          await tester.pump(const Duration(milliseconds: 600));
          expect(
            got.readAsStringSync(),
            isEmpty,
            reason: 'the wheel reached a shell that never asked',
          );
          expect(
            scroll().position.pixels,
            isNot(from),
            reason: 'the scrollback did not move',
          );
          expect(logged(), contains('scroll wheel → scrollback (session'));
          expect(logged(), isNot(contains('program as wheel')));
        }

        await _closeTabs(tester);
      },
    );
  }

  // A tap on a tmux pane asks tmux for the pane's mouse modes and puts the
  // LOCAL terminal right when it differs ("masi kena bug tidak bisa scroll
  // claude app randomly"). To make only the local side differ, the test
  // writes the mode sequence straight into the pane's own Terminal object
  // (the test runs in the app's process): going through the program would go
  // through tmux as well, which would change tmux's flags and leave the two
  // sides agreeing. That is the real fault's shape: tmux holds the program's
  // modes, and what reached this terminal did not (output dropped around a
  // reconnect, a mode set while the capture was being asked for).
  // Real X wheel and click. 2x2 with the agree case:
  //  lost:  program reads the mouse, local mode wiped -> before the tap the
  //         wheel does not reach it; after the tap it does (positive).
  //  stuck: program reads none, local mode set -> before the tap the program
  //         is sent the wheel; after it nothing is and the scrollback moves.
  //  agree: no desync -> logged as agreeing, nothing put right (negative).
  // Mutation: no resync call in TmuxPaneLayout's onPointerDown, which fails
  // the lost and stuck tap cases. The same three cases run again with no tap:
  // the app goes inactive and resumed, and the resume checks every pane
  // (JEANSH-F: nothing was logged between a reconnect and the report, the app
  // having been inactive many times). Mutation: ResumeObserver never added
  // in app.dart, which fails the lost and stuck resume cases.
  for (final (kind, via) in [
    for (final k in ['lost', 'stuck', 'agree'])
      for (final v in ['tap', 'resume']) (k, v),
  ]) {
    final mouse = kind != 'stuck';
    _test(
      'a ${via == 'tap' ? 'tap on a tmux pane' : 'resume of the app with a tmux pane'} ${kind == 'agree'
          ? 'finds its mouse modes agree and leaves them'
          : kind == 'lost'
          ? 'puts back the mouse mode the terminal lost: the wheel reaches '
                'the program'
          : 'takes away a mouse mode the program never asked for: the wheel '
                'scrolls'}',
      skip: Platform.isLinux ? null : 'the wheel goes through xdotool on Xvfb',
      (tester) async {
        await _launch(tester);
        final dir = _scratch();
        final got = File('${dir.path}/wheel');
        final view = await _localShell(tester, tmux: true);
        _run(
          view,
          mouse
              ? r"printf '\033[?1049h\033[?1000h\033[?1002h\033[?1006h'; "
                    'stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null'
              : 'seq 1 400; stty raw -echo; dd bs=1 of=${got.path} 2>/dev/null',
        );
        await _until(
          tester,
          () =>
              got.existsSync() &&
              (!mouse ||
                  (view.terminal.isUsingAltBuffer &&
                      view.terminal.mouseMode != MouseMode.none)),
          'the program to start',
        );
        if (!mouse) {
          await _until(
            tester,
            () => _text(view).any((line) => line.trim() == '400'),
            'seq to print 400 lines',
          );
        }

        Future<void> pointer(List<String> click) async {
          final box = tester.getRect(find.byType(TerminalView).first);
          final window = await _windowRect();
          final ratio = tester.view.devicePixelRatio;
          final frame = (window.width - tester.view.physicalSize.width) / 2;
          final x = (window.left + frame + box.center.dx * ratio).round();
          final y = (window.top + frame + box.center.dy * ratio).round();
          await _xdo(['windowfocus', '--sync', await _window()]);
          await _realPointer(() async {
            await _xdo(['mousemove', '$x', '$y', 'sleep', '0.2', ...click]);
            await tester.pump(const Duration(milliseconds: 400));
          });
        }

        Future<void> wheel() =>
            pointer(['click', '--repeat', '4', '--delay', '80', '4']);
        // The scrollback's own Scrollable is the innermost under the view:
        // with a mouse mode on, xterm2 wraps it in an InfiniteScrollView
        // whose Scrollable, outside it, turns the wheel into reports and
        // moves with every wheel.
        ScrollableState scroll() => tester.state<ScrollableState>(
          find
              .descendant(
                of: find.byType(TerminalView).first,
                matching: find.byType(Scrollable),
              )
              .last,
        );
        final wheelEvent = RegExp(r'\x1b\[<6[45];\d+;\d+M');
        String heardSince(int from) => got.readAsStringSync().substring(from);
        final differed = RegExp(
          'tmux: pane %\\d+ modes differed \\($via\\), put right',
        );
        final agreed = RegExp('tmux: pane %\\d+ modes agree \\($via\\)');
        int count(RegExp r) => r.allMatches(appLog.current).length;

        // Only the local terminal is changed; tmux keeps what the program set.
        if (kind == 'lost') {
          view.terminal.write('\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l');
        } else if (kind == 'stuck') {
          view.terminal.write('\x1b[?1000h\x1b[?1006h');
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          view.terminal.mouseMode,
          kind == 'lost' ? MouseMode.none : isNot(MouseMode.none),
          reason: 'the desync took ($kind)',
        );

        // Before the tap: what the desynced terminal does.
        var heard = got.readAsStringSync().length;
        var from = scroll().position.pixels;
        if (kind != 'agree') {
          await wheel();
          if (kind == 'lost') {
            expect(
              wheelEvent.hasMatch(heardSince(heard)),
              isFalse,
              reason: 'the wheel reached the program with no mode here',
            );
          } else {
            await _until(
              tester,
              () => wheelEvent.hasMatch(heardSince(heard)),
              'the stuck mode to send the wheel to the program '
              '(it was sent ${heardSince(heard)})',
            );
            // Reported, not scrolled: the scrollback did not move.
            expect(scroll().position.pixels, from, reason: 'it scrolled');
          }
        }

        // The tap, by a real click, or the resume, with no tap at all.
        final putRight = count(differed);
        final same = count(agreed);
        final watched = kind == 'agree' ? agreed : differed;
        final watchedFrom = kind == 'agree' ? same : putRight;
        if (via == 'tap') {
          await pointer(['click', '1']);
        } else {
          // No tap: the app goes inactive and comes back, as a window losing
          // and taking focus or a sleep and a wake does, through the real
          // app's own lifecycle observer. xdotool cannot be relied on to
          // make Flutter's GTK embedder report a focus loss under Xvfb with
          // no window manager, so the state change is sent in-process; the
          // OS side of it is unproven here.
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          await tester.pump(const Duration(milliseconds: 200));
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump(const Duration(milliseconds: 200));
        }
        await _until(
          tester,
          () => count(watched) > watchedFrom,
          'the tap to be checked against tmux (the log)',
        );
        await tester.pump(const Duration(milliseconds: 300));
        if (kind == 'agree') {
          expect(count(differed), putRight, reason: 'put right with no cause');
        } else {
          expect(
            count(agreed),
            same,
            reason: 'said to agree while it differed',
          );
          expect(
            view.terminal.mouseMode,
            kind == 'lost' ? isNot(MouseMode.none) : MouseMode.none,
            reason: 'the terminal now holds what tmux holds',
          );
        }

        // After it.
        heard = got.readAsStringSync().length;
        from = scroll().position.pixels;
        await wheel();
        if (mouse) {
          await _until(
            tester,
            () => wheelEvent.hasMatch(heardSince(heard)),
            'an SGR wheel event to reach the program after the tap '
            '(it was sent ${heardSince(heard)})',
          );
        } else {
          expect(
            heardSince(heard),
            isEmpty,
            reason: 'the wheel reached a program that never asked',
          );
          expect(
            scroll().position.pixels,
            isNot(from),
            reason: 'the scrollback did not move after the tap',
          );
        }

        await _closeTabs(tester);
      },
    );
  }

  // #117: on Linux and Windows the runner draws no title bar, and the app
  // draws its buttons and moves the window from the tab strip's empty space.
  // Pressed with the real pointer, as each goes a way no widget test reaches:
  // on Windows the maximize button is Windows' own to answer, for the snap
  // layouts, and a press on the strip is Flutter's first and then the window
  // manager's, which moves the window while the button is held.
  //
  // Last, as it moves the window every test before it expects where it was.
  // Linux maximizes through a window manager, which Xvfb has none of, so this
  // test starts openbox for itself and stops it after.
  _test(
    'the window buttons and the tab strip move, maximize and restore the '
    'real window',
    skip: Platform.isMacOS
        ? "a Mac's window keeps its own buttons"
        : Platform.isLinux &&
              Process.runSync('sh', ['-c', 'command -v openbox']).exitCode != 0
        ? 'maximizing wants a window manager, and openbox is not installed'
        : null,
    (tester) async {
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      // Put back whatever happens: a test that failed before the end of its
      // body left it set, and the next test then failed on it ("The value of
      // shouldPropagateDevicePointerEvents was changed by the test", run
      // 46149960895). The body still puts it back itself, before the binding
      // checks it.
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      await _launch(tester);
      if (Platform.isLinux) {
        await _window();
        final wm = await Process.start('openbox', []);
        addTearDown(wm.kill);
        await _windowManagerReady(tester);
      }
      final ratio = tester.view.devicePixelRatio;

      // [local], a point in the app, where the real pointer finds it: on
      // Windows the client area's physical pixels, on Linux the screen's,
      // past the frame GTK draws around the view.
      Future<Offset> real(Offset local) async {
        if (Platform.isWindows) return local * ratio;
        final window = await _windowRect();
        final frame = (window.width - tester.view.physicalSize.width) / 2;
        return window.topLeft + Offset(frame, frame) + local * ratio;
      }

      Future<void> click(Offset local, {int times = 1}) async {
        final at = await real(local);
        debugPrint(
          'real click at ${at.dx.round()},${at.dy.round()} for $local, '
          'window ${Platform.isWindows ? '' : await _windowRect()}',
        );
        if (Platform.isWindows) {
          await _winMouse([
            'move ${at.dx.round()} ${at.dy.round()}',
            for (var i = 0; i < times; i++) ...[
              'down',
              'sleep 40',
              'up',
              'sleep 60',
            ],
          ]);
        } else {
          await _xdo(['mousemove', '${at.dx.round()}', '${at.dy.round()}']);
          await _xdo(['click', '--repeat', '$times', '--delay', '100', '1']);
        }
        await tester.pump(const Duration(milliseconds: 300));
      }

      final restored = tester.view.physicalSize;
      Future<void> becomes(String button, String what) =>
          _until(tester, () => _named(button).evaluate().isNotEmpty, what);

      // Maximize, and back.
      if (Platform.isLinux) {
        // The window has the focus, as it has once a person has used it: the
        // click is then Flutter's alone, with no focusing press before it.
        await _xdo(['windowfocus', '--sync', await _window()]);
      }
      await click(tester.getCenter(_named('Maximize')));
      try {
        await becomes('Restore', 'the maximize button to maximize the window');
      } catch (_) {
        if (Platform.isLinux) {
          // Whether the window maximized and only the label is missing, or the
          // click did nothing at all (run 46966210364).
          final win = await _window();
          final state = await Process.run('xprop', [
            '-id',
            win,
            '_NET_WM_STATE',
          ]);
          debugPrint(
            'maximize diag: window ${await _windowRect()}, view '
            '${tester.view.physicalSize} (was $restored), focus '
            '${await _xdo(['getwindowfocus'])} (window $win), mouse '
            '${await _xdo(['getmouselocation'])}, state ${state.stdout}'
            'semantics ${_named('Maximize').evaluate().length} Maximize, '
            '${_named('Restore').evaluate().length} Restore',
          );
        }
        rethrow;
      }
      expect(tester.view.physicalSize.height, greaterThan(restored.height));
      await click(tester.getCenter(_named('Restore')));
      await becomes('Maximize', 'the restore button to restore the window');
      await _until(
        tester,
        () => tester.view.physicalSize == restored,
        'the window to come back to its size',
      );

      // A double-click on the strip's empty space, beside the buttons, does
      // the same, as on any title bar.
      Offset strip() => tester.getCenter(_named('Help')) - const Offset(60, 0);
      await click(strip(), times: 2);
      await becomes('Restore', 'a double-click on the strip to maximize');
      await click(strip(), times: 2);
      await becomes('Maximize', 'a double-click on the strip to restore');
      await _until(
        tester,
        () => tester.view.physicalSize == restored,
        'the window to come back to its size',
      );

      // A drag on the strip moves the window.
      final before = await _windowRect();
      final from = await real(strip());
      if (Platform.isWindows) {
        await _winMouse([
          'move ${from.dx.round()} ${from.dy.round()}',
          'down',
          'sleep 150',
          for (var i = 0; i < 6; i++) ...['moveby -10 8', 'sleep 50'],
          'up',
        ]);
      } else {
        await _xdo(['mousemove', '${from.dx.round()}', '${from.dy.round()}']);
        await _xdo(['mousedown', '1']);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        for (var i = 1; i <= 6; i++) {
          await _xdo([
            'mousemove',
            '${from.dx.round() - 10 * i}',
            '${from.dy.round() + 8 * i}',
          ]);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        await _xdo(['mouseup', '1']);
      }
      await tester.pump(const Duration(milliseconds: 500));
      final moved = (await _windowRect()).topLeft - before.topLeft;
      expect(moved.dx, closeTo(-60, 12), reason: 'the drag moved it $moved');
      expect(moved.dy, closeTo(48, 12), reason: 'the drag moved it $moved');

      // Minimize, and back by the desktop's own hand.
      await tester.tap(_named('Minimize'));
      await tester.pump(const Duration(milliseconds: 800));
      if (Platform.isWindows) {
        expect((await _winMouse(const [])).iconic, isTrue);
        await _winMouse(const ['restore']);
      } else {
        final shown = await Process.run('xdotool', [
          'search', '--onlyvisible', '--name', r'^Jeansh$', //
        ]);
        expect('${shown.stdout}'.trim(), isEmpty, reason: 'still on screen');
        final hidden = (await _xdo(['search', '--name', r'^Jeansh$']))
            .split('\n')
            .first;
        await _xdo(['windowmap', '--sync', hidden]);
      }
      await tester.pump(const Duration(milliseconds: 800));
      expect(_named('Close'), findsOneWidget);
      // In the body: the binding checks it is back before any tear-down runs.
      binding.shouldPropagateDevicePointerEvents = false;
    },
  );

  // A new chat's first message starts a session with `claude --bg`, which a
  // user's host listed running with no pid at first; chat resumed it, and the
  // CLI refused: "That session is running in the background". The stand-in's
  // `--bg` leaves a live process behind, its `agents` lists that session
  // running with no pid twice before it gives one, and its `-p --resume`
  // refuses in the CLI's words while that process lives. Every call it takes
  // goes to ~/.e2e-bg-calls. With `finished`, it lists the session as one
  // that has ended, which `--resume` takes, and the chat continues it.
  for (final finished in [false, true]) {
    _test(
      finished
          ? "a new chat whose session is listed finished is continued, and "
                'not watched'
          : "a new chat's background session, listed first with no pid, is "
                'watched and never resumed',
      skip: !Platform.isLinux
          ? 'the stand-in is the Linux job\'s'
          : Platform.environment['CI'] != 'true' || _claudeInstalled()
          ? "off CI it would write a claude into the user's own home"
          : null,
      (tester) async {
        final home = Platform.environment['HOME']!;
        final claude = File('$home/.local/bin/claude');
        final config = Directory('$home/.claude');
        final calls = File('$home/.e2e-bg-calls');
        final pidFile = File('$home/.e2e-bg-pid');
        final hadConfig = config.existsSync();
        final hadBin = claude.parent.existsSync();
        addTearDown(() {
          if (pidFile.existsSync()) {
            final pid = int.tryParse(pidFile.readAsStringSync().trim());
            if (pid != null) Process.killPid(pid);
          }
          for (final f in [
            claude,
            calls,
            pidFile,
            File('$home/.e2e-bg-looks'),
            File('$home/.e2e-bg-finished'),
          ]) {
            if (f.existsSync()) f.deleteSync();
          }
          if (!hadBin) claude.parent.deleteSync(recursive: true);
          final ours = hadConfig
              ? Directory('${config.path}/projects/jeansh-e2e')
              : config;
          if (ours.existsSync()) ours.deleteSync(recursive: true);
        });
        if (finished) File('$home/.e2e-bg-finished').writeAsStringSync('');
        claude.parent.createSync(recursive: true);
        claude.writeAsStringSync(_bgStandIn);
        Process.runSync('chmod', ['755', claude.path]);

        await _launch(tester);
        await _localShell(tester);
        await tester.tap(find.byTooltip('Chat with Claude'));
        await _until(
          tester,
          () => _composer.evaluate().isNotEmpty,
          'the chat tab to open, its version check passed',
        );
        await tester.enterText(_composer, 'hello');
        await tester.pump();
        await tester.tap(find.byTooltip('Send'));
        final answer = find.textContaining(
          'Answered in the background',
          findRichText: true,
        );
        await _until(
          tester,
          () => answer.evaluate().isNotEmpty,
          "the session's answer in the chat",
          timeout: const Duration(seconds: 40),
        );
        if (finished) {
          await _until(
            tester,
            () => calls.readAsStringSync().contains('--resume'),
            'the finished session continued with --resume',
          );
        }
        await tester.pump(const Duration(seconds: 2));
        await _grab(tester, finished ? 'chat-bg-finished' : 'chat-bg-watched');
        final made = calls.readAsLinesSync();
        final resumes = made.where((c) => c.contains('--resume')).toList();
        final refused = find.textContaining(
          'is running in the background',
          findRichText: true,
        );
        final watching = find.textContaining(
          'Watching “hello” live.',
          findRichText: true,
        );
        if (finished) {
          expect(resumes, hasLength(1), reason: 'calls: $made');
          expect(watching, findsNothing);
          expect(refused, findsNothing);
          expect(
            find.textContaining('Continuing “hello”.', findRichText: true),
            findsOneWidget,
          );
        } else {
          expect(resumes, isEmpty, reason: 'calls: $made');
          expect(watching, findsOneWidget);
          expect(refused, findsNothing);
          expect(
            find.textContaining(
              'Claude is no longer running on this host.',
              findRichText: true,
            ),
            findsNothing,
          );
          // It was listed with no pid before it was watched.
          expect(
            int.parse(File('$home/.e2e-bg-looks').readAsStringSync().trim()),
            greaterThan(2),
          );
        }
        expect(made.any((c) => c.startsWith('stop')), isFalse);
        expect(made.any((c) => c.contains('--fork-session')), isFalse);
        await _closeTabs(tester);
      },
    );
  }

  // #137: a Local shell's chat types into an interactive Claude in a tmux
  // pane, as an SSH host's does (.maestro/chat_two_way on Android). The
  // session is tools/e2e_live_claude.py in a pane of the run's own tmux
  // server (tools/e2e_desktop.sh), with a stand-in claude that lists it, both
  // in the runner's home, which on CI holds no Claude Code of its own.
  _test(
    "a Local shell's chat types into a session's tmux pane, and its answer "
    'comes back',
    skip: !Platform.isLinux
        ? "the session's pane needs the run's own tmux server, which "
              'tools/e2e_desktop.sh gives Linux alone'
        : Platform.environment['CI'] != 'true' || _claudeInstalled()
        ? "off CI it would write a claude into the user's own home"
        : null,
    (tester) async {
      final home = Platform.environment['HOME']!;
      const sid = 'e2e00005-0000-4000-8000-000000000005';
      final claude = File('$home/.local/bin/claude');
      final config = Directory('$home/.claude');
      final agents = File('$home/.e2e-agents.json');
      final script = File('tools/e2e_live_claude.py').absolute;
      expect(script.existsSync(), isTrue, reason: 'no ${script.path}');
      expect(agents.existsSync(), isFalse, reason: '${agents.path} is there');
      final hadConfig = config.existsSync();
      addTearDown(() {
        final shown = Process.runSync('tmux', [
          'capture-pane',
          '-p',
          '-t',
          'e2e-pane',
        ]);
        debugPrint('Pane: ${shown.stdout}${shown.stderr}');
        Process.runSync('tmux', ['kill-session', '-t', 'e2e-pane']);
        if (claude.existsSync()) claude.deleteSync();
        if (agents.existsSync()) agents.deleteSync();
        if (!hadConfig && config.existsSync()) {
          config.deleteSync(recursive: true);
        }
      });
      claude.parent.createSync(recursive: true);
      claude.writeAsStringSync(
        '#!/bin/sh\ncase "\$1" in\n'
        "  --version) echo '2.1.300 (Claude Code)' ;;\n"
        '  agents) cat "\$HOME/.e2e-agents.json" ;;\n'
        '  *) exec cat >/dev/null ;;\nesac\n',
      );
      Process.runSync('chmod', ['755', claude.path]);
      final projects = Directory(
        '${config.path}/projects/${home.replaceAll(RegExp('[/.]'), '-')}',
      )..createSync(recursive: true);
      final transcript = File('${projects.path}/$sid.jsonl')
        ..writeAsStringSync(
          '${jsonEncode({
            'type': 'user',
            'message': {'role': 'user', 'content': 'Earlier question'},
          })}\n'
          '${jsonEncode({
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': 'Earlier answer'},
              ],
            },
          })}\n',
        );
      agents.writeAsStringSync('[]');
      final pane = await Process.run(
        'tmux',
        [
          'new-session', '-d', '-s', 'e2e-pane', '-x', '120', '-y', '30', //
          '-c', home,
          'env PYTHONIOENCODING=utf-8 python3 ${script.path} $sid',
        ],
        environment: const {'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8'},
      );
      expect(pane.exitCode, 0, reason: 'tmux: ${pane.stderr}');
      // The stand-in's own pid, as `claude agents` gives Claude's.
      final states = Directory('${config.path}/sessions');
      final started = DateTime.now().add(const Duration(seconds: 10));
      String? state;
      while ((state = states.existsSync()
              ? states
                    .listSync()
                    .map((f) => f.path)
                    .where((p) => File(p).readAsStringSync().contains(sid))
                    .firstOrNull
              : null) ==
          null) {
        if (DateTime.now().isAfter(started)) fail('the stand-in never started');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final pid = int.parse(state!.split('/').last.replaceAll('.json', ''));
      agents.writeAsStringSync(
        jsonEncode([
          {
            'kind': 'interactive', 'pid': pid, 'sessionId': sid, //
            'name': 'E2E pane session', 'cwd': home, 'status': 'idle',
            'startedAt': 1790000000100,
          },
        ]),
      );

      await _launch(tester);
      await _localShell(tester);
      await tester.tap(find.byTooltip('Chat with Claude'));
      final row = find.text('E2E pane session');
      await _showSessions(tester, row);
      await _until(
        tester,
        () => row.evaluate().isNotEmpty,
        'the live session listed',
      );
      await tester.tap(row.first);
      await _until(
        tester,
        () => find.textContaining('in tmux pane').evaluate().isNotEmpty,
        'the chat to watch the session, typing into its pane',
      );
      final chat = tester.widget<ChatPage>(find.byType(ChatPage)).session.chat;
      String said() => chat.entries
          .map(
            (e) => switch (e) {
              ChatSaid(:final text, :final why) => '$text${why ?? ''}',
              ChatNotice(:final text) => text,
              _ => '$e',
            },
          )
          .join(' | ');

      final field = find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            w.decoration?.hintText == 'Message “E2E pane session”…',
      );
      await _until(tester, () => field.evaluate().isNotEmpty, 'the field');
      await tester.enterText(field, 'hello from the desktop');
      // Send turns on in the frame after the text goes in. Tapped sooner it
      // is still off and sends nothing — which, with no frame waited for,
      // read as a chat that never typed into the pane (run 36875853136).
      await _until(
        tester,
        () =>
            tester
                .widget<IconButton>(
                  find
                      .ancestor(
                        of: find.byTooltip('Send'),
                        matching: find.byType(IconButton),
                      )
                      .first,
                )
                .onPressed !=
            null,
        'Send to turn on',
      );
      await tester.tap(find.byTooltip('Send'));
      final end = DateTime.now().add(const Duration(seconds: 40));
      while (!transcript.readAsStringSync().contains(
        'hello from the desktop',
      )) {
        if (DateTime.now().isAfter(end)) {
          fail('never reached the pane; the chat said: ${said()}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }
      await _until(
        tester,
        () => chat.entries.whereType<ChatSaid>().any(
          (e) => e.text == 'Echo: hello from the desktop',
        ),
        "the stand-in's answer in the chat",
      );
      await _closeTabs(tester);
    },
  );

  // #132. A tab's menu from a right-click the OS itself sends, not one the
  // test makes up inside Flutter: on a desktop the strip is the window's
  // title bar, and what the runner, the window manager or AppKit does with a
  // press there comes before any widget. Not a Mac's Ctrl+click: the
  // binding that makes it a right-click (JeanshBinding) is the app's, and
  // integration_test's is made first; right_click_test.dart holds that one.
  // On Linux under openbox, where there is one, since a
  // window manager is what turns a right-click on a title bar into its
  // window menu; after the window-buttons test, as it may move the window.
  _test('a real right-click on a tab opens its menu', (tester) async {
    final binding = IntegrationTestWidgetsFlutterBinding.instance;
    binding.shouldPropagateDevicePointerEvents = true;
    addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
    await _launch(tester);
    if (Platform.isLinux &&
        Process.runSync('sh', ['-c', 'command -v openbox']).exitCode == 0) {
      await _window();
      final wm = await Process.start('openbox', []);
      addTearDown(wm.kill);
      await Future<void>.delayed(const Duration(seconds: 2));
      await tester.pump();
    }
    await _localShell(tester);
    final close = find.byWidgetPredicate(
      (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
    );
    final tabs = find.byWidgetPredicate(
      (w) =>
          w is Tooltip &&
          ((w.message ?? '').startsWith('Close ') || w.message == 'Reconnect'),
    );
    // Left of its close button, on the chip's title: where a hand aims.
    Offset chip() => tester.getCenter(close.first) - const Offset(40, 0);

    final before = tabs.evaluate().length;
    await _realRightClick(tester, chip());
    await _pick(tester, 'Duplicate session');
    await _until(
      tester,
      () => tabs.evaluate().length == before + 1,
      'a second Local shell',
    );
    await _closeTabs(tester);
    // In the body: the binding checks it is back before any tear-down runs.
    binding.shouldPropagateDevicePointerEvents = false;
  });

  // #448. One menu at a time: the tab chip's menu, the ⋯ menu and a tab
  // group's menu used to be open together on Windows, the ⋯ and the strip
  // sitting above the navigator, whose barrier never saw the press. Every
  // press here is the OS's own (xdotool, Win32 mouse_event), as a hand's.
  // Each step prints a ✅ or ❌ line and the test fails at the end on any ❌,
  // so one log shows every step. A Mac's Help is the native menu bar, outside
  // Flutter, so it does not run there.
  _test(
    'one menu is open at a time: the tab, the ⋯ and a tab group menu',
    skip: Platform.isMacOS
        ? "a Mac's Help is the native menu bar, not a menu Flutter draws"
        : Platform.isLinux &&
              Process.runSync('sh', ['-c', 'command -v openbox']).exitCode != 0
        ? 'maximizing wants a window manager, and openbox is not installed'
        : null,
    (tester) async {
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      await _launch(tester);
      if (Platform.isLinux) {
        await _window();
        final wm = await Process.start('openbox', []);
        addTearDown(wm.kill);
        await _windowManagerReady(tester);
      }
      await _localShell(tester);
      final failures = <String>[];
      void check(String step, bool ok, String what) {
        debugPrint('${ok ? '✅' : '❌'} one-menu $step: $what');
        if (!ok) failures.add('$step: $what');
      }

      final close = find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
      );
      Offset chip() => tester.getCenter(close.first) - const Offset(40, 0);
      Future<void> leftClick(Offset local) async {
        await _osMouse(tester, [
          'move ${local.dx} ${local.dy}',
          'down',
          'sleep 60',
          'up',
        ]);
        await tester.pump(const Duration(milliseconds: 300));
      }

      Future<void> settle() async {
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 250));
        }
      }

      bool shown(String item) => _label(item).evaluate().isNotEmpty;
      const tabMenu = 'Duplicate session';
      const helpMenu = 'Zoom in';
      Future<void> help() async {
        await leftClick(tester.getCenter(_named('Help')));
        await settle();
      }

      Future<void> chipMenu() async {
        await _realRightClick(tester, chip());
        await settle();
      }

      Future<void> groupMenu() async {
        await _realRightClick(
          tester,
          tester.getCenter(find.byTooltip('Tab group')),
        );
        await settle();
      }

      Future<void> none() async {
        await _escape(tester);
        await settle();
      }

      // 0. Help on its own opens only its menu; Escape closes it.
      await help();
      check(
        '0',
        shown(helpMenu) && !shown(tabMenu),
        'Help alone opens only its menu',
      );
      await none();
      check('0', !shown(helpMenu), 'Escape closes it');

      // 1. The tab's menu, then ⋯: one menu, the ⋯ one.
      await chipMenu();
      check(
        '1',
        shown(tabMenu),
        'a right-click on the tab chip opens its menu',
      );
      await help();
      check('1', shown(helpMenu), 'then ⋯ shows Zoom in');
      check('1', !shown(tabMenu), 'and the tab menu is gone');
      await none();

      // 2. ⋯, then the tab's menu: only the tab's.
      await help();
      check('2', shown(helpMenu), '⋯ opens its menu first');
      // The chip sits under the ⋯ menu's barrier, which takes a right-click
      // as any press and closes the menu: one menu at most, then a second
      // right-click opens the tab's.
      await chipMenu();
      check(
        '2',
        !shown(helpMenu),
        'a right-click on the chip leaves no Zoom in',
      );
      check('2', !(shown(tabMenu) && shown(helpMenu)), 'never both menus');
      if (!shown(tabMenu)) {
        debugPrint(
          'one-menu 2: the first right-click only closed ⋯, as a barrier does',
        );
        await chipMenu();
      }
      check(
        '2',
        shown(tabMenu),
        'a right-click on the chip then shows the tab menu',
      );
      check('2', !shown(helpMenu), 'and no Zoom in with it');
      await none();
      check(
        '2',
        !shown(tabMenu) && !shown(helpMenu),
        'Escape leaves no menu at all',
      );

      // 3. An outside click, and Maximize with a menu open.
      await help();
      final body = tester.getCenter(find.byType(TerminalView).first);
      await leftClick(body);
      await settle();
      check('3a', !shown(helpMenu), 'a click outside closes the ⋯ menu');
      await chipMenu();
      await leftClick(body);
      await settle();
      check('3a', !shown(tabMenu), 'a click outside closes the tab menu');
      await help();
      final restored = tester.view.physicalSize;
      await leftClick(tester.getCenter(_named('Maximize')));
      await _until(
        tester,
        () => _named('Restore').evaluate().isNotEmpty,
        'the Maximize press to maximize the window',
      );
      await settle();
      check(
        '3b',
        tester.view.physicalSize != restored,
        'Maximize maximized the window',
      );
      check(
        '3b',
        !shown(helpMenu),
        'with the ⋯ menu open, Maximize leaves no menu',
      );
      await help();
      check('3b', shown(helpMenu), 'the ⋯ menu opens again while maximized');
      await leftClick(tester.getCenter(_named('Restore')));
      await _until(
        tester,
        () => _named('Maximize').evaluate().isNotEmpty,
        'Restore to put the window back',
      );
      await settle();
      check(
        '3b',
        !shown(helpMenu) && !shown(tabMenu),
        'with a menu open, Restore leaves none',
      );
      await leftClick(tester.getCenter(_named('Maximize')));
      await _until(
        tester,
        () => _named('Restore').evaluate().isNotEmpty,
        'Maximize again, with no menu open',
      );
      await settle();
      check(
        '3b',
        !shown(helpMenu) && !shown(tabMenu),
        'Maximize with no menu open opens none',
      );
      await leftClick(tester.getCenter(_named('Restore')));
      await _until(
        tester,
        () => _named('Maximize').evaluate().isNotEmpty,
        'Restore after the empty Maximize',
      );
      await settle();

      // 4. A tab group's menu, then ⋯: one menu. Two shells in one group.
      await chipMenu();
      await _pick(tester, 'Duplicate session');
      await _until(
        tester,
        () => close.evaluate().length == 2,
        'a second Local shell',
      );
      await settle();
      await chipMenu();
      await _pick(tester, 'Group with…');
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(_kind('SimpleDialogOption', 'TuiSheetOption').last);
      await _until(
        tester,
        () => find.byTooltip('Tab group').evaluate().isNotEmpty,
        'the two shells in one group',
      );
      await settle();
      await groupMenu();
      check(
        '4',
        shown('Ungroup') && !shown(tabMenu),
        "a right-click on the group button opens the group's menu",
      );
      await help();
      check('4', shown(helpMenu), 'then ⋯ shows Zoom in');
      check(
        '4',
        !shown('Ungroup') && !shown('Focus group'),
        'and the group menu is gone',
      );
      await none();
      await help();
      await groupMenu();
      check(
        '4',
        !shown(helpMenu),
        'a right-click on the group button leaves no Zoom in',
      );
      if (!shown('Ungroup')) await groupMenu();
      check(
        '4',
        shown('Ungroup') && !shown(tabMenu) && !shown(helpMenu),
        'a group menu after ⋯ is the only one',
      );
      await none();
      await groupMenu();
      await chipMenu();
      check(
        '4',
        // A grouped tab's own menu offers Ungroup too (#451), so both menus
        // open would show it twice.
        _label('Ungroup').evaluate().length < 2,
        'never the tab and group menus together',
      );
      if (!shown(tabMenu)) await chipMenu();
      check(
        '4',
        shown(tabMenu) && _label('Ungroup').evaluate().length == 1,
        'the tab menu replaces the group menu',
      );
      await none();

      binding.shouldPropagateDevicePointerEvents = false;
      await _closeTabs(tester);
      expect(failures, isEmpty, reason: 'one menu: ${failures.join('; ')}');
    },
  );

  // #143: the line chat shows while a watched turn runs, as .maestro's
  // chat_progress checks it on Android, over a Local shell: Working… with its
  // seconds ticking, the tokens and the tool, gone at the turn's end; what a
  // turn stopped at a permission prompt waits for; and a chat hidden behind
  // the shell's tab while Claude writes coming back still following.
  //
  // The session is tools/e2e_live_claude.py in a pane of the run's own tmux
  // server (tools/e2e_desktop.sh), with a stand-in claude that lists it, both
  // in the runner's home, which on CI holds no Claude Code of its own.
  _test(
    'a watched turn shows its progress, and a hidden chat still follows it',
    skip: !Platform.isLinux
        ? "the session's pane needs the run's own tmux server, which "
              'tools/e2e_desktop.sh gives Linux alone'
        : Platform.environment['CI'] != 'true' || _claudeInstalled()
        ? "off CI it would write a claude into the user's own home"
        : null,
    (tester) async {
      final home = Platform.environment['HOME']!;
      const sid = 'e2e00004-0000-4000-8000-000000000004';
      final claude = File('$home/.local/bin/claude');
      final config = Directory('$home/.claude');
      final agents = File('$home/.e2e-agents.json');
      final script = File('tools/e2e_live_claude.py').absolute;
      expect(script.existsSync(), isTrue, reason: 'no ${script.path}');
      // Nothing of anyone's is written over.
      expect(agents.existsSync(), isFalse, reason: '${agents.path} is there');
      final hadConfig = config.existsSync();
      addTearDown(() {
        // What the session saw, for a run that went red.
        final shown = Process.runSync('tmux', [
          'capture-pane',
          '-p',
          '-t',
          'e2e-live',
        ]);
        debugPrint('Pane: ${shown.stdout}${shown.stderr}');
        final env = Process.runSync('tmux', ['show-environment', '-g']);
        debugPrint(
          'tmux env: ${'${env.stdout}'.split('\n').where((l) => l.startsWith('HOME') || l.startsWith('CLAUDE') || l.startsWith('LANG')).join(' ')}',
        );
        for (final f
            in config.existsSync()
                ? config.listSync(recursive: true).whereType<File>()
                : const <File>[]) {
          final text = f.readAsStringSync();
          final tail = text.length > 1500
              ? text.substring(text.length - 1500)
              : text;
          debugPrint('${f.path}: $tail');
        }
        if (agents.existsSync()) {
          debugPrint('Listing: ${agents.readAsStringSync()}');
        }
        Process.runSync('tmux', ['kill-session', '-t', 'e2e-live']);
        if (claude.existsSync()) claude.deleteSync();
        if (agents.existsSync()) agents.deleteSync();
        if (!hadConfig && config.existsSync()) {
          config.deleteSync(recursive: true);
        }
      });
      claude.parent.createSync(recursive: true);
      claude.writeAsStringSync(
        '#!/bin/sh\ncase "\$1" in\n'
        "  --version) echo '2.1.300 (Claude Code)' ;;\n"
        '  agents) cat "\$HOME/.e2e-agents.json" ;;\n'
        '  *) exec cat >/dev/null ;;\nesac\n',
      );
      Process.runSync('chmod', ['755', claude.path]);
      // One turn already said, so the chat has a transcript to open.
      final projects = Directory(
        '${config.path}/projects/${home.replaceAll('/', '-').replaceAll('.', '-')}',
      )..createSync(recursive: true);
      File('${projects.path}/$sid.jsonl').writeAsStringSync(
        '${jsonEncode({
          'type': 'user',
          'message': {'role': 'user', 'content': 'Earlier question'},
        })}\n'
        '${jsonEncode({
          'type': 'assistant',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'Earlier answer'},
            ],
          },
        })}\n',
      );
      agents.writeAsStringSync('[]');
      const utf8Env = {'LANG': 'C.UTF-8', 'LC_ALL': 'C.UTF-8'};
      final pane = await Process.run('tmux', [
        'new-session', '-d', '-s', 'e2e-live', '-x', '120', '-y', '30', //
        '-c', home,
        'env PYTHONIOENCODING=utf-8 python3 ${script.path} $sid',
      ], environment: utf8Env);
      expect(pane.exitCode, 0, reason: 'tmux: ${pane.stderr}');
      await Future<void>.delayed(const Duration(seconds: 1));
      final pid = int.parse(
        '${(await Process.run('tmux', ['list-panes', '-t', 'e2e-live', '-F', '#{pane_pid}'])).stdout}'
            .trim(),
      );
      // Listed as the CLI lists an interactive session: its pid, idle.
      agents.writeAsStringSync(
        jsonEncode([
          {
            'kind': 'interactive', 'pid': pid, 'sessionId': sid, //
            'name': 'E2E live session', 'cwd': home, 'status': 'idle',
            'startedAt': 1790000000100,
          },
        ]),
      );

      await _launch(tester);
      await _localShell(tester);
      final shell = find
          .byWidgetPredicate(
            (w) =>
                w is Tooltip &&
                (w.message ?? '').startsWith('Close ') &&
                !(w.message ?? '').contains('· Claude'),
          )
          .first;
      final shellChip = find
          .ancestor(of: shell, matching: find.byType(InkWell))
          .first;
      await tester.tap(find.byTooltip('Chat with Claude'));
      final row = find.text('E2E live session');
      await _showSessions(tester, row);
      await _until(
        tester,
        () => row.evaluate().isNotEmpty,
        'the live session listed',
      );
      await tester.tap(row.first);
      await _until(
        tester,
        () => find.textContaining('in tmux pane').evaluate().isNotEmpty,
        'the chat to watch the session, typing into its pane',
      );

      Future<void> send(String text) async {
        final field = find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.hintText == 'Message “E2E live session”…',
        );
        await _until(
          tester,
          () => field.evaluate().isNotEmpty,
          'the message field',
        );
        await tester.enterText(field, text);
        await tester.pump();
        // What the box holds right after typing, for a run where Send stays
        // off: the text, whether it takes input, and whether it has focus.
        final box = tester.widget<TextField>(field);
        final editable = tester.state<EditableTextState>(
          find.descendant(of: field, matching: find.byType(EditableText)),
        );
        debugPrint(
          'Typed "$text": box holds "${box.controller?.text}", '
          'enabled ${box.enabled}, focused ${editable.widget.focusNode.hasFocus}',
        );
        // Send turns on a frame after the text is in, and a tap on it while
        // still off sends nothing. The text itself stays: the box is never
        // shut between turns (run 36883132321 lost it when it was).
        await _until(
          tester,
          () =>
              tester
                  .widget<IconButton>(
                    find.ancestor(
                      of: find.byTooltip('Send'),
                      matching: find.byType(IconButton),
                    ),
                  )
                  .onPressed !=
              null,
          'Send to turn on, the text still in the box',
        );
        await tester.tap(find.byTooltip('Send'));
        // In the session's own transcript, typed into its pane, or what the
        // chat said instead: a toast, or its own word after 30 s.
        final transcript = File('${projects.path}/$sid.jsonl');
        final toasts = <String>{};
        final end = DateTime.now().add(const Duration(seconds: 40));
        while (!transcript.readAsStringSync().contains(jsonEncode(text))) {
          toasts.addAll(
            find
                .descendant(
                  of: find.byType(TuiToastCard),
                  matching: find.byType(Text),
                )
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .whereType<String>(),
          );
          if (DateTime.now().isAfter(end)) {
            final words = find
                .byType(Text)
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .whereType<String>()
                .join(' | ');
            fail(
              '"$text" never reached the pane; toasts: $toasts; on screen: $words',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        }
      }

      String? line() => find
          .byType(Text)
          .evaluate()
          .map((e) => (e.widget as Text).data)
          .whereType<String>()
          .where(
            (t) => t.startsWith('Working… (') || t.startsWith('Waiting for '),
          )
          .firstOrNull;
      int seconds() => int.parse(
        RegExp(r'Working… \((\d+)s').firstMatch(line()!)!.group(1)!,
      );
      Finder said(String text) => find.textContaining(text, findRichText: true);

      // The slow turn: the line as the prompt lands, then its tokens and tool.
      await send('slow: run it');
      await _until(
        tester,
        () => line()?.startsWith('Working… (') ?? false,
        'Working… as the prompt lands',
        timeout: const Duration(seconds: 8),
      );
      final first = seconds();
      await _until(
        tester,
        () =>
            line()?.contains('↓ 87 tokens) · Bash: sleep 2; echo done') ??
            false,
        'the tokens and the tool on the line',
        timeout: const Duration(seconds: 10),
      );
      expect(seconds(), greaterThan(first), reason: 'the seconds did not tick');
      await _until(
        tester,
        () => said('Slow answer: done').evaluate().isNotEmpty,
        'the answer',
      );
      expect(line(), isNull, reason: 'the line outlived the turn: ${line()}');

      // A turn stopped at a permission prompt: what for, and no Working….
      await send('wait: approve it');
      await _until(
        tester,
        () =>
            line() ==
            'Waiting for permission prompt at its terminal. Answer it there.',
        'the chat to say what the turn waits for',
        timeout: const Duration(seconds: 15),
      );
      await _until(
        tester,
        () => said('Waited answer: done').evaluate().isNotEmpty,
        'the waited answer',
        timeout: const Duration(seconds: 40),
      );
      expect(line(), isNull, reason: 'the line outlived the turn: ${line()}');

      // Hidden behind the shell's tab while six long answers come, and back.
      await send('long: go');
      await tester.tap(shellChip);
      final end = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }
      final chat = find
          .byWidgetPredicate(
            (w) => w is Tooltip && (w.message ?? '').contains('· Claude'),
          )
          .first;
      await tester.tap(
        find.ancestor(of: chat, matching: find.byType(InkWell)).first,
      );
      final window = tester.view.physicalSize / tester.view.devicePixelRatio;
      await _until(
        tester,
        () {
          final last = said('Long answer 6 end');
          if (last.evaluate().isEmpty) return false;
          final rect = tester.getRect(last.last);
          return rect.bottom > 0 && rect.top < window.height;
        },
        'the chat, shown again, to be on the last answer',
        timeout: const Duration(seconds: 5),
      );
      await _closeTabs(tester);
    },
  );

  // #180: tool rows read as words, not JSON, and open as a tree. A stand-in
  // session makes a SendMessage, an MCP call with a nested input, and gets a
  // JSON result back.
  _test(
    'tool rows have readable titles and open as a tree',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, and this stand-in is sh'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      final home = Platform.environment['HOME']!;
      final long = List.filled(40, 'abcdefghij').join();
      final answer = File('$home/.claude/e2e-answer.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '${jsonEncode({
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': 'Echo from the stand-in.'},
                {
                  'type': 'tool_use',
                  'id': 'toolu_msg',
                  'name': 'SendMessage',
                  'input': {'to': 'peer session', 'summary': 'review passed', 'message': 'Merge it.'},
                },
                {
                  'type': 'tool_use',
                  'id': 'toolu_mcp',
                  'name': 'mcp__tracker__file_issue',
                  'input': {
                    'meta': {
                      'inner': {'deep': 'value'},
                    },
                    'note': long,
                  },
                },
              ],
            },
          })}\n'
          '${jsonEncode({
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {'type': 'tool_result', 'tool_use_id': 'toolu_msg', 'content': 'sent'},
                {
                  'type': 'tool_result',
                  'tool_use_id': 'toolu_mcp',
                  'content': jsonEncode({
                    'rows': [1, 2],
                    'ok': true,
                  }),
                },
              ],
            },
          })}',
        );
      addTearDown(() {
        if (answer.existsSync()) answer.deleteSync();
      });

      await _launch(tester);
      await _chatAnswered(tester);
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('→ peer session: review passed'), findsOneWidget);
      expect(find.text('tracker · file_issue'), findsOneWidget);
      expect(find.text('mcp__tracker__file_issue'), findsNothing);
      expect(find.textContaining('{"to"'), findsNothing);

      Finder node(String text) => find.byWidgetPredicate(
        (w) =>
            (w is RichText && w.text.toPlainText() == text) ||
            (w is EditableText && w.controller.text == text),
      );

      // A row growing while the chat follows its end runs the list to the
      // end, and a list running takes no taps: one made before it stops
      // lands on nothing, as on macOS in v1.0.114's gate.
      Future<void> tap(Finder target) async {
        await tester.pump();
        await _scrollsStill(tester);
        await tester.tap(target);
        await tester.pump(const Duration(milliseconds: 300));
      }

      await tap(find.text('tracker · file_issue'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(node('meta: Object(1)'), findsOneWidget);
      expect(node('deep: value'), findsNothing);
      await tap(node('meta: Object(1)'));
      await tap(node('inner: Object(1)'));
      expect(node('deep: value'), findsOneWidget);
      await tap(node('meta: Object(1)'));
      expect(node('deep: value'), findsNothing);

      expect(find.text('show more'), findsOneWidget);
      await tap(find.text('show more'));
      expect(node('note: $long'), findsOneWidget);
      expect(node('rows: Array(2)'), findsOneWidget);
      await _grab(tester, 'chat-tool-rows');
      await _closeTabs(tester);
    },
  );

  // #349: what a chat holds of a tool's input is cut at 32 KB a string. A
  // stand-in session Writes a file of 60,000 characters and a small one. 2x2:
  // positive, the big Write's opened row ends in "… N more characters" with N
  // what was cut, its early lines are there and its late ones are not, and
  // its Copy code copies the cut text; negative, the small Write is whole,
  // with its last line, and carries no note, and the note is on exactly one
  // row. Mutation: trimToolInput's call taken out, which fails the note.
  _test(
    'a tool input over 32 KB is cut with a note, a small one is whole',
    skip: Platform.isWindows
        ? 'a Windows Local shell is PowerShell, and this stand-in is sh'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      final home = Platform.environment['HOME']!;
      String big() => [
        for (var i = 0; i < 1200; i++)
          'line ${'$i'.padLeft(4, '0')}: ${'x' * 38}',
      ].join('\n');
      final bigContent = big();
      const limit = 32 * 1024;
      final cut = bigContent.length - limit;
      final note = '… $cut more characters';
      const smallContent = 'small first\nsmall last';
      final answer = File('$home/.claude/e2e-answer.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '${jsonEncode({
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': 'Echo from the stand-in.'},
                {
                  'type': 'tool_use',
                  'id': 'toolu_big',
                  'name': 'Write',
                  'input': {'file_path': '/tmp/big-file.txt', 'content': bigContent},
                },
                {
                  'type': 'tool_use',
                  'id': 'toolu_small',
                  'name': 'Write',
                  'input': {'file_path': '/tmp/small-file.txt', 'content': smallContent},
                },
              ],
            },
          })}\n'
          '${jsonEncode({
            'type': 'user',
            'message': {
              'role': 'user',
              'content': [
                {'type': 'tool_result', 'tool_use_id': 'toolu_big', 'content': 'written'},
                {'type': 'tool_result', 'tool_use_id': 'toolu_small', 'content': 'written'},
              ],
            },
          })}',
        );
      addTearDown(() {
        if (answer.existsSync()) answer.deleteSync();
      });

      await _launch(tester);
      await _chatAnswered(tester);
      await tester.pump(const Duration(milliseconds: 500));

      Finder body(String text) => find.textContaining(text, findRichText: true);

      Future<void> open(String path) async {
        final row = find.textContaining(path);
        await tester.pump();
        await _scrollsStill(tester);
        await tester.ensureVisible(row.first);
        await tester.pump();
        await tester.tap(row.first);
        await tester.pump(const Duration(milliseconds: 400));
      }

      await open('small-file.txt');
      expect(body('small last'), findsOneWidget);
      await open('big-file.txt');
      expect(body('line 0000:'), findsOneWidget);

      // The cut: early lines in, late ones out, the note where it was cut.
      expect(body('line 0600:'), findsOneWidget);
      expect(body('line 0700:'), findsNothing, reason: 'past 32 KB, held');
      expect(body('line 1199:'), findsNothing, reason: 'the last line, held');
      expect(
        body(note),
        findsOneWidget,
        reason: 'no "$note" at the end of the big Write\'s content',
      );
      // Negative: the note is on that row alone, the small one whole.
      expect(body('more characters'), findsOneWidget);
      expect(body('small first\nsmall last'), findsOneWidget);

      // What Copy code takes from each block is what is held.
      final copies = <String>[];
      for (final button in find.byTooltip('Copy code').evaluate().toList()) {
        await tester.ensureVisible(find.byWidget(button.widget));
        await tester.pump();
        await Clipboard.setData(const ClipboardData(text: 'untouched'));
        await tester.tap(find.byWidget(button.widget));
        await _until(
          tester,
          () async => (await _clipboard()) != 'untouched',
          'Copy code to put its block on the clipboard',
        );
        copies.add((await _clipboard())!);
      }
      expect(
        copies,
        contains(smallContent),
        reason: 'the small Write was not copied whole: $copies',
      );
      final held = copies.where((c) => c.endsWith(note)).toList();
      expect(held, hasLength(1), reason: 'no copy ends in the note');
      expect(
        held.single.length,
        limit + '\n$note'.length,
        reason: 'the big Write was held at 32 KB and the note',
      );
      await _closeTabs(tester);
    },
  );

  // Copying code out of a chat reply, with the real pointer and the real
  // keyboard, read back off the system clipboard: a code line wider than the
  // chat wraps rather than scrolling sideways, the Copy icon gives it
  // unbroken, a drag over inline code and the copy chord copy it, and a
  // double-click on a word in the block copies that word. Widget tests pass
  // all of this; a user reported they could not copy, so this is the OS's
  // word on it.
  _test(
    'code in a chat reply copies with the mouse and the keyboard',
    skip: Platform.isWindows
        ? 'no real clipboard reader here'
        : _claudeInstalled()
        ? 'this machine has a Claude Code of its own, which this would run'
        : null,
    (tester) async {
      _standInClaudeFor();
      final home = Platform.environment['HOME']!;
      final words = [for (var i = 0; i < 60; i++) 'wd$i'].join(' ');
      final reply =
          'Echo from the stand-in.\n\nUse `inline_code()` here.\n\n'
          '```sh\n$words\n```\n\n'
          'Before the table.\n\n'
          '| Name | Note |\n| --- | --- |\n'
          '| alpha | first `cell_code()` here |\n'
          '| beta | second row words |\n\n'
          'After the table.\n';
      final answer = File('$home/.claude/e2e-answer.json')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': reply},
              ],
            },
          }),
        );
      addTearDown(() {
        if (answer.existsSync()) answer.deleteSync();
      });

      Future<void> setClipboard(String text) async {
        final put = Platform.isMacOS
            ? await Process.run('sh', [
                '-c',
                r'printf %s "$1" | pbcopy',
                'sh',
                text,
              ])
            : await Process.run('sh', [
                '-c',
                r'printf %s "$1" | xclip -selection clipboard -i >/dev/null 2>&1',
                'sh',
                text,
              ]);
        expect(put.exitCode, 0, reason: 'clipboard set: ${put.stderr}');
      }

      Future<String> systemClipboard() async {
        final got = Platform.isMacOS
            ? await Process.run('pbpaste', [])
            : await Process.run('xclip', ['-selection', 'clipboard', '-o']);
        return '${got.stdout}';
      }

      // The clipboard to read [want], polled: the chord is pressed with the
      // real keyboard and the answer comes when the app has handled it.
      Future<void> clipboardIs(String want, String step) async {
        final end = DateTime.now().add(const Duration(seconds: 8));
        var got = '';
        while (DateTime.now().isBefore(end)) {
          got = await systemClipboard();
          if (got == want) return;
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        fail('$step: the clipboard held "$got", not "$want"');
      }

      final chord = Platform.isMacOS ? 'cmdc' : 'ctrlc';

      // Global ends, in logical pixels, of [word] in the paragraph that
      // holds [within].
      (Offset, Offset) ends(String word, {String? within}) {
        final para = tester.renderObject<RenderParagraph>(
          find.textContaining(within ?? word, findRichText: true).first,
        );
        final from = para.text.toPlainText().indexOf(word);
        final boxes = para.getBoxesForSelection(
          TextSelection(baseOffset: from, extentOffset: from + word.length),
        );
        return (
          para.localToGlobal(boxes.first.toRect().centerLeft) +
              const Offset(1, 0),
          para.localToGlobal(boxes.last.toRect().centerRight) -
              const Offset(1, 0),
        );
      }

      String xy(Offset o) =>
          '${o.dx.toStringAsFixed(1)} ${o.dy.toStringAsFixed(1)}';

      await _launch(tester);
      await _chatAnswered(tester);
      await tester.pump(const Duration(milliseconds: 500));
      await _grab(tester, 'chat-code-copy-start');

      await _realPointer(() async {
        // 1. The line wraps: nothing in the chat scrolls sideways, and the
        // block is several rows tall.
        final sideways = find.descendant(
          of: find.byType(ChatPage),
          matching: find.byWidgetPredicate(
            (w) =>
                w is SingleChildScrollView &&
                w.scrollDirection == Axis.horizontal,
          ),
        );
        expect(
          sideways.evaluate().length,
          lessThanOrEqualTo(1),
          reason: 'only a table may scroll sideways, not a code block',
        );
        final block = tester.renderObject<RenderParagraph>(
          find.textContaining('wd0 wd1', findRichText: true).first,
        );
        expect(
          block.size.height,
          greaterThan(block.text.style!.fontSize! * 2.5),
          reason: 'the block grows downwards, in several rows',
        );

        // 2. A real click on the Copy icon.
        await setClipboard('SENTINEL');
        final copy = tester.getCenter(find.byTooltip('Copy code'));
        await _osMouse(tester, ['move ${xy(copy)}', 'sleep 200', 'down', 'up']);
        try {
          await clipboardIs(words, '2. the Copy icon');
        } on TestFailure {
          final flutter = await _clipboard();
          debugPrint(
            'Copy icon at ${xy(copy)} of ${tester.view.physicalSize / tester.view.devicePixelRatio}; '
            "Flutter's clipboard says "
            '"${flutter?.substring(0, flutter.length.clamp(0, 30))}"; '
            'toasts: ${find.byType(TuiToastCard).evaluate().length}',
          );
          await _grab(tester, 'chat-code-copy-step2');
          rethrow;
        }

        // 3. A real drag over inline code, then the real chord.
        await setClipboard('SENTINEL');
        final (a, b) = ends('inline_code()');
        await _osMouse(tester, [
          'move ${xy(a)}',
          'sleep 200',
          'down',
          'move ${xy(Offset.lerp(a, b, 0.5)!)}',
          'move ${xy(b)}',
          'sleep 200',
          'up',
          'sleep 300',
          chord,
        ]);
        await clipboardIs('inline_code()', '3. a drag over inline code');

        // 4. A real double-click on a word in the block, then the chord.
        await setClipboard('SENTINEL');
        final (w, x) = ends('wd7 ', within: 'wd0 wd1');
        await _osMouse(tester, [
          'move ${xy(Offset.lerp(w, x, 0.4)!)}',
          'sleep 200',
          'dclick',
          'sleep 300',
          chord,
        ]);
        await clipboardIs('wd7', '4. a double-click on a word');

        // 5. A real drag within a table cell, then the chord.
        await setClipboard('SENTINEL');
        final (c, d) = ends('second row words');
        await _osMouse(tester, [
          'move ${xy(c)}',
          'sleep 200',
          'down',
          'move ${xy(Offset.lerp(c, d, 0.5)!)}',
          'move ${xy(d)}',
          'sleep 200',
          'up',
          'sleep 300',
          chord,
        ]);
        await clipboardIs('second row words', '5. a drag within a table cell');

        // 6. A real drag over inline code in a table cell.
        await setClipboard('SENTINEL');
        final (e, f) = ends('cell_code()');
        await _osMouse(tester, [
          'move ${xy(e)}',
          'sleep 200',
          'down',
          'move ${xy(Offset.lerp(e, f, 0.5)!)}',
          'move ${xy(f)}',
          'sleep 200',
          'up',
          'sleep 300',
          chord,
        ]);
        await clipboardIs('cell_code()', '6. a drag over code in a table cell');

        // 7. A real double-click on a word in a table cell.
        await setClipboard('SENTINEL');
        final (g, h) = ends('alpha');
        await _osMouse(tester, [
          'move ${xy(Offset.lerp(g, h, 0.5)!)}',
          'sleep 200',
          'dclick',
          'sleep 300',
          chord,
        ]);
        await clipboardIs('alpha', '7. a double-click in a table cell');

        // 8. A real drag from the paragraph before the table, across it, to
        // the paragraph after: the blocks come apart by a newline and a
        // row's cells by a tab.
        await setClipboard('SENTINEL');
        final (i, _) = ends('Before the table.');
        final (_, j) = ends('After the table.');
        await _osMouse(tester, [
          'move ${xy(i)}',
          'sleep 200',
          'down',
          'move ${xy(Offset.lerp(i, j, 0.5)!)}',
          'move ${xy(j + const Offset(30, 0))}',
          'sleep 200',
          'up',
          'sleep 300',
          chord,
        ]);
        await clipboardIs(
          'Before the table.\nName\tNote\nalpha\tfirst cell_code() here\n'
              'beta\tsecond row words\nAfter the table.',
          '8. a drag across a paragraph, a table and a paragraph',
        );
      });
      await _grab(tester, 'chat-code-copy-end');
      await _closeTabs(tester);
    },
  );

  // #223: the app log holds the keys that type nothing and the pastes by
  // kind, and no character typed. Real X key events through xdotool.
  _test(
    'the app log holds named keys and pastes, never what was typed',
    skip: Platform.isLinux ? null : 'xdotool drives the Linux build only',
    (tester) async {
      // What the log holds, each line without its timestamp and level.
      List<String> lines() {
        inputLog.flush();
        // Only what this test did: earlier tests' keys share the one log.
        final all = appLog.current
            .split('\n')
            .map((l) => l.split(' ').skip(2).join(' '))
            .toList();
        return all.sublist(all.lastIndexOf('e2e: start #223') + 1);
      }

      Future<void> quiet() => tester.pump(const Duration(milliseconds: 900));
      appLog.add('e2e: start #223');

      await _launch(tester);
      final view = await _localShell(tester);
      await _xdo(['windowfocus', '--sync', await _window()]);

      // 1. Positive: keys that type nothing, with where they went.
      await _xdo(['key', 'Home']);
      await _xdo(['key', 'End']);
      await _xdo(['key', 'Prior']);
      await _xdo(['key', 'ctrl+k']);
      // 2. Negative: letters and digits are typing, and are no line.
      await _xdo(['type', '--delay', '60', 'zq7hunter2']);
      await _xdo(['key', 'Return']);
      await quiet();
      var seen = lines();
      expect(seen, contains('key Home (terminal)'));
      expect(seen, contains('key End (terminal)'));
      expect(seen, contains('key PageUp (terminal)'));
      expect(seen, contains('key Ctrl+K (terminal)'));
      expect(seen, contains('key Enter (terminal)'));
      const allowed = {'Home', 'End', 'PageUp', 'Ctrl+K', 'Enter'};
      for (final line in seen.where((l) => l.startsWith('key '))) {
        final label = line.split(' ')[1];
        expect(
          allowed,
          contains(label),
          reason: 'a typed key was logged: $line',
        );
      }
      expect(lines().join('\n'), isNot(contains('hunter')));
      expect(lines().join('\n'), isNot(contains('zq7')));

      // 4. Positive: a text paste, by length. 5. Negative: not its words.
      const clip = 'clip-secret-words';
      final put = await Process.run('sh', [
        '-c',
        r'printf %s "$1" | xclip -selection clipboard -i >/dev/null 2>&1',
        'sh',
        clip,
      ]);
      expect(put.exitCode, 0);
      await _paste(tester);
      await _until(
        tester,
        // A size bucket since #274: the exact length of a paste is part of
        // what was pasted.
        () => lines().contains('paste text <50 (terminal)'),
        'the text paste in the log',
      );
      await quiet();
      expect(appLog.current, isNot(contains('clip-secret')));

      // A picture, by kind.
      final picture = File('${_scratch().path}/picture-log.png')
        ..writeAsBytesSync(
          base64.decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAj'
            'CB0C8AAAAASUVORK5CYII=',
          ),
        );
      await _putPicture(picture.path);
      await _paste(tester);
      await _until(
        tester,
        () => lines().contains('paste image 1 (terminal)'),
        'the picture paste in the log',
      );
      expect(appLog.current, isNot(contains('picture-log')));
      expect(view.terminal.buffer.lines.length, greaterThan(0));

      // 3. Negative: an obscured field logs nothing, not even Backspace.
      await _closeTabs(tester);
      await tester.tap(_label('Add'));
      await tester.pump(const Duration(milliseconds: 600));
      await _pick(tester, 'Host');
      final obscured = find.byWidgetPredicate(
        (w) => w is EditableText && w.obscureText,
      );
      await _until(
        tester,
        () => obscured.evaluate().isNotEmpty,
        'the host editor with its password field',
      );
      await tester.ensureVisible(obscured.first);
      await tester.tap(obscured.first);
      await tester.pump(const Duration(milliseconds: 300));
      await _xdo(['windowfocus', '--sync', await _window()]);
      await quiet();
      final before = lines().length;
      await _xdo(['type', '--delay', '60', 'pw9secret']);
      await _xdo(['key', 'BackSpace']);
      await _xdo(['key', 'Home']);
      await quiet();
      seen = lines();
      expect(
        seen.skip(before).where((l) => l.startsWith('key ')),
        isEmpty,
        reason: 'keys were logged in an obscured field: ${seen.skip(before)}',
      );
      expect(appLog.current, isNot(contains('pw9')));
      await _xdo(['key', 'Escape']);
      await tester.pump(const Duration(milliseconds: 600));
    },
  );

  // The file editor saves with the platform's command key and S from
  // anywhere on the page: the text, the find bar's field, a toolbar button,
  // and a Markdown file's preview. Real keys, through X on Linux and System
  // Events on a Mac, a test a case so each has a verdict of its own. A 2x2:
  // the command key saves, the file on disk changing, Saved shown and no s
  // typed; the other modifier, or the command key with nothing edited,
  // writes nothing, the file's text and mtime as they were and no s typed.
  const editorKeys =
      'the keys go through xdotool on Linux and System Events '
      'on a Mac';
  final editorSkip = Platform.isLinux || Platform.isMacOS ? null : editorKeys;
  final save = Platform.isMacOS ? 'cmd' : 'ctrl';
  final other = Platform.isMacOS ? 'ctrl' : 'super';

  _test(
    'editor save: $save+S in the text saves, $other+S writes nothing',
    skip: editorSkip,
    (tester) async {
      final k = await _EditorSave.start(tester, 'plain.txt');
      await k.edit();
      await k.chord(other);
      await k.untouched('$other+S in the text', text: k.edited);
      expect(k.unsaved, findsOneWidget, reason: '$other+S cleared Unsaved');
      await k.chord(save);
      await k.saved('$save+S in the text');
      await _closeTabs(tester);
    },
  );

  _test(
    'editor save: $save+S with nothing edited writes nothing',
    skip: editorSkip,
    (tester) async {
      final k = await _EditorSave.start(tester, 'idle.txt');
      await k.chord(save);
      await k.untouched('$save+S unedited', text: _EditorSave.original);
      expect(k.unsaved, findsNothing, reason: 'unedited, yet Unsaved shown');
      await _closeTabs(tester);
    },
  );

  // #468: a quote or bracket typed over a selection of several lines wraps
  // them, as re_editor already does for one line. Real keys: xdotool on
  // Linux, System Events on a Mac. The file is five lines and the selection
  // is made with Down, Shift+Down and Shift+End, so the keys are the user's.
  const wrapText = 'aa\nbb\ncc\ndd\nee\n';
  const wrapPairs = {'"': '"', '(': ')', '[': ']'};

  Future<void> wrapStart(_EditorSave k) async {
    // The very start of the file, then line 2.
    await k.press('ctrl+Home', 'key code 126 using command down');
    await k.press('Down', 'key code 125');
  }

  CodeLineSelection wrapSelection(_EditorSave k) =>
      k.code().controller!.selection;

  String wrapSelected(_EditorSave k) => k.code().controller!.selectedText;

  Future<void> wrapUndo(_EditorSave k) =>
      k.press('ctrl+z', 'keystroke "z" using command down');

  _test(
    'editor wrap: a quote or bracket over lines 2 to 4 wraps them and one '
    'undo puts them back',
    skip: editorSkip,
    (tester) async {
      final k = await _EditorSave.start(tester, 'wrap.txt', text: wrapText);
      for (final MapEntry(key: open, value: close) in wrapPairs.entries) {
        await wrapStart(k);
        await k.press('shift+Down', 'key code 125 using shift down');
        await k.press('shift+Down', 'key code 125 using shift down');
        await k.press(
          'shift+End',
          'key code 124 using {command down, shift down}',
        );
        expect(wrapSelected(k), 'bb\ncc\ndd', reason: 'the selection before $open');
        await k.type(open);
        final want = 'aa\n${open}bb\ncc\ndd$close\nee\n';
        debugPrint('editor wrap: after $open: ${jsonEncode(k.text())}');
        expect(k.text(), want, reason: '$open over lines 2 to 4 did not wrap');
        final sel = wrapSelection(k);
        expect(
          (sel.baseIndex, sel.baseOffset, sel.extentIndex, sel.extentOffset),
          (1, 1, 3, 2),
          reason: '$open: the selection did not stay on the inner text',
        );
        await wrapUndo(k);
        expect(k.text(), wrapText, reason: 'one undo after $open');
      }
      await _closeTabs(tester);
    },
  );

  _test(
    'editor wrap: a backward selection wraps, and one undo puts it back',
    skip: editorSkip,
    (tester) async {
      final k = await _EditorSave.start(tester, 'wrapback.txt', text: wrapText);
      // From the end of line 4 up to the start of line 2.
      await wrapStart(k);
      await k.press('Down', 'key code 125');
      await k.press('Down', 'key code 125');
      await k.endOfLine();
      await k.press('shift+Up', 'key code 126 using shift down');
      await k.press('shift+Up', 'key code 126 using shift down');
      await k.press(
        'shift+Home',
        'key code 123 using {command down, shift down}',
      );
      expect(wrapSelected(k), 'bb\ncc\ndd', reason: 'the backward selection');
      await k.type('"');
      debugPrint('editor wrap: backward: ${jsonEncode(k.text())}');
      expect(k.text(), 'aa\n"bb\ncc\ndd"\nee\n');
      final sel = wrapSelection(k);
      expect(
        (sel.baseIndex, sel.baseOffset, sel.extentIndex, sel.extentOffset),
        (3, 2, 1, 1),
        reason: 'the backward selection did not stay backward on the inner text',
      );
      await wrapUndo(k);
      expect(k.text(), wrapText, reason: 'one undo after a backward wrap');
      await _closeTabs(tester);
    },
  );

  _test(
    'editor wrap: one line still wraps, and a caret wraps nothing',
    skip: editorSkip,
    (tester) async {
      final k = await _EditorSave.start(tester, 'wrapone.txt', text: wrapText);
      // Line 3 alone.
      await wrapStart(k);
      await k.press('Down', 'key code 125');
      await k.press(
        'shift+End',
        'key code 124 using {command down, shift down}',
      );
      expect(wrapSelected(k), 'cc');
      await k.type('"');
      debugPrint('editor wrap: one line: ${jsonEncode(k.text())}');
      expect(k.text(), 'aa\nbb\n"cc"\ndd\nee\n', reason: 'a one-line wrap');
      await wrapUndo(k);
      expect(k.text(), wrapText);
      // A caret and no selection: the quote auto-pairs here and nothing
      // anywhere else changes.
      await k.press('ctrl+Home', 'key code 126 using command down');
      await k.type('"');
      debugPrint('editor wrap: caret: ${jsonEncode(k.text())}');
      expect(k.text(), '""aa\nbb\ncc\ndd\nee\n', reason: 'a caret and a quote');
      await _closeTabs(tester);
    },
  );

  // The find bar's field focused: it saves, and the field keeps the focus
  // and exactly what was typed into it.
  _test('editor save: $save+S in the find bar saves', skip: editorSkip, (
    tester,
  ) async {
    final k = await _EditorSave.start(tester, 'find.txt');
    await k.edit();
    await tester.tap(find.byTooltip('Find'));
    final bar = find.byType(TuiFindBar);
    TuiFindBar findBar() => tester.widget<TuiFindBar>(bar);
    await _until(
      tester,
      () =>
          bar.evaluate().isNotEmpty &&
          (findBar().findFocusNode?.hasPrimaryFocus ?? false),
      'the find bar to open with its field focused',
    );
    await k.type('hello');
    await _until(
      tester,
      () => findBar().findController.text == 'hello',
      'the find field to take the typing',
    );
    await k.chord(save);
    await k.saved('$save+S in the find bar');
    expect(findBar().findController.text, 'hello', reason: 'an s typed');
    expect(
      findBar().findFocusNode?.hasPrimaryFocus,
      isTrue,
      reason: 'the find field lost the focus',
    );
    await _closeTabs(tester);
  });

  // A toolbar button focused: it saves, and the button is not pressed,
  // which would ask about the unsaved edit.
  _test('editor save: $save+S on a toolbar button saves', skip: editorSkip, (
    tester,
  ) async {
    final k = await _EditorSave.start(tester, 'button.txt');
    await k.edit();
    final reload = Focus.of(
      tester.element(
        find.descendant(
          of: find.byTooltip('Reload from host'),
          matching: find.byType(Icon),
        ),
      ),
    );
    reload.requestFocus();
    await tester.pump(const Duration(milliseconds: 300));
    expect(reload.hasPrimaryFocus, isTrue, reason: 'Reload not focused');
    await k.chord(save);
    await k.saved('$save+S on a toolbar button');
    expect(find.byType(TuiDialog), findsNothing, reason: 'Reload pressed');
    await _closeTabs(tester);
  });

  // A Markdown file opens in Rich text: the command key with nothing edited
  // writes nothing; edited in Source and back in Rich text, where no text
  // holds the focus, it saves.
  _test(
    'editor save: $save+S in Markdown Rich text saves, and unedited writes '
    'nothing',
    skip: editorSkip,
    (tester) async {
      final k = await _EditorSave.start(tester, 'notes.md');
      expect(
        _label('rich text'),
        findsOneWidget,
        reason: 'no Rich text toggle',
      );
      await k.chord(save);
      await k.untouched(
        '$save+S in unedited Rich text',
        text: _EditorSave.original,
      );
      await tester.tap(_label('source'));
      // Source by a click hands the text the focus (_setRich), so typing
      // after it lands there, as after opening a plain file.
      try {
        await _until(
          tester,
          () => k.code().focusNode?.hasPrimaryFocus ?? false,
          'Source to give the text the focus',
          timeout: const Duration(seconds: 5),
        );
      } on TestFailure {
        debugPrint('The focus: ${FocusManager.instance.primaryFocus}');
        rethrow;
      }
      await k.edit();
      await tester.tap(_label('rich text'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        k.code().focusNode?.hasFocus,
        isFalse,
        reason: 'the text kept the focus behind Rich text',
      );
      await k.chord(save);
      await k.saved('$save+S in Rich text');
      await _closeTabs(tester);
    },
  );

  // Markdown edited as one live document, with real keys and a real click: a
  // 2x2. Opened in Rich text and saved with nothing typed, the file and its
  // mtime are as they were. A word typed into the paragraph, a selection run
  // from the first list item down across the paragraph and bolded, and the
  // task ticked, then saved, change those lines by those bytes and no other:
  // the list's `*` and `-`, the paragraph's `*plain*`, the table and every
  // other line as they were.
  _test(
    'rich text: typing, a bold across blocks and a ticked task save those '
    'bytes alone, and nothing typed writes nothing',
    skip: editorSkip,
    (tester) async {
      const original =
          '# Rich e2e\n'
          '\n'
          '* first item\n'
          '- second item\n'
          '\n'
          'A *plain* paragraph here.\n'
          '\n'
          '- [ ] a task\n'
          '\n'
          '| a | b |\n'
          '|---|---|\n'
          '| 1 | 2 |\n';
      final typed = original.replaceFirst(
        'A *plain* paragraph here.',
        'A *plain* paragraph here. added',
      );
      final bolded = typed
          .replaceFirst('* first item', '* **first item**')
          .replaceFirst('- second item', '- **second item**')
          .replaceFirst(
            'A *plain* paragraph here. added',
            '**A *plain* paragraph here. added**',
          );
      final expected = bolded.replaceFirst('- [ ] a task', '- [x] a task');
      final k = await _EditorSave.start(tester, 'rich.md', text: original);
      expect(
        _label('rich text'),
        findsOneWidget,
        reason: 'no Rich text toggle',
      );
      final field = find.descendant(
        of: find.byType(MarkdownRichEditor),
        matching: find.byType(EditableText),
      );
      expect(field, findsOneWidget, reason: 'not one field over the file');
      TextEditingController rich() =>
          tester.widget<EditableText>(field).controller;
      // Read: the markers hidden, the table drawn as a table.
      expect(find.byType(Table), findsOneWidget, reason: 'table not drawn');
      await _grab(tester, 'desktop-md-rich-text-opened');

      await k.chord(save);
      await k.untouched('$save+S in unedited Rich text', text: original);

      // A click on the paragraph's words, which are drawn apart until the
      // caret is in them: the caret goes where the click was.
      final drawn = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains('paragraph here'),
      );
      expect(drawn, findsOneWidget, reason: 'the paragraph not drawn');
      final paragraph = tester.renderObject<RenderParagraph>(drawn);
      final at = paragraph.text.toPlainText().indexOf('paragraph here');
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: at, extentOffset: at + 1),
          )
          .first
          .toRect();
      await tester.tapAt(paragraph.localToGlobal(box.center));
      await tester.pump(const Duration(milliseconds: 300));
      final line = original.indexOf('A *plain*');
      await _until(tester, () {
        final caret = rich().selection.baseOffset;
        return caret >= line && caret <= line + 25;
      }, 'the click to put the caret in the paragraph');
      await k.endOfLine();
      await k.type(' added');
      await _until(
        tester,
        () => k.text() == typed && k.unsaved.evaluate().isNotEmpty,
        'the typing to reach the document and say Unsaved changes',
      );

      // From the first item's start down to the paragraph's end, with Shift
      // and the arrows, across a list and a blank line: one selection.
      // The caret put at the first item's start, where a click would put
      // it; the selection from there is the keys'.
      rich().selection = TextSelection.collapsed(
        offset: typed.indexOf('* first item'),
      );
      await tester.pump(const Duration(milliseconds: 300));
      // What Shift and the arrows do from there, printed and not held to:
      // on this runner they have stopped at the blank line before the
      // paragraph, which the widget test driving them as Linux does not.
      final start = typed.indexOf('* first item');
      final moves = <int>[];
      for (var i = 0; i < 4; i++) {
        await k.press('shift+Down', 'key code 125 using shift down');
        moves.add(rich().selection.extentOffset);
      }
      debugPrint('rich text: Shift+Down from $start reached $moves');
      // The selection across the blocks by Shift and a click at the end of
      // the paragraph's line, from the first item's start.
      rich().selection = TextSelection.collapsed(offset: start);
      await tester.pump(const Duration(milliseconds: 300));
      final editable = tester.state<EditableTextState>(field).renderEditable;
      final end = typed.indexOf(' added') + ' added'.length;
      final caret = editable.getLocalRectForCaret(TextPosition(offset: end));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(
        editable.localToGlobal(caret.centerRight + const Offset(40, 0)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump(const Duration(milliseconds: 300));
      final sel = rich().selection;
      expect(
        typed.substring(sel.start, sel.end),
        '* first item\n- second item\n\nA *plain* paragraph here. added',
        reason: 'the selection did not run across the blocks',
      );
      await k.press('ctrl+b', 'keystroke "b" using command down');
      await _until(
        tester,
        () => k.text() == bolded,
        'Ctrl+B to bold each block of the selection',
      );

      await tester.tap(find.byType(TuiCheckbox));
      await _until(
        tester,
        () => k.text() == expected,
        'a tap on the box to tick the task',
      );
      await _grab(tester, 'desktop-md-rich-text-edited');

      await k.chord(save);
      await _until(
        tester,
        () => k.file.readAsStringSync() == expected,
        'the save to write what was done',
        timeout: const Duration(seconds: 8),
      );
      final before = original.split('\n');
      final after = k.file.readAsStringSync().split('\n');
      expect(after.length, before.length);
      expect(
        [
          for (var i = 0; i < after.length; i++)
            if (after[i] != before[i]) after[i],
        ],
        [
          '* **first item**',
          '- **second item**',
          '**A *plain* paragraph here. added**',
          '- [x] a task',
        ],
        reason: 'lines beside the ones edited changed',
      );
      await _closeTabs(tester);
    },
  );

  // #327: Rich text reads again only the sections an edit touched, and the
  // whole text when the edit reaches past them. Real keys into a long file,
  // a 2x2: a word typed mid-document leaves a heading far below drawn as a
  // heading; a fence typed open in the same place draws everything below it
  // as code, the heading far below included. Saved, the file is the original
  // with those bytes and no other. A mutation that keeps the sections'
  // reading when a fence runs on past them still draws the heading below as
  // a heading.
  _test(
    'rich text: a fence typed open mid-document draws all below it as code, '
    'and a word typed there leaves what is below as it was',
    skip: editorSkip,
    (tester) async {
      // Front matter and a task first, drawn rendered, for the evidence.
      final original =
          '---\ntitle: Rich e2e\ntags: [e2e, md]\n---\n\n'
          '- [ ] a task <b>with HTML</b>\n- [x] a done task\n\n'
          '${[for (var i = 0; i < 40; i++) '## Head $i\n\nPara $i **b** text.\n'].join('\n')}';
      final k = await _EditorSave.start(tester, 'fence.md', text: original);
      expect(find.text('title'), findsOneWidget, reason: 'no front matter');
      await _grab(tester, 'desktop-md-rich-text-front-matter');
      final field = find.descendant(
        of: find.byType(MarkdownRichEditor),
        matching: find.byType(EditableText),
      );
      TextEditingController rich() =>
          tester.widget<EditableText>(field).controller;
      // The size [text] is drawn at: in the field's own text, or in a
      // section drawn apart; null when drawn nowhere.
      double? sizeOf(String text) {
        double? found;
        void walk(InlineSpan span, TextStyle? inherited) {
          final style = inherited?.merge(span.style) ?? span.style;
          if (span is TextSpan) {
            if (found == null &&
                (span.text ?? '').contains(text) &&
                (style?.fontSize ?? 1) > 1) {
              found = style?.fontSize;
            }
            for (final c in span.children ?? const <InlineSpan>[]) {
              walk(c, style);
            }
          }
        }

        walk(
          rich().buildTextSpan(
            context: tester.element(field),
            withComposing: false,
          ),
          null,
        );
        for (final r in tester.widgetList<RichText>(
          find.descendant(
            of: find.byType(MarkdownRichEditor),
            matching: find.byType(RichText),
          ),
        )) {
          walk(r.text, null);
        }
        return found;
      }

      const far = 'Head 35';
      expect(sizeOf(far), greaterThan(20), reason: 'not drawn as a heading');

      // The caret at the end of a paragraph mid-document.
      const at = 'Para 12 **b** text.';
      final end = original.indexOf(at) + at.length;
      await tester.showKeyboard(field);
      rich().selection = TextSelection.collapsed(offset: end);
      await tester.pump(const Duration(milliseconds: 300));

      // A word: what is below is as it was.
      await k.type(' word');
      final worded = original.replaceFirst(at, '$at word');
      await _until(
        tester,
        () => k.text() == worded,
        'the word to reach the document',
      );
      expect(
        sizeOf(far),
        greaterThan(20),
        reason: 'a word typed mid-document redrew a heading below it',
      );

      // A fence opened on the next line: all below it is code.
      await k.press('Return', 'key code 36');
      await k.type('```');
      final fenced = worded.replaceFirst('$at word', '$at word\n```');
      await _until(
        tester,
        () => k.text() == fenced,
        'the fence to reach the document',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await _grab(tester, 'desktop-md-rich-text-fence');
      expect(
        sizeOf(far),
        lessThan(16),
        reason: 'a fence opened above it, yet $far is not drawn as code',
      );

      await k.chord(save);
      await _until(
        tester,
        () => k.file.readAsStringSync() == fenced,
        'the save to write the word and the fence alone',
        timeout: const Duration(seconds: 8),
      );
      await _closeTabs(tester);
    },
  );

  // #340: moving the caret out of a code fence shown as its source draws the
  // fence rendered again, of another height, and the line moved to stays
  // where it was on the page. A 2x2, by a click and by Down: a paragraph
  // below the fence clicked, or reached by Down from the fence, moves 5 px at
  // most; a second paragraph clicked, nothing above changing, holds still
  // too. A mutation that keeps no line moves the first by the fence's change
  // of height.
  _test(
    'rich text: leaving a fence shown as source by a click or Down keeps the '
    'line where it was',
    skip: editorSkip,
    (tester) async {
      const words =
          'amber basil cedar delta ember fjord garnet harbor indigo juniper';
      final text = [
        '# Caret e2e',
        '',
        '```sh',
        for (var i = 0; i < 26; i++) 'echo "fence line $i"',
        '```',
        '',
        for (var i = 0; i < 30; i++) ...[
          'Paragraph $i: ${List.filled(1 + i % 3, words).join(' ')}.',
          '',
        ],
      ].join('\n');
      final k = await _EditorSave.start(tester, 'caret.md', text: text);
      final field = find.descendant(
        of: find.byType(MarkdownRichEditor),
        matching: find.byType(EditableText),
      );
      final controller = tester.widget<EditableText>(field).controller;
      editable() => tester.state<EditableTextState>(field).renderEditable;
      // The field's own scroller, which the page scrolls with: the first
      // vertical one, a code block's own scrolling sideways.
      final scroll = tester
          .stateList<ScrollableState>(
            find.descendant(of: field, matching: find.byType(Scrollable)),
          )
          .firstWhere((s) => s.position.axis == Axis.vertical)
          .position;

      // Where [line] starts on the page: in a section drawn apart, its own
      // paragraph, placed as if the field were not scrolled (as the widget
      // test reads it); otherwise the field's text, where it is drawn.
      Offset at(String line) {
        // The paragraphs through their own elements, not allRenderObjects:
        // that takes every element's renderObject with a `!`, and one whose
        // child is not built yet, as a section coming into view after the
        // scroll jump, has none (a null check in run 46119695092).
        for (final e in find.byType(RichText).evaluate()) {
          final p = e.renderObject;
          if (p is! RenderParagraph) continue;
          final i = p.text.toPlainText().indexOf(line);
          if (i < 0 || !p.attached || !p.hasSize) continue;
          final boxes = p.getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          );
          if (boxes.isEmpty) continue;
          return p.localToGlobal(boxes.first.toRect().topLeft) -
              Offset(0, scroll.pixels);
        }
        final i = text.indexOf(line);
        final box = editable()
            .getBoxesForSelection(
              TextSelection(baseOffset: i, extentOffset: i + 1),
            )
            .first
            .toRect();
        return editable().localToGlobal(box.topLeft);
      }

      final view = tester.getRect(field);
      final middle = view.top + view.height / 2;

      // The caret on [inFence], so the fence shows its source, and [line]
      // scrolled to the middle of the page: again until it holds, as
      // sections coming into view lay out at their own heights.
      Future<void> sourceShown(String inFence, String line) async {
        await tester.showKeyboard(field);
        controller.selection = TextSelection.collapsed(
          offset: text.indexOf(inFence),
        );
        await tester.pump(const Duration(milliseconds: 300));
        for (var i = 0; i < 4; i++) {
          scroll.jumpTo(
            (scroll.pixels + at(line).dy - middle).clamp(
              scroll.minScrollExtent,
              scroll.maxScrollExtent,
            ),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        debugPrint(
          'rich text caret: "$line" at ${at(line).dy}, the page\'s middle '
          '$middle, the page ${view.top} to ${view.bottom}',
        );
      }

      // How far [line] moved on the page while [act] ran.
      Future<double> moved(
        String what,
        String line,
        Future<void> Function() act,
      ) async {
        final before = at(line).dy;
        await act();
        await tester.pump(const Duration(milliseconds: 300));
        final by = at(line).dy - before;
        debugPrint('rich text caret: $what moved "$line" by $by px');
        return by;
      }

      Future<void> click(String line) => tester.tapAt(
        at(line) + const Offset(30, 6),
        kind: PointerDeviceKind.mouse,
      );

      final moves = <String, double>{};

      // A click below the fence shown as its source.
      await sourceShown('echo "fence line 3"', 'Paragraph 0:');
      await _grab(tester, 'desktop-md-rich-caret-source');
      final fenceSource = at('Paragraph 0:').dy - at('# Caret e2e').dy;
      var by = await moved(
        'a click below the fence',
        'Paragraph 0:',
        () => click('Paragraph 0:'),
      );
      await _grab(tester, 'desktop-md-rich-caret-clicked');
      debugPrint(
        'rich text caret: heading to Paragraph 0, source '
        '$fenceSource px, rendered '
        '${at('Paragraph 0:').dy - at('# Caret e2e').dy} px',
      );
      expect(
        controller.selection.extentOffset,
        // In it, or at the end of the blank line above it, where the click
        // landed on CI (559 for 560): either way out of the fence.
        inInclusiveRange(
          text.indexOf('Paragraph 0:') - 1,
          text.indexOf('Paragraph 1:') - 1,
        ),
        reason: 'the click did not put the caret in the paragraph',
      );
      moves['the line clicked'] = by;

      // The fence already rendered: a click on another paragraph.
      by = await moved(
        'a click with the fence rendered',
        'Paragraph 1:',
        () => click('Paragraph 1:'),
      );
      moves['a still page'] = by;

      // Down from the fence's closing line, out of the fence.
      await sourceShown('```\n\nParagraph 0', 'Paragraph 0:');
      by = await moved(
        'Down out of the fence',
        'Paragraph 0:',
        () => k.press('Down', 'key code 125'),
      );
      expect(
        controller.selection.extentOffset,
        greaterThan(text.indexOf('```\n\nParagraph 0') + 3),
        reason: 'Down did not leave the fence',
      );
      moves['Down out of the fence'] = by;
      // Every move measured before any is held to, so a mutation shows
      // each case's verdict.
      for (final MapEntry(:key, :value) in moves.entries) {
        expect(value.abs(), lessThanOrEqualTo(5), reason: '$key moved');
      }
      await _closeTabs(tester);
    },
  );

  // A README-like file of about [kb] KB for Rich text, ending in a section of
  // words found nowhere else.
  String readme(int kb) {
    final parts = ['# Jeansh e2e speed\n\nA README-like file for Rich text.\n'];
    var size = parts.first.length;
    for (var i = 0; size < kb * 1024; i++) {
      final s = StringBuffer(
        '## Section $i\n\nSome **bold** text, _italic_, `code` and a '
        '[link](https://example.com/$i) in a paragraph long enough to wrap '
        'onto a second line, word${i}x.\n\n- one $i\n- [ ] task $i\n',
      );
      if (i % 5 == 0) s.write('\n```sh\necho $i\n```\n');
      if (i % 7 == 0) s.write('\n| a | b |\n|---|---|\n| $i | x |\n');
      parts.add('$s');
      size += s.length + 1;
    }
    parts.add('## Far section\n\n$_far\n');
    return parts.join('\n');
  }

  // The Rich text limit, 240 KB: a 200 KB file opens in Rich text, where it
  // used to say it was too large and show Source; a 250 KB file still says
  // so. A mutation with the limit back at 160 KB opens 200 KB in Source.
  _test(
    'rich text: a 200 KB file opens in Rich text, and a 250 KB one in Source '
    'with the toast',
    skip: editorSkip,
    (tester) async {
      final rich = find.byType(MarkdownRichEditor);
      final tooLarge = find.textContaining('Too large for Rich text');
      var k = await _EditorSave.start(tester, 'big200.md', text: readme(200));
      debugPrint('rich text limit: 200 KB file is ${k.initial.length} chars');
      await _grab(tester, 'desktop-md-rich-speed-200kb');
      expect(rich, findsOneWidget, reason: '200 KB not opened in Rich text');
      expect(tooLarge, findsNothing, reason: '200 KB said too large');
      await _closeTabs(tester);

      k = await _EditorSave.start(tester, 'big250.md', text: readme(250));
      debugPrint('rich text limit: 250 KB file is ${k.initial.length} chars');
      expect(rich, findsNothing, reason: '250 KB opened in Rich text');
      // The toast is up for a second from the open; asked again, it says so
      // again and Source stays.
      await tester.tap(_label('rich text'));
      await _until(
        tester,
        () => find
            .textContaining('Too large for Rich text (over 240 KB)')
            .evaluate()
            .isNotEmpty,
        'the 250 KB file to say it is too large for Rich text',
      );
      await _grab(tester, 'desktop-md-rich-speed-250kb');
      expect(rich, findsNothing, reason: '250 KB went to Rich text');
      await _closeTabs(tester);
    },
  );

  // A copy across sections shaped as blanks, with real keys: select all and
  // copy in an 83 KB file, the far section drawn as spaces in the field
  // while no screen reader is on, and the clipboard holds the file's own
  // text, its words. Then a screen reader on (semantics): the field's text
  // holds the far section's words, not spaces; off again, the blanks.
  _test(
    'rich text: a copy across a far section shaped as blanks copies its '
    'words, and a screen reader reads them',
    skip: editorSkip,
    // No screen reader of the test's own: testWidgets turns semantics on
    // unless told not to, and with it on nothing is blanked.
    semantics: false,
    (tester) async {
      final original = readme(83);
      final k = await _EditorSave.start(tester, 'speed.md', text: original);
      final field = find.descendant(
        of: find.byType(MarkdownRichEditor),
        matching: find.byType(EditableText),
      );
      String drawn() => tester
          .widget<EditableText>(field)
          .controller
          .buildTextSpan(context: tester.element(field), withComposing: false)
          .toPlainText(includeSemanticsLabels: false);
      int longestBlank(String s) =>
          RegExp(r' +')
              .allMatches(s)
              .fold(0, (m, r) => r[0]!.length > m ? r[0]!.length : m);

      await tester.showKeyboard(field);
      tester.widget<EditableText>(field).controller.selection =
          const TextSelection.collapsed(offset: 0);
      await tester.pump(const Duration(milliseconds: 300));
      final reader = SemanticsBinding.instance.semanticsEnabled;
      var shown = drawn();
      debugPrint(
        'rich text blanks: screen reader $reader, the field draws the far '
        'words: ${shown.contains(_far)}, longest blank ${longestBlank(shown)}',
      );
      // The platform's own accessibility on, as on CI's Mac: the field is
      // drawn for a screen reader from the start, and nothing is blanked.
      if (reader) {
        expect(shown.contains(_far), isTrue, reason: 'reader on: far blanked');
      } else {
        expect(shown.contains(_far), isFalse, reason: 'far not blanked');
        expect(longestBlank(shown), greaterThan(40), reason: 'no blanks');
      }

      await Clipboard.setData(const ClipboardData(text: 'untouched'));
      await k.press('ctrl+a', 'keystroke "a" using command down');
      await k.press('ctrl+c', 'keystroke "c" using command down');
      String? copied;
      await _until(tester, () {
        _clipboard().then((t) => copied = t);
        return copied != null && copied != 'untouched';
      }, 'the copy to reach the clipboard');
      debugPrint(
        'rich text copy: ${copied!.length} chars of ${original.length}, '
        'far words ${copied!.contains(_far)}, longest blank '
        '${longestBlank(copied!)}',
      );
      expect(copied, original, reason: 'the copy is not the file');

      // The selection back to a caret at the top, as before the copy, so
      // what follows is the reader's doing alone.
      tester.widget<EditableText>(field).controller.selection =
          const TextSelection.collapsed(offset: 0);
      await tester.pump(const Duration(milliseconds: 300));
      debugPrint(
        'rich text, caret back at the top: far words drawn '
        '${drawn().contains(_far)}',
      );

      // A screen reader on: the far section's own words in the field's text.
      final semantics = tester.ensureSemantics();
      await tester.pump(const Duration(milliseconds: 300));
      shown = drawn();
      debugPrint(
        'rich text, screen reader on: far words ${shown.contains(_far)}, '
        'longest blank ${longestBlank(shown)}',
      );
      expect(shown.contains(_far), isTrue, reason: 'reader on: far blanked');
      expect(longestBlank(shown), lessThan(4), reason: 'reader on: blanks');
      semantics.dispose();
      // The reader let go: blanks again, as at the start. The binding may
      // drop semantics a frame or two later.
      await tester.pump(const Duration(milliseconds: 300));
      debugPrint(
        'rich text, reader let go: semantics '
        '${SemanticsBinding.instance.semanticsEnabled}, far words drawn '
        '${drawn().contains(_far)}',
      );
      await _until(
        tester,
        () => drawn().contains(_far) == reader,
        'the reader let go: the far section drawn as at the start',
        timeout: const Duration(seconds: 5),
      );
      await _closeTabs(tester);
    },
  );

  // #333: a Markdown file's flowchart and sequence diagram, the first and
  // the last of docs/notification-architecture.md, are drawn natively in
  // Rich text on every desktop, web view or none, never as their source;
  // a pie, which has no native drawing, shows its source under a line
  // saying so, and Open in Mermaid only where a web view is (the Mac).
  // Opened and looked at, the file is not written.
  _test(
    'rich text: a flowchart and a sequence diagram draw natively, and a pie '
    'shows its source',
    skip: editorSkip,
    (tester) async {
      const original = r'''
# Mermaid e2e

```mermaid
pie title E2E pets
  "Dogs" : 3
  "Cats" : 2
```

```mermaid
flowchart LR
  subgraph Tablet
    App["Jeansh app"]
    Store[("Secret store<br/>sshbox.notify.keys<br/>sshbox.notify.revoke")]
  end
  subgraph Server["SSH server"]
    SSHD["sshd or Tailscale SSH"]
    Shell["shell or tmux"]
    Notify["sshbox-notify<br/>(notify.sh)"]
  end
  subgraph Cloudflare
    Relay["jeansh-notify Worker<br/>jeansh-notify.brata.cloud"]
    KV[("Workers KV<br/>KEYS")]
  end
  subgraph Google
    OAuth["OAuth token endpoint"]
    FCM["FCM HTTP v1"]
  end

  App --- Store
  App <-->|"SSH connection: shell, LC_SSHBOX_* variables,<br/>remote forward on 127.0.0.1:0"| SSHD
  SSHD --> Shell --> Notify
  Notify -->|"1 direct: HTTP to 127.0.0.1:port,<br/>down the SSH connection"| SSHD
  Notify -->|"2 fallback: signed POST /v1/send"| Relay
  App -->|"signed POST /v1/register<br/>and DELETE /v1/key"| Relay
  Relay --- KV
  Relay -->|"service-account JWT"| OAuth
  Relay -->|"messages:send"| FCM
  FCM -->|"push"| App
```

```mermaid
sequenceDiagram
  autonumber
  participant FCM as FCM SDK on the tablet
  participant App as Jeansh app
  participant Store as Secret store
  participant Relay as jeansh-notify relay
  participant KV as Workers KV

  Note over FCM,App: PushMessaging.initialize: getToken() at launch, then every onTokenRefresh
  FCM->>App: token T2, replacing T1
  App->>App: NotifyKeys.useFcmToken(T2): _fcmToken = T2,<br/>and the keys waiting for a revoke are tried again (diagram 6)
  loop every host with a key, all at once (Future.wait)
    App->>App: _sync(hostId): registered for T1, not T2
    App->>Relay: POST /v1/register {token: T2, publicKey: the same SPKI, host: hostId},<br/>signed with that key (diagram 1)
    Relay->>KV: put k:keyId, the same keyId, now with token T2
    Relay-->>App: 200 {keyId}, the same id
    App->>Store: save the key with fcmToken T2
  end
  Note over App,Relay: _register goes round again if the token changed meanwhile.<br/>Servers keep their LC_SSHBOX_KEY and carry on, with no reconnect.<br/>A failure keeps the T1 registration, tried again at the next connect, token or launch.
```
''';
      final k = await _EditorSave.start(tester, 'diagrams.md', text: original);
      final canvases = find.descendant(
        of: find.byType(MarkdownRichEditor),
        matching: find.byType(MermaidCanvas),
      );
      await _until(
        tester,
        () => canvases.evaluate().length == 2,
        'the flowchart and the sequence diagram to be drawn',
      );
      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(
        tester.getSemantics(canvases.at(0)).label,
        startsWith('Flowchart: '),
      );
      expect(
        tester.getSemantics(canvases.at(1)).label,
        startsWith(
          'Sequence diagram between FCM SDK on the tablet, Jeansh app',
        ),
      );
      semantics.dispose();
      // What a diagram's block draws as text: no diagram's source. (The
      // field's own text holds every source, drawn or not.)
      Finder drawn(String text) => find.descendant(
        of: find.byType(MermaidBlock),
        matching: find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().contains(text),
        ),
      );
      expect(drawn('flowchart LR'), findsNothing);
      expect(drawn('sequenceDiagram'), findsNothing);
      debugPrint(
        '✅ rich text: flowchart and sequence diagram drawn natively, '
        'no source shown',
      );

      // The pie: its source, the word, and Open in Mermaid where a web view
      // can draw it.
      expect(find.text('pie is not drawn natively'), findsOneWidget);
      expect(drawn('pie title E2E pets'), findsWidgets);
      expect(
        _label('Open in Mermaid'),
        hasWebView ? findsOneWidget : findsNothing,
      );
      debugPrint(
        '✅ rich text: a pie shows its source, '
        '${hasWebView ? 'with' : 'and no'} Open in Mermaid',
      );
      await _grab(tester, 'desktop-md-mermaid');

      // Where it is offered, a real click on it opens Mermaid's own dialog,
      // and does not put the caret in the block instead. Bounded, so a hang
      // fails here rather than running into the job's own time limit, which
      // cancels the job and keeps no log.
      if (hasWebView) {
        Future<void> openIt() async {
          final button = _label('Open in Mermaid');
          await tester.ensureVisible(button);
          await tester.pump(const Duration(milliseconds: 300));
          debugPrint('rich text: clicking Open in Mermaid');
          await _realPointer(() async {
            // Where it is drawn: an inline block's reported centre sits one
            // field-scroll below it (RenderEditable's paint transform leaves
            // its scroll offset out, which hit testing takes off), so the
            // field's own scroll is taken off here.
            // The field's own scroll, as its RenderEditable is offset: not a
            // Scrollable found under it, which may be a diagram's own.
            final scrolled = tester
                .state<EditableTextState>(
                  find.descendant(
                    of: find.byType(MarkdownRichEditor),
                    matching: find.byType(EditableText),
                  ),
                )
                .renderEditable
                .offset
                .pixels;
            final at = tester.getCenter(button) - Offset(0, scrolled);
            debugPrint(
              'rich text: the field is scrolled $scrolled px; the button '
              'reported at ${tester.getCenter(button)}, clicked at $at',
            );
            await _osMouse(tester, [
              'move ${at.dx} ${at.dy}',
              'down',
              'sleep 40',
              'up',
            ]);
          });
          debugPrint('rich text: clicked Open in Mermaid');
          await _until(
            tester,
            () => find.byType(MermaidView).evaluate().isNotEmpty,
            'Open in Mermaid to open its dialog',
          );
          expect(find.text('COPY SOURCE'), findsOneWidget);
          expect(
            tester.widget<MermaidView>(find.byType(MermaidView)).source,
            startsWith('pie title E2E pets'),
          );
          debugPrint(
            '✅ rich text: a click on Open in Mermaid opens its dialog',
          );
          await tester.tap(find.text('CLOSE'));
          await _until(
            tester,
            () => find.byType(MermaidView).evaluate().isEmpty,
            'the dialog to close',
          );
          debugPrint('rich text: the dialog closed');
        }

        await openIt().timeout(const Duration(minutes: 2));
      }
      expect(k.file.readAsStringSync(), original, reason: 'looking wrote it');
      await _closeTabs(tester);
    },
  );

  // D: Rich text's selection menu in termul's face. A real right-click on a
  // selection opens the panel with the field's own rows and, under them,
  // the formatting with its keys (Ctrl+B, or ⌘B on a Mac); its Bold wraps
  // the selection, which saved is the file. With no selection, a right-click
  // opens the panel with no Cut. A mutation with the panel taken out leaves
  // Flutter's own menu, which has no Ctrl+B.
  _test(
    'rich text: a right-click on a selection shows termul\'s panel with its '
    'keys, and its Bold wraps the selection; with none, no Cut',
    skip: editorSkip,
    (tester) async {
      const original = 'one two three\n';
      final k = await _EditorSave.start(tester, 'chrome.md', text: original);
      final field = find.descendant(
        of: find.byType(MarkdownRichEditor),
        matching: find.byType(EditableText),
      );
      final editable = tester.state<EditableTextState>(field);
      Offset at(int offset) {
        final render = editable.renderEditable;
        return render.localToGlobal(
          render.getLocalRectForCaret(TextPosition(offset: offset)).center,
        );
      }

      final bold = Platform.isMacOS ? '⌘B' : 'Ctrl+B';
      Future<void> click(Offset p, {bool right = false}) => _realPointer(
        () => right
            ? _realRightClick(tester, p)
            : _osMouse(tester, [
                'move ${p.dx} ${p.dy}',
                'down',
                'sleep 40',
                'up',
              ]),
      );

      // The whole line selected, and a right-click inside it.
      await tester.showKeyboard(field);
      editable.userUpdateTextEditingValue(
        editable.textEditingValue.copyWith(
          selection: const TextSelection(baseOffset: 0, extentOffset: 13),
        ),
        SelectionChangedCause.keyboard,
      );
      await tester.pump(const Duration(milliseconds: 300));
      await click(at(5), right: true);
      await _until(
        tester,
        () => find.text(bold).evaluate().isNotEmpty,
        "the panel, with Bold's $bold",
      );
      expect(find.text('Cut'), findsOneWidget);
      expect(find.text('Copy'), findsWidgets);
      debugPrint(
        "✅ rich text: a right-click on a selection shows termul's "
        'panel, Cut, Copy and Bold $bold',
      );
      await _grab(tester, 'desktop-md-chrome-panel');
      await click(tester.getCenter(find.text('Bold')));
      await _until(
        tester,
        () => k.text() == '**one two three**\n',
        'Bold to wrap the selection',
      );
      debugPrint('✅ rich text: the panel\'s Bold wrapped the selection');
      await k.chord(save);
      await _until(
        tester,
        () => k.file.readAsStringSync() == '**one two three**\n',
        'the save to write the bold alone',
        timeout: const Duration(seconds: 8),
      );

      // No selection: the one Bold left collapsed to the end, and a
      // right-click there, on the empty last line, where no word is for a
      // Mac to select.
      editable.userUpdateTextEditingValue(
        editable.textEditingValue.copyWith(
          selection: TextSelection.collapsed(offset: k.text().length),
        ),
        SelectionChangedCause.keyboard,
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(editable.textEditingValue.selection.isCollapsed, isTrue);
      await click(at(k.text().length), right: true);
      await _until(
        tester,
        () => find.text(bold).evaluate().isNotEmpty,
        'the panel with no selection',
      );
      expect(
        find.text('Cut'),
        findsNothing,
        reason: 'Cut offered with nothing selected',
      );
      debugPrint('✅ rich text: with no selection the panel has no Cut');
      await _escape(tester);
      await _closeTabs(tester);
    },
  );

  // D: italic off `***x***`, bold and italic in one pair of markers, takes
  // italic's own star and leaves **x**. A real Ctrl+I (⌘I on a Mac). A
  // mutation without the three-marker branch leaves `x`.
  _test('rich text: italic off ***x*** leaves **x**', skip: editorSkip, (
    tester,
  ) async {
    const original = '***x***\n';
    final k = await _EditorSave.start(tester, 'triple.md', text: original);
    final field = find.descendant(
      of: find.byType(MarkdownRichEditor),
      matching: find.byType(EditableText),
    );
    final editable = tester.state<EditableTextState>(field);
    await tester.showKeyboard(field);
    editable.userUpdateTextEditingValue(
      editable.textEditingValue.copyWith(
        selection: const TextSelection(baseOffset: 3, extentOffset: 4),
      ),
      SelectionChangedCause.keyboard,
    );
    await tester.pump(const Duration(milliseconds: 300));
    await k.press('ctrl+i', 'keystroke "i" using command down');
    await _until(
      tester,
      () => k.text() != original,
      'the italic chord to change the text',
    );
    expect(k.text(), '**x**\n');
    debugPrint(
      '✅ rich text: ${Platform.isMacOS ? '⌘I' : 'Ctrl+I'} on ***x*** '
      'left **x**',
    );
    await k.chord(save);
    await _until(
      tester,
      () => k.file.readAsStringSync() == '**x**\n',
      'the save to write **x**',
      timeout: const Duration(seconds: 8),
    );
    await _closeTabs(tester);
  });

  // Not a check but a measure, for the PR: how long a frame takes while keys
  // are typed into a long Markdown file in Rich text, build and raster, as
  // the engine reports them. Run it in profile to read a real number.
  _test(
    'rich text: frame times while typing into a long file (a measure)',
    skip: editorSkip,
    (tester) async {
      String doc(int sections) => [
        for (var i = 0; i < sections; i++)
          '## Section $i\n\nSome **bold** text, _italic_, `code` and a '
              '[link](https://example.com/$i) in a paragraph long enough to '
              'wrap.\n\n- one\n- [ ] two\n',
      ].join('\n');
      for (final (name, sections) in [('500 lines', 72), ('1.5k lines', 215)]) {
        final text = doc(sections);
        final k = await _EditorSave.start(tester, 'long.md', text: text);
        final field = find.descendant(
          of: find.byType(MarkdownRichEditor),
          matching: find.byType(EditableText),
        );
        await tester.showKeyboard(field);
        tester
            .widget<EditableText>(field)
            .controller
            .selection = TextSelection.collapsed(
          offset: text.indexOf('wrap.', text.length ~/ 2),
        );
        await tester.pump(const Duration(milliseconds: 300));
        final timings = <ui.FrameTiming>[];
        void heard(List<ui.FrameTiming> t) => timings.addAll(t);
        SchedulerBinding.instance.addTimingsCallback(heard);
        await k.type('abcdefghijklmnopqrst');
        await tester.pump(const Duration(seconds: 1));
        SchedulerBinding.instance.removeTimingsCallback(heard);
        int ms(Duration d) => d.inMicroseconds ~/ 1000;
        final build = [for (final t in timings) ms(t.buildDuration)]..sort();
        final raster = [for (final t in timings) ms(t.rasterDuration)]..sort();
        int at(List<int> l, double q) =>
            l.isEmpty ? -1 : l[((l.length - 1) * q).round()];
        debugPrint(
          'perf: rich text, $name (${text.length} chars), '
          '${timings.length} frames: build p50 ${at(build, .5)} ms '
          'p90 ${at(build, .9)} ms max ${at(build, 1)} ms; raster p50 '
          '${at(raster, .5)} ms p90 ${at(raster, .9)} ms',
        );
        expect(k.text().length, text.length + 20, reason: '$name: typing lost');
        await _closeTabs(tester);
      }
    },
  );

  // #449: a tab's own name, from the real pointer, on a desktop that has one
  // (Linux and a Mac). Rename tab… from the chip's menu, an empty title giving
  // the automatic name back, Cancel changing nothing, a double-click on a chip
  // asking for the new name while a single click and two clicks on different
  // chips ask for nothing, and the terminal's pane menu holding the tag
  // entries (Remove from tag only once the tab has one).
  _test(
    'tab names: Rename tab…, an empty title, Cancel, a double-click, and the pane menu holds the tag entries',
    skip: Platform.isWindows
        ? 'no pointer helper here for a double-click'
        : null,
    (tester) async {
      final binding = IntegrationTestWidgetsFlutterBinding.instance;
      binding.shouldPropagateDevicePointerEvents = true;
      addTearDown(() => binding.shouldPropagateDevicePointerEvents = false);
      await _launch(tester);
      await _localShell(tester);
      final failures = <String>[];
      void check(String step, bool ok, String what) {
        debugPrint('${ok ? '✅' : '❌'} tab-names $step: $what');
        if (!ok) failures.add('$step: $what');
      }

      final close = find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').startsWith('Close '),
      );
      List<Offset> chips() => [
        for (final e in close.evaluate())
          tester.getCenter(find.byWidget(e.widget)) - const Offset(40, 0),
      ]..sort((a, b) => a.dx.compareTo(b.dx));
      bool shown(String text) => _label(text).evaluate().isNotEmpty;
      Future<void> settle() async {
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 250));
        }
      }

      Future<void> click(Offset at, {bool twice = false}) async {
        await _osMouse(tester, [
          'move ${at.dx} ${at.dy}',
          'down',
          'sleep 40',
          'up',
          if (twice) ...['sleep 60', 'down', 'sleep 40', 'up'],
        ]);
        await settle();
      }

      final field = find.descendant(
        of: find.byType(TuiDialog),
        matching: find.byType(TextField),
      );
      Future<void> renameDialog(int chip) async {
        await _realRightClick(tester, chips()[chip]);
        await settle();
        await _pick(tester, 'Rename tab…');
        await _until(
          tester,
          () => field.evaluate().isNotEmpty,
          'the title field',
        );
      }

      // Two tabs.
      await _realRightClick(tester, chips().first);
      await settle();
      await _pick(tester, 'Duplicate session');
      await _until(
        tester,
        () => close.evaluate().length == 2,
        'a second Local shell',
      );
      await settle();

      // 1. Rename tab… from the chip's menu.
      await renameDialog(0);
      await tester.enterText(field, 'prod');
      await tester.tap(_label('Rename'));
      await settle();
      check('1', shown('prod'), 'Rename tab… puts prod on the strip');

      // 2. Cancel changes nothing.
      await renameDialog(0);
      await tester.enterText(field, 'nope');
      await tester.tap(_label('Cancel'));
      await settle();
      check(
        '2',
        !shown('nope') && shown('prod'),
        'Cancel leaves prod as it was',
      );

      // 3. An empty title gives the automatic name back.
      await renameDialog(0);
      await tester.enterText(field, '');
      await tester.tap(_label('Rename'));
      await settle();
      check(
        '3',
        !shown('prod'),
        'an empty title gives the automatic name back',
      );

      // 4. A single click, and a click on each of two chips, ask for nothing;
      // a double-click on one chip asks for its name.
      await click(chips().first);
      check(
        '4',
        find.byType(TuiDialog).evaluate().isEmpty,
        'a single click opens no dialog',
      );
      await click(chips().first);
      await click(chips().last);
      check(
        '4',
        find.byType(TuiDialog).evaluate().isEmpty,
        'a click on each of two chips opens no dialog',
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      await click(chips().first, twice: true);
      await _until(
        tester,
        () => field.evaluate().isNotEmpty,
        'a double-click to open Rename tab',
      );
      check(
        '4',
        shown('Rename tab'),
        'a double-click on a chip opens Rename tab',
      );
      await tester.tap(_label('Cancel'));
      await settle();

      // 5. The terminal's pane menu holds the tag entries; Remove from tag
      // only once the tab is in a tag.
      final pane = tester.getCenter(find.byType(TerminalView).first);
      await _realRightClick(tester, pane);
      await settle();
      check(
        '5',
        shown('Add to tag…') && shown('Rename tab…'),
        'the pane menu offers Add to tag… and Rename tab…',
      );
      // The pane menu lists every entry and greys what does not apply: a tap
      // on Remove from tag with no tag does nothing, the menu staying open.
      await tester.tap(_label('Remove from tag'));
      await settle();
      check(
        '5',
        shown('Add to tag…') && !shown('crew'),
        'Remove from tag does nothing for a tab with no tag',
      );
      if (!shown('Add to tag…')) {
        await _realRightClick(
          tester,
          tester.getCenter(find.byType(TerminalView).first),
        );
        await settle();
      }
      await _pick(tester, 'Add to tag…');
      await _until(
        tester,
        () => _label('New tag…').evaluate().isNotEmpty,
        'the pick dialog',
      );
      await tester.tap(_label('New tag…'));
      await _until(tester, () => field.evaluate().isNotEmpty, 'the name field');
      await tester.enterText(field, 'crew');
      await tester.tap(_label('Create'));
      await settle();
      await _realRightClick(
        tester,
        tester.getCenter(find.byType(TerminalView).first),
      );
      await settle();
      check('5', shown('crew'), 'Add to tag… put the label crew on the strip');
      await _pick(tester, 'Remove from tag');
      await settle();
      check(
        '5',
        !shown('crew'),
        'once tagged, Remove from tag takes the tab out and the label goes',
      );

      binding.shouldPropagateDevicePointerEvents = false;
      expect(failures, isEmpty, reason: failures.join('; '));
      await _closeTabs(tester);
    },
  );

  // #450: Settings is a list of sections with the section chosen on its
  // right, and a search above the list. Every step is read from both sides:
  // a section shows its settings and not the others', a search that finds
  // opens the section and lights the setting, one that finds nothing says so
  // and leaves the section where it was, Escape clears it. The keys go
  // through xdotool on Linux and as key events elsewhere, Ctrl+F on Linux and
  // Windows and ⌘F on a Mac.
  _test('settings nav: sections, search and keys', (tester) async {
    addTearDown(() => settingsSection.choose('terminal'));
    await _launch(tester);
    await _settings(tester, 'theme');
    final failures = <String>[];
    void check(String id, bool ok, String what) {
      if (!ok) failures.add('$id $what');
    }

    Finder section(String id) => find.byKey(ValueKey('settings-scroll:$id'));
    final list = find.byType(TuiSideList);
    Finder row(String title) =>
        find.descendant(of: list, matching: find.text(title));
    final field = find.descendant(
      of: find.byType(TuiInput),
      matching: find.byType(EditableText),
    );
    String typed() => tester.widget<EditableText>(field).controller.text;
    bool searchFocused() =>
        tester.widget<EditableText>(field).focusNode.hasFocus;
    Future<void> settle([int ms = 400]) async {
      await tester.pump(Duration(milliseconds: ms));
      await tester.pump(Duration(milliseconds: ms));
    }

    final mod = Platform.isMacOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    Future<void> press(String key) async {
      if (Platform.isLinux) {
        await _xdo(['windowfocus', '--sync', await _window()]);
        await _xdo([
          'key',
          '--clearmodifiers',
          switch (key) {
            'find' => 'ctrl+f',
            'escape' => 'Escape',
            'down' => 'Down',
            _ => 'Return',
          },
        ]);
      } else if (key == 'find') {
        await tester.sendKeyDownEvent(mod);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
        await tester.sendKeyUpEvent(mod);
      } else {
        await tester.sendKeyEvent(switch (key) {
          'escape' => LogicalKeyboardKey.escape,
          'down' => LogicalKeyboardKey.arrowDown,
          _ => LogicalKeyboardKey.enter,
        });
      }
      await settle();
    }

    // The page opens on the section remembered, and shows nothing of the
    // others'.
    check('1', section('theme').evaluate().isNotEmpty, 'Theme is not open');
    check('1', section('security').evaluate().isEmpty, 'Security is open');
    check('1', _label('Colours').evaluate().isNotEmpty, 'no Colours');

    // 1: a click on Security shows the app lock's settings alone.
    await tester.ensureVisible(row('Security'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(row('Security'));
    await settle();
    check('1', section('security').evaluate().isNotEmpty, 'no Security');
    check('1', find.text('App lock').evaluate().isNotEmpty, 'no App lock');
    check('1', section('theme').evaluate().isEmpty, 'Theme is still there');
    check('1', _label('Colours').evaluate().isEmpty, 'Colours is there');
    check(
      '1',
      find.text('Terminal font').evaluate().isEmpty,
      'Terminal font is there',
    );
    debugPrint('settings nav 1: $failures');

    // 2: Ctrl+F or ⌘F focuses the search, "font" lists the setting, picking
    // it opens Terminal, clears the search and lights the Font row.
    check('2', !searchFocused(), 'the search has focus before the key');
    await press('find');
    check('2', searchFocused(), 'the key did not focus the search');
    await tester.enterText(field, 'font');
    await settle();
    check('2', row('Terminal font').evaluate().isNotEmpty, 'font not listed');
    check('2', row('Security').evaluate().isEmpty, 'the sections still show');
    await tester.ensureVisible(row('Terminal font'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(row('Terminal font'));
    await tester.pump(const Duration(milliseconds: 300));
    check('2', section('terminal').evaluate().isNotEmpty, 'no Terminal');
    check('2', section('security').evaluate().isEmpty, 'Security still open');
    check('2', typed().isEmpty, 'the search was not cleared: "${typed()}"');
    final lit = find.byKey(const ValueKey('setting-highlight:terminal.font'));
    final palette = TermulThemeData.of(
      tester.element(find.byType(SettingsPage)),
    ).palette;
    Color? colour() =>
        ((tester.widget<AnimatedContainer>(lit).decoration) as BoxDecoration)
            .color;
    check('2', lit.evaluate().isNotEmpty, 'no Font anchor');
    if (lit.evaluate().isNotEmpty) {
      check('2', colour() == palette.selection, 'the Font row is not lit');
      await tester.pump(const Duration(milliseconds: 2400));
      check('2', colour() != palette.selection, 'the Font row stays lit');
    }
    debugPrint('settings nav 2: $failures');

    // 2b: a setting below the fold is scrolled to: the window short enough
    // that Terminal's last row is off it.
    tester.view.physicalSize = const Size(1000, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await settle();
    ScrollPosition position() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: section('terminal'),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    position().jumpTo(0);
    await settle();
    await press('find');
    await tester.tap(field);
    await settle();
    await tester.enterText(field, 'clipboard');
    await settle();
    debugPrint(
      'settings nav 2b: field "${typed()}", rows ${find.descendant(of: list, matching: find.byType(Text)).evaluate().map((e) => (e.widget as Text).data).toList()}',
    );
    await tester.ensureVisible(row('Programs may copy to the clipboard'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(row('Programs may copy to the clipboard'));
    await settle(500);
    check('2b', position().pixels > 0, 'the section was not scrolled');
    final shown = tester.getRect(
      find.byKey(const ValueKey('setting-highlight:terminal.clipboard')),
    );
    check(
      '2b',
      shown.bottom <= 360 && shown.top >= 0,
      'the setting is off the screen: $shown',
    );
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    await settle();

    // 3: a search with no match says so and leaves the section alone.
    await press('find');
    await tester.tap(field);
    await settle();
    await tester.enterText(field, 'zzzz');
    debugPrint('settings nav 3: field "${typed()}"');
    await settle();
    check('3', find.text('No settings match').evaluate().isNotEmpty, 'no word');
    check('3', section('terminal').evaluate().isNotEmpty, 'section changed');
    check('3', row('Security').evaluate().isEmpty, 'the list is still up');
    debugPrint('settings nav 3: $failures');

    // 4: Escape clears the search, and with it empty does nothing.
    await press('escape');
    check('4', typed().isEmpty, 'Escape left "${typed()}"');
    check('4', row('Security').evaluate().isNotEmpty, 'the list is not back');
    check('4', find.text('No settings match').evaluate().isEmpty, 'word stays');
    await press('escape');
    check('4', find.byType(SettingsPage).evaluate().isNotEmpty, 'Escape left');

    // 5: from a row, Down and Enter change the section.
    await tester.ensureVisible(row('Keyboard'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(row('Keyboard'));
    await settle();
    check('5', section('keyboard').evaluate().isNotEmpty, 'no Keyboard');
    await press('down');
    await press('enter');
    check('5', section('tmux').evaluate().isNotEmpty, 'Down, Enter: no tmux');
    check('5', section('keyboard').evaluate().isEmpty, 'Keyboard stays');
    debugPrint('settings nav 5: $failures');

    expect(failures, isEmpty, reason: failures.join('; '));
    await _backHome(tester);
    await _closeTabs(tester);
  });
}

/// One file in the editor, opened from a Local shell's drawer, with the
/// real keys that type into it and save it: xdotool on Linux, System Events
/// on a Mac.
class _EditorSave {
  _EditorSave._(this.tester, this.file, this.initial);

  final WidgetTester tester;
  final File file;

  /// What the file held when the test opened it.
  final String initial;

  static const original = 'hello e2e\n';

  /// Old enough that a write of any kind moves it.
  static final past = DateTime(2020);

  /// What is typed: no s in it, so one appearing is a chord's own S.
  static final mark = 'edit-${DateTime.now().millisecondsSinceEpoch % 100000}-';

  String get edited => '$mark$original';
  String get name => file.uri.pathSegments.last;

  /// The text, kept built behind a Markdown preview, so found offstage too.
  final editor = find.byType(CodeEditor, skipOffstage: false);
  final unsaved = find.text('Unsaved changes');
  CodeEditor code() => tester.widget<CodeEditor>(editor);
  String text() => code().controller!.text;

  /// The app launched and [name], a file of [original] with an old mtime in
  /// a folder of the test's own in the home, opened from the drawer.
  static Future<_EditorSave> start(
    WidgetTester tester,
    String name, {
    String text = original,
  }) async {
    addTearDown(_logKeys('editor'));
    // A digit first, so the drawer draws it without a scroll.
    final dir = Directory(Platform.environment['HOME']!)
        .createTempSync('0-jeansh-e2e-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/$name')
      ..writeAsStringSync(text)
      ..setLastModifiedSync(past);
    final k = _EditorSave._(tester, file, text);
    await _launch(tester);
    await _localShell(tester);
    await tester.tap(find.byTooltip('Browse files'));
    final folder = find.text(dir.path.split('/').last);
    await _until(
      tester,
      () => folder.evaluate().isNotEmpty,
      "the drawer to list the test's folder in the home",
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(folder);
    final entry = find.text(name);
    await _until(
      tester,
      () => entry.evaluate().isNotEmpty,
      'the drawer to list $name',
    );
    await tester.tap(entry);
    await _until(
      tester,
      () =>
          find.byType(FileEditorPage).evaluate().length == 1 &&
          k.editor.evaluate().length == 1 &&
          k.text() == text,
      '$name to open in the editor',
    );
    await tester.pump(const Duration(milliseconds: 600));
    return k;
  }

  Future<void> _osascript(String line) async {
    final done = await Process.run('osascript', [
      '-e',
      'tell application "System Events" to tell process "Jeansh"',
      '-e',
      'set frontmost to true',
      '-e',
      line,
      '-e',
      'end tell',
    ]);
    expect(done.exitCode, 0, reason: 'System Events: ${done.stderr}');
  }

  /// [mod]+S: ctrl, super or cmd.
  Future<void> chord(String mod) async {
    if (Platform.isMacOS) {
      final using = mod == 'cmd' ? 'command down' : 'control down';
      await _osascript('keystroke "s" using $using');
    } else {
      await _xdo(['windowfocus', '--sync', await _window()]);
      await _xdo(['key', '--clearmodifiers', '$mod+s']);
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// A key or a chord: [xdo] as xdotool names it, or [mac] as a System
  /// Events command.
  Future<void> press(String xdo, String mac) async {
    if (Platform.isMacOS) {
      await _osascript(mac);
    } else {
      await _xdo(['windowfocus', '--sync', await _window()]);
      await _xdo(['key', '--clearmodifiers', xdo]);
    }
    await tester.pump(const Duration(milliseconds: 200));
  }

  /// The caret to the end of its line: End, or ⌘→ on a Mac.
  Future<void> endOfLine() async {
    if (Platform.isMacOS) {
      await _osascript('key code 124 using command down');
    } else {
      await _xdo(['windowfocus', '--sync', await _window()]);
      await _xdo(['key', '--clearmodifiers', 'End']);
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> type(String text) async {
    if (Platform.isMacOS) {
      final quoted = text.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
      await _osascript('keystroke "$quoted"');
    } else {
      await _xdo(['windowfocus', '--sync', await _window()]);
      await _xdo(['type', '--delay', '30', text]);
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// [mark] typed into the text, which must hold the focus.
  Future<void> edit() async {
    await type(mark);
    try {
      await _until(
        tester,
        () => text() == edited && unsaved.evaluate().isNotEmpty,
        '$name to take the typing and say Unsaved changes',
      );
    } on TestFailure {
      // Where the typing went instead: the text as it stands, and the focus.
      debugPrint('The text: ${jsonEncode(text())}');
      debugPrint('The focus: ${FocusManager.instance.primaryFocus}');
      rethrow;
    }
  }

  /// Saved: the file on disk is what was typed and no more, Saved shown,
  /// Unsaved changes gone, the mtime moved, and no s typed.
  Future<void> saved(String when) async {
    await _until(
      tester,
      () => file.readAsStringSync() == edited,
      '$when: to write $name',
      timeout: const Duration(seconds: 8),
    );
    await _until(
      tester,
      () => find.textContaining('Saved $name').evaluate().isNotEmpty,
      '$when: the Saved $name toast',
      timeout: const Duration(seconds: 5),
    );
    await _until(
      tester,
      () => unsaved.evaluate().isEmpty,
      '$when: Unsaved changes to go',
    );
    expect(text(), edited, reason: '$when: an s typed');
    expect(
      file.lastModifiedSync().isAfter(past),
      isTrue,
      reason: '$when: the mtime did not move',
    );
  }

  /// Nothing written: the file and its mtime as they were, no Saved toast,
  /// and the text as [text], with no s typed.
  Future<void> untouched(String when, {required String text}) async {
    await tester.pump(const Duration(seconds: 2));
    expect(file.readAsStringSync(), initial, reason: '$when: written');
    expect(file.lastModifiedSync(), past, reason: '$when: mtime moved');
    expect(
      find.textContaining('Saved $name'),
      findsNothing,
      reason: '$when: Saved shown',
    );
    expect(this.text(), text, reason: '$when: the text changed');
  }
}

const _far = 'quokkafar marmalade zephyr lantern.';

/// A host held in memory: `/home/me/dev` holding [files], name to bytes. For
/// names this machine's own disk could not hold side by side.
class _MemoryHost extends Fake implements FileBrowser {
  _MemoryHost(this.files);

  final Map<String, List<int>> files;

  @override
  Future<String> resolveHome() async => '/home/me';

  @override
  Future<RemoteEntryKind?> stat(String path) async =>
      path.startsWith('/home/me/dev/')
      ? RemoteEntryKind.file
      : RemoteEntryKind.directory;

  @override
  Future<List<RemoteEntry>> list(String path) async => switch (path) {
    '/home/me' || '/home/me/' => const [
      RemoteEntry(
        name: 'dev',
        path: '/home/me/dev',
        kind: RemoteEntryKind.directory,
      ),
    ],
    '/home/me/dev' => [
      for (final MapEntry(:key, :value) in files.entries)
        RemoteEntry(
          name: key,
          path: '/home/me/dev/$key',
          kind: RemoteEntryKind.file,
          size: value.length,
        ),
    ],
    _ => const [],
  };

  @override
  Future<void> download(
    String path,
    String localPath, {
    int offset = 0,
    int? length,
    void Function(int received, int total)? onProgress,
    Future<void>? cancel,
  }) async {
    final bytes = files[path.substring('/home/me/dev/'.length)]!;
    File(localPath).writeAsBytesSync(bytes);
    onProgress?.call(bytes.length, bytes.length);
  }

  @override
  Future<void> close() async {}
}
