// Not from upstream: termul has a sidebar of workspaces and agents but no
// plain list of rows to pick one from. This is that list, in the sidebar's
// own look: its row, its selection colour, its mono text and hairline.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'termul_palette.dart';
import 'termul_theme.dart';
import 'tui_text.dart';

class TuiSideListItem {
  const TuiSideListItem({required this.id, required this.title, this.subtitle});

  final String id;
  final String title;

  /// A dim line under the title.
  final String? subtitle;
}

/// A list of rows, one of them selected, as termul's sidebar draws its rows.
///
/// From the keyboard: ↑ and ↓ move a cursor, Home and End go to the ends, and
/// Enter or Space picks the row the cursor is on, as a tap does.
class TuiSideList extends StatefulWidget {
  const TuiSideList({
    super.key,
    required this.items,
    required this.onSelect,
    this.selectedId,
    this.focusNode,
    this.semanticLabel,
  });

  final List<TuiSideListItem> items;
  final String? selectedId;
  final ValueChanged<String> onSelect;
  final FocusNode? focusNode;
  final String? semanticLabel;

  @override
  State<TuiSideList> createState() => _TuiSideListState();
}

class _TuiSideListState extends State<TuiSideList> {
  late final FocusNode _ownFocus = FocusNode(debugLabel: 'TuiSideList');
  FocusNode get _focus => widget.focusNode ?? _ownFocus;
  final _rowKeys = <String, GlobalKey>{};
  int _cursor = 0;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _cursor = _indexOfSelected();
    _focus.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(TuiSideList old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _ownFocus).removeListener(_focusChanged);
      _focus.addListener(_focusChanged);
    }
    if (widget.items.length != old.items.length ||
        widget.selectedId != old.selectedId) {
      _cursor = widget.selectedId == old.selectedId
          ? _cursor.clamp(0, (widget.items.length - 1).clamp(0, 1 << 20))
          : _indexOfSelected();
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_focusChanged);
    _ownFocus.dispose();
    super.dispose();
  }

  int _indexOfSelected() {
    final i = widget.items.indexWhere((e) => e.id == widget.selectedId);
    return i < 0 ? 0 : i;
  }

  void _focusChanged() {
    if (_focused != _focus.hasFocus) {
      setState(() => _focused = _focus.hasFocus);
    }
  }

  void _move(int to) {
    if (widget.items.isEmpty) return;
    final next = to.clamp(0, widget.items.length - 1);
    setState(() => _cursor = next);
    final context = _rowKeys[widget.items[next].id]?.currentContext;
    if (context != null) {
      Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 80),
      );
    }
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || widget.items.isEmpty) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _move(_cursor + 1);
    } else if (key == LogicalKeyboardKey.arrowUp) {
      _move(_cursor - 1);
    } else if (key == LogicalKeyboardKey.home) {
      _move(0);
    } else if (key == LogicalKeyboardKey.end) {
      _move(widget.items.length - 1);
    } else if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      widget.onSelect(
        widget.items[_cursor.clamp(0, widget.items.length - 1)].id,
      );
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Focus(
      focusNode: _focus,
      onKeyEvent: _key,
      child: Semantics(
        container: true,
        label: widget.semanticLabel,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < widget.items.length; i++)
                _Row(
                  key: _rowKeys.putIfAbsent(widget.items[i].id, GlobalKey.new),
                  item: widget.items[i],
                  selected: widget.items[i].id == widget.selectedId,
                  cursor: _focused && i == _cursor,
                  palette: p,
                  onTap: () {
                    _focus.requestFocus();
                    setState(() => _cursor = i);
                    widget.onSelect(widget.items[i].id);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Row extends StatefulWidget {
  const _Row({
    super.key,
    required this.item,
    required this.selected,
    required this.cursor,
    required this.palette,
    required this.onTap,
  });

  final TuiSideListItem item;
  final bool selected;
  final bool cursor;
  final TermulPalette palette;
  final VoidCallback onTap;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final bg = widget.selected
        ? p.selection
        : (_hover ? p.surface.withValues(alpha: 0.45) : Colors.transparent);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Semantics(
          button: true,
          selected: widget.selected,
          label: widget.item.subtitle == null
              ? widget.item.title
              : '${widget.item.title}, ${widget.item.subtitle}',
          excludeSemantics: true,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 80),
            margin: const EdgeInsets.symmetric(vertical: 1),
            padding: const EdgeInsets.fromLTRB(8, 7, 8, 7),
            decoration: BoxDecoration(
              color: bg,
              border: Border(
                left: BorderSide(
                  color: widget.cursor ? p.accent : Colors.transparent,
                  width: 2,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TuiText(
                  widget.item.title,
                  bold: true,
                  size: 12,
                  tone: widget.selected
                      ? TuiTextTone.accent
                      : TuiTextTone.normal,
                ),
                if (widget.item.subtitle case final sub?)
                  TuiText(sub, tone: TuiTextTone.dim, size: 10),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
