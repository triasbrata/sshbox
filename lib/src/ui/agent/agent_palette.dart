import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../agent/agent_search.dart';
import '../tui.dart';

/// Where choosing a row goes: an agent, and the message in it to scroll to.
typedef PaletteChoice = ({String ws, String tab, String? uuid});

/// A recently opened agent, a row of the palette before anything is typed.
class PaletteRecent {
  const PaletteRecent({
    required this.ws,
    required this.tab,
    required this.where,
    this.status = '',
  });
  final String ws;
  final String tab;

  /// `workspace › project › agent`.
  final String where;
  final String status;
}

/// Cmd+P: a palette at the top of the window to find a message in any agent of
/// this host, or, with nothing typed, to switch to one opened lately.
Future<PaletteChoice?> showAgentPalette(
  BuildContext context, {
  required AgentSearch search,
  required List<PaletteRecent> recent,
}) => showDialog<PaletteChoice>(
  context: context,
  barrierColor: TermulThemeData.of(context).palette.text
      .withValues(alpha: 0.25),
  builder: (ctx) => AgentPalette(search: search, recent: recent),
);

class AgentPalette extends StatefulWidget {
  const AgentPalette({super.key, required this.search, required this.recent});

  final AgentSearch search;
  final List<PaletteRecent> recent;

  @override
  State<AgentPalette> createState() => _AgentPaletteState();
}

class _AgentPaletteState extends State<AgentPalette> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  int _index = 0;

  @override
  void initState() {
    super.initState();
    widget.search.addListener(_changed);
  }

  @override
  void dispose() {
    widget.search.removeListener(_changed);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() => _index = _index.clamp(0, (_count - 1).clamp(0, 1 << 20)));
  }

  bool get _typing => _text.text.trim().isNotEmpty;

  int get _count =>
      _typing ? widget.search.state.hits.length : widget.recent.length;

  void _move(int by) {
    if (_count == 0) return;
    setState(() => _index = (_index + by).clamp(0, _count - 1));
  }

  void _choose(int i) {
    if (i < 0 || i >= _count) return;
    if (_typing) {
      final h = widget.search.state.hits[i];
      Navigator.pop(context, (
        ws: h.ws,
        tab: h.tab,
        uuid: h.uuid.isEmpty ? null : h.uuid,
      ));
    } else {
      final r = widget.recent[i];
      Navigator.pop(context, (ws: r.ws, tab: r.tab, uuid: null));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final state = widget.search.state;
    return Dialog(
      alignment: Alignment.topCenter,
      insetPadding: const EdgeInsets.fromLTRB(16, 56, 16, 16),
      backgroundColor: p.panel,
      shape: RoundedRectangleBorder(side: BorderSide(color: p.border)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 520),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1),
            const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1),
            const SingleActivator(LogicalKeyboardKey.enter): () =>
                _choose(_index),
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(10),
                child: TextField(
                  key: const ValueKey('palette-field'),
                  controller: _text,
                  focusNode: _focus,
                  autofocus: true,
                  style: Theme.of(context).textTheme.bodyMedium,
                  decoration: const InputDecoration(
                    hintText: 'Search the agents of this host…',
                    border: InputBorder.none,
                    isDense: true,
                    prefixIcon: Icon(Icons.search, size: 18),
                  ),
                  onChanged: (v) {
                    widget.search.query(v);
                    setState(() => _index = 0);
                  },
                ),
              ),
              Divider(height: 1, color: p.border),
              Flexible(child: _list(context, state)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _list(BuildContext context, AgentSearchState state) {
    if (!_typing) {
      if (widget.recent.isEmpty) {
        return const Padding(
          padding: EdgeInsets.all(16),
          child: TuiText('Nothing opened lately.', tone: TuiTextTone.muted),
        );
      }
      return ListView(
        shrinkWrap: true,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(14, 10, 14, 4),
            child: TuiText('RECENT', tone: TuiTextTone.muted, size: 11),
          ),
          for (final (i, r) in widget.recent.indexed)
            _Row(
              key: ValueKey('palette-row-$i'),
              selected: i == _index,
              onTap: () => _choose(i),
              icon: Icons.history,
              title: Text(r.where),
              subtitle: r.status,
            ),
        ],
      );
    }
    if (state.error != null) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: TuiText(state.error!, tone: TuiTextTone.red),
      );
    }
    if (state.hits.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: TuiText(
          state.searching ? 'Searching…' : 'No match.',
          tone: TuiTextTone.muted,
        ),
      );
    }
    return ListView(
      shrinkWrap: true,
      children: [
        for (final (i, h) in state.hits.indexed)
          _Row(
            key: ValueKey('palette-row-$i'),
            selected: i == _index,
            onTap: () => _choose(i),
            icon: switch (h.role) {
              'user' => Icons.person_outline,
              'assistant' => Icons.auto_awesome_outlined,
              _ => Icons.label_outline,
            },
            title: _Highlighted(h.snippet, h.match),
            subtitle: [
              h.where,
              if (h.time != null) agentAgo(h.time),
            ].join(' · '),
          ),
        if (state.truncated)
          const Padding(
            padding: EdgeInsets.all(10),
            child: TuiText(
              'Showing the newest matches only. Type more to narrow it.',
              tone: TuiTextTone.muted,
              size: 11,
            ),
          ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.selected,
    required this.onTap,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final bool selected;
  final VoidCallback onTap;
  final IconData icon;
  final Widget title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        color: selected ? p.selection : null,
        child: Row(
          children: [
            Icon(icon, size: 16, color: p.muted),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DefaultTextStyle.merge(
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    child: title,
                  ),
                  if (subtitle.isNotEmpty)
                    TuiText(
                      subtitle,
                      tone: TuiTextTone.muted,
                      size: 11,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// [text] with the [ranges] set in the accent colour and bold.
class _Highlighted extends StatelessWidget {
  const _Highlighted(this.text, this.ranges);
  final String text;
  final List<(int, int)> ranges;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final spans = <TextSpan>[];
    var at = 0;
    for (final (a, b) in [...ranges]..sort((x, y) => x.$1.compareTo(y.$1))) {
      if (a < at) continue;
      if (a > at) spans.add(TextSpan(text: text.substring(at, a)));
      spans.add(
        TextSpan(
          text: text.substring(a, b),
          style: TextStyle(
            color: p.accent,
            fontWeight: FontWeight.w700,
            backgroundColor: p.selection,
          ),
        ),
      );
      at = b;
    }
    if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
    return Text.rich(
      TextSpan(children: spans),
      style: Theme.of(context).textTheme.bodyMedium,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }
}
