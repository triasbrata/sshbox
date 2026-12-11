// ignore_for_file: sort_child_properties_last

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:xterm2/xterm.dart';

import '../../agent/agent_layout.dart';
import '../../agent/agent_terminals.dart';
import '../../agent/workspace.dart';
import '../../session/clipboard_terminal.dart';
import '../../session/terminal_session.dart' show CommandChannel;
import '../settings_page.dart' show terminalSettings, terminalThemeOf;
import '../tui.dart';
import 'agent_dialogs.dart';

typedef OpenPty = Future<CommandChannel> Function(
  String command,
  int columns,
  int rows,
);

/// One real terminal: tmux session [name] on the host, made in [folder] or
/// joined where it exists, so every device lands in the same shell. It opens
/// its pty when it is first laid out, at that size, and closing it only hangs
/// this client up: the session and what runs in it stay.
class AgentTerminalView extends StatefulWidget {
  const AgentTerminalView({
    super.key,
    required this.name,
    required this.folder,
    required this.open,
  });

  final String name;
  final String folder;
  final OpenPty open;

  @override
  State<AgentTerminalView> createState() => _AgentTerminalViewState();
}

class _AgentTerminalViewState extends State<AgentTerminalView> {
  Terminal? _terminal;
  CommandChannel? _channel;
  StreamSubscription<Uint8List>? _sub;
  String? _error;
  bool _opening = false;

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _channel?.close();
    super.dispose();
  }

  Future<void> _connect(int columns, int rows) async {
    if (_opening || _channel != null) return;
    _opening = true;
    try {
      final channel = await widget.open(
        terminalAttachCommand(widget.name, widget.folder),
        columns,
        rows,
      );
      if (!mounted) {
        channel.close();
        return;
      }
      _channel = channel;
      final terminal = _terminal!;
      terminal.onOutput = (data) =>
          channel.write(Uint8List.fromList(utf8.encode(data)));
      _sub = channel.output.listen(
        (bytes) => terminal.write(utf8.decode(bytes, allowMalformed: true)),
        onDone: () {
          if (mounted) setState(() => _error = 'The terminal ended.');
        },
      );
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Center(child: TuiText(_error!, tone: TuiTextTone.red));
    }
    final terminal = _terminal ??= ClipboardTerminal(maxLines: 5000)
      ..onResize = (cols, rows, _, _) {
        // The pty opens at the size the view first had.
        if (_channel == null && cols > 2 && rows > 1) {
          unawaited(_connect(cols, rows));
        }
      };
    return ValueListenableBuilder(
      valueListenable: terminalSettings,
      builder: (context, style, _) => TerminalView(
        terminal,
        textStyle: style,
        theme: terminalThemeOf(context),
        padding: const EdgeInsets.all(6),
        autofocus: false,
      ),
    );
  }
}

/// The terminal under the conversation, bound to a PROJECT: every agent of
/// the project shows it, and it keeps its tabs when the agent changes. Its
/// tabs are tmux sessions `ade-<workspace>-<project>-<n>` read from the host,
/// so each device sees the same ones; `+` makes another in the project's
/// folder, a tab can be renamed or closed (which ends its session).
///
/// How tall it is — folded to its bar, [AgentTerminalSize.normal] or
/// maximized — is [agentLayout]'s, and its parent gives it that height.
class AgentTerminalDock extends StatefulWidget {
  const AgentTerminalDock({
    super.key,
    required this.workspace,
    required this.project,
    required this.run,
    required this.open,
    this.pollEvery = const Duration(seconds: 5),
    this.folded,
  });

  final Workspace workspace;
  final AgentProject project;
  final TerminalRun run;
  final OpenPty open;
  final Duration pollEvery;

  /// Overrides the layout's size where this device decides otherwise (a
  /// phone's terminal starts folded).
  final bool? folded;

  @override
  State<AgentTerminalDock> createState() => _AgentTerminalDockState();
}

class _AgentTerminalDockState extends State<AgentTerminalDock> {
  late final AgentTerminals _terminals = AgentTerminals(
    widget.run,
    widget.workspace.id,
    widget.project.id,
    widget.project.path,
  );
  final Set<int> _visited = {};
  Timer? _poll;
  bool _ensured = false;

  @visibleForTesting
  AgentTerminals testTerminals() => _terminals;

  bool get _folded =>
      widget.folded ?? agentLayout.terminal == AgentTerminalSize.folded;

  @override
  void initState() {
    super.initState();
    _terminals.addListener(_changed);
    agentLayout.addListener(_layoutChanged);
    unawaited(_terminals.refresh().then((_) => _maybeEnsure()));
    _poll = Timer.periodic(widget.pollEvery, (_) {
      unawaited(_terminals.refresh());
    });
  }

  @override
  void didUpdateWidget(AgentTerminalDock old) {
    super.didUpdateWidget(old);
    _maybeEnsure();
  }

  @override
  void dispose() {
    _poll?.cancel();
    agentLayout.removeListener(_layoutChanged);
    _terminals.removeListener(_changed);
    _terminals.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _layoutChanged() {
    if (!mounted) return;
    setState(() {});
    _maybeEnsure();
  }

  /// A project that has no terminal gets its first one once its terminal is
  /// shown, not while it is folded.
  void _maybeEnsure() {
    if (_ensured || _folded || !_terminals.loaded) return;
    _ensured = true;
    unawaited(_terminals.ensureOne());
  }

  Future<void> _add() async {
    // Adding is asking to see it.
    if (agentLayout.terminal == AgentTerminalSize.folded) {
      await agentLayout.setTerminal(AgentTerminalSize.normal);
    }
    await _terminals.add();
  }

  Future<void> _rename(TerminalTab tab) async {
    final title = await askText(
      context,
      title: 'Rename terminal',
      label: 'Name (blank: ${'Terminal ${tab.n}'})',
      initial: tab.title,
    );
    if (title == null || !mounted) return;
    await _terminals.rename(tab, title);
  }

  Future<void> _close(TerminalTab tab) async {
    final busy = await _terminals.busy(tab);
    if (!mounted) return;
    if (busy) {
      final ok = await showTuiConfirmDialog(
        context,
        title: 'close terminal',
        message: 'Close ${tab.label}?',
        detail: 'Something is running in it. Closing ends it.',
        confirmLabel: 'Close',
        cancelLabel: 'Keep it',
      );
      if (!ok || !mounted) return;
    }
    _visited.remove(tab.n);
    await _terminals.close(tab);
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final size = agentLayout.terminal;
    final folded = _folded;
    final current = _terminals.current;
    if (current != null) _visited.add(current.n);
    final shown = [
      for (final t in _terminals.tabs)
        if (_visited.contains(t.n)) t,
    ];
    return Container(
      key: ValueKey(
        'terminal-dock-${widget.workspace.id}-${widget.project.id}',
      ),
      decoration: BoxDecoration(
        color: p.bg,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Column(
        children: [
          _header(p, size, folded),
          Expanded(
            // Kept while folded: a terminal that was open is still there.
            child: Offstage(
              offstage: folded,
              child: _terminals.error != null && _terminals.tabs.isEmpty
                  ? Center(
                      child: TuiText(_terminals.error!, tone: TuiTextTone.red),
                    )
                  : shown.isEmpty
                  ? const Center(child: TuiText('…', tone: TuiTextTone.muted))
                  : IndexedStack(
                      index: shown
                          .indexWhere((t) => t.n == current?.n)
                          .clamp(0, shown.length - 1),
                      children: [
                        for (final t in shown)
                          AgentTerminalView(
                            key: ValueKey('term-${t.session}'),
                            name: t.session,
                            folder: widget.project.path,
                            open: widget.open,
                          ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _header(TermulPalette p, AgentTerminalSize size, bool folded) {
    return Container(
      height: 32,
      color: p.sidebar,
      child: Row(
        children: [
          InkWell(
            key: const ValueKey('terminal-fold'),
            onTap: () => agentLayout.setTerminal(
              folded ? AgentTerminalSize.normal : AgentTerminalSize.folded,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  TuiText(folded ? '▸' : '▾', size: 12),
                  const SizedBox(width: 8),
                  const TuiText('Terminal', bold: true, size: 12),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final t in _terminals.tabs) _tab(p, t),
                IconButton(
                  key: const ValueKey('terminal-add'),
                  tooltip: 'New terminal',
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  icon: const Icon(Icons.add),
                  onPressed: _add,
                ),
              ],
            ),
          ),
          if (MediaQuery.sizeOf(context).width > 700)
            Flexible(
              flex: 0,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 260),
                child: TuiText(
                  widget.project.path,
                  tone: TuiTextTone.muted,
                  size: 11,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          IconButton(
            key: const ValueKey('terminal-maximize'),
            tooltip: size == AgentTerminalSize.maximized
                ? 'Restore the terminal'
                : 'Maximize the terminal',
            visualDensity: VisualDensity.compact,
            iconSize: 15,
            icon: Icon(
              size == AgentTerminalSize.maximized
                  ? Icons.close_fullscreen
                  : Icons.open_in_full,
            ),
            onPressed: () => agentLayout.setTerminal(
              size == AgentTerminalSize.maximized
                  ? AgentTerminalSize.normal
                  : AgentTerminalSize.maximized,
            ),
          ),
        ],
      ),
    );
  }

  Widget _tab(TermulPalette p, TerminalTab t) {
    final selected = t.n == _terminals.selected;
    return TuiContextMenuRegion<String>(
      entries: const [
        TuiMenuItem(value: 'rename', label: 'Rename…'),
        TuiMenuItem(value: 'close', label: 'Close…', destructive: true),
      ],
      onSelected: (v) => v == 'rename' ? _rename(t) : _close(t),
      child: InkWell(
        key: ValueKey('terminal-tab-${t.n}'),
        onTap: () {
          _terminals.select(t.n);
          if (agentLayout.terminal == AgentTerminalSize.folded) {
            unawaited(agentLayout.setTerminal(AgentTerminalSize.normal));
          }
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? p.bg : null,
            border: Border(
              top: BorderSide(
                color: selected ? p.green : Colors.transparent,
                width: 2,
              ),
              right: BorderSide(color: p.border),
            ),
          ),
          child: TuiText(t.label, size: 12),
        ),
      ),
    );
  }
}
