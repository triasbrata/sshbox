import 'package:flutter/material.dart';

import 'tab_tags.dart';
import 'tui.dart';

/// The dialogs tags and renaming ask their questions in. termul has no swatch
/// or colour picker, so a swatch is a plain square of the palette's colour
/// in a row, each one a button.

/// A row of the [tagColors] swatches, [picked] outlined; a tap calls [onPick].
class TagSwatches extends StatelessWidget {
  const TagSwatches({super.key, required this.picked, required this.onPick});

  final String picked;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final name in tagColors)
          Semantics(
            button: true,
            selected: name == picked,
            label: 'Colour $name',
            child: GestureDetector(
              onTap: () => onPick(name),
              child: Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: tagColor(p, name),
                  border: Border.all(
                    color: name == picked ? p.text : Colors.transparent,
                    width: 2,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Asks for a tag's name, its colour or both: a null [name] leaves the field
/// out, a null [color] the swatches. The answer is null when cancelled.
Future<({String name, String color})?> showTagDialog(
  BuildContext context, {
  required String title,
  required String confirm,
  String? name,
  String? color,
}) {
  final controller = TextEditingController(text: name ?? '');
  var picked = color ?? tagColors.first;
  return showDialog<({String name, String color})>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) {
        void done() {
          if (name != null && controller.text.trim().isEmpty) return;
          Navigator.pop(context, (name: controller.text.trim(), color: picked));
        }

        return TuiDialog(
          title: title,
          actions: [
            TuiButton(
              label: 'Cancel',
              logName: 'Cancel',
              variant: TuiButtonVariant.ghost,
              onPressed: () => Navigator.pop(context),
            ),
            TuiButton(label: confirm, logName: 'Tag confirm', onPressed: done),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (name != null)
                TuiField(
                  label: 'Name',
                  controller: controller,
                  autofocus: true,
                  onSubmitted: (_) => done(),
                ),
              if (name != null && color != null) const SizedBox(height: 12),
              if (color != null)
                TagSwatches(
                  picked: picked,
                  onPick: (c) => setState(() => picked = c),
                ),
            ],
          ),
        );
      },
    ),
  );
}

/// Asks for a tab's own title, empty to take its name back. The answer is
/// null when cancelled.
Future<String?> showRenameTabDialog(
  BuildContext context,
  String current,
  String auto,
) {
  final controller = TextEditingController(text: current);
  return showDialog<String>(
    context: context,
    builder: (context) => TuiDialog(
      title: 'Rename tab',
      actions: [
        TuiButton(
          label: 'Cancel',
          logName: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        TuiButton(
          label: 'Rename',
          logName: 'Rename tab',
          onPressed: () => Navigator.pop(context, controller.text),
        ),
      ],
      child: TuiField(
        label: 'Title',
        hint: auto,
        controller: controller,
        autofocus: true,
        helper: 'Empty gives the tab its own name back.',
        onSubmitted: (text) => Navigator.pop(context, text),
      ),
    ),
  );
}

/// Which tag the tabs go in: one of [tags] but [except], or a new one. The
/// answer is the tag's id, '' for a new tag, null when cancelled.
Future<String?> showPickTagDialog(
  BuildContext context,
  List<TabTag> tags, {
  String? except,
}) => showDialog<String>(
  context: context,
  builder: (context) => TuiDialog(
    title: 'Add to tag',
    actions: [
      TuiButton(
        label: 'Cancel',
        logName: 'Cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
      ),
    ],
    child: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final tag in tags)
            if (tag.id != except) ...[
              TuiSheetOption(
                label: tag.name,
                onTap: () => Navigator.pop(context, tag.id),
              ),
              const TuiDivider(),
            ],
          TuiSheetOption(
            label: 'New tag…',
            onTap: () => Navigator.pop(context, ''),
          ),
        ],
      ),
    ),
  ),
);
