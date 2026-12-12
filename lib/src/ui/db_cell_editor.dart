import 'package:flutter/material.dart';

import 'tui.dart';

/// A cell's new value: what is typed, or NULL where there is one. It pops a
/// record of one, so a NULL is told apart from Cancel's null.
class DbCellEditor extends StatefulWidget {
  const DbCellEditor({
    super.key,
    required this.column,
    required this.value,
    required this.hint,
    required this.nulls,
  });

  final String column;
  final String? value;

  /// What an empty box stands for: NULL, or a new row's untouched cell.
  final String hint;

  /// Whether the value can be NULL.
  final bool nulls;

  @override
  State<DbCellEditor> createState() => DbCellEditorState();
}

class DbCellEditorState extends State<DbCellEditor> {
  late final _text = TextEditingController(text: widget.value);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _ok() => Navigator.of(context).pop(
    // An empty box left empty keeps what it stood for.
    widget.value == null && _text.text.isEmpty ? null : (_text.text,),
  );

  @override
  Widget build(BuildContext context) {
    // One line, where Enter is OK, unless the value has more: a one-line
    // box takes line breaks out of what is edited in it.
    final lines = widget.value?.contains('\n') ?? false;
    return TuiDialog(
      title: 'edit cell',
      maxWidth: 420,
      actions: [
        TuiButton(
          label: 'Cancel', logName: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        if (widget.nulls)
          TuiButton(
            label: 'Set NULL', logName: 'Set NULL',
            variant: TuiButtonVariant.ghost,
            onPressed: () => Navigator.of(context).pop((null,)),
          ),
        TuiButton(label: 'OK', logName: 'OK', onPressed: _ok),
      ],
      child: TuiField(
        label: widget.column,
        controller: _text,
        autofocus: true,
        minLines: 1,
        maxLines: lines ? 8 : 1,
        autocorrect: false,
        enableSuggestions: false,
        onSubmitted: lines ? null : (_) => _ok(),
        hint: widget.hint,
      ),
    );
  }
}
