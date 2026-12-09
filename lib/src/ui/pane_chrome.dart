import 'dart:async';

import 'package:flutter/material.dart';

import '../session/tmux.dart' show PaneDirection;
import 'termul/termul_palette.dart';
import 'termul/termul_theme.dart';
import 'termul/tui_text.dart';
import 'termul/tui_tooltip.dart';

/// What a dragged pane carries: whose panes these are ([scope], so a tmux
/// pane is never dropped among a group's, nor one tab's among another's) and
/// which one it is.
class PaneDrag {
  const PaneDrag(this.scope, this.id);

  final Object scope;
  final String id;
}

/// Which side of a pane of [size] the pointer at [at] is nearest, when it is
/// within a quarter of the way in from it; null in the middle, where a drop
/// swaps rather than joins.
PaneDirection? paneEdgeAt(Offset at, Size size) {
  if (size.isEmpty) return null;
  final x = at.dx / size.width;
  final y = at.dy / size.height;
  final fromLeft = x;
  final fromRight = 1 - x;
  final fromTop = y;
  final fromBottom = 1 - y;
  final nearest = [
    fromLeft,
    fromRight,
    fromTop,
    fromBottom,
  ].reduce((a, b) => a < b ? a : b);
  if (nearest > 0.25) return null;
  if (nearest == fromLeft) return PaneDirection.left;
  if (nearest == fromRight) return PaneDirection.right;
  if (nearest == fromTop) return PaneDirection.up;
  return PaneDirection.down;
}

/// Tells a pane's own chrome that it sits inside another pane's, so the two
/// do not draw their buttons in the same corner.
class PaneChromeNesting extends InheritedWidget {
  const PaneChromeNesting({
    super.key,
    required this.active,
    required super.child,
  });

  /// Whether the pane around draws its buttons.
  final bool active;

  static bool of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PaneChromeNesting>()?.active ??
      false;

  @override
  bool updateShouldNotify(PaneChromeNesting oldWidget) =>
      active != oldWidget.active;
}

/// A pane's small chrome, drawn only while there is more than one pane: a
/// handle to drag the pane by, and a × that closes it without closing the tab
/// around it. Dropped on another pane's edge, a pane goes beside it on that
/// side, with the edge marked; dropped in the middle it swaps places.
///
/// The child stays at the same place in the tree whether or not the chrome is
/// shown, so a terminal below it keeps its state as a pane comes and goes.
class PaneChrome extends StatefulWidget {
  const PaneChrome({
    super.key,
    required this.scope,
    required this.id,
    required this.child,
    required this.shown,
    this.onClose,
    required this.onDrop,
    this.accepts,
  });

  final Object scope;
  final String id;
  final Widget child;

  /// Whether the buttons are drawn: with more than one pane.
  final bool shown;
  final VoidCallback? onClose;

  /// A pane of [source] dropped on this one, on [edge] or in the middle.
  final void Function(String source, PaneDirection? edge) onDrop;

  /// Whether a drop on [edge] would do anything, for the marker to show it.
  final bool Function(String source, PaneDirection? edge)? accepts;

  /// Tests that look at the buttons themselves keep every pane's chrome
  /// open, rather than hovering or tapping each one first.
  @visibleForTesting
  static bool debugAlwaysExpanded = false;

  /// How long the buttons stay once the pointer has left them, and how long
  /// a tap that opened them leaves them be.
  static const hoverGrace = Duration(milliseconds: 400);
  static const touchIdle = Duration(seconds: 4);

  @override
  State<PaneChrome> createState() => _PaneChromeState();
}

class _PaneChromeState extends State<PaneChrome> {
  PaneDirection? _edge;
  bool _over = false;

  /// The corner's buttons are one faint icon until the pointer comes to them
  /// (or a finger taps the icon): they sit over the pane's content.
  bool _expanded = false;
  bool _dragging = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _expand([Duration? collapseAfter]) {
    _timer?.cancel();
    if (!_expanded) setState(() => _expanded = true);
    if (collapseAfter != null) _arm(collapseAfter);
  }

  void _arm(Duration after) {
    _timer?.cancel();
    _timer = Timer(after, _collapse);
  }

  void _collapse() {
    _timer?.cancel();
    if (_dragging || !_expanded || !mounted) return;
    setState(() => _expanded = false);
  }

  PaneDirection? _edgeOf(DragTargetDetails<PaneDrag> details) {
    final box = context.findRenderObject() as RenderBox;
    return paneEdgeAt(box.globalToLocal(details.offset), box.size);
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final nested = PaneChromeNesting.of(context);
    return DragTarget<PaneDrag>(
      onWillAcceptWithDetails: (details) =>
          widget.shown &&
          details.data.scope == widget.scope &&
          details.data.id != widget.id,
      onMove: (details) {
        final edge = _edgeOf(details);
        final ok = widget.accepts?.call(details.data.id, edge) ?? true;
        final shown = ok ? edge : null;
        if (!_over || _edge != shown) {
          setState(() {
            _over = ok;
            _edge = shown;
          });
        }
      },
      onLeave: (_) => setState(() => _over = false),
      onAcceptWithDetails: (details) {
        final edge = _edgeOf(details);
        final ok = widget.accepts?.call(details.data.id, edge) ?? true;
        setState(() => _over = false);
        if (ok) widget.onDrop(details.data.id, edge);
      },
      builder: (context, candidates, _) => Stack(
        fit: StackFit.expand,
        children: [
          PaneChromeNesting(active: widget.shown, child: widget.child),
          if (_over && candidates.isNotEmpty)
            Positioned.fill(
              child: IgnorePointer(
                child: FractionallySizedBox(
                  key: const ValueKey('pane drop marker'),
                  alignment: switch (_edge) {
                    PaneDirection.left => Alignment.centerLeft,
                    PaneDirection.right => Alignment.centerRight,
                    PaneDirection.up => Alignment.topCenter,
                    PaneDirection.down => Alignment.bottomCenter,
                    null => Alignment.center,
                  },
                  widthFactor: switch (_edge) {
                    PaneDirection.left || PaneDirection.right => 0.5,
                    _ => 1,
                  },
                  heightFactor: switch (_edge) {
                    PaneDirection.up || PaneDirection.down => 0.5,
                    _ => 1,
                  },
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: p.accent.withValues(alpha: 0.18),
                      border: Border.all(color: p.accent, width: 2),
                    ),
                  ),
                ),
              ),
            ),
          if (widget.shown)
            Positioned(
              top: 2,
              // Inside another pane's chrome, beside its buttons.
              right: nested ? 62 : 2,
              child: _corner(p),
            ),
        ],
      ),
    );
  }

  Widget _corner(TermulPalette p) {
    final open = _expanded || PaneChrome.debugAlwaysExpanded;
    return TapRegion(
      onTapOutside: (_) => _collapse(),
      child: MouseRegion(
        onEnter: (_) => _expand(),
        onExit: (_) {
          if (_expanded) _arm(PaneChrome.hoverGrace);
        },
        child: open ? _buttons(p) : _collapsedIcon(p),
      ),
    );
  }

  /// All that shows of the chrome at rest: one small, see-through icon.
  Widget _collapsedIcon(TermulPalette p) => GestureDetector(
    key: const ValueKey('pane chrome toggle'),
    behavior: HitTestBehavior.opaque,
    onTap: () => _expand(PaneChrome.touchIdle),
    child: Container(
      width: 22,
      height: 22,
      color: p.panel.withValues(alpha: 0.3),
      alignment: Alignment.center,
      child: Opacity(
        opacity: 0.5,
        child: const TuiText('⠿', tone: TuiTextTone.muted, size: 12),
      ),
    ),
  );

  Widget _buttons(TermulPalette p) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Draggable<PaneDrag>(
        data: PaneDrag(widget.scope, widget.id),
        dragAnchorStrategy: pointerDragAnchorStrategy,
        onDragStarted: () {
          _timer?.cancel();
          _dragging = true;
        },
        onDragEnd: (_) {
          _dragging = false;
          if (mounted) _arm(PaneChrome.hoverGrace);
        },
        feedback: IgnorePointer(
          child: Container(
            width: 28,
            height: 28,
            color: p.accent.withValues(alpha: 0.85),
            alignment: Alignment.center,
            child: TuiText('⠿', tone: TuiTextTone.normal, size: 16),
          ),
        ),
        child: TuiTooltip(
          message: 'Drag to move this pane',
          child: Container(
            key: const ValueKey('pane handle'),
            width: 28,
            height: 28,
            color: p.panel.withValues(alpha: 0.9),
            alignment: Alignment.center,
            child: const TuiText('⠿', tone: TuiTextTone.muted, size: 16),
          ),
        ),
      ),
      const SizedBox(width: 2),
      if (widget.onClose != null)
        Material(
          color: p.panel.withValues(alpha: 0.9),
          child: TuiIconButton(
            key: const ValueKey('pane close'),
            icon: '×',
            tooltip: 'Close pane',
            size: 28,
            iconSize: 14,
            onPressed: widget.onClose,
          ),
        ),
    ],
  );
}
