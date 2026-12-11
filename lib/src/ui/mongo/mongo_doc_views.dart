import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../db/mongo_format.dart';
import '../toast.dart';
import '../termul/components.dart';
import '../termul/termul_palette.dart';
import '../termul/termul_theme.dart';

/// What a shown document is in: as read, edited and waiting to be saved,
/// flagged for deletion, or new.
enum DocState { plain, edited, deleted, added }

/// One document as the List view draws it: a card of `field: value` lines,
/// the changed ones marked, with its actions under it.
class MongoDocCard extends StatefulWidget {
  const MongoDocCard({
    super.key,
    required this.doc,
    required this.state,
    this.changed = const {},
    this.onEdit,
    this.onClone,
    this.onDelete,
    this.onUndo,
    this.readOnly = false,
  });

  final Map<String, Object?> doc;
  final DocState state;

  /// Fields differing from the document as loaded.
  final Set<String> changed;
  final VoidCallback? onEdit;
  final VoidCallback? onClone;
  final VoidCallback? onDelete;

  /// Takes back the pending edit, deletion or new document.
  final VoidCallback? onUndo;
  final bool readOnly;

  @override
  State<MongoDocCard> createState() => _MongoDocCardState();
}

class _MongoDocCardState extends State<MongoDocCard> {
  final _open = <String>{};

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final mono = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 12.5,
      color: p.text,
      height: 1.5,
    );
    final deleted = widget.state == DocState.deleted;
    final border = switch (widget.state) {
      DocState.plain => p.border,
      DocState.edited => p.yellow,
      DocState.deleted => p.red,
      DocState.added => p.green,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(
          color: border,
          width: widget.state == DocState.plain ? 1 : 1.5,
        ),
        color: deleted ? p.red.withValues(alpha: 0.06) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.state != DocState.plain)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                switch (widget.state) {
                  DocState.edited => 'EDITED · not saved',
                  DocState.deleted => 'FLAGGED FOR DELETION · not saved',
                  DocState.added => 'NEW · not saved',
                  DocState.plain => '',
                },
                style: TextStyle(
                  color: border,
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 0.4,
                ),
              ),
            ),
          for (final e in widget.doc.entries) _line(e, mono, p, deleted),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              TuiButton(
                label: 'copy JSON',
                logName: 'Mongo copy document',
                variant: TuiButtonVariant.ghost,
                onPressed: () {
                  Clipboard.setData(
                    ClipboardData(text: mongoJsonText(widget.doc)),
                  );
                  showToast(context, 'Copied');
                },
              ),
              if (widget.state == DocState.plain && !widget.readOnly) ...[
                TuiButton(
                  label: 'edit',
                  logName: 'Mongo edit document',
                  variant: TuiButtonVariant.ghost,
                  onPressed: widget.onEdit,
                ),
                TuiButton(
                  label: 'clone',
                  logName: 'Mongo clone document',
                  variant: TuiButtonVariant.ghost,
                  onPressed: widget.onClone,
                ),
                TuiButton(
                  label: 'delete',
                  logName: 'Mongo delete document',
                  variant: TuiButtonVariant.ghost,
                  onPressed: widget.onDelete,
                ),
              ],
              if (widget.state == DocState.edited) ...[
                TuiButton(
                  label: 'edit',
                  variant: TuiButtonVariant.ghost,
                  onPressed: widget.onEdit,
                ),
                TuiButton(
                  label: 'undo',
                  variant: TuiButtonVariant.ghost,
                  onPressed: widget.onUndo,
                ),
              ],
              if (widget.state == DocState.deleted ||
                  widget.state == DocState.added)
                TuiButton(
                  label: widget.state == DocState.added ? 'remove' : 'keep it',
                  variant: TuiButtonVariant.ghost,
                  onPressed: widget.onUndo,
                ),
              if (widget.state == DocState.plain && widget.readOnly)
                TuiButton(
                  label: 'clone',
                  variant: TuiButtonVariant.ghost,
                  onPressed: null,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _line(
    MapEntry<String, Object?> e,
    TextStyle mono,
    TermulPalette p,
    bool deleted,
  ) {
    final nested =
        e.value is Map && !_isScalarMap(e.value as Map) || e.value is List;
    final open = _open.contains(e.key);
    final changed = widget.changed.contains(e.key);
    final valueStyle = mono.copyWith(
      color: switch (e.value) {
        String _ => p.green,
        num _ || bool _ => p.cyan,
        null => p.dim,
        _ => p.text,
      },
      decoration: deleted ? TextDecoration.lineThrough : null,
    );
    final line = Container(
      color: changed ? p.yellow.withValues(alpha: 0.12) : null,
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '${e.key}: ',
              style: mono.copyWith(color: p.blue),
            ),
            TextSpan(
              text: open ? '' : mongoValueText(e.value),
              style: valueStyle,
            ),
          ],
        ),
      ),
    );
    if (!nested) return SelectionArea(child: line);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() {
            open ? _open.remove(e.key) : _open.add(e.key);
          }),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(open ? '▾ ' : '▸ ', style: mono.copyWith(color: p.muted)),
              Expanded(child: line),
            ],
          ),
        ),
        if (open)
          Padding(
            padding: const EdgeInsets.only(left: 16, bottom: 4),
            child: SelectableText(
              mongoJsonText(e.value),
              style: mono.copyWith(fontSize: 12),
            ),
          ),
      ],
    );
  }

  static bool _isScalarMap(Map m) =>
      m.length == 1 && m.keys.first.toString().startsWith(r'$');
}
