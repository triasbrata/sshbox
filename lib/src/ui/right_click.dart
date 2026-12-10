import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../platform.dart';
import '../session/tmux.dart' show PaneDirection;
import 'pan_zoom_heal.dart';
import 'tui.dart';

/// A right-click that opens whatever a long press opens, for a widget's
/// `onSecondaryTapUp`: a desktop is driven by a mouse, which has no long
/// press, so there the second button is how a menu is asked for. [open] is
/// handed where the click landed, in global coordinates, for [showMenuAt].
///
/// Null on a phone or a tablet, where nothing changes, and when [open] is:
/// nothing to open. It adds the click and takes nothing away, so a desktop
/// touchscreen still long-presses.
GestureTapUpCallback? rightClick(void Function(Offset at)? open) =>
    isDesktop && open != null
    ? (details) => open(details.globalPosition)
    : null;

/// A Mac's Ctrl+click, made the right-click it is everywhere else on a Mac.
///
/// AppKit hands Flutter a Ctrl+click as what it is, the primary button with
/// Ctrl held (FlutterViewController's mouseDown:), and no Flutter widget
/// reads it as a context menu — so on a trackpad set to Ctrl+click, or a
/// one-button mouse, not one of [rightClick]'s menus opened. Every press
/// goes through [convert] before any widget sees it, so each of them, and
/// the terminal's own right-click, hears the secondary button there.
///
/// Not while Ctrl is the key that opens a terminal link, which is a
/// Ctrl+click of its own; ⌘, the Mac's default, leaves Ctrl free.
class ControlClick {
  ControlClick({required this.ctrlOpensLinks});

  final bool Function() ctrlOpensLinks;

  /// The presses made secondary, until they are up.
  final _pressed = <int>{};

  PointerEvent convert(PointerEvent event) {
    if (defaultTargetPlatform != TargetPlatform.macOS ||
        event.kind != PointerDeviceKind.mouse) {
      return event;
    }
    if (event is PointerDownEvent &&
        event.buttons == kPrimaryMouseButton &&
        HardwareKeyboard.instance.isControlPressed &&
        !ctrlOpensLinks()) {
      _pressed.add(event.pointer);
    }
    if (!_pressed.contains(event.pointer)) return event;
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      _pressed.remove(event.pointer);
      return event;
    }
    return event.buttons & kPrimaryMouseButton == 0
        ? event
        : event.copyWith(
            buttons:
                event.buttons & ~kPrimaryMouseButton | kSecondaryMouseButton,
          );
  }
}

/// The app's binding: Flutter's own, with every pointer event passed
/// through [ControlClick] first, and a trackpad's scrolls through
/// [PanZoomHeal].
class JeanshBinding extends WidgetsFlutterBinding {
  JeanshBinding._(this._controlClick);

  final ControlClick _controlClick;

  /// In place of [WidgetsFlutterBinding.ensureInitialized], first in main.
  ///
  /// Not over a binding already made, which only integration_test makes,
  /// always in a debug build — the one kind that records it.
  static void ensureInitialized({required bool Function() ctrlOpensLinks}) {
    if (BindingBase.debugBindingType() != null) return;
    JeanshBinding._(ControlClick(ctrlOpensLinks: ctrlOpensLinks));
  }

  final _panZoomHeal = PanZoomHeal();

  @override
  void handlePointerEvent(PointerEvent event) {
    for (final each in _panZoomHeal.convert(_controlClick.convert(event))) {
      super.handlePointerEvent(each);
    }
  }
}

/// Opens termul's menu ([showTuiMenu]) with its corner at [at], a global
/// position — the pointer's, as a context menu opens, or the finger's.
///
/// After a frame already asked for: the click that opens it may have moved
/// focus — a group's pane takes it on the pointer going down — and that
/// frame's rebuild would otherwise take the focus from the menu it had just
/// been given, so Escape reached nothing and the menu stayed open under the
/// next click.
Future<T?> showMenuAt<T>(
  BuildContext context,
  Offset at,
  List<TuiMenuEntry<T>> entries,
) async {
  if (SchedulerBinding.instance.hasScheduledFrame) {
    await SchedulerBinding.instance.endOfFrame;
  }
  if (!context.mounted) return null;
  if (!Overlay.of(context).context.mounted) return null;
  return showTuiMenu<T>(context, at: at, entries: entries);
}

/// A menu whose entries each do something: [showMenuAt], and what was
/// picked done once it has closed.
Future<void> showActionsAt(
  BuildContext context,
  Offset at,
  List<TuiMenuEntry<VoidCallback>> entries,
) async => (await showMenuAt(context, at, entries))?.call();

/// A tab's own menu — what a right-click on its chip opens — handed down to
/// its page, so a right-click inside the page opens it too. [items] is asked
/// at the click, so it is the menu as the strip last drew it.
///
/// The shell opens it for a right-click that nothing in the page took; a
/// page with a context menu of its own, the terminal's, puts it below its
/// own items.
class TabMenu extends InheritedWidget {
  const TabMenu({
    super.key,
    required this.items,
    this.actions,
    required super.child,
  });

  final List<(String, VoidCallback)> Function() items;

  /// The same tab's actions one by one, for a menu that lays them out in an
  /// order of its own: a terminal pane's, which follows iTerm2's.
  final TabActions? Function()? actions;

  static TabMenu? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<TabMenu>();

  /// The menu's entries, as the chip shows them.
  List<TuiMenuEntry<VoidCallback>> entries() => tabMenuEntries(items());

  @override
  bool updateShouldNotify(TabMenu oldWidget) => false;
}

/// What a terminal tab can do, each null where it cannot: what its chip's
/// menu offers, and the rest a pane's right-click menu wants from the tab.
class TabActions {
  const TabActions({
    this.newTab,
    this.splitSideBySide,
    this.splitStacked,
    this.splitWait,
    this.splitReconnect = false,
    this.splitInGroup = false,
    this.groupWith,
    this.takeOutOfGroup,
    this.moveLabel,
    this.moveToWindow,
    this.swap,
    this.closePane,
    this.move = const {},
    this.editSession,
    this.addToTag,
    this.removeFromTag,
    this.renameTab,
    required this.close,
    this.restart,
    this.duplicate,
    this.detach,
    this.closeKeepRunning,
    this.attach,
    this.record,
  });

  /// Where a new tab can go — the Local shell, each WSL distro, each saved
  /// host — asked for when it is wanted, the saved hosts being read then.
  final Future<List<(String, VoidCallback)>> Function()? newTab;
  final VoidCallback? splitSideBySide;
  final VoidCallback? splitStacked;

  /// Why the splits are not offered yet, for a tab that runs in tmux and
  /// has no connection just now; null otherwise.
  final String? splitWait;

  /// The splits reconnect the tab first, then split it.
  final bool splitReconnect;

  /// The splits open another session in a group beside this one, as there is
  /// no tmux here to split.
  final bool splitInGroup;
  final VoidCallback? groupWith;
  final VoidCallback? takeOutOfGroup;

  /// Move to window, or to a new window where there is no other: its label
  /// and what it does. Null where tabs cannot move.
  final String? moveLabel;
  final VoidCallback? moveToWindow;
  final VoidCallback? swap;

  /// Closes the focused pane and not the tab around it; null where there is
  /// no other pane.
  final VoidCallback? closePane;

  /// Moves the pane one place on each side; a side with nowhere to go is
  /// absent or null.
  final Map<PaneDirection, VoidCallback?> move;
  final VoidCallback? editSession;

  /// Tab tags: put the tab in one, take it out, and give it a title.
  final VoidCallback? addToTag;
  final VoidCallback? removeFromTag;
  final VoidCallback? renameTab;
  final VoidCallback close;
  final VoidCallback? restart;
  final VoidCallback? duplicate;
  final VoidCallback? detach;

  /// Close the tab and leave its tmux session running: the same act as
  /// [detach], named for what it does to the tab.
  final VoidCallback? closeKeepRunning;
  final VoidCallback? attach;
  final VoidCallback? record;
}

/// An item of a tab's menu that has nothing to do now, drawn greyed out:
/// pass it where the action goes.
void disabledAction() {}

/// A tab's menu as termul's entries: closing the tab in deep ink.
List<TuiMenuEntry<VoidCallback>> tabMenuEntries(
  List<(String, VoidCallback)> items,
) => [
  for (final (label, onTap) in items)
    menuAction(
      label,
      onTap,
      destructive: label == 'Close tab',
      enabled: !identical(onTap, disabledAction),
    ),
];
