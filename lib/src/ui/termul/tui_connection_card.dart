// Jeansh's own, in termul's style: a saved database connection as the
// DB UI flow draws it. screens/components/TuiConnectionCard in the design.

import 'package:flutter/material.dart';

import 'termul_theme.dart';

/// "5 min ago", "2 h ago", "3 d ago"; "just now" under a minute.
String sinceLabel(DateTime now, DateTime then) {
  final d = now.difference(then);
  if (d.inMinutes < 1) return 'just now';
  if (d.inHours < 1) return '${d.inMinutes} min ago';
  if (d.inDays < 1) return '${d.inHours} h ago';
  return '${d.inDays} d ago';
}

/// A connection's text, as termul's card draws it: the name large in the
/// accent with what a tap does beside it, an environment tag in its colour,
/// the line of what it is (`PostgreSQL · user@host:5432/shop`), how it is
/// guarded (`safe mode 3 · read-only`) and a status line. A bar of the
/// environment's colour runs down its left edge. Wrapped by its row, which
/// brings the tile and the menu, so it is only the text.
class TuiConnectionCard extends StatelessWidget {
  const TuiConnectionCard({
    super.key,
    required this.title,
    required this.endpoint,
    required this.status,
    this.verb = 'open',
    this.envLabel,
    this.envColor,
    this.safety,
    this.live = false,
  });

  final String title;
  final String endpoint;
  final String status;

  /// What a tap does, in capitals beside the name.
  final String verb;

  /// `Production`; null for a connection with no environment.
  final String? envLabel;
  final Color? envColor;

  /// `safe mode 3 · read-only`; null leaves the line out.
  final String? safety;

  /// Something of it is running: its status in the accent.
  final bool live;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final theme = Theme.of(context);
    final small = theme.textTheme.labelSmall!;
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineMedium!.copyWith(
                  color: p.accent,
                  fontSize: 22,
                ),
              ),
            ),
            if (envLabel != null && envColor != null) ...[
              DecoratedBox(
                key: const ValueKey('connection-env'),
                decoration: BoxDecoration(border: Border.all(color: envColor!)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  child: Text(
                    envLabel!.toUpperCase(),
                    style: small.copyWith(color: envColor, letterSpacing: 0.4),
                  ),
                ),
              ),
              const SizedBox(width: 8),
            ],
            ExcludeSemantics(
              child: Text(
                verb.toUpperCase(),
                style: small.copyWith(color: p.accent, letterSpacing: 0.4),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          endpoint,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: small.copyWith(color: p.dim, letterSpacing: 0.4),
        ),
        if (safety != null) ...[
          const SizedBox(height: 4),
          Text(
            safety!,
            key: const ValueKey('connection-safety'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: small.copyWith(color: p.text, letterSpacing: 0.3),
          ),
        ],
        const SizedBox(height: 4),
        Semantics(
          label: status,
          excludeSemantics: true,
          child: Text(
            status.toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: small.copyWith(
              color: live ? p.accent : p.muted,
              letterSpacing: 0.3,
            ),
          ),
        ),
      ],
    );
    final color = envColor;
    if (color == null) return text;
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            key: const ValueKey('connection-bar'),
            width: 3,
            color: color,
          ),
          const SizedBox(width: 10),
          Expanded(child: text),
        ],
      ),
    );
  }
}
