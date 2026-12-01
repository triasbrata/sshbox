import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../session/tmux.dart';
import 'toast.dart';
import 'tui.dart';

/// Asks before a pane that is running something goes: closing it ends the
/// program. A pane at its shell's prompt closes without a word.
Future<bool> confirmClosePane(BuildContext context, {required bool running}) {
  if (!running) return Future.value(true);
  return showTuiConfirmDialog(
    context,
    title: 'close pane',
    message: 'Close this pane?',
    detail: 'The program running in it will end.',
    confirmLabel: 'Close pane',
    cancelLabel: 'Keep it',
  );
}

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

/// Closes one tmux pane, asking first when something runs in it. The last
/// pane of a window is the tab: that goes by the tab's own close.
Future<void> closeTmuxPane(
  BuildContext context,
  TmuxSession tmux,
  TmuxPane pane,
) async {
  final now = await tmux.foreground(pane);
  if (!context.mounted) return;
  if (!await confirmClosePane(
    context,
    running: now != null && !now.shellInForeground,
  )) {
    return;
  }
  if (!context.mounted) return;
  await runPaneCommand(context, () => tmux.closePane(pane));
}

/// The pane chords: Ctrl+Shift with W or an arrow, ⌘⇧ on a Mac. null for any
/// other key, and for a chord with another modifier held.
///
/// [close] is W; otherwise [direction] is the arrow.
({bool close, PaneDirection? direction})? paneChord(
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
  if (key == LogicalKeyboardKey.keyW) return (close: true, direction: null);
  final direction = switch (key) {
    LogicalKeyboardKey.arrowLeft => PaneDirection.left,
    LogicalKeyboardKey.arrowRight => PaneDirection.right,
    LogicalKeyboardKey.arrowUp => PaneDirection.up,
    LogicalKeyboardKey.arrowDown => PaneDirection.down,
    _ => null,
  };
  return direction == null ? null : (close: false, direction: direction);
}
