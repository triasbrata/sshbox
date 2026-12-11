import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:xterm2/xterm.dart';

import '../../agent/agent_cli.dart' show agentQuote;
import '../../agent/workspace.dart';
import '../../session/clipboard_terminal.dart';
import '../../session/terminal_session.dart' show CommandChannel;
import '../../session/tmux.dart' show TmuxSession;
import '../settings_page.dart' show terminalSettings, terminalThemeOf;
import '../tui.dart';

/// What the host runs for an agent's terminal: tmux's session [name], made
/// in [folder] or joined where it already is, so every device that opens it
/// lands in the same shell. Closing the terminal only hangs up this client;
/// the session and what runs in it stay.
String agentTerminalCommand(String name, String folder) =>
    "sh -c '${TmuxSession.findTmux}"
    r'n=$1; d=$2; case $d in "~") d=$HOME;; "~/"*) d=$HOME/${d#"~/"};; esac; '
    r'[ -d "$d" ] || d=$HOME; '
    r'exec "$t" -u new-session -A -s "$n" -c "$d"'
    "' sh ${agentQuote(name)} ${agentQuote(folder)}";

typedef OpenPty = Future<CommandChannel> Function(
  String command,
  int columns,
  int rows,
);

/// The collapsible terminal under an agent: a bar that opens a real terminal
/// in tmux session `ade-<workspace>-<tab>`, in the project's folder.
class AgentTerminal extends StatefulWidget {
  const AgentTerminal({
    super.key,
    required this.workspace,
    required this.project,
    required this.tab,
    required this.open,
    this.startOpen = true,
  });

  final Workspace workspace;
  final AgentProject project;
  final AgentTab tab;
  final OpenPty open;
  final bool startOpen;

  @override
  State<AgentTerminal> createState() => _AgentTerminalState();
}

class _AgentTerminalState extends State<AgentTerminal> {
  late bool _open = widget.startOpen;
  Terminal? _terminal;
  CommandChannel? _channel;
  StreamSubscription<Uint8List>? _sub;
  String? _error;
  bool _opening = false;

  String get _name => agentTmuxName(widget.workspace.id, widget.tab.id);

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    // Hangs up this client only: tmux keeps the session.
    _channel?.close();
    super.dispose();
  }

  Future<void> _connect(int columns, int rows) async {
    if (_opening || _channel != null) return;
    _opening = true;
    try {
      final channel = await widget.open(
        agentTerminalCommand(_name, widget.project.path),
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
    final p = TermulThemeData.of(context).palette;
    return Container(
      decoration: BoxDecoration(
        color: p.bg,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            key: const ValueKey('agent-terminal-bar'),
            onTap: () => setState(() => _open = !_open),
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              color: p.sidebar,
              child: Row(
                children: [
                  TuiText(_open ? '▾' : '▸', size: 12),
                  const SizedBox(width: 10),
                  const TuiText('Terminal', bold: true, size: 12),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TuiText(
                      '${widget.project.path} · tmux $_name',
                      tone: TuiTextTone.muted,
                      size: 11,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_open)
            SizedBox(
              height: 190,
              child: _error != null
                  ? Center(child: TuiText(_error!, tone: TuiTextTone.red))
                  : _view(context),
            ),
        ],
      ),
    );
  }

  Widget _view(BuildContext context) {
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
