// Jeansh's own, in termul's style: the bar under a data grid that says what
// is waiting to be saved. screens/components/TuiPendingBar in the DB UI flow.

import 'package:flutter/material.dart';

import 'termul_theme.dart';
import 'tui_button.dart';

/// "● N unsaved changes" with Preview SQL, Discard and Save, under a yellow
/// top rule. Shown only while something is pending; the host decides when.
class TuiPendingBar extends StatelessWidget {
  const TuiPendingBar({
    super.key,
    required this.message,
    this.onPreview,
    this.onDiscard,
    this.onSave,
    this.busy = false,
    this.previewLabel = 'Preview SQL',
  });

  /// `1 unsaved change`.
  final String message;
  final VoidCallback? onPreview;
  final VoidCallback? onDiscard;
  final VoidCallback? onSave;

  /// What the preview button says: `Preview commands` for Redis, for one.
  final String previewLabel;

  /// A save is running: the buttons rest.
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.surface,
        border: Border(top: BorderSide(color: p.yellow, width: 2)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          runSpacing: 6,
          spacing: 8,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('●', style: TextStyle(fontSize: 10, color: p.yellow)),
                const SizedBox(width: 8),
                Text(
                  message,
                  style: TextStyle(
                    fontFamily: TermulFonts.mono,
                    fontSize: 12,
                    color: p.yellow,
                  ),
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                TuiButton(
                  label: previewLabel,
                  logName: 'Preview',
                  variant: TuiButtonVariant.ghost,
                  onPressed: busy ? null : onPreview,
                ),
                TuiButton(
                  label: 'Discard',
                  logName: 'Discard',
                  variant: TuiButtonVariant.ghost,
                  onPressed: busy ? null : onDiscard,
                ),
                TuiButton(
                  label: 'Save',
                  logName: 'Save',
                  prefix: '✓',
                  onPressed: busy ? null : onSave,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
