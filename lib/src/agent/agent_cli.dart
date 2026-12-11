import 'dart:async';
import 'dart:convert';

import 'workspace.dart';

/// jeansh-agent said no, or nothing sensible.
class AgentCliException implements Exception {
  const AgentCliException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The workspace on the host changed since it was read: reload it.
class WorkspaceConflict extends AgentCliException {
  const WorkspaceConflict(this.updated)
    : super('The workspace was changed from another device.');

  /// What the host has now.
  final String updated;
}

/// One agent as `jeansh-agent list` tells it.
class AgentInfo {
  const AgentInfo({
    required this.ws,
    required this.tab,
    required this.state,
    this.session,
  });
  final String ws;
  final String tab;

  /// `running`, `sleeping` or `exited`.
  final String state;
  final String? session;
}

/// Quotes [value] as one argument for `sh`.
String agentQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";

/// The program on the host: every command, as a line to run on an exec
/// channel. Pure strings, so a test reads exactly what would be sent.
class AgentCommands {
  const AgentCommands._();

  static const program = r'"$HOME/.local/share/jeansh/jeansh-agent"';

  static String wsList() => '$program ws list';

  /// The body goes through printf into stdin: an exec channel has no way to
  /// say end-of-input, which `ws put` reads to.
  static String wsPut(String id, String body, {String? ifUpdated}) =>
      'printf %s ${agentQuote(body)} | $program ws put ${agentQuote(id)}'
      '${ifUpdated == null ? '' : ' --if-updated ${agentQuote(ifUpdated)}'}';
  static String wsDelete(String id) => '$program ws delete ${agentQuote(id)}';
  static String list([String? ws]) =>
      '$program list${ws == null ? '' : ' --ws ${agentQuote(ws)}'}';
  static String stop(String ws, String tab) =>
      '$program stop --ws ${agentQuote(ws)} --tab ${agentQuote(tab)}';

  /// A new agent when [resume] is null, else the saved session brought back.
  static String start({
    required String ws,
    required String tab,
    required String cwd,
    required String name,
    String? model,
    String? permissionMode,
    String? resume,
  }) =>
      '$program start --ws ${agentQuote(ws)} --tab ${agentQuote(tab)}'
      ' --cwd ${agentQuote(cwd)} --name ${agentQuote(name)}'
      '${model == null || model.isEmpty ? '' : ' --model ${agentQuote(model)}'}'
      '${permissionMode == null || permissionMode.isEmpty ? '' : ' --permission-mode ${agentQuote(permissionMode)}'}'
      '${resume == null ? '' : ' --resume ${agentQuote(resume)}'}';

  /// Search of the conversations of this host's agents; [query] after `--`
  /// so a query that starts with a dash is a query.
  static String search(String query, {int limit = 50}) =>
      '$program search --limit $limit -- ${agentQuote(query)}';

  static String attach(String ws, String tab, {int from = 0, String? label}) =>
      '$program attach --ws ${agentQuote(ws)} --tab ${agentQuote(tab)}'
      ' --from $from${label == null ? '' : ' --label ${agentQuote(label)}'}';
}

/// Runs [command] on the host and gives its stdout.
typedef AgentRun = Future<String> Function(String command);

/// The workspaces and agents of one host, over exec channels of one
/// connection.
class AgentCli {
  AgentCli(this._run, {this.device = ''});
  final AgentRun _run;

  /// Who is writing, stored as a workspace's `by`.
  final String device;

  Map<String, dynamic> _json(String out) {
    final line = out.trim().split('\n').where((l) => l.trim().isNotEmpty);
    if (line.isEmpty) throw const AgentCliException('The host said nothing.');
    try {
      final v = jsonDecode(line.last);
      if (v is Map<String, dynamic>) {
        if (v['error'] == 'conflict') {
          throw WorkspaceConflict(v['updated'] as String? ?? '');
        }
        if (v['error'] is String) throw AgentCliException(v['error'] as String);
        return v;
      }
    } on FormatException {
      // fall through
    }
    throw AgentCliException(
      'jeansh-agent answered something unexpected: ${out.trim()}',
    );
  }

  Future<List<Workspace>> workspaces() async {
    final v = _json(await _run(AgentCommands.wsList()));
    return [
      if (v['workspaces'] case final List l)
        for (final w in l) ?Workspace.fromJson(w),
    ];
  }

  /// Writes [ws]. [ifUpdated] is the `updated` read before ('new' for one
  /// that must not exist yet); a [WorkspaceConflict] says the host's copy has
  /// moved on. Returns the stored copy, with the host's stamp.
  Future<Workspace> put(Workspace ws, {required String ifUpdated}) async {
    final stamped = ws.copyWith(by: device.isEmpty ? ws.by : device);
    final v = _json(
      await _run(
        AgentCommands.wsPut(ws.id, stamped.encode(), ifUpdated: ifUpdated),
      ),
    );
    return Workspace.fromJson(v) ??
        (throw const AgentCliException('The host stored something odd.'));
  }

  Future<void> delete(String id) async {
    _json(await _run(AgentCommands.wsDelete(id)));
  }

  Future<List<AgentInfo>> agents([String? ws]) async {
    final v = _json(await _run(AgentCommands.list(ws)));
    return [
      if (v['agents'] case final List l)
        for (final a in l)
          if (a is Map && a['ws'] is String && a['tab'] is String)
            AgentInfo(
              ws: a['ws'] as String,
              tab: a['tab'] as String,
              state: a['state'] as String? ?? 'exited',
              session: a['session'] as String?,
            ),
    ];
  }

  /// Starts the agent (a no-op when it runs) and gives its session id.
  Future<String> start({
    required String ws,
    required String tab,
    required String cwd,
    required String name,
    String? model,
    String? permissionMode,
    String? resume,
  }) async {
    final v = _json(
      await _run(
        AgentCommands.start(
          ws: ws,
          tab: tab,
          cwd: cwd,
          name: name,
          model: model,
          permissionMode: permissionMode,
          resume: resume,
        ),
      ),
    );
    final id = v['session_id'];
    if (id is! String || id.isEmpty) {
      throw const AgentCliException('The agent did not say its session.');
    }
    return id;
  }

  Future<void> stop(String ws, String tab) async {
    _json(await _run(AgentCommands.stop(ws, tab)));
  }
}
