import 'dart:async';

import 'package:flutter/foundation.dart';

import '../session/tmux.dart' show TmuxSession;
import 'agent_cli.dart' show agentQuote;

/// The tmux session of terminal number [n] of a project:
/// `ade_<workspace>_<project>_<n>`, the same from every device. Ids are
/// letters, digits and dashes, so the underscore tells the parts apart.
String agentTerminalSession(String ws, String project, int n) =>
    'ade_${ws}_${project}_$n';

/// One terminal tab of a project, as the host's tmux lists it.
class TerminalTab {
  const TerminalTab(this.n, this.session, this.title);

  final int n;
  final String session;

  /// The name the user gave it; empty for the default.
  final String title;

  String get label => title.isEmpty ? 'Terminal $n' : title;
}

/// The terminal tabs of [ws]'s [project] in [out], the answer of
/// [terminalListCommand]: sessions named `ade_<ws>_<project>_<n>`, by number.
/// A name is split on its underscores into exactly four parts, so a name that
/// only looks like one (another project whose id starts with this one's, a
/// session of the user's own, the `ade-…` names of earlier builds) is not a
/// tab.
List<TerminalTab> parseTerminalList(String out, String ws, String project) {
  final tabs = <TerminalTab>[];
  for (final line in out.split('\n')) {
    final space = line.indexOf(' ');
    final name = (space < 0 ? line : line.substring(0, space)).trim();
    final parts = name.split('_');
    if (parts.length != 4 || parts[0] != 'ade') continue;
    if (parts[1] != ws || parts[2] != project) continue;
    final n = int.tryParse(parts[3]);
    if (n == null || n < 1 || '$n' != parts[3]) continue;
    final title = space < 0 ? '' : line.substring(space + 1).trim();
    tabs.add(TerminalTab(n, name, title));
  }
  return tabs..sort((a, b) => a.n.compareTo(b.n));
}

/// The folder step: `$2` is the folder, `~` the home, a missing one the home.
const _folder =
    r'd=$2; case $d in "~") d=$HOME;; "~/"*) d=$HOME/${d#"~/"};; esac; '
    r'[ -d "$d" ] || d=$HOME; ';

String _script(String body, List<String> args) =>
    "sh -c '${TmuxSession.findTmux}$body' sh ${args.map(agentQuote).join(' ')}";

/// What the host runs to print every tmux session, a line each: its name,
/// a space and the title the user gave it (a tmux user option, so every
/// device reads the same).
String terminalListCommand() =>
    "sh -c '${TmuxSession.findTmux}"
    r'"$t" list-sessions -F "#{session_name} #{@jeansh-title}" 2>/dev/null; '
    "true'";

/// Makes session [name] in [folder], detached, and says `ok`.
String terminalCreateCommand(String name, String folder) => _script(
  'n=\$1; $_folder'
  r'"$t" -u new-session -d -s "$n" -c "$d" && echo ok',
  [name, folder],
);

/// The terminal a pty is opened on: joins session [name], or makes it in
/// [folder].
String terminalAttachCommand(String name, String folder) => _script(
  'n=\$1; $_folder'
  r'exec "$t" -u new-session -A -s "$n" -c "$d"',
  [name, folder],
);

/// Gives session [name] the title [title], or none with an empty one.
String terminalRenameCommand(String name, String title) => _script(
  r'n=$1; if [ -z "$2" ]; then "$t" set-option -u -t "=$n:" @jeansh-title; '
  r'else "$t" set-option -t "=$n:" @jeansh-title "$2"; fi && echo ok',
  [name, title],
);

/// The commands running in the panes of session [name], a line each.
String terminalBusyCommand(String name) => _script(
  r'"$t" list-panes -s -t "=$1:" -F "#{pane_current_command}" 2>/dev/null; true',
  [name],
);

/// Ends session [name] and what runs in it.
String terminalKillCommand(String name) =>
    _script(r'"$t" kill-session -t "=$1" && echo ok', [name]);

/// Whether one of [commands], what runs in a terminal's panes, is something
/// more than a shell waiting at its prompt.
bool terminalIsBusy(String commands) {
  const shells = {
    'bash',
    'zsh',
    'sh',
    'fish',
    'dash',
    'ksh',
    'tcsh',
    'csh',
    'ash',
    'nu',
    '-bash',
    '-zsh',
    '-sh',
    '-fish',
  };
  return commands
      .split('\n')
      .map((c) => c.trim())
      .where((c) => c.isNotEmpty)
      .any((c) => !shells.contains(c));
}

typedef TerminalRun = Future<String> Function(String command);

/// The terminal tabs of one project: read from the host's tmux, so what one
/// device adds, renames or closes the others see at their next look.
class AgentTerminals extends ChangeNotifier {
  AgentTerminals(this._run, this.ws, this.project, this.folder);

  final TerminalRun _run;
  final String ws;
  final String project;
  final String folder;

  List<TerminalTab> _tabs = const [];
  List<TerminalTab> get tabs => _tabs;
  bool loaded = false;
  String? error;

  /// The number of the tab in front.
  int? selected;
  bool _disposed = false;

  TerminalTab? get current {
    for (final t in _tabs) {
      if (t.n == selected) return t;
    }
    return null;
  }

  void select(int n) {
    if (selected == n) return;
    selected = n;
    _tell();
  }

  void _tell() {
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh() async {
    try {
      final out = await _run(terminalListCommand());
      if (_disposed) return;
      _tabs = parseTerminalList(out, ws, project);
      final failed = _tabs.isEmpty && out.contains('tmux is not installed');
      error = failed ? out.trim().split('\n').first : null;
    } catch (e) {
      if (_disposed) return;
      error = '$e';
    }
    loaded = true;
    if (current == null) selected = _tabs.firstOrNull?.n;
    _tell();
  }

  /// A project with no terminal gets its first one.
  Future<void> ensureOne() async {
    if (!loaded) await refresh();
    if (loaded && _tabs.isEmpty && error == null) await add();
  }

  /// Another terminal, numbered after the highest there is, in the folder.
  Future<TerminalTab?> add() async {
    final n = (_tabs.isEmpty ? 0 : _tabs.last.n) + 1;
    try {
      final out = await _run(
        terminalCreateCommand(agentTerminalSession(ws, project, n), folder),
      );
      if (!out.contains('ok')) {
        error = out.trim().isEmpty ? 'The host did not make it.' : out.trim();
        _tell();
        return null;
      }
    } catch (e) {
      error = '$e';
      _tell();
      return null;
    }
    selected = n;
    await refresh();
    selected = n;
    _tell();
    return current;
  }

  Future<void> rename(TerminalTab tab, String title) async {
    await _run(terminalRenameCommand(tab.session, title.trim()));
    await refresh();
  }

  Future<bool> busy(TerminalTab tab) async =>
      terminalIsBusy(await _run(terminalBusyCommand(tab.session)));

  Future<void> close(TerminalTab tab) async {
    await _run(terminalKillCommand(tab.session));
    if (selected == tab.n) selected = null;
    await refresh();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
