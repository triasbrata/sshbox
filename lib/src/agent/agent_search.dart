import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../session/terminal_session.dart' show CommandChannel;
import 'agent_cli.dart';

/// One hit of `jeansh-agent search`: a message of a conversation, or an
/// agent's metadata.
class AgentHit {
  const AgentHit({
    required this.ws,
    required this.wsName,
    required this.project,
    required this.projectName,
    required this.tab,
    required this.tabName,
    required this.uuid,
    required this.role,
    required this.time,
    required this.snippet,
    required this.match,
  });

  final String ws;
  final String wsName;
  final String project;
  final String projectName;
  final String tab;
  final String tabName;

  /// The transcript message's uuid; empty for a meta hit.
  final String uuid;

  /// `user`, `assistant` or `meta`.
  final String role;
  final DateTime? time;
  final String snippet;

  /// [start, end) ranges in UTF-16 units of [snippet].
  final List<(int, int)> match;

  bool get isMeta => role == 'meta';

  String get where => '$wsName › $projectName › $tabName';

  static AgentHit? fromJson(Object? json) {
    if (json is! Map) return null;
    String s(String k) => json[k] is String ? json[k] as String : '';
    final ws = s('ws');
    final tab = s('tab');
    if (ws.isEmpty || tab.isEmpty) return null;
    final snippet = s('snippet')
        .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '');
    final ranges = <(int, int)>[];
    if (json['match'] case final List m) {
      for (final r in m) {
        if (r is List && r.length == 2 && r[0] is int && r[1] is int) {
          final a = r[0] as int;
          final b = r[1] as int;
          if (a >= 0 && b > a && b <= snippet.length) ranges.add((a, b));
        }
      }
    }
    final role = s('role');
    return AgentHit(
      ws: ws,
      wsName: s('ws_name').isEmpty ? ws : s('ws_name'),
      project: s('project'),
      projectName: s('project_name').isEmpty ? s('project') : s('project_name'),
      tab: tab,
      tabName: s('tab_name').isEmpty ? tab : s('tab_name'),
      uuid: s('uuid'),
      role: const {'user', 'assistant', 'meta'}.contains(role) ? role : 'meta',
      time: DateTime.tryParse(s('time')),
      snippet: snippet,
      match: ranges,
    );
  }
}

/// What the palette shows for the text typed so far.
class AgentSearchState {
  const AgentSearchState({
    this.query = '',
    this.hits = const [],
    this.searching = false,
    this.truncated = false,
    this.error,
  });
  final String query;
  final List<AgentHit> hits;
  final bool searching;
  final bool truncated;
  final String? error;
}

typedef AgentSearchOpen = Future<CommandChannel> Function(String command);

/// Runs `jeansh-agent search` as the query changes: debounced, the run before
/// cancelled (its channel closed) and anything it still says dropped, so a
/// stale result is never shown.
class AgentSearch extends ChangeNotifier {
  AgentSearch(
    this._open, {
    this.debounce = const Duration(milliseconds: 200),
    this.limit = 50,
  });

  final AgentSearchOpen _open;
  final Duration debounce;
  final int limit;

  AgentSearchState _state = const AgentSearchState();
  AgentSearchState get state => _state;

  Timer? _timer;
  int _run = 0;
  CommandChannel? _channel;
  StreamSubscription<String>? _lines;
  bool _disposed = false;

  /// The query the user typed. Empty ends any run and shows nothing: the
  /// palette shows the recent agents then.
  void query(String text) {
    final q = text.trim();
    _timer?.cancel();
    _cancelRun();
    if (q.isEmpty) {
      _set(const AgentSearchState());
      return;
    }
    _set(AgentSearchState(query: q, searching: true));
    _timer = Timer(debounce, () => unawaited(_start(q)));
  }

  void _cancelRun() {
    _run++;
    unawaited(_lines?.cancel());
    _lines = null;
    _channel?.close();
    _channel = null;
  }

  Future<void> _start(String q) async {
    final run = ++_run;
    final hits = <AgentHit>[];
    try {
      final channel = await _open(AgentCommands.search(q, limit: limit));
      if (_disposed || run != _run) {
        channel.close();
        return;
      }
      _channel = channel;
      var truncated = false;
      _lines = utf8.decoder
          .bind(channel.output)
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (run != _run) return;
              final t = line.trim();
              if (!t.startsWith('{')) return;
              try {
                final v = jsonDecode(t);
                if (v is Map && v['done'] == true) {
                  truncated = v['truncated'] == true;
                  _set(
                    AgentSearchState(
                      query: q,
                      hits: List.of(hits),
                      truncated: truncated,
                    ),
                  );
                  return;
                }
                if (v is Map && v['error'] is String) {
                  _set(AgentSearchState(query: q, error: v['error'] as String));
                  return;
                }
                final hit = AgentHit.fromJson(v);
                if (hit != null) {
                  hits.add(hit);
                  _set(
                    AgentSearchState(
                      query: q,
                      hits: List.of(hits),
                      searching: true,
                    ),
                  );
                }
              } on FormatException {
                // A line that is not JSON is not a hit.
              }
            },
            onDone: () {
              if (run == _run && _state.searching) {
                _set(AgentSearchState(query: q, hits: List.of(hits)));
              }
            },
          );
    } catch (e) {
      if (run == _run) {
        _set(AgentSearchState(query: q, error: 'Search failed: $e'));
      }
    }
  }

  void _set(AgentSearchState s) {
    if (_disposed) return;
    _state = s;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _cancelRun();
    super.dispose();
  }
}

/// The agents of one host opened lately, newest first, kept on this device:
/// what the palette lists before anything is typed.
class AgentRecent {
  AgentRecent(this.hostId, {this.keep = 12});

  final String hostId;
  final int keep;

  String get _key => 'sshbox.agent.recent.$hostId';

  Future<List<({String ws, String tab})>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return [
        for (final e in prefs.getStringList(_key) ?? const <String>[])
          if (e.contains('/'))
            (ws: e.split('/').first, tab: e.split('/').skip(1).join('/')),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> touch(String ws, String tab) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = '$ws/$tab';
      final list = [
        id,
        for (final e in prefs.getStringList(_key) ?? const <String>[])
          if (e != id) e,
      ].take(keep).toList();
      await prefs.setStringList(_key, list);
    } catch (_) {}
  }
}

/// "3 min ago", "yesterday": a time as the palette says it.
String agentAgo(DateTime? time, {DateTime? now}) {
  if (time == null) return '';
  final d = (now ?? DateTime.now()).difference(time);
  if (d.inSeconds < 60) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays < 2) return 'yesterday';
  if (d.inDays < 60) return '${d.inDays} days ago';
  return '${d.inDays ~/ 30} months ago';
}
