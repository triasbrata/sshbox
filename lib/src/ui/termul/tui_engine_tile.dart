// Jeansh's own, in termul's style: one database engine as a card.
// screens/components/TuiEngineTile in the DB UI flow.

import 'package:flutter/material.dart';

import 'termul_theme.dart';

/// An engine's brand [mark] over its name and what it connects through,
/// in a bordered card; the border takes the accent when [selected].
class TuiEngineTile extends StatelessWidget {
  const TuiEngineTile({
    super.key,
    required this.mark,
    required this.name,
    this.subtitle = 'via SSH host',
    this.selected = false,
    this.onTap,
  });

  /// The engine's tile, as the brand badge draws it.
  final Widget mark;
  final String name;
  final String subtitle;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final theme = Theme.of(context);
    return Semantics(
      container: true,
      button: onTap != null,
      selected: selected,
      label: '$name, $subtitle',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: p.panel,
            border: Border.all(color: selected ? p.green : p.border),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              mark,
              const SizedBox(height: 10),
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium!.copyWith(color: p.text),
              ),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall!.copyWith(color: p.muted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
