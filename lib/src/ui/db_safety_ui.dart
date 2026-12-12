import 'package:flutter/material.dart';

import '../db/safety/safety_gate.dart';
import 'termul/components.dart';
import 'termul/termul_theme.dart';

String levelLabel(int level) => switch (level) {
  1 => '1 · Run without asking',
  2 => '2 · Confirm every query',
  3 => '3 · Confirm data changes',
  4 => '4 · Device check on every query',
  _ => '5 · Device check on data changes',
};

String trustLabel(TrustKind k) =>
    k == TrustKind.data ? 'data changes' : 'structure changes';

/// The connection editor's safety part: the environment tag, read-only, the
/// safe-mode level, and what is trusted for good (each revocable).
class DbSafetyForm extends StatelessWidget {
  const DbSafetyForm({
    super.key,
    required this.safety,
    required this.onChanged,
  });

  final DbSafety safety;
  final ValueChanged<DbSafety> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final note = TextStyle(color: p.muted, fontSize: 12, height: 1.4);
    final always = safety.effectiveAlways;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Environment', style: note),
        const SizedBox(height: 6),
        TuiSelect<DbEnvironment>(
          options: [for (final e in DbEnvironment.values) (e, e.label)],
          value: safety.env,
          // Tagging picks that environment's defaults: Production opens
          // read-only at level 3. Both can be changed after.
          onChanged: (env) {
            final d = DbSafety.defaultsFor(env);
            onChanged(
              d.copyWith(
                alwaysTrusted: env.isProduction
                    ? const {}
                    : safety.alwaysTrusted,
              ),
            );
          },
        ),
        const SizedBox(height: 12),
        TuiSwitch(
          label: 'Read-only',
          logName: 'Read-only connection',
          value: safety.readOnly,
          onChanged: (v) => onChanged(safety.copyWith(readOnly: v)),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            'Refuses every command that changes data or structure before it '
            'is sent, whatever the level or trust. Allowing writes in a tab '
            'asks your device to confirm.',
            style: note,
          ),
        ),
        const SizedBox(height: 12),
        Text('Safe mode', style: note),
        const SizedBox(height: 6),
        TuiSelect<int>(
          options: [for (final l in safeLevels) (l, levelLabel(l))],
          value: safety.level,
          onChanged: (l) => onChanged(safety.copyWith(level: l)),
        ),
        const SizedBox(height: 12),
        Text('Trusted for good', style: note),
        const SizedBox(height: 6),
        if (always.isEmpty)
          Text(
            safety.env.isProduction
                ? 'Production connections can be trusted for a session only.'
                : 'Nothing. "Trust" in a confirmation can add to this.',
            style: note,
          )
        else
          for (final k in always)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Trusted: ${trustLabel(k)}',
                      style: TextStyle(color: p.text, fontSize: 13),
                    ),
                  ),
                  TuiButton(
                    label: 'revoke',
                    logName: 'Revoke trust',
                    variant: TuiButtonVariant.ghost,
                    onPressed: () => onChanged(
                      safety.copyWith(alwaysTrusted: {...always}..remove(k)),
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }
}

/// The coloured bar a database tab wears: the environment and its name, a
/// read-only switch, the safe-mode level and a "trusted" badge. Rebuilds as
/// the [gate] changes.
class DbEnvBar extends StatelessWidget {
  const DbEnvBar({super.key, required this.gate});

  final DbSafetyGate gate;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: gate,
    builder: (context, _) {
      final p = TermulThemeData.of(context).palette;
      final env = gate.safety.env;
      final color = env.color;
      final small = TextStyle(
        color: color == null ? p.text : Colors.white,
        fontSize: 11,
        fontWeight: FontWeight.bold,
        letterSpacing: 0.4,
      );
      Widget chip(String text, {VoidCallback? onTap, String? name}) {
        final w = Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            border: Border.all(
              color: (color == null ? p.border : Colors.white70),
            ),
          ),
          child: Text(text, style: small),
        );
        return Semantics(
          button: onTap != null,
          label: text,
          excludeSemantics: true,
          onTap: onTap,
          child: onTap == null
              ? w
              : GestureDetector(
                  key: name == null ? null : ValueKey(name),
                  onTap: onTap,
                  child: w,
                ),
        );
      }

      return Container(
        key: const ValueKey('db-env-bar'),
        color: color ?? p.surface,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (env != DbEnvironment.none)
              Text(env.label.toUpperCase(), style: small),
            chip(
              gate.readOnly ? 'READ-ONLY' : 'WRITABLE',
              name: 'db-readonly-toggle',
              onTap: () async {
                if (gate.readOnly) {
                  await gate.disableReadOnly();
                } else {
                  gate.enableReadOnly();
                }
              },
            ),
            chip(
              'SAFE ${gate.level}',
              name: 'db-level-chip',
              onTap: () => _pickLevel(context, gate),
            ),
            if (gate.trusted.isNotEmpty)
              chip(
                'TRUSTED',
                name: 'db-trusted-chip',
                onTap: () => _revokeTrust(context, gate),
              ),
          ],
        ),
      );
    },
  );
}

Future<void> _pickLevel(BuildContext context, DbSafetyGate gate) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => TuiDialog(
        title: 'Safe mode',
        message: 'For this tab',
        detail:
            'The connection\'s saved level stays as it is. Lowering a level '
            'of 4 or 5 asks your device to confirm.',
        actions: [
          TuiButton(
            label: 'close',
            variant: TuiButtonVariant.ghost,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
        child: TuiSelect<int>(
          options: [for (final l in safeLevels) (l, levelLabel(l))],
          value: gate.level,
          onChanged: (l) async {
            Navigator.of(ctx).pop();
            await gate.setLevel(l);
          },
        ),
      ),
    );

/// What this tab trusts, each kind with a way to take the trust back: the
/// session's and the one saved with the connection.
Future<void> _revokeTrust(BuildContext context, DbSafetyGate gate) =>
    showDialog<void>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: gate,
        builder: (ctx, _) => TuiDialog(
          title: 'Trusted',
          message: gate.trusted.isEmpty
              ? 'Nothing is trusted now.'
              : 'Changes of these kinds go without asking.',
          detail:
              'Destructive commands still ask, and read-only still refuses.',
          actions: [
            TuiButton(
              label: 'close',
              variant: TuiButtonVariant.ghost,
              onPressed: () => Navigator.of(ctx).pop(),
            ),
          ],
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final k in gate.trusted)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Expanded(child: Text(trustLabel(k))),
                        TuiButton(
                          label: 'revoke ${trustLabel(k)}',
                          variant: TuiButtonVariant.ghost,
                          onPressed: () => gate.revoke(k),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
