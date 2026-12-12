// The composer's two chips and what they open, shared by Chat mode and the
// Agent mode tab: a mode chip (Claude Code's permission mode) and an info chip
// ("Opus 5.5 · med · ◔ 28%") whose click shows the session's details.
//
// Everything shown is what Claude itself reported; a figure it did not report
// is left out, never drawn as 0.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../chat/claude_chat.dart';
import 'tui.dart';

/// Below this width the pickers and the details are bottom sheets.
const composerSheetBelow = 600.0;

/// Whether the mode chip keeps its name below [composerSheetBelow] (true), or
/// shows its icon alone there (false). One switch for the phone design choice.
const composerPhoneModeLabel = true;

/// What the info chip and its popover show. Each field is null or empty when
/// Claude did not report it.
class ComposerInfo {
  const ComposerInfo({
    this.modelId,
    this.modelName,
    this.modelAlias,
    this.effort,
    this.contextTokens,
    this.contextWindow,
    this.contextRecounting = false,
    this.tokensIn,
    this.tokensOut,
    this.costUsd,
    this.limits = const [],
    this.running,
    this.title,
    this.canPickModel = false,
    this.canPickEffort = false,
    this.canCompact = false,
    this.pickHint,
    this.effortPickHint,
    this.effortHint,
    this.limitsAsOf,
    this.limitsNotReported = false,
  });

  /// From a chat: only what its events and its quota say.
  factory ComposerInfo.fromChat(
    ClaudeChat chat, {
    String? running,
    String? title,
  }) {
    final context = chat.context;
    final starting = chat.modelStarting;
    return ComposerInfo(
      modelId: chat.modelId,
      modelAlias: chat.modelAlias,
      modelName: chat.modelName,
      effort: chat.effort,
      contextTokens: context != null && !context.recounting
          ? context.tokens
          : null,
      contextWindow: context?.window,
      contextRecounting: context?.recounting ?? false,
      tokensIn: chat.tokensIn,
      tokensOut: chat.tokensOut,
      costUsd: chat.costUsd,
      limits: chat.quota?.windows ?? const [],
      running: running,
      title: title,
      canPickModel: chat.canPickModel && !starting,
      canPickEffort: chat.canPickEffort && !starting,
      canCompact: chat.canCompact,
      pickHint: starting
          ? 'Claude is starting; pick once it is up.'
          : chat.canPickModel
          ? null
          : ClaudeChat.modelReadOnlyHint,
      effortPickHint: starting || chat.canPickEffort
          ? null
          : ClaudeChat.effortReadOnlyHint,
      effortHint: chat.canPickEffort ? chat.effortHint : null,
      limitsAsOf: chat.quota?.asOf,
      limitsNotReported: chat.quotaNotReported && chat.quota == null,
    );
  }

  final String? modelId;
  final String? modelName;

  /// The alias the picker marks: the one picked, else the family of the id.
  final String? modelAlias;
  final String? effort;
  final int? contextTokens;
  final int? contextWindow;
  final bool contextRecounting;
  final int? tokensIn;
  final int? tokensOut;
  final double? costUsd;
  final List<QuotaWindow> limits;

  /// `2 sessions on dev-box`, where the caller knows it.
  final String? running;
  final String? title;
  final bool canPickModel;
  final bool canPickEffort;
  final bool canCompact;

  /// Why the model, or the effort, cannot be picked from here; and what a
  /// pick of effort also does.
  final String? pickHint;
  final String? effortPickHint;
  final String? effortHint;

  /// When the limits were read, for a reading that is a snapshot.
  final DateTime? limitsAsOf;

  /// Claude Code was asked for the plan's usage and had none to report.
  final bool limitsNotReported;

  /// 0 to 1, or more, null when the window or the count is not known.
  double? get fraction {
    final used = contextTokens;
    final window = contextWindow;
    return used == null || window == null || window <= 0 ? null : used / window;
  }

  /// The highest of the plan's limits, as a percentage.
  double? get highestLimit => limits.isEmpty
      ? null
      : limits.map((w) => w.percent).reduce((a, b) => a > b ? a : b);

  /// `low` `med` `high` `xhigh` `max`.
  static String shortEffort(String level) => level == 'medium' ? 'med' : level;
}

/// `50m`, `3d 6h`, `2h 5m`: how long until [at], or null when past.
String? resetsIn(DateTime at, DateTime now) {
  final d = at.difference(now);
  if (d.isNegative) return null;
  if (d.inDays > 0) {
    final h = d.inHours % 24;
    return h == 0 ? '${d.inDays}d' : '${d.inDays}d ${h}h';
  }
  if (d.inHours > 0) {
    final m = d.inMinutes % 60;
    return m == 0 ? '${d.inHours}h' : '${d.inHours}h ${m}m';
  }
  return '${math.max(1, d.inMinutes)}m';
}

String _count(int tokens) => ChatProgress.count(tokens);

/// A popup anchored over [anchor] on a wide screen (right edge to the
/// anchor's, opening upward), a bottom sheet on a narrow one. [builder] gets a
/// function that closes it with a value.
Future<T?> showComposerPopup<T>(
  BuildContext context, {
  required BuildContext anchor,
  required Widget Function(BuildContext context, void Function([T?]) close)
  builder,
  double width = 380,
}) {
  final screen = MediaQuery.sizeOf(context);
  if (screen.width < composerSheetBelow) {
    return showTuiSheet<T>(
      context,
      builder: (ctx) => Flexible(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: builder(ctx, ([value]) => Navigator.pop(ctx, value)),
        ),
      ),
    );
  }
  final box = anchor.findRenderObject()! as RenderBox;
  final top = box.localToGlobal(Offset.zero);
  final right = top.dx + box.size.width;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.transparent,
    transitionDuration: Duration.zero,
    pageBuilder: (ctx, _, _) {
      final p = TermulThemeData.of(ctx).palette;
      final w = math.min(width, screen.width - 16);
      return Stack(
        children: [
          Positioned(
            right: math.max(8, screen.width - right),
            bottom: screen.height - top.dy + 6,
            width: w,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: screen.height - 24),
              child: Material(
                color: p.panel,
                shape: RoundedRectangleBorder(
                  side: BorderSide(color: p.border),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(14),
                  child: builder(ctx, ([value]) => Navigator.pop(ctx, value)),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// One row of a picker: label, optional badge, a line under it, a check.
class ComposerChoice<T> {
  const ComposerChoice({
    required this.id,
    required this.value,
    required this.label,
    required this.line,
    this.badge,
    this.icon,
    this.danger = false,
    this.checked = false,
    this.badgeWarn = false,
  });

  /// A fixed word for a finder and a log, never the label.
  final String id;
  final T value;
  final String label;
  final String line;
  final String? badge;
  final bool badgeWarn;
  final IconData? icon;
  final bool danger;
  final bool checked;
}

/// Opens a picker of [choices] over [anchor] and gives back the pick.
Future<T?> showComposerPicker<T>(
  BuildContext context, {
  required BuildContext anchor,
  required String title,
  required List<ComposerChoice<T>> choices,
  String? footer,
}) => showComposerPopup<T>(
  context,
  anchor: anchor,
  width: 380,
  builder: (ctx, close) {
    final p = TermulThemeData.of(ctx).palette;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: TuiText(title.toUpperCase(), size: 10, tone: TuiTextTone.dim),
        ),
        for (final c in choices)
          Semantics(
            container: true,
            button: true,
            selected: c.checked,
            label: '${c.label}. ${c.line}',
            excludeSemantics: true,
            child: InkWell(
              key: ValueKey('choice-${c.id}'),
              hoverColor: p.selection,
              onTap: () => close(c.value),
              child: Container(
                color: c.checked ? p.selection : null,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    if (c.icon != null) ...[
                      Icon(c.icon, size: 16, color: c.danger ? p.red : p.dim),
                      const SizedBox(width: 10),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: TuiText(
                                  c.label,
                                  size: 13,
                                  tone: c.danger
                                      ? TuiTextTone.red
                                      : TuiTextTone.normal,
                                ),
                              ),
                              if (c.badge != null) ...[
                                const SizedBox(width: 8),
                                TuiBadge(label: c.badge!),
                              ],
                            ],
                          ),
                          TuiText(c.line, size: 11, tone: TuiTextTone.dim),
                        ],
                      ),
                    ),
                    if (c.checked) Icon(Icons.check, size: 16, color: p.accent),
                  ],
                ),
              ),
            ),
          ),
        if (footer != null)
          Padding(
            padding: const EdgeInsets.only(top: 8, left: 10),
            child: TuiText(footer, size: 11, tone: TuiTextTone.dim),
          ),
      ],
    );
  },
);

/// The icon of a mode.
IconData modeIcon(ChatPermission mode) => switch (mode) {
  ChatPermission.manual => Icons.shield_outlined,
  ChatPermission.acceptEdits => Icons.edit_outlined,
  ChatPermission.plan => Icons.description_outlined,
  ChatPermission.auto => Icons.smart_toy_outlined,
  ChatPermission.bypass => Icons.warning_amber_rounded,
};

/// The modes, in the order Shift+Tab goes through them.
const composerModes = [
  ChatPermission.manual,
  ChatPermission.acceptEdits,
  ChatPermission.plan,
  ChatPermission.auto,
  ChatPermission.bypass,
];

/// The mode after [mode] in a Shift+Tab: bypass is never entered by a cycle,
/// it takes its own confirm.
ChatPermission nextMode(ChatPermission mode) {
  const cycle = [
    ChatPermission.manual,
    ChatPermission.acceptEdits,
    ChatPermission.plan,
    ChatPermission.auto,
  ];
  final at = cycle.indexOf(mode);
  return cycle[(at + 1) % cycle.length];
}

/// Asks to turn Bypass on; true when the user confirmed.
Future<bool> confirmBypass(BuildContext context, {required bool restarts}) =>
    showTuiConfirmDialog(
      context,
      title: 'Turn on Bypass?',
      message:
          'Claude runs every edit and command without asking, including '
          'deletes and git push. Use it only in a sandbox or a throwaway '
          'checkout.',
      detail: restarts
          ? 'Claude restarts to apply it, and picks up this conversation.'
          : null,
      confirmLabel: 'Turn on Bypass',
    );

/// The mode chip: icon, short name, a chevron. A click opens the picker.
class ModeChip extends StatelessWidget {
  const ModeChip({
    super.key,
    required this.mode,
    required this.onPick,
    this.enabled = true,
    this.disabledHint,
  });

  final ChatPermission mode;
  final ValueChanged<ChatPermission> onPick;
  final bool enabled;
  final String? disabledHint;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final danger = mode == ChatPermission.bypass;
    final color = danger ? p.red : p.text;
    return Builder(
      builder: (chipContext) => TuiTooltip(
        message: enabled ? 'Shift+Tab to change' : disabledHint ?? '',
        excludeFromSemantics: true,
        child: Semantics(
          container: true,
          button: enabled,
          label: 'Mode ${mode.label}',
          excludeSemantics: true,
          child: InkWell(
            key: const ValueKey('mode-chip'),
            hoverColor: p.selection,
            onTap: enabled
                ? () async {
                    final picked = await showComposerPicker<ChatPermission>(
                      context,
                      anchor: chipContext,
                      title: 'Mode',
                      footer:
                          'Shift+Tab cycles modes · Bypass asks you to '
                          'confirm',
                      choices: [
                        for (final m in composerModes)
                          ComposerChoice(
                            id: m.name,
                            value: m,
                            label: m.label,
                            line: m.line,
                            icon: modeIcon(m),
                            danger: m == ChatPermission.bypass,
                            checked: m == mode,
                            badge: m == ChatPermission.manual
                                ? 'default'
                                : null,
                          ),
                      ],
                    );
                    if (picked != null) onPick(picked);
                  }
                : null,
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                border: Border.all(color: danger ? p.red : p.border),
                borderRadius: BorderRadius.circular(4),
              ),
              // Scaled down, not cut, where the row is short of room.
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(modeIcon(mode), size: 14, color: color),
                    if (composerPhoneModeLabel ||
                        MediaQuery.sizeOf(context).width >=
                            composerSheetBelow) ...[
                      const SizedBox(width: 6),
                      TuiText(
                        mode.label,
                        size: 12,
                        tone: danger ? TuiTextTone.red : TuiTextTone.normal,
                      ),
                    ],
                    if (enabled) ...[
                      const SizedBox(width: 4),
                      Icon(Icons.expand_more, size: 14, color: p.dim),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The info chip: `Opus 5.5 · med · ◔ 28%` and a dot when a limit is near.
class InfoChip extends StatelessWidget {
  const InfoChip({
    super.key,
    required this.listenable,
    required this.info,
    this.onPickModel,
    this.onPickEffort,
    this.onCompact,
    this.onOpen,
  });

  /// Redraws the chip and the popover it opens as the session reports.
  final Listenable listenable;
  final ComposerInfo Function() info;
  final ValueChanged<String>? onPickModel;
  final ValueChanged<String?>? onPickEffort;
  final VoidCallback? onCompact;

  /// Called when the details open: a caller refreshes what it can then.
  final VoidCallback? onOpen;

  static const warnFraction = 0.85;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: listenable,
    builder: (context, _) => _chip(context, info()),
  );

  Widget _chip(BuildContext context, ComposerInfo i) {
    final p = TermulThemeData.of(context).palette;
    final narrow = MediaQuery.sizeOf(context).width < composerSheetBelow;
    final name = i.modelName == null
        ? null
        : narrow
        ? i.modelName!.split(' ').first
        : i.modelName;
    final fraction = i.fraction;
    final percent = fraction == null ? null : (fraction * 100).round();
    final limit = i.highestLimit;
    final dot = limit == null || limit < 70
        ? null
        : limit >= 90
        ? p.red
        : p.yellow;
    final warn = fraction != null && fraction >= warnFraction;
    final parts = [
      ?name,
      if (i.effort != null) ComposerInfo.shortEffort(i.effort!),
    ];
    // Said in full whatever the screen: the chip drops the version on a phone.
    final label = [
      ?i.modelName,
      if (i.effort != null) ComposerInfo.shortEffort(i.effort!),
      if (percent != null) 'context $percent%',
      if (i.contextRecounting) 'context compacted, counted at the next reply',
    ].join(', ');
    final empty =
        parts.isEmpty &&
        fraction == null &&
        !i.contextRecounting &&
        dot == null;
    final tooltip = [
      ?i.modelId,
      if (i.effort != null) 'effort ${i.effort}',
      if (percent != null) 'context $percent% used',
      if (limit != null) 'limit ${limit.round()}%',
    ].join(' · ');
    return Builder(
      builder: (chipContext) => TuiTooltip(
        message: tooltip.isEmpty ? 'Session details' : tooltip,
        excludeFromSemantics: true,
        child: Semantics(
          container: true,
          button: true,
          label: 'Session: $label. Details',
          hint: i.pickHint,
          excludeSemantics: true,
          child: InkWell(
            key: const ValueKey('info-chip'),
            hoverColor: p.selection,
            onTap: () => _open(context, chipContext),
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                border: Border.all(color: p.border),
                borderRadius: BorderRadius.circular(4),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (empty)
                      TuiText('Session', size: 12, tone: TuiTextTone.dim),
                    for (var n = 0; n < parts.length; n++) ...[
                      if (n > 0) _sep(p),
                      TuiText(
                        parts[n],
                        size: 12,
                        tone: n == 0 ? TuiTextTone.normal : TuiTextTone.dim,
                      ),
                    ],
                    if (fraction != null || i.contextRecounting) ...[
                      if (parts.isNotEmpty) _sep(p),
                      // After a compaction the ring is empty until the next
                      // reply says what the context holds.
                      ContextGauge(fraction: fraction ?? 0, warn: warn),
                      if (percent != null) ...[
                        const SizedBox(width: 4),
                        TuiText(
                          '$percent%',
                          size: 12,
                          tone: warn ? TuiTextTone.yellow : TuiTextTone.dim,
                        ),
                      ],
                    ],
                    if (dot != null) ...[
                      const SizedBox(width: 6),
                      Container(
                        key: const ValueKey('limit-dot'),
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: dot,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _sep(dynamic p) => const Padding(
    padding: EdgeInsets.symmetric(horizontal: 3),
    child: TuiText('·', size: 12, tone: TuiTextTone.dim),
  );

  Future<void> _open(BuildContext context, BuildContext anchor) async {
    onOpen?.call();
    final action = await showComposerPopup<String>(
      context,
      anchor: anchor,
      // Redrawn every second, so how old a reading is keeps up with the clock.
      builder: (ctx, close) => StreamBuilder<void>(
        stream: Stream<void>.periodic(const Duration(seconds: 1)),
        builder: (ctx, _) => ListenableBuilder(
          listenable: listenable,
          builder: (ctx, _) => _Details(
            info: info(),
            close: close,
            canCompact: onCompact != null,
          ),
        ),
      ),
    );
    if (!context.mounted) return;
    switch (action) {
      case 'compact':
        onCompact?.call();
      case 'model':
        await _pickModel(context, anchor);
      case 'effort':
        await _pickEffort(context, anchor);
    }
  }

  Future<void> _pickModel(BuildContext context, BuildContext anchor) async {
    final i = info();
    // Where the picker puts the model's version, only the one in use is
    // known; the others show the alias's own name.
    const order = [
      ('opus', 'Most capable; best for hard, long work'),
      ('sonnet', 'Fast and strong for everyday coding'),
      ('haiku', 'Fastest and cheapest; quick edits'),
      ('fable', 'Newest family member'),
    ];
    final current =
        ChatModel.known(i.modelAlias) ??
        ChatModel.known(i.modelId) ??
        _family(i.modelId) ??
        ChatModel.known(i.modelName?.split(' ').first.toLowerCase());
    final picked = await showComposerPicker<String>(
      context,
      anchor: anchor,
      title: 'Model',
      footer: 'Applies to the next message · /model',
      choices: [
        for (final (alias, line) in order)
          ComposerChoice(
            id: alias,
            value: alias,
            label: alias == current && i.modelName != null
                ? i.modelName!
                : ChatModel.choices.firstWhere((m) => m.alias == alias).label,
            line: line,
            checked: alias == current,
            // Said only where Claude reported the window of the model in use.
            badge: alias == current && (i.contextWindow ?? 0) >= 1000000
                ? '1M context'
                : null,
          ),
      ],
    );
    if (picked != null) onPickModel?.call(picked);
  }

  static String? _family(String? id) {
    final m = RegExp(r'^claude-([a-z]+)-').firstMatch(id ?? '');
    return ChatModel.known(m?.group(1));
  }

  Future<void> _pickEffort(BuildContext context, BuildContext anchor) async {
    final i = info();
    const lines = {
      'low': ('Quick answers', null),
      'medium': ('Default balance', null),
      'high': ('Thinks longer', 'slower · more tokens'),
      'xhigh': ('Thinks much longer', 'slower · more tokens'),
      'max': ('Deepest thinking', 'slowest · most tokens'),
    };
    final picked = await showComposerPicker<String>(
      context,
      anchor: anchor,
      title: 'Effort',
      footer: 'Applies to the next message · /effort',
      choices: [
        for (final level in ChatEffort.levels)
          ComposerChoice(
            id: level,
            value: level,
            label: level,
            line: lines[level]!.$1,
            badge: lines[level]!.$2,
            checked: i.effort == level,
          ),
      ],
    );
    if (picked != null) onPickEffort?.call(picked);
  }
}

class _Details extends StatelessWidget {
  const _Details({
    required this.info,
    required this.close,
    required this.canCompact,
  });

  final ComposerInfo info;
  final void Function([String?]) close;
  final bool canCompact;

  static String _usd(double v) => '\$${v.toStringAsFixed(2)}';

  static String _two(int n) => n.toString().padLeft(2, '0');

  /// `as of 12:00`, with how old once it is old enough to matter.
  static String _asOf(DateTime at, DateTime now) {
    final local = at.toLocal();
    final age = now.difference(at);
    final old = age >= ClaudeChat.quotaEvery * 2;
    return 'as of ${_two(local.hour)}:${_two(local.minute)}'
        '${old ? ' · ${age.inMinutes} min ago' : ''}';
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final now = chatNow();
    final i = info;
    Widget label(String text) => SizedBox(
      width: 96,
      child: TuiText(text, size: 12, tone: TuiTextTone.dim),
    );
    Widget row(
      String name,
      Widget value, {
      Widget? trailing,
      VoidCallback? onTap,
    }) {
      final content = Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            label(name),
            Expanded(child: value),
            ?trailing,
          ],
        ),
      );
      return onTap == null
          ? content
          : InkWell(
              key: ValueKey('detail-$name'),
              hoverColor: p.selection,
              onTap: onTap,
              child: content,
            );
    }

    Widget bar(double fraction, {bool danger = false, bool warn = false}) =>
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: TuiProgressBar(
            value: fraction.clamp(0.0, 1.0),
            height: 4,
            tone: danger || warn
                ? TuiProgressTone.danger
                : TuiProgressTone.accent,
          ),
        );
    final fraction = i.fraction;
    final windowNames = {
      'Session (5 h)': '5-hour limit',
      'Weekly': 'Weekly limit',
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: TuiText(
            (i.title ?? 'Session').toUpperCase(),
            size: 10,
            tone: TuiTextTone.dim,
          ),
        ),
        // A row to pick from is drawn even before Claude has said which model
        // it runs: its value then reads Default, which is no figure of Claude's.
        if (i.modelName != null || i.modelId != null || i.canPickModel)
          row(
            'Model',
            TuiText(
              i.modelName ?? i.modelId ?? 'Default',
              size: 12,
              bold: true,
            ),
            trailing: i.modelName != null && i.modelId != null
                ? TuiText(i.modelId!, size: 11, tone: TuiTextTone.dim)
                : null,
            onTap: i.canPickModel ? () => close('model') : null,
          ),
        if (i.effort != null || i.canPickEffort)
          row(
            'Effort',
            TuiText(i.effort ?? 'Default', size: 12, bold: true),
            onTap: i.canPickEffort ? () => close('effort') : null,
          ),
        if (i.contextRecounting)
          row(
            'Context',
            const TuiText(
              'compacted · counted at the next reply',
              size: 12,
              tone: TuiTextTone.dim,
            ),
          )
        else if (fraction != null)
          row(
            'Context',
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    TuiText(
                      '${(fraction * 100).round()}%',
                      size: 12,
                      bold: true,
                      tone: fraction >= InfoChip.warnFraction
                          ? TuiTextTone.yellow
                          : TuiTextTone.normal,
                    ),
                    const Spacer(),
                    TuiText(
                      '${_count(i.contextTokens!)} of ${_count(i.contextWindow!)}',
                      size: 11,
                      tone: TuiTextTone.dim,
                    ),
                  ],
                ),
                bar(fraction, warn: fraction >= InfoChip.warnFraction),
              ],
            ),
          ),
        if (i.tokensIn != null && i.tokensOut != null)
          row(
            'Tokens',
            Row(
              children: [
                TuiText('↑ ${_count(i.tokensIn!)} in', size: 12, bold: true),
                const Spacer(),
                TuiText(
                  '↓ ${_count(i.tokensOut!)} out',
                  size: 11,
                  tone: TuiTextTone.dim,
                ),
              ],
            ),
          ),
        for (final w in i.limits)
          row(
            windowNames[w.label] ?? w.label,
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    TuiText(
                      '${w.percent.round()}%',
                      size: 12,
                      bold: true,
                      tone: w.percent >= 90
                          ? TuiTextTone.red
                          : TuiTextTone.normal,
                    ),
                    const SizedBox(width: 8),
                    // As wide as is left, from the right: a reset the host
                    // printed in words can be long.
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child:
                            w.resetsAt != null &&
                                resetsIn(w.resetsAt!, now) != null
                            ? TuiText(
                                'resets in ${resetsIn(w.resetsAt!, now)}',
                                size: 11,
                                tone: w.percent >= 90
                                    ? TuiTextTone.red
                                    : TuiTextTone.dim,
                              )
                            : w.resetsText != null
                            ? TuiText(
                                'resets ${w.resetsText}',
                                size: 11,
                                tone: TuiTextTone.dim,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              )
                            : const SizedBox.shrink(),
                      ),
                    ),
                  ],
                ),
                bar(w.percent / 100, danger: w.percent >= 90),
              ],
            ),
          ),
        if (i.costUsd != null)
          row('Session cost', TuiText(_usd(i.costUsd!), size: 12, bold: true)),
        if (i.running != null)
          row('Running', TuiText(i.running!, size: 12, bold: true)),
        if (i.pickHint != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TuiText(i.pickHint!, size: 11, tone: TuiTextTone.dim),
          ),
        if (i.effortPickHint != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TuiText(i.effortPickHint!, size: 11, tone: TuiTextTone.dim),
          ),
        if (i.effortHint != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TuiText(i.effortHint!, size: 11, tone: TuiTextTone.dim),
          ),
        if (i.limits.isEmpty && i.limitsNotReported)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: TuiText(
              "Claude Code didn't report plan usage.",
              size: 11,
              tone: TuiTextTone.dim,
            ),
          ),
        if (i.limits.isNotEmpty && i.limitsAsOf != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: TuiText(
              _asOf(i.limitsAsOf!, now),
              size: 11,
              tone: TuiTextTone.dim,
            ),
          ),
        if (canCompact)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                TuiButton(
                  label: 'Compact now',
                  variant: TuiButtonVariant.ghost,
                  logName: 'Compact',
                  onPressed: i.canCompact ? () => close('compact') : null,
                ),
                const SizedBox(width: 10),
                const TuiText('/compact', size: 11, tone: TuiTextTone.dim),
              ],
            ),
          ),
      ],
    );
  }
}

/// "Context 85% full · Compact frees space" over the composer, from 85%.
class ContextFullBar extends StatelessWidget {
  const ContextFullBar({
    super.key,
    required this.percent,
    required this.onCompact,
  });

  final int percent;
  final VoidCallback? onCompact;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Container(
      key: const ValueKey('context-full-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: p.yellow.withValues(alpha: 0.12),
        border: Border(top: BorderSide(color: p.yellow.withValues(alpha: 0.5))),
      ),
      child: Row(
        children: [
          Expanded(
            child: TuiText(
              'Context $percent% full · Compact frees space',
              size: 12,
              tone: TuiTextTone.yellow,
            ),
          ),
          TuiButton(
            label: 'Compact',
            variant: TuiButtonVariant.ghost,
            logName: 'Compact bar',
            onPressed: onCompact,
          ),
        ],
      ),
    );
  }
}

/// A ring that fills as the context window is used, in the warning colour
/// from 80%.
class ContextGauge extends StatelessWidget {
  const ContextGauge({super.key, required this.fraction, required this.warn});

  final double fraction;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return CustomPaint(
      size: const Size.square(18),
      painter: _GaugePainter(
        fraction: fraction.clamp(0.0, 1.0),
        track: p.border,
        fill: warn ? p.yellow : p.dim,
      ),
    );
  }
}

class _GaugePainter extends CustomPainter {
  const _GaugePainter({
    required this.fraction,
    required this.track,
    required this.fill,
  });

  final double fraction;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(1.5);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;
    canvas.drawArc(rect, 0, math.pi * 2, false, stroke..color = track);
    canvas.drawArc(
      rect,
      -math.pi / 2,
      math.pi * 2 * fraction,
      false,
      stroke..color = fill,
    );
  }

  @override
  bool shouldRepaint(_GaugePainter old) =>
      old.fraction != fraction || old.track != track || old.fill != fill;
}
