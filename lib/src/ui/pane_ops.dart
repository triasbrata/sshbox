import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../session/tmux.dart';
import 'settings_page.dart' show askBeforeClosing;
import 'toast.dart';
import 'tui.dart';

/// Asks before a pane that is running something goes: closing it ends the
/// program. A pane at its shell's prompt closes without a word, unless
/// [always] is set or Settings' "Ask before closing" is on, which asks
/// whatever the pane holds, however it is closed.
Future<bool> confirmClosePane(
  BuildContext context, {
  required bool running,
  bool always = false,
}) {
  if (!running && !always && !askBeforeClosing.value) {
    return Future.value(true);
  }
  return showTuiConfirmDialog(
    context,
    title: 'close pane',
    message: 'Close this pane?',
    detail: running ? 'The program running in it will end.' : null,
    confirmLabel: 'Close pane',
    cancelLabel: 'Keep it',
  );
}

/// The same question for a tab, which only Settings' "Ask before closing"
/// ever asks: true at once while that is off.
Future<bool> confirmCloseTab(BuildContext context) =>
    askBeforeClosing.value ? _askCloseTab(context) : Future.value(true);

Future<bool> _askCloseTab(BuildContext context) => showTuiConfirmDialog(
  context,
  title: 'close tab',
  message: 'Close this tab?',
  confirmLabel: 'Close tab',
  cancelLabel: 'Keep it',
);

/// Runs a pane command and says so when tmux turns it down.
Future<void> runPaneCommand(
  BuildContext context,
  Future<void> Function() command,
) async {
  try {
    await command();
  } on TmuxException catch (error) {
    if (!context.mounted) return;
    showToast(context, 'tmux: $error', type: TuiToastType.error);
  }
}

/// Closes one tmux pane, asking first when something runs in it (or always,
/// see [confirmClosePane]). The last pane of a window is the tab: that goes
/// by the tab's own close. True when the pane was closed, false when the
/// user kept it.
Future<bool> closeTmuxPane(
  BuildContext context,
  TmuxSession tmux,
  TmuxPane pane, {
  bool always = false,
}) async {
  final now = await tmux.foreground(pane);
  if (!context.mounted) return false;
  if (!await confirmClosePane(
    context,
    running: now != null && !now.shellInForeground,
    always: always,
  )) {
    return false;
  }
  if (!context.mounted) return false;
  await runPaneCommand(context, () => tmux.closePane(pane));
  return true;
}

/// The pane chords: Ctrl+Shift with an arrow, ⌘⇧ on a Mac, which move the
/// focused pane. null for any other key, and for a chord with another
/// modifier held. Closing is [closeChord].
PaneDirection? paneChord(
  LogicalKeyboardKey key, {
  required bool control,
  required bool shift,
  required bool alt,
  required bool meta,
  required TargetPlatform platform,
}) {
  final mac = platform == TargetPlatform.macOS;
  if (!shift || alt) return null;
  if (mac ? (!meta || control) : (!control || meta)) return null;
  return switch (key) {
    LogicalKeyboardKey.arrowLeft => PaneDirection.left,
    LogicalKeyboardKey.arrowRight => PaneDirection.right,
    LogicalKeyboardKey.arrowUp => PaneDirection.up,
    LogicalKeyboardKey.arrowDown => PaneDirection.down,
    _ => null,
  };
}

/// The close chord: ⌘W on a Mac (⌘⇧W too), Ctrl+Shift+W elsewhere. Ctrl+W
/// is never it: a terminal's, which readline and vim take as delete-word.
bool closeChord(
  LogicalKeyboardKey key, {
  required bool control,
  required bool shift,
  required bool alt,
  required bool meta,
  required TargetPlatform platform,
}) {
  if (key != LogicalKeyboardKey.keyW || alt) return false;
  return platform == TargetPlatform.macOS
      ? meta && !control
      : control && shift && !meta;
}

/// Whether a key is the one ⌘` names: the key left of 1 on a Mac, by where it
/// sits as well as what it types, so a layout that puts the backtick
/// elsewhere still has the system's chord on it.
bool isCycleKey(LogicalKeyboardKey logical, PhysicalKeyboardKey physical) =>
    physical == PhysicalKeyboardKey.backquote ||
    logical == LogicalKeyboardKey.backquote ||
    logical == LogicalKeyboardKey.tilde;

/// The window-cycling chord, on a Mac alone: ⌘` is the next window (false),
/// ⌘⇧` the previous (true), null for anything else. Ctrl and Option with ⌘
/// are not it, and a terminal hears a plain backtick.
bool? cycleWindowsChord({
  required bool control,
  required bool shift,
  required bool alt,
  required bool meta,
  required TargetPlatform platform,
}) {
  if (platform != TargetPlatform.macOS || !meta || control || alt) return null;
  return shift;
}
