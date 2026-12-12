// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../chat/claude_chat.dart';
import '../telemetry/app_log.dart';
import '../session/terminal_session.dart' show CommandChannel;
import 'agent_cli.dart';

/// Where an Agent mode tab's attach stands.
enum AgentLink {
  /// Opening the attach, or waiting to open it again.
  connecting,

  /// Replay done, events arrive as they happen.
  live,

  /// The attach ended and will be opened again from the last seq.
  reconnecting,

  /// Not coming back by itself: the agent is not running on the host, or the
  /// tab closed.
  closed,
}

typedef AgentOpen = Future<CommandChannel> Function(String command);

/// What `claude agents`' transcript holds of a session, read when the relay no
/// longer has the beginning: the lines of the file, in order.
typedef AgentHistory = Future<List<String>> Function(String sessionId);

/// One agent tab's conversation: the events `jeansh-agent attach` prints,
/// made into the same entries Chat mode draws.
///
/// THE TWO INVARIANTS: a permission card gets exactly one answer line written,
/// from here, and only while it is [PermissionState.pending]; and it stops
/// being answerable the moment the relay says `answered` for its request,
/// whichever device that was.
class AgentChat extends ChangeNotifier {
  AgentChat({
    required this.open,
    required this.ws,
    required this.tab,
    required this.device,
    this.history,
    this.sessionId,
    this.reconnectDelay = const Duration(seconds: 2),
    this.canReconnect,
    int lastSeq = 0,
  }) : _lastSeq = lastSeq;

  final AgentOpen open;
  final String ws;
  final String tab;

  /// This device's name, the attach's `--label`: what other devices read in
  /// "answered on …".
  final String device;
  final AgentHistory? history;

  /// The Claude session, for [history].
  String? sessionId;
  final Duration reconnectDelay;

  /// False while the connection itself is down, so no attach is tried.
  final bool Function()? canReconnect;

  final List<ChatEntry> _entries = [];
  List<ChatEntry> get entries => List.unmodifiable(_entries);

  AgentLink _link = AgentLink.connecting;
  AgentLink get link => _link;

  /// A turn is in progress.
  bool get working => _working;
  bool _working = false;

  /// `sleeping` or `waking` while the relay says so, else null.
  String? get sleep => _sleep;
  String? _sleep;

  /// The relay's last words about a state of the agent, for the tab chip.
  String? error;

  int _lastSeq;
  int get lastSeq => _lastSeq;

  bool _disposed = false;
  CommandChannel? _channel;
  StreamSubscription<String>? _lines;
  Timer? _retry;

  final Map<String, ChatToolRun> _tools = {};
  final Map<String, ChatPermissionRequest> _permissions = {};
  final Map<String, ChatAsk> _asks = {};
  final Map<ChatAsk, String> _askHints = {};

  /// The transcript uuid of the message an entry was made from, where the
  /// event or line carried one.
  final Map<ChatEntry, String> _uuids = {};

  /// The entry made from the message [uuid], if it is on show.
  ChatEntry? entryOfUuid(String uuid) {
    for (final e in _entries) {
      if (_uuids[e] == uuid) return e;
    }
    return null;
  }

  /// Makes the message [uuid] available to scroll to: where it is not on
  /// show (the relay's log began after it) the conversation is read again from
  /// the Claude transcript, keeping what still waits for an answer. False
  /// when no history can be read or the message is not in it.
  Future<bool> reveal(String uuid) async {
    if (entryOfUuid(uuid) != null) return true;
    final read = history;
    final sid = sessionId;
    if (read == null || sid == null) return false;
    final List<String> lines;
    try {
      lines = await read(sid);
    } catch (_) {
      return false;
    }
    if (_disposed) return false;
    final parsed = _parse(lines);
    if (!parsed.any((e) => _uuids[e] == uuid)) return false;
    final waiting = [
      for (final e in _entries)
        if ((e is ChatPermissionRequest && e.pending) ||
            (e is ChatQuestion && e.ask.open))
          e,
    ];
    _entries
      ..clear()
      ..addAll(parsed)
      ..add(ChatNotice('Earlier output is read from the Claude transcript.'))
      ..addAll(waiting);
    _tools
      ..clear()
      ..addEntries([
        for (final e in parsed.whereType<ChatToolRun>()) MapEntry(e.id, e),
      ]);
    notifyListeners();
    return true;
  }

  /// The hint for an ask this tab cannot answer any more, or null.
  String? askHint(ChatAsk ask) => _askHints[ask];

  // History after a gap: see [_onGap].
  bool _gapped = false;
  bool _replaying = true;
  bool _historyDone = true;
  final List<Map<String, dynamic>> _held = [];

  /// Opens the attach, from just after the last seq seen.
  Future<void> connect() async {
    if (_disposed || _channel != null) return;
    _retry?.cancel();
    _link = AgentLink.connecting;
    _replaying = true;
    notifyListeners();
    try {
      final channel = await open(
        AgentCommands.attach(
          ws,
          tab,
          from: _lastSeq == 0 ? 0 : _lastSeq + 1,
          label: device,
        ),
      );
      if (_disposed) {
        channel.close();
        return;
      }
      _channel = channel;
      appLog.add(
        'agent chat $tab: attached from ${_lastSeq == 0 ? 0 : _lastSeq + 1}',
      );
      _lines = utf8.decoder
          .bind(channel.output)
          .transform(const LineSplitter())
          .listen(handleLine, onDone: _onDone, onError: (_) => _onDone());
    } catch (e) {
      _channel = null;
      _scheduleRetry();
    }
  }

  void _onDone() {
    appLog.add('agent chat $tab: attach ended');
    _channel = null;
    unawaited(_lines?.cancel());
    _lines = null;
    if (_disposed) return;
    if (_link != AgentLink.closed) _scheduleRetry();
  }

  void _scheduleRetry() {
    if (_disposed) return;
    _link = AgentLink.reconnecting;
    notifyListeners();
    _retry?.cancel();
    _retry = Timer(reconnectDelay, () {
      if (canReconnect?.call() == false) return _scheduleRetry();
      unawaited(connect());
    });
  }

  /// Starts over after the user restarted a stopped agent.
  Future<void> reopen() async {
    _retry?.cancel();
    _channel?.close();
    _channel = null;
    _link = AgentLink.connecting;
    error = null;
    await connect();
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    unawaited(_lines?.cancel());
    _channel?.close();
    _channel = null;
    super.dispose();
  }

  // ---- input ----------------------------------------------------------------

  bool _write(Map<String, Object?> line) {
    final channel = _channel;
    if (channel == null || _link != AgentLink.live) {
      appLog.add('agent chat $tab: write refused, link ${_link.name}');
      return false;
    }
    appLog.add('agent chat $tab: wrote ${line['type']}');
    channel.write(Uint8List.fromList(utf8.encode('${jsonEncode(line)}\n')));
    return true;
  }

  /// Sends [text] as the user's message. It shows once the relay echoes it,
  /// on every device alike. False when there is no live attach.
  /// The model alias and the effort a device last changed, as the relay
  /// announced them (`settings_changed`), for every device. The mode is
  /// [permission]; Claude's own `system`/`status` carries it too.
  String? get modelAlias => _modelAlias;
  String? _modelAlias;
  String? get effort => _effort;
  String? _effort;

  /// Changes a device asked for, by request id: said when Claude refuses.
  final _changeAsks = <String, String>{};
  int _changeCount = 0;

  /// Whether the mode, model and effort can be changed now: the attach is up.
  bool get canChange => _link == AgentLink.live;

  bool _change(String what, Map<String, Object?> request) {
    final id = 'jeansh-$device-${++_changeCount}';
    _changeAsks[id] = what;
    final sent = _write({
      'type': 'control_request',
      'request_id': id,
      'request': request,
    });
    if (!sent) _changeAsks.remove(id);
    return sent;
  }

  /// Switches Claude's mode for every device: live through
  /// `set_permission_mode`, or, for Bypass, which Claude only takes in a
  /// process started with it, through the relay's own restart with --resume.
  bool setPermission(ChatPermission mode) {
    if (mode == ChatPermission.bypass && false) {
      return _write({
        'type': 'jeansh_restart',
        'permission_mode': ChatPermission.bypass.flag,
      });
    }
    return _change('mode', {
      'subtype': 'set_permission_mode',
      'mode': mode.flag,
    });
  }

  bool setModel(String alias) {
    final known = ChatModel.known(alias);
    if (known == null || known == ChatModel.defaultAlias) return false;
    return _change('model', {'subtype': 'set_model', 'model': known});
  }

  bool setEffort(String level) {
    final known = ChatEffort.known(level);
    if (known == null) return false;
    return _change('effort', {
      'subtype': 'apply_flag_settings',
      'settings': {'effortLevel': known},
    });
  }

  bool send(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return false;
    // A plain string: Claude Code takes it as the text of the message, and so
    // does every stand-in.
    return _write({
      'type': 'user',
      'message': {'role': 'user', 'content': clean},
    });
  }

  bool _respond(String requestId, Map<String, Object?> response) => _write({
    'type': 'control_response',
    'response': {
      'subtype': 'success',
      'request_id': requestId,
      'response': response,
    },
  });

  /// Allow: exactly once, with the call's own input.
  bool allow(ChatPermissionRequest request) {
    if (!request.pending) return false;
    final sent = _respond(request.requestId, {
      'behavior': 'allow',
      'updatedInput': request.input,
    });
    if (!sent) return false;
    request.state = PermissionState.allowed;
    notifyListeners();
    return true;
  }

  /// Deny: exactly once, with a message Claude reads.
  bool deny(ChatPermissionRequest request, {String? message}) {
    if (!request.pending) return false;
    final sent = _respond(request.requestId, {
      'behavior': 'deny',
      'message': message ?? 'The user denied this.',
    });
    if (!sent) return false;
    request.state = PermissionState.denied;
    notifyListeners();
    return true;
  }

  /// Answers an AskUserQuestion with [answers] by question text. False when it
  /// cannot be answered now.
  bool answerAsk(ChatAsk ask, Map<String, String> answers) {
    final id = ask.requestId;
    if (id == null || !ask.answerable) return false;
    final texts = {for (final q in ask.questions) q.question};
    if (answers.length != texts.length || !texts.containsAll(answers.keys)) {
      return false;
    }
    final sent = _respond(id, {
      'behavior': 'allow',
      'updatedInput': {...ask.input, 'answers': answers},
    });
    if (!sent) return false;
    ask
      ..requestId = null
      ..answers = Map.of(answers);
    notifyListeners();
    return true;
  }

  bool declineAsk(ChatAsk ask) {
    final id = ask.requestId;
    if (id == null || !ask.answerable) return false;
    final sent = _respond(id, {
      'behavior': 'deny',
      'message': 'The user dismissed the question.',
    });
    if (!sent) return false;
    ask
      ..requestId = null
      ..declined = true;
    notifyListeners();
    return true;
  }

  // ---- events ---------------------------------------------------------------

  /// One line of the attach's output.
  @visibleForTesting
  void handleLine(String line) {
    final text = line.trim();
    if (text.isEmpty || !text.startsWith('{')) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    if (!decoded.containsKey('ev')) {
      // `{"error":...}` from a failed attach.
      final err = decoded['error'];
      if (err is String) {
        error = err;
        _link = AgentLink.closed;
        _entries.add(ChatNotice(err, failed: true));
        notifyListeners();
      }
      return;
    }
    final seq = decoded['seq'];
    if (seq is int && seq > _lastSeq) _lastSeq = seq;
    final ev = decoded['ev'];
    if (ev is! Map<String, dynamic>) return;
    if (ev['relay'] is String) {
      _relay(ev['relay'] as String, ev);
    } else {
      _content(ev);
    }
    notifyListeners();
  }

  void _relay(String kind, Map<String, dynamic> ev) {
    // Only the kind: what a device said is never logged.
    appLog.add('agent chat $tab: relay $kind');
    switch (kind) {
      case 'attached':
        _link = AgentLink.live;
        _replaying = true;
      case 'gap':
        _onGap(ev);
      case 'live':
        _link = AgentLink.live;
        _replaying = false;
        if (_gapped) _gapLive();
      case 'user':
        _content(
          ev['message'] is Map<String, dynamic>
              ? {...(ev['message'] as Map<String, dynamic>), '_by': ev['by']}
              : {
                  'type': 'user',
                  'message': {'content': '(a long message)'},
                },
          fromRelay: true,
        );
        _working = true;
      case 'started':
        // A new process: nothing it waited on is waited on any more.
        for (final p in _permissions.values) {
          if (p.pending) p.state = PermissionState.withdrawn;
        }
        for (final a in _asks.values) {
          if (a.open) {
            a.requestId = null;
            _askHints[a] = 'Claude restarted; ask again if it still matters.';
          }
        }
        _sleep = null;
        _working = false;
      case 'answered':
        _onAnswered(ev);
      case 'dropped_answer':
        _onDroppedAnswer(ev['request_id']);
      case 'sleeping':
        _sleep = 'sleeping';
        _working = false;
      case 'waking':
        _sleep = 'waking';
      case 'wake_failed':
        _sleep = null;
        _entries.add(
          ChatNotice(
            'The agent could not wake up: ${ev['error']}',
            failed: true,
          ),
        );
      case 'exited':
        _working = false;
        _sleep = null;
        for (final p in _permissions.values) {
          if (p.pending) p.state = PermissionState.withdrawn;
        }
        _entries.add(ChatNotice('The agent has exited.'));
      case 'rejected':
        _entries.add(
          ChatNotice('${ev['reason'] ?? 'Rejected.'}', failed: true),
        );
      case 'dropped':
        // Too slow a reader: the channel closes and reattaches by itself.
        break;
      case 'session_changed':
        final actual = ev['actual'];
        if (actual is String) sessionId = actual;
      case 'settings_changed':
        _permission =
            ChatPermission.reported(ev['permission_mode']) ?? _permission;
        final model = ev['model'];
        if (model is String) _modelAlias = model;
        final level = ev['effort'];
        if (level is String) _effort = level;
      case 'restarted':
        break;
    }
  }

  void _onAnswered(Map<String, dynamic> ev) {
    final id = ev['request_id'];
    if (id is! String) return;
    final by = ev['by'] is String ? ev['by'] as String : null;
    final cancelled = ev['cancelled'] == true;
    final p = _permissions[id];
    if (p != null && p.pending) {
      p.state = cancelled
          ? PermissionState.withdrawn
          : PermissionState.answeredElsewhere;
      p.answeredBy = by;
    }
    for (final a in _asks.values) {
      if (a.requestId == id) {
        a.requestId = null;
        _askHints[a] = cancelled
            ? 'Claude no longer waits for this answer.'
            : 'Answered on ${by ?? 'another device'}.';
      }
    }
  }

  void _onDroppedAnswer(Object? id) {
    final p = _permissions[id];
    if (p != null && p.state != PermissionState.pending) {
      p.state = PermissionState.answeredElsewhere;
      p.answeredBy ??= 'another device';
    }
  }

  void _onGap(Map<String, dynamic> ev) {
    _gapped = true;
    if (history == null || sessionId == null) {
      _entries.add(ChatNotice('Earlier output is no longer kept on the host.'));
      _gapped = false;
      return;
    }
    _historyDone = false;
    _held.clear();
    unawaited(_loadHistory());
  }

  List<ChatEntry>? _historyEntries;

  Future<void> _loadHistory() async {
    final lines = await history!(sessionId!).catchError((_) => <String>[]);
    if (_disposed) return;
    _historyEntries = _parse(lines);
    _historyDone = true;
    if (!_replaying) _gapLive();
    notifyListeners();
  }

  /// The replay is over: the transcript stands for everything before, and
  /// what arrived live meanwhile goes after it.
  void _gapLive() {
    if (!_historyDone) return;
    final base = _historyEntries ?? const <ChatEntry>[];
    _entries
      ..clear()
      ..addAll(base)
      ..add(ChatNotice('Earlier output is read from the Claude transcript.'));
    _tools
      ..clear()
      ..addEntries([
        for (final e in _entries.whereType<ChatToolRun>()) MapEntry(e.id, e),
      ]);
    for (final held in _held) {
      _content(held, direct: true);
    }
    _held.clear();
    _historyEntries = null;
    _gapped = false;
  }

  List<ChatEntry> _parse(List<String> lines) {
    final saved = List<ChatEntry>.of(_entries);
    final savedTools = Map.of(_tools);
    _entries.clear();
    _tools.clear();
    for (final line in lines) {
      final t = line.trim();
      if (!t.startsWith('{')) continue;
      try {
        final v = jsonDecode(t);
        if (v is Map<String, dynamic> && v['isSidechain'] != true) {
          if (v['type'] == 'user' || v['type'] == 'assistant') {
            _content(v, direct: true, transcript: true);
          }
        }
      } on FormatException {
        // A half line at the cut.
      }
    }
    final parsed = List<ChatEntry>.of(_entries);
    _entries
      ..clear()
      ..addAll(saved);
    _tools
      ..clear()
      ..addAll(savedTools);
    return parsed;
  }

  static String _clean(String s) =>
      s.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '');

  void _content(
    Map<String, dynamic> ev, {
    bool fromRelay = false,
    bool direct = false,
    bool transcript = false,
  }) {
    // After a gap: the replay's content is not kept, the transcript has it;
    // what comes after `live` waits for the transcript to arrive.
    if (_gapped && !direct && !fromRelay) {
      if (_replaying) {
        if (ev['type'] == 'control_request') _controlRequest(ev);
        return;
      }
      if (!_historyDone) {
        _held.add(ev);
        return;
      }
    }
    if (_gapped && fromRelay && !direct) {
      if (_replaying) return;
      if (!_historyDone) {
        _held.add(ev);
        return;
      }
    }
    final before = _entries.length;
    _dispatch(ev, fromRelay: fromRelay, transcript: transcript);
    final uuid = ev['uuid'];
    if (uuid is String && uuid.isNotEmpty) {
      for (var i = before; i < _entries.length; i++) {
        _uuids[_entries[i]] = uuid;
      }
    }
  }

  /// What Claude's own events say of the session, for the composer's chips:
  /// only what they carry, so a figure Claude did not report stays null.
  ChatContext? get context => _context;
  ChatContext? _context;
  String? get modelId => _modelId;
  String? _modelId;
  ChatPermission? get permission => _permission;
  ChatPermission? _permission;
  double? get costUsd => _costUsd;
  double? _costUsd;
  int? get tokensIn => _tokensIn;
  int? get tokensOut => _tokensOut;
  int? _tokensIn;
  int? _tokensOut;
  ChatQuota? get quota => _quota;
  ChatQuota? _quota;

  void _stats(Map<String, dynamic> ev) {
    switch (ev['type']) {
      case 'system' when ev['subtype'] == 'init' || ev['subtype'] == 'status':
        final model = ev['model'];
        if (model is String && model.isNotEmpty) _modelId = model;
        _permission =
            ChatPermission.reported(ev['permissionMode']) ?? _permission;
      case 'assistant':
        final message = ev['message'];
        _context = ChatContext.from(message) ?? _context;
        final model = message is Map ? message['model'] : null;
        if (model is String && !model.startsWith('<')) _modelId = model;
      case 'rate_limit_event':
        _quota = ChatQuota.fromRateLimitEvent(ev, asOf: chatNow()) ?? _quota;
      case 'control_response':
        // Claude refusing a change a device asked for; a success is told by
        // the relay's settings_changed.
        final response = ev['response'];
        final asked = response is Map
            ? _changeAsks.remove(response['request_id'])
            : null;
        if (asked != null &&
            response is Map &&
            response['subtype'] != 'success') {
          _entries.add(
            ChatNotice(
              'The $asked was not changed: ${_clean('${response['error'] ?? 'refused'}')}',
              failed: true,
            ),
          );
        }
      case 'result':
        final cost = ev['total_cost_usd'];
        if (cost is num && cost.isFinite && cost >= 0) {
          _costUsd = cost.toDouble();
        }
        final usage = ev['usage'];
        if (usage is Map) {
          int count(String key) {
            final value = usage[key];
            return value is int && value > 0 ? value : 0;
          }

          final input =
              count('input_tokens') +
              count('cache_creation_input_tokens') +
              count('cache_read_input_tokens');
          final output = count('output_tokens');
          if (input + output > 0) {
            _tokensIn = (_tokensIn ?? 0) + input;
            _tokensOut = (_tokensOut ?? 0) + output;
          }
        }
        final usages = ev['modelUsage'];
        final window = usages is Map
            ? usages.values
                  .whereType<Map>()
                  .map((u) => u['contextWindow'])
                  .whereType<int>()
                  .firstOrNull
            : null;
        final c = _context;
        if (window != null && window > 0 && c != null) {
          _context = ChatContext(
            tokens: c.tokens,
            model: c.model,
            reportedWindow: window,
          );
        }
    }
  }

  void _dispatch(
    Map<String, dynamic> ev, {
    required bool fromRelay,
    required bool transcript,
  }) {
    if (!transcript) _stats(ev);
    switch (ev['type']) {
      case 'assistant':
        _assistant(ev);
      case 'user':
        _user(ev, fromRelay: fromRelay, transcript: transcript);
      case 'result':
        _working = false;
        if (ev['is_error'] == true && ev['subtype'] != 'success') {
          final r = ev['result'];
          if (r is String && r.isNotEmpty) {
            _entries.add(ChatNotice(_clean(r), failed: true));
          }
        }
      case 'control_request':
        _controlRequest(ev);
      case 'control_cancel_request':
        _controlCancel(ev['request_id']);
    }
  }

  void _assistant(Map<String, dynamic> ev) {
    final message = ev['message'];
    if (message is! Map<String, dynamic>) return;
    final content = message['content'];
    if (content is String) {
      if (content.trim().isNotEmpty) {
        _entries.add(ChatSaid(content, mine: false));
      }
      return;
    }
    if (content is! List) return;
    for (final block in content) {
      if (block is! Map<String, dynamic>) continue;
      switch (block['type']) {
        case 'text':
          final t = block['text'];
          if (t is String && t.trim().isNotEmpty) {
            _entries.add(ChatSaid(t, mine: false));
          }
        case 'tool_use':
          final id = block['id'];
          final name = block['name'];
          if (id is! String || name is! String) continue;
          final input = block['input'] is Map<String, dynamic>
              ? block['input'] as Map<String, dynamic>
              : <String, dynamic>{};
          if (name == 'AskUserQuestion') {
            final ask = ChatAsk.parse(id, input);
            if (ask != null && !_asks.containsKey(id)) {
              _asks[id] = ask;
              _entries.add(ChatQuestion(ask));
              continue;
            }
          }
          final run = ChatToolRun(id: id, name: name, input: input);
          _tools[id] = run;
          _entries.add(run);
      }
    }
  }

  void _user(
    Map<String, dynamic> ev, {
    required bool fromRelay,
    required bool transcript,
  }) {
    final message = ev['message'];
    if (message is! Map<String, dynamic>) return;
    final content = message['content'];
    if (content is String) {
      if (fromRelay || transcript) {
        if (content.trim().isNotEmpty) {
          _entries.add(ChatSaid(content, mine: true));
        }
      }
      return;
    }
    if (content is! List) return;
    for (final block in content) {
      if (block is! Map<String, dynamic>) continue;
      switch (block['type']) {
        case 'text':
          final t = block['text'];
          if (t is String && t.trim().isNotEmpty && (fromRelay || transcript)) {
            _entries.add(ChatSaid(t, mine: true));
          }
        case 'tool_result':
          final id = block['tool_use_id'];
          if (id is! String) continue;
          final result = _resultText(block['content']);
          final run = _tools[id];
          if (run != null) {
            run.result = result;
            run.failed = block['is_error'] == true;
          }
          final ask = _asks[id];
          if (ask != null && ask.answers == null && !ask.declined) {
            final res = ev['tool_use_result'] ?? ev['toolUseResult'];
            if (res is Map && res['answers'] is Map) {
              ask.answers = {
                for (final e in (res['answers'] as Map).entries)
                  '${e.key}': '${e.value}',
              };
              ask.requestId = null;
            } else {
              ask.declined = true;
              ask.requestId = null;
            }
          }
      }
    }
  }

  static String _resultText(Object? content) {
    final text = switch (content) {
      String s => s,
      List l => [
        for (final b in l)
          if (b is Map && b['type'] == 'text' && b['text'] is String)
            b['text'] as String,
      ].join('\n'),
      _ => '',
    };
    final clean = _clean(text);
    return clean.length > 4000 ? '${clean.substring(0, 4000)}…' : clean;
  }

  void _controlRequest(Map<String, dynamic> ev) {
    final id = ev['request_id'];
    final request = ev['request'];
    if (id is! String || request is! Map<String, dynamic>) return;
    if (request['subtype'] != 'can_use_tool') return;
    final tool = request['tool_name'];
    final callId = request['tool_use_id'] is String
        ? request['tool_use_id'] as String
        : null;
    final input = request['input'] is Map<String, dynamic>
        ? request['input'] as Map<String, dynamic>
        : <String, dynamic>{};
    if (tool == 'AskUserQuestion' && callId != null) {
      var ask = _asks[callId];
      if (ask == null) {
        ask = ChatAsk.parse(callId, input);
        if (ask != null) {
          _asks[callId] = ask;
          _entries.add(ChatQuestion(ask));
        }
      }
      if (ask != null && ask.open) {
        ask.requestId = id;
        _askHints.remove(ask);
        return;
      }
    }
    if (_permissions.containsKey(id)) return;
    final name = tool is String && tool.isNotEmpty ? _clean(tool) : 'a tool';
    final card = ChatPermissionRequest(
      requestId: id,
      tool: name.length > 64 ? name.substring(0, 64) : name,
      input: input,
      toolUseId: callId,
    );
    _permissions[id] = card;
    _entries.add(card);
  }

  void _controlCancel(Object? id) {
    final p = _permissions[id];
    if (p != null && p.pending) p.state = PermissionState.withdrawn;
    for (final a in _asks.values) {
      if (a.requestId == id) {
        a.requestId = null;
        _askHints[a] = 'Claude no longer waits for this answer.';
      }
    }
  }
}
