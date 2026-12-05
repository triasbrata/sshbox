// Ported from TUI-Termul/termul at 27d94c6fc16502efd103ba217f9e0b52bb164dc5,
// lib/components/tui_menu.dart. MIT License, Copyright (c) 2026 TUI-Termul: see
// LICENSE beside this file.
//
// Changed for Jeansh:
// A control's Semantics is its own node (container: true), so its word is
// not merged into whatever is around it: a screen reader, an e2e flow and a
// finder can each reach it by that word.
// TuiTextMenu: a text field's selection menu drawn with this file's own
// rows, for a field's contextMenuBuilder.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../telemetry/tap_log.dart';

import 'termul_palette.dart';
import 'termul_theme.dart';

/// An entry in a [showTuiMenu] panel — action or separator.
sealed class TuiMenuEntry<T> {
  const TuiMenuEntry();
}

/// A tappable menu row.
class TuiMenuItem<T> extends TuiMenuEntry<T> {
  const TuiMenuItem({
    required this.value,
    required this.label,
    this.shortcut,
    this.enabled = true,
    this.destructive = false,
    this.checked,
    this.logName,
  });

  final T value;
  final String label;

  /// The name a tap is logged under: a fixed word from code, never a label
  /// built from a host, a file or a session.
  final String? logName;

  /// Optional mono hint on the trailing edge (`⌘C`, `del`, …).
  final String? shortcut;
  final bool enabled;

  /// Uses deep/danger ink instead of accent hover.
  final bool destructive;

  /// When non-null, draws a leading check mark when true.
  final bool? checked;
}

/// Hairline divider between groups.
class TuiMenuDivider<T> extends TuiMenuEntry<T> {
  const TuiMenuDivider();
}

/// The menus open right now, each as the route it was pushed as and the
/// navigator holding it. Only one may be open: opening a menu closes the
/// others first, and so does [closeOpenMenus] for a control that sits outside
/// every navigator, whose barrier cannot take its press. App-wide, so a menu
/// opened in one window closes the one open in another.
final List<(NavigatorState, Route<dynamic>)> _openMenus = [];

/// Closes every menu opened through [showTuiMenu], settling each one's
/// future with null.
void closeOpenMenus() {
  for (final (navigator, route) in List.of(_openMenus)) {
    if (!navigator.mounted || !route.isActive) continue;
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }
  _openMenus.clear();
}

/// How many menus are open, for tests.
@visibleForTesting
int get openMenuCount => _openMenus.length;

/// Opens a Termul popup / context menu. Any other menu already open closes
/// first, so there is never more than one.
///
/// Pass [at] (global coordinates) for pointer/long-press placement, or
/// [anchor] to open below a widget (overflow menu). Prefer one of the two.
Future<T?> showTuiMenu<T>(
  BuildContext context, {
  Offset? at,
  RelativeRect? position,
  BuildContext? anchor,
  required List<TuiMenuEntry<T>> entries,
  double minWidth = 180,
  double maxWidth = 280,
}) {
  assert(
    at != null || position != null || anchor != null,
    'showTuiMenu needs at, position, or anchor',
  );

  final p = TermulThemeData.of(context).palette;
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;

  RelativeRect rect;
  if (position != null) {
    rect = position;
  } else if (at != null) {
    final local = overlay.globalToLocal(at);
    rect = RelativeRect.fromRect(local & Size.zero, Offset.zero & overlay.size);
  } else {
    final box = anchor!.findRenderObject()! as RenderBox;
    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
    final size = box.size;
    rect = RelativeRect.fromRect(
      Rect.fromLTWH(topLeft.dx, topLeft.dy + size.height, size.width, 0),
      Offset.zero & overlay.size,
    );
  }

  // mutation: closeOpenMenus();
  final navigator = Navigator.of(context);
  final future = showMenu<T>(
    context: context,
    position: rect,
    elevation: 0,
    color: p.panel,
    surfaceTintColor: Colors.transparent,
    shadowColor: Colors.transparent,
    shape: RoundedRectangleBorder(side: BorderSide(color: p.border)),
    constraints: BoxConstraints(minWidth: minWidth, maxWidth: maxWidth),
    items: [for (final entry in entries) _toPopupEntry(entry, p, context)],
  );
  // showMenu pushes its route at once, so it is the top one now; popUntil
  // stops on the first route it is given and pops nothing.
  Route<dynamic>? pushed;
  navigator.popUntil((route) {
    pushed = route;
    return true;
  });
  final open = (navigator, pushed!);
  _openMenus.add(open);
  return future.whenComplete(() => _openMenus.remove(open));
}

PopupMenuEntry<T> _toPopupEntry<T>(
  TuiMenuEntry<T> entry,
  TermulPalette p,
  BuildContext opener,
) {
  return switch (entry) {
    TuiMenuDivider() => PopupMenuDivider(height: 9, color: p.border),
    TuiMenuItem(
      :final value,
      :final label,
      :final shortcut,
      :final enabled,
      :final destructive,
      :final checked,
      :final logName,
    ) =>
      PopupMenuItem<T>(
        value: value,
        enabled: enabled,
        onTap: () => logTap(opener, logName, 'menu item'),
        height: 36,
        padding: EdgeInsets.zero,
        child: _TuiMenuRow(
          label: label,
          shortcut: shortcut,
          enabled: enabled,
          destructive: destructive,
          checked: checked,
        ),
      ),
  };
}

class _TuiMenuRow extends StatelessWidget {
  const _TuiMenuRow({
    required this.label,
    this.shortcut,
    required this.enabled,
    required this.destructive,
    this.checked,
  });

  final String label;
  final String? shortcut;
  final bool enabled;
  final bool destructive;
  final bool? checked;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final Color fg;
    if (!enabled) {
      fg = p.dim;
    } else if (destructive) {
      fg = p.isLight ? p.deep : p.red;
    } else {
      fg = p.text;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          SizedBox(
            width: 16,
            child: checked == null
                ? null
                : Text(
                    checked! ? '✓' : '',
                    style: TextStyle(
                      fontFamily: TermulFonts.mono,
                      fontSize: 12,
                      color: p.accent,
                      height: 1,
                    ),
                  ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontFamily: TermulFonts.mono,
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: fg,
                height: 1.25,
                letterSpacing: 0.2,
              ),
            ),
          ),
          if (shortcut != null) ...[
            const SizedBox(width: 16),
            Text(
              shortcut!,
              style: TextStyle(
                fontFamily: TermulFonts.mono,
                fontSize: 11,
                color: p.dim,
                height: 1.25,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Overflow / ⋮ button that opens a [showTuiMenu] below itself.
class TuiMenuButton<T> extends StatelessWidget {
  const TuiMenuButton({
    super.key,
    required this.entries,
    this.onSelected,
    this.tooltip = 'Menu',
    this.icon = '⋮',
    this.enabled = true,
  });

  final List<TuiMenuEntry<T>> entries;
  final ValueChanged<T>? onSelected;
  final String tooltip;
  final String icon;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Builder(
      builder: (buttonContext) {
        return Semantics(
          container: true,
          button: true,
          enabled: enabled,
          label: tooltip,
          child: InkWell(
            onTap: !enabled
                ? null
                : () async {
                    final selected = await showTuiMenu<T>(
                      context,
                      anchor: buttonContext,
                      entries: entries,
                    );
                    if (selected != null) onSelected?.call(selected);
                  },
            hoverColor: p.selection,
            child: SizedBox(
              width: 36,
              height: 36,
              child: Center(
                child: ExcludeSemantics(
                  child: Text(
                    icon,
                    style: TextStyle(
                      fontFamily: TermulFonts.mono,
                      fontSize: 16,
                      height: 1,
                      color: enabled ? p.text : p.dim,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Wraps [child] so long-press (touch) and secondary-click (desktop) open a
/// Termul context menu at the pointer.
class TuiContextMenuRegion<T> extends StatefulWidget {
  const TuiContextMenuRegion({
    super.key,
    required this.entries,
    required this.child,
    this.onSelected,
    this.enabled = true,
  });

  final List<TuiMenuEntry<T>> entries;
  final Widget child;
  final ValueChanged<T>? onSelected;
  final bool enabled;

  @override
  State<TuiContextMenuRegion<T>> createState() =>
      _TuiContextMenuRegionState<T>();
}

class _TuiContextMenuRegionState<T> extends State<TuiContextMenuRegion<T>> {
  Offset? _lastGlobal;

  Future<void> _open(Offset global) async {
    if (!widget.enabled || widget.entries.isEmpty) return;
    final selected = await showTuiMenu<T>(
      context,
      at: global,
      entries: widget.entries,
    );
    if (selected != null) widget.onSelected?.call(selected);
  }

  @override
  Widget build(BuildContext context) {
    // Desktop secondary click; touch long-press. Avoid stealing primary taps.
    final desktop = switch (defaultTargetPlatform) {
      TargetPlatform.macOS ||
      TargetPlatform.linux ||
      TargetPlatform.windows => true,
      _ => false,
    };

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapDown: (d) => _lastGlobal = d.globalPosition,
      onLongPress: () {
        final at = _lastGlobal;
        if (at != null) _open(at);
      },
      onSecondaryTapUp: desktop ? (d) => _open(d.globalPosition) : null,
      child: widget.child,
    );
  }
}

/// Theme helper — apply Termul look to any Material [PopupMenuItem] host.
PopupMenuThemeData tuiPopupMenuTheme(TermulPalette p) => PopupMenuThemeData(
  color: p.panel,
  surfaceTintColor: Colors.transparent,
  shadowColor: Colors.transparent,
  elevation: 0,
  textStyle: TextStyle(
    fontFamily: TermulFonts.mono,
    fontSize: 12,
    color: p.text,
  ),
  labelTextStyle: WidgetStateProperty.resolveWith((states) {
    if (states.contains(WidgetState.disabled)) {
      return TextStyle(
        fontFamily: TermulFonts.mono,
        fontSize: 12,
        color: p.dim,
      );
    }
    return TextStyle(fontFamily: TermulFonts.mono, fontSize: 12, color: p.text);
  }),
  shape: RoundedRectangleBorder(side: BorderSide(color: p.border)),
);

/// One row of a [TuiTextMenu]: a word, an optional mono shortcut hint, and
/// what it does.
class TuiTextMenuItem {
  const TuiTextMenuItem({
    required this.label,
    required this.onPressed,
    this.shortcut,
    this.logName,
  });

  final String label;
  final VoidCallback onPressed;
  final String? shortcut;

  /// The name a tap is logged under: a fixed word from code.
  final String? logName;
}

/// A text field's selection menu in termul's face, for a field's
/// `contextMenuBuilder`: on a desktop a [showTuiMenu]-like panel at the
/// pointer, rows with their shortcuts; on touch a row of words above
/// the selection, as the platform's own toolbar sits, going on to a second
/// row where the screen is too narrow for one. A null in [items] is a
/// divider, drawn only in the panel.
class TuiTextMenu extends StatelessWidget {
  const TuiTextMenu({
    super.key,
    required this.anchors,
    required this.items,
    required this.panel,
  });

  final TextSelectionToolbarAnchors anchors;
  final List<TuiTextMenuItem?> items;

  /// The desktop panel rather than the touch row.
  final bool panel;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final shown = [
      for (var i = 0; i < items.length; i++)
        if (items[i] != null ||
            (panel && i > 0 && i < items.length - 1 && items[i - 1] != null))
          items[i],
    ];
    Widget tap(TuiTextMenuItem item, Widget child) => Semantics(
      container: true,
      button: true,
      label: item.label,
      child: InkWell(
        onTap: () {
          logTap(context, item.logName, 'menu item');
          item.onPressed();
        },
        hoverColor: p.selection,
        child: ExcludeSemantics(child: child),
      ),
    );
    final decoration = BoxDecoration(
      color: p.panel,
      border: Border.all(color: p.border),
      boxShadow: const [BoxShadow(blurRadius: 8, color: Color(0x33000000))],
    );
    final Widget body = panel
        ? ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 180, maxWidth: 280),
            child: IntrinsicWidth(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final item in shown)
                    item == null
                        ? Container(
                            height: 1,
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            color: p.border,
                          )
                        : tap(
                            item,
                            _TuiMenuRow(
                              label: item.label,
                              shortcut: item.shortcut,
                              enabled: true,
                              destructive: false,
                            ),
                          ),
                ],
              ),
            ),
          )
        // On a narrow phone, or at a large text size, the words go on to a
        // second row of the same panel rather than past its edge.
        : Wrap(
            children: [
              for (final item in shown.whereType<TuiTextMenuItem>())
                tap(
                  item,
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                    child: Text(
                      item.label,
                      style: TextStyle(
                        fontFamily: TermulFonts.mono,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.text,
                        height: 1.25,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ),
                ),
            ],
          );
    final menu = Material(
      type: MaterialType.transparency,
      child: DecoratedBox(decoration: decoration, child: body),
    );
    final padding = MediaQuery.paddingOf(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(8, padding.top + 8, 8, 8),
      child: CustomSingleChildLayout(
        delegate: panel
            ? DesktopTextSelectionToolbarLayoutDelegate(
                anchor: anchors.primaryAnchor - Offset(8, padding.top + 8),
              )
            : TextSelectionToolbarLayoutDelegate(
                anchorAbove:
                    anchors.primaryAnchor - Offset(8, padding.top + 16),
                anchorBelow:
                    (anchors.secondaryAnchor ?? anchors.primaryAnchor) -
                    Offset(8, padding.top - 8),
              ),
        child: menu,
      ),
    );
  }
}
