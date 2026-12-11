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
        actions: [
          TuiButton(
            label: 'Close',
            variant: TuiButtonVariant.ghost,
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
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
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => TuiDialog(
      title: title,
      child: TuiField(
        label: label,
        controller: controller,
        hint: hint,
        helper: helper,
        autofocus: true,
        autocorrect: false,
        onSubmitted: (v) => Navigator.pop(ctx, v),
      ),
      actions: [
        TuiButton(
          label: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.pop(ctx),
        ),
        TuiButton(
          label: confirm,
          onPressed: () => Navigator.pop(ctx, controller.text),
        ),
      ],
    ),
  ).whenComplete(controller.dispose);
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
