import 'dart:async';

import 'package:flutter/material.dart';

import '../../db/redis_ops.dart';
import '../../db/safety/safety_gate.dart' hide SqlDialect;
import '../toast.dart';
import '../tui.dart';

/// Asks the gate about [commands], then runs them as one MULTI … EXEC. True
/// when they ran. The gate shows its own dialogs; a block or a refusal that
/// came with words is said as a toast, a plain cancel is silent.
Future<bool> commitRedis(
  BuildContext context, {
  required RedisOps ops,
  required DbSafetyGate? gate,
  required List<List<String>> commands,
  int? bulkCount,
}) async {
  if (commands.isEmpty) return true;
  if (gate != null) {
    final result = await gate.check([
      for (final c in commands)
        PlannedCommand.redis(redisLine(c), bulkCount: bulkCount),
    ]);
    if (!result.allowed) {
      if (context.mounted &&
          result.outcome != GateOutcome.cancelled &&
          result.message.isNotEmpty) {
        showToast(context, result.message, type: TuiToastType.warning);
      }
      return false;
    }
  }
  try {
    await ops.exec(commands);
    return true;
  } catch (error) {
    if (context.mounted) {
      showToast(context, '$error', type: TuiToastType.error);
    }
    return false;
  }
}

/// The commands a Save will send, one to a line, exactly as they go.
Future<void> previewRedis(BuildContext context, List<List<String>> commands) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => TuiDialog(
        title: 'Commands to send',
        maxWidth: 520,
        actions: [
          TuiButton(
            label: 'Close',
            variant: TuiButtonVariant.ghost,
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
            child: SelectableText(
              [
                'MULTI',
                for (final c in commands) redisLine(c),
                'EXEC',
              ].join('\n'),
              style: TextStyle(
                fontFamily: TermulFonts.mono,
                fontSize: 12,
                color: TermulThemeData.of(ctx).palette.text,
              ),
            ),
          ),
        ),
      ),
    );

/// A one-line text question. Null when cancelled.
Future<String?> askText(
  BuildContext context, {
  required String title,
  required String label,
  String initial = '',
  String? hint,
  String? helper,
  String confirm = 'OK',
}) => showDialog<String>(
  context: context,
  builder: (_) => _AskDialog(
    title: title,
    label: label,
    initial: initial,
    hint: hint,
    helper: helper,
    confirm: confirm,
  ),
);

/// What a one-value edit answers: the text, and whether it is to be written
/// at once ("Save now") rather than left pending.
typedef EditAnswer = ({String text, bool now});

/// [askText] for editing one value: with [offerNow] there is a "Save now"
/// beside "Set", and Enter means Save now.
Future<EditAnswer?> askEdit(
  BuildContext context, {
  required String title,
  required String label,
  String initial = '',
  bool offerNow = true,
}) => showDialog<EditAnswer>(
  context: context,
  builder: (_) => _AskDialog(
    title: title,
    label: label,
    initial: initial,
    hint: null,
    helper: null,
    confirm: 'Set',
    offerNow: offerNow,
    asEdit: true,
  ),
);

class _AskDialog extends StatefulWidget {
  const _AskDialog({
    this.offerNow = false,
    this.asEdit = false,
    required this.title,
    required this.label,
    required this.initial,
    required this.hint,
    required this.helper,
    required this.confirm,
  });

  final String title;
  final String label;
  final String initial;
  final String? hint;
  final String? helper;
  final String confirm;
  final bool offerNow;
  final bool asEdit;

  @override
  State<_AskDialog> createState() => _AskDialogState();
}

class _AskDialogState extends State<_AskDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: widget.title,
    actions: [
      TuiButton(
        label: 'Cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
      ),
      TuiButton(
        label: widget.confirm,
        variant: widget.offerNow
            ? TuiButtonVariant.ghost
            : TuiButtonVariant.primary,
        onPressed: () => _done(false),
      ),
      if (widget.offerNow)
        TuiButton(label: 'Save now', onPressed: () => _done(true)),
    ],
    child: TuiField(
      label: widget.label,
      controller: _controller,
      hint: widget.hint,
      helper: widget.helper,
      autofocus: true,
      autocorrect: false,
      onSubmitted: (_) => _done(widget.offerNow),
    ),
  );

  void _done(bool now) => Navigator.pop<Object>(
    context,
    widget.asEdit ? (text: _controller.text, now: now) : _controller.text,
  );
}

/// A yes or no.
Future<bool> askYes(
  BuildContext context, {
  required String title,
  required String message,
  String confirm = 'Continue',
}) => showTuiConfirmDialog(
  context,
  title: title,
  message: message,
  confirmLabel: confirm,
  confirmVariant: TuiButtonVariant.primary,
);
