import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:xterm2/xterm.dart' show Terminal;

import '../session/terminal_session.dart';
import '../session/tmux.dart';
import 'chat_ask.dart';
import 'outbox.dart';
import 'slash_commands.dart';
import '../telemetry/app_log.dart';
import '../telemetry/input_log.dart' show sizeBucket;

export 'chat_ask.dart';
export 'slash_commands.dart';

/// How much of a tool's result is kept for the transcript. A `cat` of a large
/// file comes back whole, and every byte of it would sit in memory for as
/// long as the tab is open; what is shown is the head of it, and the rest is
/// counted rather than kept.
const _resultLimit = 4000;

/// One line of the transcript.
sealed class ChatEntry {}

/// Where a message typed into a watched session has got to. Null once the
/// session has recorded it — which is the only thing that makes it sent.
enum Delivery {
  /// Being typed into the session.
  sending,

  /// Recorded by the session as waiting behind the turn it is running.
  queued,

  /// Not delivered; [ChatSaid.why] says why.
  failed,
}

/// A picture in a message: the copy of the app's own one sent from here was
/// taken into ([path]), or the bytes a transcript holds ([bytes]).
class ChatPicture {
  const ChatPicture({this.path, this.bytes, this.name = '', this.number = 0});

  final String? path;
  final Uint8List? bytes;
  final String name;

  /// The `[Image #N]` in the message's text that stands for it.
  final int number;
}

/// `[Image #N]`, as Claude Code writes a picture into a message, and as a
/// message written here marks where each of its pictures goes.
///
/// At most nine digits, so its number is always an int: a longer one, which
/// no picture has, is text, and parsing it can never throw.
final pictureToken = RegExp(r'\[Image #(\d{1,9})\]');

/// Any `[Image #N]`, however long its number: what a screen is counted by,
/// as the pane's awk counts it, since Claude draws text as it was typed.
/// Counted only, never parsed.
final _anyChip = RegExp(r'\[Image #\d+\]');

/// Puts [picture] on the host and hands back its path there.
typedef PictureUpload = Future<String> Function(ChatPicture picture);

/// What the user typed, or what Claude answered.
class ChatSaid extends ChatEntry {
  ChatSaid(this.text, {required this.mine, this.pictures = const []});

  final String text;

  /// The pictures it carries, in the order of their `[Image #N]`.
  final List<ChatPicture> pictures;

  /// Whose turn it was: the user's, or Claude's.
  final bool mine;

  /// For a message typed into a session being watched, until that session has
  /// recorded it.
  Delivery? delivery;

  /// Why it was not delivered, when [delivery] is [Delivery.failed].
  String? why;

  /// The folder a new chat's start was refused in as not trusted by Claude
  /// Code, so the bubble can offer another.
  String? refusedFolder;

  /// The short id of the session a new chat's start made, when this, its
  /// first message, did not reach it: sent again there, never by starting
  /// another.
  String? startedAs;

  /// This message's place in the outbox, when it has one: the file it is kept
  /// in and its id there. Null for a message nothing keeps.
  String? outboxKey;
  String? outboxId;

  /// Set when a reconnect cleared the view this message was drawn in: its
  /// entry goes on waiting in the outbox for the same session, and nothing
  /// that happens to this object is a failure of it.
  bool keepInOutbox = false;
}

/// A tool Claude asked for, and what came back — one entry rather than two,
/// so the result folds into the call that asked for it, as the VS Code
/// plugin shows it.
class ChatToolRun extends ChatEntry {
  ChatToolRun({required this.id, required this.name, required this.input});

  /// The `tool_use_id` a result arrives under.
  final String id;
  final String name;
  final Map<String, dynamic> input;

  String? result;
  bool failed = false;

  /// Whether this call started a sub-agent: Agent, and Task as it was called
  /// before.
  bool get isSubAgentCall => name == 'Agent' || name == 'Task';

  /// False while the tool is still running, which is how the row draws a
  /// spinner rather than a result.
  bool get done => result != null;

  /// The tool as the row names it: `mcp__server__tool` as `server · tool`,
  /// any other name as it is.
  String get title {
    if (name.startsWith('mcp__')) {
      final parts = name.substring(5).split('__');
      if (parts.length >= 2 && parts.every((part) => part.isNotEmpty)) {
        return '${parts.first} · ${parts.skip(1).join('__')}';
      }
    }
    return name;
  }

  /// Tools drawn by a renderer of their own, whose own fields say what they
  /// are about: for them the command or the path comes before a description.
  static const own = {
    'Bash',
    'BashOutput',
    'Read',
    'Write',
    'Edit',
    'MultiEdit',
    'NotebookEdit',
    'Grep',
    'Glob',
    'TodoWrite',
  };

  /// The text of [key] in [input] when it is a non-empty string, on one line.
  String? _text(String key) {
    final value = input[key];
    if (value is! String || value.trim().isEmpty) return null;
    return value.trim().replaceAll(RegExp(r'\s*\n\s*'), ' ');
  }

  /// The one line the row shows beside the tool's name: what the call is
  /// about, in words, never the JSON it came as. Everything else is behind
  /// the row's own expansion, as a tree.
  String get summary {
    switch (name) {
      case 'SendMessage':
        final to = _text('to');
        final what = _text('summary') ?? _text('message');
        if (to != null || what != null) {
          return [if (to != null) '→ $to', ?what].join(': ');
        }
      case 'TaskUpdate':
        final id = _text('taskId');
        final status = _text('status');
        if (id != null && status != null) return '#$id → $status';
    }
    final keys = own.contains(name)
        ? const [
            'command',
            'file_path',
            'path',
            'pattern',
            'url',
            'query',
            'prompt',
            'description',
          ]
        : const [
            'description',
            'summary',
            'subject',
            'to',
            'command',
            'file_path',
            'path',
            'pattern',
            'url',
            'query',
            'prompt',
          ];
    for (final key in keys) {
      if (_text(key) case final text?) return text;
    }
    if (own.contains(name)) return input.isEmpty ? '' : jsonEncode(input);
    for (final value in input.values) {
      if (value is String && value.trim().isNotEmpty && value.length <= 80) {
        return value.trim().replaceAll(RegExp(r'\s*\n\s*'), ' ');
      }
    }
    return '';
  }
}

/// Something the run itself has to say: it started, it ended, it was refused.
/// Not part of the conversation, so it draws quietly.
class ChatNotice extends ChatEntry {
  ChatNotice(this.text, {this.failed = false, this.retry});

  final String text;
  final bool failed;

  /// What a Retry beside the notice does, when it offers one.
  final Future<void> Function()? retry;
}

/// Where the session's conversation was compacted, by `/compact` or by Claude
/// Code itself near the window's end: everything above it was replaced, for
/// Claude, by [summary]. Claude Code writes that summary as a `user` line, but
/// nobody typed it, so it is drawn as this marker rather than as a message of
/// the user's. Measured on 2.1.287: a transcript records a `system` line,
/// `compact_boundary`, then the summary marked `isCompactSummary`; a
/// stream-json run sends the same boundary, then the summary marked
/// `isSynthetic`.
class ChatCompacted extends ChatEntry {
  ChatCompacted({this.auto = false});

  /// From the boundary's `compactMetadata` or `compact_metadata`.
  factory ChatCompacted.from(Object? metadata) =>
      ChatCompacted(auto: metadata is Map && metadata['trigger'] == 'auto');

  /// Compacted by Claude Code on its own, rather than by `/compact`.
  final bool auto;

  /// What Claude was left with, once its line has come; Claude's own words.
  String? summary;
}

/// What time it is, for a turn's elapsed seconds and how often the host is
/// asked how a session is doing; a test replaces it with a clock it moves.
DateTime Function() chatNow = DateTime.now;

/// A turn in flight, for the line under the chat that says the session is
/// working rather than stuck — what Claude Code's own `✶ Zesting… (33s · ↓
/// 1.4k tokens)` says at a terminal.
/// A sub-agent a session started with its Agent (or Task) tool, as Claude Code
/// 2.1.300 files it: its own transcript, `agent-<id>.jsonl`, beside a
/// `agent-<id>.meta.json`, in `<sessionId>/subagents/` next to the session's —
/// every line of it `isSidechain: true`, none in the session's own. The meta
/// names the tool_use that started it, and a sub-agent's own sub-agents sit
/// flat in the same folder, their meta naming a tool_use inside this one's
/// file. Everything here is host data, drawn and never run.
class SubAgent {
  const SubAgent({
    required this.file,
    required this.toolUseId,
    required this.type,
    required this.description,
    this.tools = 0,
    this.toolsAtLeast = false,
    this.last,
  });

  /// `agent-<id>`, which names both its files; shaped by [shape].
  final String file;

  /// The tool_use that started it: how a row of the conversation finds it.
  final String toolUseId;
  final String type;
  final String description;

  /// How many tools it has called, counted in the last 2 MB of its transcript,
  /// and so [toolsAtLeast] once it is larger than that.
  final int tools;
  final bool toolsAtLeast;

  /// When it last wrote.
  final DateTime? last;

  /// What a file name and a tool_use id may be: nothing a shell reads.
  static final shape = RegExp(r'^[0-9A-Za-z_-]{1,100}$');

  /// The sub-agents in what [ClaudeChat.subAgentsCommand] printed: a line each,
  /// `<file> TAB <meta json> TAB <tools> TAB <size> TAB <last timestamp>`. A line
  /// that is not one, or whose names are not what a file and a tool_use id
  /// are, is left out, and anything else in a meta is not read.
  static List<SubAgent> allIn(String output) {
    final found = <SubAgent>[];
    for (final line in const LineSplitter().convert(output)) {
      final parts = line.split('\t');
      if (parts.length < 5) continue;
      final Object? meta;
      try {
        meta = jsonDecode(parts[1]);
      } catch (_) {
        continue;
      }
      if (meta is! Map) continue;
      final file = parts[0];
      final toolUseId = meta['toolUseId'];
      if (!file.startsWith('agent-') ||
          !shape.hasMatch(file.substring(6)) ||
          toolUseId is! String ||
          !shape.hasMatch(toolUseId)) {
        continue;
      }
      String text(Object? value, int max) {
        final clean = value is String
            ? value.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '').trim()
            : '';
        return clean.length > max ? clean.substring(0, max) : clean;
      }

      found.add(
        SubAgent(
          file: file,
          toolUseId: toolUseId,
          type: text(meta['agentType'], 60),
          description: text(meta['description'], 200),
          tools: int.tryParse(parts[2]) ?? 0,
          toolsAtLeast: (int.tryParse(parts[3]) ?? 0) > 2 * 1024 * 1024,
          last: DateTime.tryParse(parts[4].trim()),
        ),
      );
    }
    return found;
  }
}

/// The models a chat offers: the aliases `claude --model` and the control
/// protocol's `set_model` take, measured on 2.1.287 — `default` is no flag at
/// all — and the short name a session's model id is shown by.
class ChatModel {
  const ChatModel(this.alias, this.label);

  final String alias;
  final String label;

  static const defaultAlias = 'default';

  static const choices = [
    ChatModel(defaultAlias, 'Default'),
    ChatModel('opus', 'Opus'),
    ChatModel('sonnet', 'Sonnet'),
    ChatModel('fable', 'Fable'),
    ChatModel('haiku', 'Haiku'),
  ];

  /// An alias this offers, else null: the only text that ever reaches a
  /// command line.
  static String? known(String? alias) =>
      choices.any((c) => c.alias == alias) ? alias : null;

  /// What the app log says of a model: the id comes from the host, so only a
  /// name this app knows is written, `other` for any other: an alias it
  /// offers, or an id of a family it offers, never a family word the host
  /// made up.
  static String logName(String? model) {
    if (model == null) return 'model unknown';
    for (final c in choices) {
      if (c.alias == model) return c.label;
    }
    final name = shortName(model);
    if (name == null) return 'other';
    final family = name.split(' ').first.toLowerCase();
    final offered = choices.any(
      (c) => c.alias != defaultAlias && c.alias == family,
    );
    return offered ? name : 'other';
  }

  /// `claude-opus-5-5` → `Opus 5.5`; `claude-haiku-4-5-20251001` → `Haiku 4.5`;
  /// an alias → its label. Null for an id of a shape this does not know, so
  /// the picker shows nothing rather than a wrong name.
  static String? shortName(String? model) {
    if (model == null || model.isEmpty) return null;
    for (final c in choices) {
      if (c.alias == model) return c.label;
    }
    final m = RegExp(r'^claude-([a-z]+)((?:-\d{1,2})+)(?:-\d{8})?(?:\[\w+\])?$')
        .firstMatch(model);
    if (m == null) return null;
    final family = m.group(1)!;
    final version = m.group(2)!.substring(1).replaceAll('-', '.');
    return '${family[0].toUpperCase()}${family.substring(1)} $version';
  }
}

/// The effort levels a chat offers: what `claude --effort` takes, measured on
/// 2.1.287 as low, medium, high, xhigh and max. No pick is no flag at all, so
/// the host's own default stays in charge.
///
/// How a running session changes it, measured on 2.1.287 with stream-json:
/// there is no `set_effort` control request, but `apply_flag_settings` with
/// `{"effortLevel": "high"}` changes it at once, and `null` puts the default
/// back — `get_settings` then reports `applied.effort` as `high`, and after
/// `null` as `medium`, even in a process started with `--effort high`. A
/// value it does not know is answered success and changes nothing, which is
/// why only these levels are ever sent. `/effort <level>` exists too, and
/// `/effort auto` puts the default back; under `-p` it answers `Set effort
/// level to xhigh (this session only)`, while in an interactive session the
/// CLI also saves the level as the host's default for new sessions — the
/// same as typing it at that terminal.
class ChatEffort {
  const ChatEffort._();

  /// Shown for no pick; never sent.
  static const defaultLabel = 'Default';

  static const levels = ['low', 'medium', 'high', 'xhigh', 'max'];

  /// A level this offers, else null: the only text that ever reaches a
  /// command line or a session.
  static String? known(String? level) => levels.contains(level) ? level : null;

  /// The level a `/effort` command's output says it set: `Set effort level
  /// to high (…)` gives `high`, `Effort level set to auto …` gives
  /// [defaultLabel]; null for anything else, a refusal included.
  static String? fromOutput(String output) {
    if (output.startsWith('Effort level set to auto')) return defaultLabel;
    final m = RegExp(r'^Set effort level to ([a-z]+)').firstMatch(output);
    return known(m?.group(1));
  }
}

/// How much of its context window a session uses, from the usage of the last
/// request it made: what went in, whether new or read from the cache, plus what
/// came out, which is what the next request carries. The window is not in a
/// transcript — `[1m]` is not in the model id a message records — so it is
/// 1,000,000 where the id says so or the request was already past 200,000, and
/// 200,000 otherwise.
class ChatContext {
  const ChatContext({
    required this.tokens,
    this.model,
    this.reportedWindow,
    this.recounting = false,
  });

  final int tokens;
  final String? model;

  /// Compacted since the last request, which is all [tokens] knew: what the
  /// context holds now is not known until the next request reports it. The
  /// boundary's own `postTokens` is not it — it counts the summary alone,
  /// leaving out the system prompt and the tools, measured on 2.1.287 as
  /// 1,260 where the next request used 34,286, and 7,000 where it used
  /// 42,448 — so no number is shown rather than one far too low.
  final bool recounting;

  /// This, compacted: the model and window kept, the count not.
  ChatContext get compacted => ChatContext(
    tokens: 0,
    model: model,
    reportedWindow: reportedWindow,
    recounting: true,
  );

  /// The window as Claude Code reported it, where a stream did; else guessed.
  final int? reportedWindow;

  int get window =>
      reportedWindow ??
      (tokens > 200000 || (model?.contains('[1m]') ?? false)
          ? 1000000
          : 200000);

  /// 0 to 1, or more once past the window.
  double get fraction => tokens / window;

  /// From one message's `usage`, or null where it carries none a request
  /// made — a synthetic message has zeros, and a shape this does not know says
  /// nothing rather than a wrong number.
  static ChatContext? from(Object? message) {
    if (message is! Map) return null;
    final usage = message['usage'];
    final model = message['model'] is String ? message['model'] as String : null;
    if (usage is! Map || (model?.startsWith('<') ?? false)) return null;
    int count(String key) {
      final value = usage[key];
      return value is int && value > 0 ? value : 0;
    }

    final tokens = count('input_tokens') +
        count('cache_creation_input_tokens') +
        count('cache_read_input_tokens') +
        count('output_tokens');
    return tokens == 0 ? null : ChatContext(tokens: tokens, model: model);
  }
}

/// One limit of the plan, as Claude Code reports it: how much is used and when
/// the window resets.
class QuotaWindow {
  const QuotaWindow({
    required this.label,
    required this.percent,
    this.resetsAt,
    this.resetsText,
  });

  /// The reset as the host printed it, where it is not an instant.
  final String? resetsText;

  /// `Session (5 h)`, `Weekly`, `Weekly · Opus`, `Monthly spend`.
  final String label;

  /// 0 to 100, or more once exceeded.
  final double percent;
  final DateTime? resetsAt;
}

/// The plan's usage limits as the host's Claude Code reports them, with when
/// they were read. Quota belongs to the account on the host, not to a session,
/// and is only ever what Claude Code itself prints: no credential is read here.
class ChatQuota {
  const ChatQuota({
    required this.windows,
    required this.asOf,
    this.reachedUntil,
  });

  final List<QuotaWindow> windows;
  final DateTime asOf;

  /// When a limit that has been reached lifts: the `rate_limit_event` said
  /// `rejected` and when it resets. Null while nothing is blocked.
  final DateTime? reachedUntil;

  /// The window over [fraction] of its limit, the one that matters most to a
  /// dot on the chip: the highest, or null with no window.
  double? get highest => windows.isEmpty
      ? null
      : windows.map((w) => w.percent).reduce((a, b) => a > b ? a : b);

  /// The limits in a JSON object shaped as Claude Code's `rate_limits`: each
  /// window an object with `used_percentage` and `resets_at`, whatever the
  /// window is called — `five_hour`, `seven_day`, a per-model one — and a
  /// `spend_limit`, a monthly one. Anything else in it is not read. Null when
  /// it holds no limit at all, so the popup can say Claude Code did not report
  /// any rather than show an empty list; numbers that are not numbers are left
  /// out, never thrown on.
  static ChatQuota? fromJson(Object? json, {required DateTime asOf}) {
    final limits = json is Map && json['rate_limits'] is Map
        ? json['rate_limits'] as Map
        : json;
    if (limits is! Map) return null;
    const names = {
      'five_hour': 'Session (5 h)',
      'seven_day': 'Weekly',
      'seven_day_opus': 'Weekly · Opus',
      'seven_day_sonnet': 'Weekly · Sonnet',
      'spend_limit': 'Monthly spend',
    };
    final order = [
      'five_hour',
      'seven_day',
      ...limits.keys.whereType<String>().where(
        (key) => !const {'five_hour', 'seven_day', 'spend_limit'}.contains(key),
      ),
      'spend_limit',
    ];
    final windows = <QuotaWindow>[];
    for (final key in order) {
      final window = limits[key];
      if (window is! Map) continue;
      final percent = window['used_percentage'];
      if (percent is! num || !percent.isFinite) continue;
      final resets = window['resets_at'];
      windows.add(
        QuotaWindow(
          label: names[key] ?? _plainName(key),
          percent: percent.toDouble(),
          resetsAt: switch (resets) {
            // Seconds, and a date this side of the year 5000: a larger one is
            // milliseconds sent for seconds, or nonsense, and DateTime throws.
            final num seconds when seconds.isFinite &&
                seconds > 0 &&
                seconds < 1e11 =>
              DateTime.fromMillisecondsSinceEpoch(
                (seconds * 1000).round(),
                isUtc: true,
              ),
            final String text => DateTime.tryParse(text)?.toUtc(),
            _ => null,
          },
        ),
      );
    }
    return windows.isEmpty ? null : ChatQuota(windows: windows, asOf: asOf);
  }

  /// The windows of a `rate_limit_event` of the stream: `unifiedWindows`, each
  /// `utilization` a fraction, with `resetsAt` in epoch seconds. A turn of the
  /// chat's own carries one for free.
  static ChatQuota? fromRateLimitEvent(
    Map<String, dynamic> event, {
    required DateTime asOf,
  }) {
    final info = event['rate_limit_info'];
    final windows = info is Map ? info['unifiedWindows'] : null;
    if (windows is! Map) return null;
    final read = fromJson({
      for (final entry in windows.entries)
        if (entry.value is Map && (entry.value as Map)['utilization'] is num)
          entry.key: {
            'used_percentage':
                ((entry.value as Map)['utilization'] as num) * 100,
            'resets_at': (entry.value as Map)['resetsAt'],
          },
    }, asOf: asOf);
    if (read == null) return null;
    // `status` is `allowed` or `allowed_warning` below the limit; anything
    // else, `rejected`, is a limit reached, lifting at the event's or the
    // rejected window's `resetsAt`. Written from the CLI's own wording; a
    // rejected event could not be produced to measure.
    DateTime? until;
    if (info is Map && info['status'] == 'rejected') {
      Object? at = info['resetsAt'];
      for (final w in windows.values) {
        if (w is Map && w['status'] == 'rejected' && w['resetsAt'] is num) {
          at = w['resetsAt'];
        }
      }
      if (at is num && at.isFinite && at > 0 && at < 1e11) {
        until = DateTime.fromMillisecondsSinceEpoch(
          (at * 1000).round(),
          isUtc: true,
        );
      }
    }
    return ChatQuota(windows: read.windows, asOf: asOf, reachedUntil: until);
  }

  /// The lines of `/usage` under `-p`, which Claude Code prints as text:
  /// `Current session: 65% used · resets Oct 2, 3:59pm (Asia/Bangkok)`,
  /// `Current week (all models): 28% used · resets …`, and whatever other
  /// limit it names — a monthly one among them, where it reports one. The
  /// reset is kept as printed, in the host's own time and zone, since the zone
  /// is a name and not an offset. Any other line is ignored, so a changed
  /// output costs the popup its numbers and nothing else.
  static ChatQuota? fromUsageText(String text, {required DateTime asOf}) {
    final line = RegExp(
      r'^\s*(Current [^:\n]{1,60}|[^:\n]{1,60}(?:month|week|session|day)[^:\n]{0,40}):\s*'
      r'(\d+(?:\.\d+)?)%\s*used(?:\s*[·•-]\s*resets\s+([^\n]{1,60}))?',
      caseSensitive: false,
      multiLine: true,
    );
    final windows = <QuotaWindow>[];
    for (final match in line.allMatches(text)) {
      final percent = double.tryParse(match.group(2)!);
      if (percent == null || !percent.isFinite) continue;
      // Host text: no control or escape reaches the screen.
      String clean(String text) =>
          text.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '').trim();
      final label = clean(match.group(1)!);
      final resets = match.group(3) == null ? null : clean(match.group(3)!);
      windows.add(
        QuotaWindow(
          label: label.isEmpty ? 'Limit' : label,
          percent: percent,
          resetsText: resets == null || resets.isEmpty ? null : resets,
        ),
      );
    }
    return windows.isEmpty ? null : ChatQuota(windows: windows, asOf: asOf);
  }

  /// A host's own key, made readable and kept short: `seven_day_x` as
  /// `Seven day x`. Drawn as text, never read.
  static String _plainName(String key) {
    final words = key.replaceAll(RegExp(r'[^A-Za-z0-9]+'), ' ').trim();
    final short = words.length > 24 ? words.substring(0, 24) : words;
    return short.isEmpty ? 'Limit' : short[0].toUpperCase() + short.substring(1);
  }
}

class ChatProgress {
  const ChatProgress({
    required this.started,
    required this.tokens,
    this.tool,
    this.waitingFor,
  });

  /// When the turn began: the transcript's own time on the line that
  /// started it, so a session picked up mid-turn shows how long it has
  /// really been at it. The host's clock, not this device's.
  final DateTime started;

  /// Output tokens of the turn's messages so far. A transcript gets a
  /// message's line only once the message is whole — measured on 2.1.286 —
  /// so this moves a message at a time, not a token at a time.
  final int tokens;

  /// The tool running now, if any.
  final ChatToolRun? tool;

  /// What the session waits for at its terminal — `permission prompt` — by
  /// what `claude agents` says of it; null while it is working.
  final String? waitingFor;

  /// Seconds as Claude Code's line writes them: `33s`, `2m 5s`, `1h 4m`.
  static String elapsed(Duration time) {
    final s = math.max(0, time.inSeconds);
    if (s < 60) return '${s}s';
    if (s < 3600) return '${s ~/ 60}m ${s % 60}s';
    return '${s ~/ 3600}h ${s % 3600 ~/ 60}m';
  }

  /// Tokens as Claude Code's line writes them: `87`, `1.4k`, `12k`.
  static String count(int tokens) {
    if (tokens < 1000) return '$tokens';
    final k = tokens / 1000;
    return '${k < 10 ? k.toStringAsFixed(1).replaceFirst('.0', '') : k.round()}k';
  }
}

/// A slash command run in the session, as its transcript records it, and
/// what it printed when it runs in the CLI rather than as a prompt.
class ChatCommand extends ChatEntry {
  ChatCommand(this.name, {this.args = ''});

  final String name;
  final String args;
  String? output;
}

/// A question Claude asked with the AskUserQuestion tool, in the transcript:
/// see [ChatAsk]. What it says is Claude's, so it is only ever drawn.
class ChatQuestion extends ChatEntry {
  ChatQuestion(this.ask);

  final ChatAsk ask;
}

/// Where a tool permission request of Agent mode stands.
enum PermissionState {
  /// Waiting for a decision from any device.
  pending,

  /// Allowed or denied from this device.
  allowed,
  denied,

  /// Another device answered first.
  answeredElsewhere,

  /// Claude withdrew it, or the agent restarted and no longer waits.
  withdrawn,
}

/// Claude wants to use a tool and waits for Allow or Deny, in an Agent mode
/// tab. Everything in it is Claude's own text and is only drawn. Which tool
/// and which input it was is exactly what an Allow sends back.
class ChatPermissionRequest extends ChatEntry {
  ChatPermissionRequest({
    required this.requestId,
    required this.tool,
    required this.input,
    this.toolUseId,
  });

  final String requestId;
  final String tool;
  final Map<String, dynamic> input;
  final String? toolUseId;

  PermissionState state = PermissionState.pending;

  /// The device that answered, when another did.
  String? answeredBy;

  bool get pending => state == PermissionState.pending;
}

/// One line of the session's checklist, as Claude Code's own view lists it:
/// from TaskCreate and TaskUpdate, or TodoWrite's whole list. Host text, so
/// it is drawn and never run.
class ChatTask {
  ChatTask({
    required this.id,
    required this.subject,
    this.activeForm,
    this.status = 'pending',
  });

  final String id;
  String subject;

  /// What it reads as while in progress — `Fixing the bug` for `Fix the bug`.
  String? activeForm;

  /// `pending`, `in_progress` or `completed`.
  String status;

  bool get done => status == 'completed';
  bool get inProgress => status == 'in_progress';

  /// What a row says: the active form while it is being done.
  String get label =>
      inProgress && (activeForm?.trim().isNotEmpty ?? false)
      ? activeForm!.trim()
      : subject.trim();
}

/// What Claude may do on the host without being asked.
///
/// Nothing here can prompt: a prompt needs an SDK host on the other end of
/// the pipe to answer it, which this is not, so anything that would ask is
/// refused and Claude says so in its reply. The mode is what decides
/// everything that does not ask.
enum ChatPermission {
  /// Asks before each edit or command; Claude Code's default mode.
  manual('default', 'Manual', 'Asks before each edit or command'),

  /// Edits files without asking.
  acceptEdits(
    'acceptEdits',
    'Accept edits',
    'Edits without asking; asks for commands',
  ),

  /// Reads and plans, changes nothing.
  plan('plan', 'Plan', 'Reads and plans; changes nothing'),

  /// Claude Code's classifier decides: safe actions run, risky ones ask.
  auto('auto', 'Auto', 'Safe actions run; risky ones ask'),

  /// Everything, including commands. For a host the user already trusts
  /// Claude on. Claude Code only allows it live in a process started with it,
  /// so picking it restarts Claude.
  bypass('bypassPermissions', 'Bypass', 'Runs everything without asking');

  const ChatPermission(this.flag, this.label, this.line);

  /// What `--permission-mode` and `set_permission_mode` are given: measured
  /// on 2.1.346, `default`, `acceptEdits`, `plan`, `auto` and
  /// `bypassPermissions`; `manual` is only the CLI flag's other spelling.
  final String flag;

  /// What the chip and the picker call it.
  final String label;

  /// The picker's line under it.
  final String line;

  /// The mode a `permissionMode` of Claude's own events names (the `init`
  /// event and `system`/`status`), null for one this app does not offer, so
  /// the chip never shows a name made up.
  static ChatPermission? reported(Object? mode) {
    for (final value in values) {
      if (value.flag == mode) return value;
    }
    return mode == 'manual' ? manual : null;
  }
}

/// One session `claude agents` knows about on the host: a background one
/// started with `--bg`, or an interactive one somebody is typing into.
///
/// Every field here is data from the host, and the name is free text the user
/// typed when they started it — so it is drawn, never run, and the only piece
/// that ever reaches a command is [sessionId], quoted like any other value.
///
/// The shape is what the CLI actually prints, which is not the same for every
/// row: an interactive session has no `id` and no `state`, and a session whose
/// process has gone has no `pid` and no `status`. So everything but the
/// session id is optional here, and [live] reads the one field that says
/// whether the process is still there.
class ClaudeAgent {
  const ClaudeAgent({
    required this.sessionId,
    required this.name,
    required this.cwd,
    required this.kind,
    this.id,
    this.status,
    this.state,
    this.pid,
    this.startedAt,
    this.waitingFor,
    this.pinned = false,
  });

  /// The transcript, and the only thing `--resume` takes.
  final String sessionId;

  /// The short id `claude attach` and `claude stop` take. Background only:
  /// an interactive session has none, which is why none can be attached.
  final String? id;

  final String name;
  final String cwd;

  /// `background`, `interactive`, or whatever a later CLI adds.
  final String kind;

  /// `idle` or `busy` while the process is there; absent once it has gone.
  final String? status;

  /// What a background session is doing, as the CLI puts it: measured
  /// `working` mid-turn, `done` waiting for its next message, `blocked` at a
  /// dialog. An interactive session has none.
  final String? state;

  /// Pinned in `claude agents` on the host. Only a background session can
  /// be: pins are kept by its short [id].
  final bool pinned;

  final int? pid;
  final DateTime? startedAt;

  /// What a session held at a dialog is waiting on, as the CLI puts it —
  /// measured `permission prompt` while a tool waits to be approved. Absent
  /// when nothing is being asked.
  final String? waitingFor;

  /// Whether it is held at a question of Claude's, not a tool to approve.
  /// Measured on 2.1.287: `waitingFor` reads `input needed` for the
  /// AskUserQuestion tool, and for a dialog a tool of its own puts up, and
  /// `permission prompt` for a tool waiting to be approved.
  bool get asking => waitingFor == 'input needed';

  /// What [waitingFor] says in words, for a sentence like "waiting for …":
  /// the CLI's `input needed` is a question waiting for its answer.
  static String? waitingWords(String? waitingFor) =>
      waitingFor == 'input needed' ? 'an answer' : waitingFor;

  String? get waitingText => waitingWords(waitingFor);

  /// Everything a row of the sessions list shows, as one string: two rows
  /// with the same signature draw the same.
  String get signature => [
    sessionId,
    id,
    name,
    cwd,
    kind,
    status,
    state,
    pinned,
    pid != null,
    startedAt?.millisecondsSinceEpoch,
    waitingFor,
  ].join('\u0000');

  /// Whether the process is still running. Measured against the CLI: a live
  /// session is the one that refuses `-p --resume`, and a finished one is the
  /// one that takes it.
  bool get live => pid != null;

  /// Running as far as the row says, with no pid to follow it by: a status,
  /// which a finished row has none of, or a state of a turn under way. A
  /// session just started with `--bg` was listed so on a user's host before
  /// its pid was, and a `--resume` of it is refused as running in the
  /// background.
  bool get liveWithoutPid =>
      pid == null &&
      !interactive &&
      (status != null || state == 'working' || state == 'blocked');

  bool get busy => status == 'busy';

  /// Whether somebody is typing into this one at a terminal.
  bool get interactive => kind == 'interactive';

  /// One row of `claude agents --json`, or null when it carries no session to
  /// resume — a row from a newer CLI that means nothing here is left out
  /// rather than drawn half empty.
  static ClaudeAgent? fromJson(Object? row, {Set<String> pins = const {}}) {
    if (row is! Map<String, dynamic>) return null;
    final sessionId = row['sessionId'];
    if (sessionId is! String || sessionId.isEmpty) return null;
    final started = row['startedAt'];
    return ClaudeAgent(
      sessionId: sessionId,
      id: row['id'] is String ? row['id'] as String : null,
      name: row['name'] is String && (row['name'] as String).trim().isNotEmpty
          ? (row['name'] as String).trim()
          : sessionId,
      cwd: row['cwd'] is String ? row['cwd'] as String : '',
      kind: row['kind'] is String ? row['kind'] as String : 'background',
      status: row['status'] is String ? row['status'] as String : null,
      state: row['state'] is String ? row['state'] as String : null,
      pid: row['pid'] is int ? row['pid'] as int : null,
      startedAt: started is int && started > 0
          ? DateTime.fromMillisecondsSinceEpoch(started)
          : null,
      waitingFor: row['waitingFor'] is String
          ? row['waitingFor'] as String
          : null,
      pinned: row['id'] is String && pins.contains(row['id']),
    );
  }
}

/// A conversation with Claude Code running on the host, driven over one
/// command channel on the session's own SSH connection.
///
/// `claude -p` with JSON in and JSON out is the same doorway the VS Code
/// plugin uses: one long-lived process, a JSON line per message in, a JSON
/// line per event out, and the whole conversation in the process rather than
/// here — so nothing has to be replayed, and a turn's tool calls arrive as
/// they happen instead of as terminal drawing to be unpicked.
class ClaudeChat extends ChangeNotifier {
  ClaudeChat({
    required this.open,
    this.openTerminal,
    this.cwd,
    this.deliveryTimeout = const Duration(seconds: 30),
    this.dropGrace = const Duration(seconds: 10),
    this.chipTimeout = const Duration(seconds: 15),
    this.hostKey,
    this.outbox,
    this.backoff = outboxBackoff,
    this.askKeys = dialogKeys,
    this.connected,
    this.listingTimeout = const Duration(seconds: 10),
    this.startLook = const Duration(seconds: 1),
  }) : _parent = null,
       _sub = null,
       _subRunning = null;

  /// A read-only view of [agent], one of the sub-agents of [parent]'s session:
  /// its transcript read as a conversation through the same replay, with
  /// earlier turns on demand, and read again every few seconds while
  /// [isRunning] says it is, so it is live while it works and complete once it
  /// is done. Nothing is typed into a sub-agent from here.
  ClaudeChat.subAgent({
    required this.open,
    required ClaudeChat parent,
    required SubAgent agent,
    required bool Function() isRunning,
  }) : openTerminal = null,
       cwd = null,
       dropGrace = const Duration(seconds: 10),
       deliveryTimeout = const Duration(seconds: 30),
       chipTimeout = const Duration(seconds: 15),
       hostKey = null,
       outbox = null,
       backoff = outboxBackoff,
       askKeys = dialogKeys,
       connected = null,
       listingTimeout = const Duration(seconds: 10),
       startLook = const Duration(seconds: 1),
       // ignore: prefer_initializing_formals
       _parent = parent,
       _sub = agent,
       _subRunning = isRunning {
    _composing = false;
    _generation = parent._top._shown;
  }

  final ClaudeChat? _parent;
  final SubAgent? _sub;
  final bool Function()? _subRunning;

  /// The session's generation when this view was opened: [_shown], which goes
  /// up whenever what the session shows is thrown away — a new chat, another
  /// session picked, a reconnect picking it up again.
  late final int _generation;

  /// Whether the session this view was opened over has been replaced, so that
  /// the tool_use it came from is no longer in what is shown and nothing will
  /// say when its sub-agent ends.
  bool get subReplaced => _sub != null && _top._shown != _generation;

  /// The sub-agent this chat shows, or null for a session's own.
  SubAgent? get subAgent => _sub;

  /// The session at the top of any chain of sub-agent views.
  ClaudeChat get _top => _parent?._top ?? this;

  /// What names the host's account, so chats on one host share what is known of
  /// its plan usage and ask for it once a minute between them. Without one a
  /// chat keeps its own.
  final String? hostKey;

  /// Where every message sent from here is kept until the session records it.
  /// Without one, or without a [hostKey] to file it under, messages go as
  /// they always did and nothing is kept.
  final OutboxStore? outbox;

  /// How a picture is put on the host, for a message the outbox sends again
  /// on its own, which has no page call to bring one. Set by the page.
  PictureUpload? defaultUpload;

  /// How long to wait before automatic retry number n, null once spent;
  /// a test shortens it.
  final Duration? Function(int attempt) backoff;

  /// The keys that answer a question in a session's own dialog, for
  /// [answerAtTerminal]: [dialogKeys], which a test replaces.
  final List<AskStep>? Function(ChatAsk ask, List<AskPick> picks) askKeys;

  /// Whether the connection to the host is up, as the session says it. While
  /// it is not, a message that waits for the connection is not given up on:
  /// the waiting does not use the retry steps, and the retry comes the
  /// moment the connection is back. Null where the chat cannot know.
  final bool Function()? connected;

  /// How long a picture pasted into a session's input line has to become
  /// its `[Image #N]` before the text after it is typed. Measured on
  /// 2.1.286: Claude Code puts the chip in only once it has read the file —
  /// 2 s for an 8 MB picture — and wherever the cursor is by then, so text
  /// typed sooner lands before it.
  ///
  /// ponytail: past it the rest is typed anyway, and the picture lands at
  /// the end of the message rather than its place in it.
  final Duration chipTimeout;

  /// Starts a command on the host with a terminal of its own — what typing
  /// into a running session goes through, since `claude attach` will not run
  /// without one. Null where the connection cannot give one.
  final Future<CommandChannel> Function(String command)? openTerminal;

  /// How long a message typed into a watched session has, first for the
  /// session to come up to type into and then for it to record the message,
  /// before the chat says it did not arrive.
  final Duration deliveryTimeout;

  /// How long [agents] waits for the host's listing, opening and reading
  /// together, before it gives up.
  final Duration listingTimeout;

  /// How long a new chat waits between looks at `claude agents` for the
  /// session its `--bg` started to be listed with a process to follow.
  final Duration startLook;

  /// Starts a command on the host and hands back its pipes — the session's
  /// own [ChannelCapable.open], looked up at the moment it is called so a
  /// restart after a reconnect goes down the new connection.
  final Future<CommandChannel> Function(String command) open;

  /// Where Claude runs on the host — the host's file-tree root, so the files
  /// it reads are the ones the drawer shows. Null starts it in the login
  /// directory.
  final String? cwd;

  String? _folder;

  /// The directory the session being continued was written under.
  String? _sessionCwd;

  /// Where a new chat's `claude --bg` starts: the folder chosen for it, else
  /// the host's file-tree root.
  String? get startFolder => _folder ?? cwd;

  /// Why [folder] cannot be a start folder, or null. Absolute, and no
  /// control character, which a shell would act on even quoted.
  static String? folderProblem(String folder) {
    final path = folder.trim();
    if (path.isEmpty) return 'Type or pick a folder.';
    if (RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(path)) {
      return 'A folder name with a control character is not used.';
    }
    if (!path.startsWith('/')) return 'Use a full path, starting with /.';
    return null;
  }

  /// Makes [folder] where the next new chat starts. Null when taken, else
  /// why not, and nothing changes.
  String? startIn(String folder) {
    final problem = folderProblem(folder);
    if (problem != null) return problem;
    final path = folder.trim();
    _folder = path.length > 1 ? path.replaceFirst(RegExp(r'/+$'), '') : path;
    notifyListeners();
    return null;
  }

  /// The model alias picked for what this chat starts, or null for the host's
  /// own default. Kept across [restart], which would otherwise start Claude on
  /// the default again.
  String? _alias;

  /// The session's model as it last reported: a full id from the init event or
  /// a message, or the alias a `set_model` just took.
  String? _model;
  final _modelAsks = <String, String>{};
  int _modelRequests = 0;

  /// The model's short name for the picker (`Opus 5.5`), null when unknown.
  String? get modelName =>
      ChatModel.shortName(_model ?? (_watching == null ? _alias : null));

  /// The model's full id as Claude last reported it, null when what is known
  /// is only an alias just picked: the next reply names the id.
  String? get modelId {
    final m = _model;
    if (m == null) return _context?.model;
    return m.startsWith('claude-') ? m : null;
  }

  /// The alias to mark as chosen: the one picked, else none. For a watched
  /// session, the one its last `/model` set.
  String? get modelAlias =>
      _watching == null ? _alias : ChatModel.known(_model);

  /// A pick is applied for a new chat before its first message, for this
  /// chat's own Claude, and for a watched session chat can type into; one
  /// that is read-only from here takes none.
  bool get canPickModel => _watching == null || _readOnly == null;

  /// Why the model cannot be changed from here, for a hint.
  static const modelReadOnlyHint =
      'Read-only from here: change its model in its own terminal with /model.';

  /// Picks [alias] (see [ChatModel.choices]). A chat of this app's own
  /// switches at once with `set_model`, which takes effect on its next
  /// message, measured; a new chat starts with it, and a restart keeps it.
  /// A watched session is sent `/model <alias>` as a message is, which the
  /// CLI applies without a dialog when it is given an alias — measured on
  /// 2.1.287, `Set model to …` — and the chip follows from its record.
  Future<void> setModel(String alias) async {
    final known = ChatModel.known(alias);
    if (known == null || !canPickModel || modelStarting) return;
    if (_watching != null) return send('/model $known');
    if (!_composing && _ready && _channel != null) {
      // Taken as the chat's own only once the CLI accepts it: a refused or
      // unwritten pick must not be what the next start passes.
      final id = 'sshbox-model-${++_modelRequests}';
      _modelAsks[id] = known;
      final sent = _write({
        'type': 'control_request',
        'request_id': id,
        'request': {
          'subtype': 'set_model',
          if (known != ChatModel.defaultAlias) 'model': known,
        },
      });
      if (!sent) {
        _modelAsks.remove(id);
        _say(
          ChatNotice(
            'The model was not changed: Claude is not running.',
            failed: true,
          ),
        );
        return;
      }
    } else {
      _alias = known == ChatModel.defaultAlias ? null : known;
      _model = null;
    }
    notifyListeners();
  }

  /// The effort level picked for what this chat starts, or null for the
  /// host's own default; kept across [restart] as [_alias] is.
  String? _effort;

  /// A watched session's level as its last `/effort` reported it, or null
  /// when nothing said: [ChatEffort.defaultLabel] after `/effort auto`.
  String? _watchedEffort;
  final _effortAsks = <String, String?>{};
  int _effortRequests = 0;

  /// The level to show and to mark as chosen, null when not known or none
  /// was picked.
  String? get effort {
    final level = _watching == null
        ? _effort ?? _appliedEffort
        : _watchedEffort;
    return level == ChatEffort.defaultLabel ? null : level;
  }

  /// Taken where a model pick is taken, for the same reasons.
  bool get canPickEffort => canPickModel;

  /// Why effort cannot be changed from here, for a hint.
  static const effortReadOnlyHint =
      'Read-only from here: change its effort in its own terminal with /effort.';

  /// What a pick for a watched session also does. Read from the 2.1.287
  /// binary, not measured: an interactive session's `/effort <level>` saves
  /// the level as the host's default for new sessions ("saved as your default
  /// for new sessions"), where `-p`, measured, keeps it to the session.
  static const effortDefaultNotice =
      'Claude Code also keeps this as the default for new sessions on this '
      'host, as /effort typed at its terminal does.';

  /// The chip's hint: for a session watched live, what a pick also does.
  String? get effortHint => _watching != null && canPickEffort
      ? 'Typed as /effort into the session. $effortDefaultNotice'
      : null;

  /// A `/effort` was typed from here, so the record of it is followed by
  /// [effortDefaultNotice] once; one typed at the terminal, or read back
  /// from history, is not.
  bool _effortTyped = false;

  /// Picks [level], one of [ChatEffort.levels], or null for the default. A
  /// chat of this app's own changes it at once with `apply_flag_settings`
  /// (see [ChatEffort]); a new chat starts with `--effort`, and a restart
  /// keeps it. A watched session is sent `/effort <level>`, or `/effort auto`
  /// for the default, as a message is, and the chip follows its record.
  Future<void> setEffort(String? level) async {
    final known = ChatEffort.known(level);
    if ((level != null && known == null) || !canPickEffort || modelStarting) {
      return;
    }
    if (_watching != null) {
      _effortTyped = true;
      return send('/effort ${known ?? 'auto'}');
    }
    if (!_composing && _ready && _channel != null) {
      // Taken only once the CLI accepts it, as a model pick is.
      final id = 'sshbox-effort-${++_effortRequests}';
      _effortAsks[id] = known;
      final sent = _write({
        'type': 'control_request',
        'request_id': id,
        'request': {
          'subtype': 'apply_flag_settings',
          'settings': {'effortLevel': known},
        },
      });
      if (!sent) {
        _effortAsks.remove(id);
        _say(
          ChatNotice(
            'The effort was not changed: Claude is not running.',
            failed: true,
          ),
        );
        return;
      }
    } else {
      _effort = known;
    }
    notifyListeners();
  }

  /// Claude is on its way up: a pick now would apply only at the next start,
  /// so the picker waits.
  bool get modelStarting =>
      _watching == null && (_composing ? _busy : _starting);

  /// Set by [reviseLast] until the forked session reports itself: where in the
  /// old one the next start resumes.
  String? _resumeAt;
  bool _fork = false;

  /// The user's newest message in this view.
  ChatSaid? get lastMine =>
      _entries.whereType<ChatSaid>().where((said) => said.mine).lastOrNull;

  /// The uuid of the transcript row before the user's last prompt, which is
  /// where `--resume-session-at` cuts: the row's `parentUuid`. Null unless the
  /// last real prompt in [transcript] (the host's answer to [historyCommand])
  /// says [text], so a revision never cuts at a prompt it did not mean.
  static String? revisionPoint(String transcript, String text) {
    String? parent;
    String? said;
    for (final line in const LineSplitter().convert(transcript)) {
      if (!line.startsWith('{')) continue;
      final Object? row;
      try {
        row = jsonDecode(line);
      } catch (_) {
        continue;
      }
      if (row is! Map || row['type'] != 'user' || row['isSidechain'] == true) {
        continue;
      }
      final content = (row['message'] as Map?)?['content'];
      final String? words = content is String
          ? content
          : content is List && !content.any((b) => b is Map && b['type'] == 'tool_result')
          ? content.whereType<Map>().map((b) => b['text']).whereType<String>().join()
          : null;
      if (words == null || words.trim().isEmpty) continue;
      said = words.trim();
      parent = row['parentUuid'] as String?;
    }
    return said == text.trim() && parent != null && _uuid.hasMatch(parent)
        ? parent
        : null;
  }

  /// Goes back to just before the user's last message and returns its text
  /// for the box, or null, saying why in the chat. A fork: Claude restarts on
  /// `--resume ID --resume-session-at ROW --fork-session`, ROW being the
  /// transcript row before the prompt, measured on 2.1.287, so the earlier branch stays on the
  /// host, in the sessions list, untouched. Files the old turn changed are
  /// not put back: the CLI's rewind needs file checkpointing, which `-p` has
  /// off ("File rewinding is not enabled").
  ///
  /// Only this chat's own Claude. A session on the host is revised at its own
  /// terminal, which this never types into blind.
  Future<String?> reviseLast() async {
    if (_revising) return null;
    final said = lastMine;
    if (said == null) return null;
    String? no(String why) {
      _say(ChatNotice(why));
      return null;
    }

    if (_watching != null) {
      // Held here, nothing typed: it goes back into the box and is gone.
      final held = _held.lastOrNull;
      if (held != null) {
        _held.remove(held);
        _entries.remove(held.said);
        if (_held.isEmpty) {
          _holdTimer?.cancel();
          _holdTimer = null;
        }
        notifyListeners();
        return held.said.text;
      }
      return no(
        'A session running on the host is revised at its own terminal: press '
        'Esc Esc there. This chat does not type that for you.',
      );
    }
    final id = _sessionId;
    if (id == null || _composing || !_ready) {
      return no('There is no conversation of this chat to go back in yet.');
    }
    if (_busy) {
      return no('Claude is answering. Edit the message once it has finished.');
    }
    if (said.pictures.isNotEmpty) {
      return no('A message with pictures cannot be revised from here.');
    }
    // Nothing is sent while the transcript is read and the chat restarted:
    // a message sent then would go to the process about to be replaced.
    _revising = true;
    notifyListeners();
    try {
      final target = _target;
      final String point;
      try {
        final read = utf8.decode(
          await _readAll(historyCommand(id), const Duration(seconds: 30)),
          allowMalformed: true,
        );
        final found = revisionPoint(read, said.text);
        if (found == null) {
          return no('That message is not in the session’s transcript yet.');
        }
        point = found;
      } catch (error) {
        return no('Could not read the session to go back in it: $error');
      }
      // The read was a wait: what it was about may have changed meanwhile.
      if (_disposed) return null;
      if (!_current(target) ||
          _busy ||
          !_ready ||
          lastMine != said ||
          _watching != null) {
        return no(
          'The chat changed while the session was read, so nothing was '
          'undone. Press ↑ again.',
        );
      }
      final at = _entries.indexOf(said);
      if (at < 0) return null;
      await _stop();
      _entries.removeRange(at, _entries.length);
      _modelAsks.clear();
      _resumeAt = point;
      _fork = true;
      _busy = false;
      _ended = false;
      await start();
      if (!_ready) {
        // Not a fork that is running: nothing to say it went back, and a
        // later start must not fork by surprise.
        _resumeAt = null;
        _fork = false;
        return no(
          'Could not go back: Claude did not start on the earlier point. '
          'Restart it from the menu beside the box.',
        );
      }
      _say(
        ChatNotice(
          'Went back to before that message. The earlier branch stays in the '
          'sessions list. Files the old turn changed are not put back.',
        ),
      );
      return said.text;
    } finally {
      _revising = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Set while [reviseLast] reads the transcript and restarts: a second ↑ is
  /// ignored, and nothing can be sent (see [unsendable]).
  bool _revising = false;

  ChatPermission _permission = ChatPermission.acceptEdits;

  /// What Claude may do without being asked. A chat of this app's own changes
  /// it live with `set_permission_mode` (see [setPermission]); bypass is fixed
  /// when the process starts, so it goes through [restart].
  ChatPermission get permission => _permission;

  final _modeAsks = <String, ChatPermission>{};
  int _modeRequests = 0;

  /// Why the mode cannot be changed from here, for a hint.
  static const permissionReadOnlyHint =
      'Read-only from here: change its mode in its own terminal with '
      'Shift+Tab.';

  /// A mode pick is taken for a new chat before its first message, for this
  /// chat's own Claude, and by a restart; a session watched on the host runs
  /// in a process of its own that chat cannot send a mode to.
  bool get canPickPermission => _watching == null;

  /// Picks [mode]. A chat of this app's own switches live with
  /// `set_permission_mode`, measured on 2.1.346 to answer `{mode}` and to be
  /// followed by a `system`/`status` event carrying `permissionMode`; it
  /// refuses `bypassPermissions` in a process not started with it
  /// (`bypass_not_launched`), so bypass restarts Claude with `--resume`, as
  /// does a pick the live request refused (see the notice's wording).
  Future<void> setPermission(ChatPermission mode) async {
    if (!canPickPermission || mode == _permission) return;
    final live = !_composing && _ready && _channel != null && !modelStarting;
    if (!live || mode == ChatPermission.bypass) {
      return restart(permission: mode);
    }
    final id = 'sshbox-mode-${++_modeRequests}';
    _modeAsks[id] = mode;
    final sent = _write({
      'type': 'control_request',
      'request_id': id,
      'request': {'subtype': 'set_permission_mode', 'mode': mode.flag},
    });
    if (!sent) {
      _modeAsks.remove(id);
      _say(
        ChatNotice(
          'The mode was not changed: Claude is not running.',
          failed: true,
        ),
      );
    }
  }

  /// What the session has cost, as `result.total_cost_usd` last reported it;
  /// null until a result says.
  double? get costUsd => _costUsd;
  double? _costUsd;

  /// Tokens this process has taken in and given out over its turns, summed
  /// from each `result.usage` (new, cache-written and cache-read input apart
  /// from output). Null until a result says.
  int? get tokensIn => _tokensIn;
  int? get tokensOut => _tokensOut;
  int? _tokensIn;
  int? _tokensOut;

  /// The effort Claude reports it applies, read once the process is up with
  /// `get_settings` (`applied.effort`, measured on 2.1.346): what the chip
  /// shows when nothing was picked.
  String? _appliedEffort;
  String? _settingsAsk;
  int _settingsRequests = 0;

  bool _settingsProbed = false;

  /// Asks this chat's own Claude, once for each process, which effort it
  /// applies: when the details are first opened, so a process is not written
  /// to for a chip nobody looks into. A session watched, or not yet running,
  /// is not asked.
  void probeSettings() {
    if (_settingsProbed || _watching != null || !_ready || _channel == null) {
      return;
    }
    _settingsProbed = true;
    _askSettings();
  }

  /// Asks the session which effort it applies.
  void _askSettings() {
    final id = 'sshbox-settings-${++_settingsRequests}';
    _settingsAsk = id;
    if (!_write({
      'type': 'control_request',
      'request_id': id,
      'request': {'subtype': 'get_settings'},
    })) {
      _settingsAsk = null;
    }
  }

  /// Sends `/compact`: Claude Code summarises the conversation to free the
  /// window. For a session watched live it is typed into that session, as a
  /// message is.
  Future<void> compact() => send('/compact');

  /// Whether `/compact` can be sent now: to this chat's own Claude between
  /// its turns, or to a watched session chat can type into.
  bool get canCompact =>
      _watching != null ? _readOnly == null : (_ready && !busy);

  /// Not final: [loadEarlier] draws an earlier part into a list of its own,
  /// through the same handlers, before it goes in above.
  List<ChatEntry> _entries = [];

  List<ChatEntry> get entries => List.unmodifiable(_entries);

  /// How many of [entries], from the first, [loadEarlier] put there: drawn
  /// above where the chat opened, so the page can grow them upwards without
  /// moving what is on screen.
  int _earlier = 0;

  int get earlier => _earlier;

  /// Where what is shown of the transcript starts, in bytes: everything
  /// before it is only on the host. Zero when the start has been reached,
  /// or the whole transcript was read at once.
  int _shownFrom = 0;

  /// True while the bytes just before [_shownFrom] belong to one event too
  /// large to show, whose start is further back still.
  bool _skipping = false;

  /// How much of the transcript this chat has read, against
  /// [transcriptBudget].
  int _read = 0;

  bool _loadingEarlier = false;

  bool get loadingEarlier => _loadingEarlier;

  /// Whether the transcript goes back further than what is shown.
  bool get hasEarlier => _shownFrom > 0;

  /// Whether [loadEarlier] may read more of it.
  bool get canLoadEarlier => hasEarlier && _read < transcriptBudget;

  /// Tool results read before the part of the transcript holding their
  /// call, by `tool_use_id`: filled in when [loadEarlier] reaches the call,
  /// rather than the call opening to nothing.
  final Map<String, ({String result, bool failed})> _orphans = {};

  /// The questions Claude asked, by the tool call that asked.
  final Map<String, ChatAsk> _asks = {};

  /// The structured answer of a question read before its call was, as with
  /// [_orphans], for when [loadEarlier] reaches the call.
  final Map<String, Object?> _orphanAnswers = {};

  /// Bumped whenever what is shown is thrown away, so an earlier part still
  /// on its way for the old session is dropped rather than drawn into the new.
  int _shown = 0;

  CommandChannel? _channel;
  StreamSubscription<String>? _lines;

  /// Claude's own id for this conversation, from its first event. What a
  /// restart resumes, so changing the permission mode, or coming back after
  /// the connection dropped, keeps everything said so far.
  String? _sessionId;

  String? get sessionId => _sessionId;

  /// The session this chat was picked up from, for the list of sessions to
  /// mark as the one showing.
  String? _pickedFrom;

  String? get pickedFrom => _pickedFrom;

  /// The highest `[Image #N]` the conversation has given out, as far as this
  /// chat has seen: Claude Code numbers pictures through a whole session, not
  /// a message — measured on 2.1.286, a second message's two came in as
  /// `[Image #2]` and `[Image #3]` — and records the numbers it gave each
  /// message as `imagePasteIds`.
  int _pictures = 0;

  /// What Claude will call the next picture sent.
  ///
  /// ponytail: a picture from before the part of the transcript read is not
  /// counted, so the numbers shown can run behind Claude's; the message still
  /// goes, Claude numbering its own chips, and is still recognised.
  int get nextPicture => _pictures + 1;

  /// The running session this chat is watching live, or null. While it is
  /// set there is no Claude of this chat's own: what shows is what that
  /// session writes, followed from its transcript as it writes it.
  ClaudeAgent? _watching;

  ClaudeAgent? get watching => _watching;

  /// A session the host lists as running with no process to follow: neither
  /// watched, there being no pid to follow it by, nor resumed, since the CLI
  /// refuses `--resume` on a live session. [restart] looks for it afresh.
  ClaudeAgent? _heldLive;

  ClaudeAgent? get heldLive => _heldLive;

  /// Why the session being watched cannot be typed into from here, or null
  /// when it can: an interactive one the tmux the tabs use holds no pane of
  /// — see [paneCommand].
  String? _readOnly;

  String? get readOnly => _watching == null ? null : _readOnly;

  CommandChannel? _follower;
  StreamSubscription<String>? _followed;

  /// Set when the follow says the session's process has gone, as against the
  /// channel simply ending with the connection.
  bool _sessionGone = false;

  /// True while this chat has no conversation of its own yet: what is sent
  /// next starts one, as a background session on the host. Where a new tab
  /// starts, and where [newChat] goes back to.
  bool _composing = true;

  bool get composing => _composing;

  bool _starting = false;
  bool _ready = false;
  bool _busy = false;
  bool _ended = false;

  /// True from the moment a message is sent until Claude's turn ends, which
  /// is what the send button and the spinner follow.
  bool get busy => _busy;

  /// True once the process is up and a message may be sent.
  bool get ready => _ready;

  /// True once the process has gone: the host said Claude is not installed,
  /// it crashed, or the connection went.
  bool get ended => _ended;

  /// The tool calls still waiting for their result, by `tool_use_id`. Not
  /// final, for the same reason as [_entries].
  Map<String, ChatToolRun> _running = {};

  /// The session's checklist, in the order its tasks were made, by task id.
  /// Rebuilt from the transcript, which holds every TaskCreate, TaskUpdate and
  /// TodoWrite — measured on 2.1.286: a TaskCreate carries no id, which only
  /// its result gives (`Task #14 created successfully…`), so the call waits in
  /// [_parked] for it. A task made before the part of the transcript read is
  /// not known, and a TaskUpdate naming it is dropped.
  final Map<String, ChatTask> _tasks = {};

  /// Task calls waiting for their result, by `tool_use_id`: Claude Code's own
  /// view changes only when the tool succeeded, so nothing is applied before
  /// its result says so.
  final Map<String, ({String name, Map<String, dynamic> input})> _parked = {};

  /// The tasks still to do or being done, for the list under the working
  /// line, in order. Completed ones are only counted, by [tasksDone].
  List<ChatTask> get openTasks => [
    for (final task in _tasks.values)
      if (!task.done) task,
  ];

  int get tasksDone => _tasks.values.where((task) => task.done).length;

  /// Every task the session has, for the header Claude Code's view puts over
  /// its list: `19 tasks (11 done, 3 in progress, 5 open)`.
  int get tasksTotal => _tasks.length;
  int get tasksInProgress => _tasks.values.where((task) => task.inProgress).length;
  int get tasksPending =>
      _tasks.values.where((task) => !task.done && !task.inProgress).length;

  /// How much of the session's task store is read: this many files, this many
  /// bytes of each, this many in all. A task is a few hundred bytes; a session
  /// with thousands is not one to hand over whole.
  static const taskFiles = 300;
  static const taskFileBytes = 16 * 1024;
  static const taskTotalBytes = 1024 * 1024;

  /// What the host runs to hand over the session's own task store,
  /// `${CLAUDE_CONFIG_DIR:-~/.claude}/tasks/<sessionId>/<N>.json` — the whole
  /// list as it is, where the transcript read holds only its last 512 KB and
  /// so misses every task a long session made early. One line a task, its
  /// JSON with the line breaks between its tokens taken out.
  ///
  /// The id is quoted as [historyCommand] quotes it, and only a file named by
  /// digits is read, so nothing from the host reaches a command.
  static String tasksCommand(String sessionId) =>
      'sh -c '
      '${_shellQuote(r'd="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/tasks"; '
          'd="\$d"/${_shellQuote(sessionId)}; '
          r'[ -d "$d" ] || exit 0; '
          r'ls "$d" 2>/dev/null | grep "^[0-9][0-9]*\.json\$" '
          '| head -n $taskFiles | while read n; do '
          'head -c $taskFileBytes "\$d/\$n" | tr "\n" " "; echo; '
          'done | head -c $taskTotalBytes')}';

  /// The tasks in what [tasksCommand] printed, by number. A line that is not a
  /// task as Claude Code writes one — an id that is digits, a subject, a status
  /// of pending, in_progress or completed — is left out, and anything else in
  /// it is not read.
  @visibleForTesting
  static List<ChatTask> tasksFrom(String output) {
    final tasks = <ChatTask>[];
    for (final line in const LineSplitter().convert(output)) {
      final Object? json;
      try {
        json = jsonDecode(line);
      } catch (_) {
        continue;
      }
      if (json is! Map) continue;
      final id = json['id'];
      final subject = json['subject'];
      final status = json['status'];
      if (id is! String ||
          // Digits, and few enough to be a number: the sort parses it.
          !RegExp(r'^\d{1,9}$').hasMatch(id) ||
          subject is! String ||
          !const {'pending', 'in_progress', 'completed'}.contains(status)) {
        continue;
      }
      // Host text: no control or escape reaches the screen, as in a message.
      String clean(String text) =>
          text.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '').trim();
      tasks.add(
        ChatTask(
          id: id,
          subject: clean(subject),
          activeForm: json['activeForm'] is String
              ? clean(json['activeForm'] as String)
              : null,
          status: status as String,
        ),
      );
    }
    return tasks..sort((a, b) => int.parse(a.id).compareTo(int.parse(b.id)));
  }

  void _wantTasks() {
    if (!_replayingHistory) unawaited(_readTasks());
  }

  bool _readingTasks = false;
  bool _rereadTasks = false;

  /// True while a transcript is being replayed: its task calls and results are
  /// not each a reason to read the store, which is read once after.
  bool _replayingHistory = false;

  /// Reads the session's task store, in place of what the transcript made of
  /// it. Asked when a session is opened and again whenever a TaskCreate or
  /// TaskUpdate result arrives — the transcript is the trigger, not the
  /// source. One read at a time: one asked for during another is made when it
  /// ends. A store that is not there, or empty, leaves what the transcript
  /// made of the list, which is what a TodoWrite session has.
  Future<void> _readTasks() async {
    final id = _sessionId;
    if (id == null || !_sessionIdShape.hasMatch(id)) return;
    if (_readingTasks) {
      _rereadTasks = true;
      return;
    }
    _readingTasks = true;
    final shown = _shown;
    try {
      do {
        _rereadTasks = false;
        final String output;
        try {
          output = utf8.decode(
            await _readAll(tasksCommand(id), const Duration(seconds: 15)),
            allowMalformed: true,
          );
        } catch (_) {
          // No connection, or a host that would not: the list as it was.
          return;
        }
        // Another session picked meanwhile: this one's tasks are not its.
        if (shown != _shown) return;
        final read = tasksFrom(output);
        if (read.isNotEmpty) {
          _tasks
            ..clear()
            ..addEntries([for (final task in read) MapEntry(task.id, task)]);
          notifyListeners();
        }
      } while (_rereadTasks);
    } finally {
      _readingTasks = false;
    }
  }

  void _noteTaskCall(String name, Map<String, dynamic> input, String id) {
    if (_pastOnly || !const {'TaskCreate', 'TaskUpdate', 'TodoWrite'}.contains(name)) {
      return;
    }
    _parked[id] = (name: name, input: input);
  }

  /// A tool result: the one that lets a parked task call take effect, and, for
  /// a TaskCreate, tells it its id.
  void _noteTaskResult(Object? toolUseId, String result, bool failed) {
    final call = _parked.remove(toolUseId);
    if (call == null || failed || _pastOnly) return;
    final input = call.input;
    String? text(String key) => input[key] is String ? input[key] as String : null;
    switch (call.name) {
      case 'TaskCreate':
        final subject = text('subject');
        final id = RegExp(r'^Task #(\d+) created').firstMatch(result)?.group(1);
        if (subject == null || id == null) return;
        _tasks[id] = ChatTask(
          id: id,
          subject: subject,
          activeForm: text('activeForm'),
        );
        _wantTasks();
      case 'TaskUpdate':
        // A reason to read the store even for a task not known yet.
        _wantTasks();
        final task = _tasks[text('taskId')];
        if (task == null) return;
        switch (text('status')) {
          case 'deleted':
            _tasks.remove(task.id);
            return;
          case final status? when const {
            'pending',
            'in_progress',
            'completed',
          }.contains(status):
            task.status = status;
        }
        task.subject = text('subject') ?? task.subject;
        task.activeForm = text('activeForm') ?? task.activeForm;
      case 'TodoWrite':
        final todos = input['todos'];
        if (todos is! List) return;
        // The whole list every time.
        _tasks.clear();
        for (final (i, todo) in todos.indexed) {
          if (todo is! Map || todo['content'] is! String) continue;
          _tasks['todo-$i'] = ChatTask(
            id: 'todo-$i',
            subject: todo['content'] as String,
            activeForm: todo['activeForm'] is String
                ? todo['activeForm'] as String
                : null,
            status: const {'pending', 'in_progress', 'completed'}.contains(
                  todo['status'],
                )
                ? todo['status'] as String
                : 'pending',
          );
        }
    }
  }

  /// When the turn in flight began, or null between turns.
  DateTime? _turnStart;

  /// Output tokens of the turn in flight, by message id: every content block
  /// of a message gets a transcript line of its own, each repeating the
  /// message's whole usage, so a message is counted once.
  final Map<String, int> _turnTokens = {};

  /// What the watched session waits for, from the listing: see [checkState].
  String? _waitingFor;

  /// Set while [loadEarlier] replays older turns, which are history and say
  /// nothing about the turn in flight.
  bool _pastOnly = false;

  /// The turn in flight, or null when there is none — idle, or not begun.
  ChatProgress? get progress {
    final started = _turnStart;
    if (started == null) return null;
    return ChatProgress(
      started: started,
      tokens: _turnTokens.values.fold(0, (sum, n) => sum + n),
      tool: _running.values.lastOrNull,
      waitingFor: _watching == null ? null : _waitingFor,
    );
  }

  void _startTurn(Object? timestamp) {
    if (_pastOnly || _turnStart != null) return;
    _turnStart =
        (timestamp is String ? DateTime.tryParse(timestamp) : null) ??
        chatNow();
    _turnTokens.clear();
    // What the last turn waited for, or was seen idle after, is not this
    // one's.
    _waitingFor = null;
    _seenIdle = false;
  }

  /// Tools refused this turn that the user has been told about once.
  final Set<String> _refused = {};

  void _endTurn() {
    if (_pastOnly) return;
    _dropped.clear();
    _refused.clear();
    _turnStart = null;
    _turnTokens.clear();
    _waitingFor = null;
    _seenIdle = false;
  }

  /// What an assistant line says of the turn: its tokens, and whether it is
  /// the turn's last message. A line read with no turn open — the history cut
  /// into one — opens it at its own time, the nearest there is.
  /// The sub-agents of the session, by the tool_use that started each, read from
  /// the host: a row of the conversation with an Agent or Task call looks its
  /// sub-agent up here. Shared by the views of a chain, which all sit in one
  /// folder.
  Map<String, SubAgent> get subAgents => _top._subAgents;
  final Map<String, SubAgent> _subAgents = {};

  /// The sub-agent started by [toolUseId], once the host has told.
  SubAgent? subAgentOf(String toolUseId) => subAgents[toolUseId];

  bool _readingSubs = false;
  bool _rereadSubs = false;

  void _wantSubAgents() {
    if (!_pastOnly) unawaited(refreshSubAgents());
  }

  /// What the host runs to list the session's sub-agents with what a row says
  /// of each: from `<transcript without .jsonl>/subagents`, at most 200 files,
  /// 4 KB of each meta, the tool calls counted in the last 2 MB of its
  /// transcript and the time of its last line. The session is found by its id
  /// and quoted as [historyCommand] does; only files named `agent-…` are read.
  static String subAgentsCommand(String sessionId) =>
      'sh -c ${_shellQuote('${_findTranscript(sessionId, quiet: true)}'
          // A link in the way — the session's folder, its subagents folder, a
          // file in it — is not followed: it could name anything on the host.
          r'dir="${f%.jsonl}/subagents"; '
          r'[ -d "$dir" ] && [ ! -L "$dir" ] && [ ! -L "${f%.jsonl}" ] || exit 0; '
          r'ls "$dir" 2>/dev/null | grep "^agent-[0-9A-Za-z_-]*\.meta\.json$" '
          '| head -n 200 | while read m; do '
          r'b=${m%.meta.json}; t="$dir/$b.jsonl"; '
          r'[ -L "$dir/$m" ] || [ -L "$t" ] && continue; '
          r's=$(wc -c < "$t" 2>/dev/null | tr -d " "); '
          r'n=$(tail -c 2097152 "$t" 2>/dev/null | grep -c "\"type\": *\"tool_use\""); '
          r'l=$(tail -n 1 "$t" 2>/dev/null | grep -o "\"timestamp\": *\"[^\"]*\"" | head -n 1 | cut -d "\"" -f4); '
          r'printf "%s\t%s\t%s\t%s\t%s\n" "$b" '
          r'"$(head -c 4096 "$dir/$m" | tr "\n\t" "  ")" "${n:-0}" "${s:-0}" "$l"; '
          'done')}';

  /// Reads the session's sub-agents from the host, in place of what was known,
  /// one read at a time and one more after it if asked for during it. A
  /// failure, or a session with none, leaves what was known.
  Future<void> refreshSubAgents() async {
    final top = _top;
    final id = top._sessionId;
    if (id == null || !_sessionIdShape.hasMatch(id) || _disposed) return;
    if (top._readingSubs) {
      top._rereadSubs = true;
      return;
    }
    top._readingSubs = true;
    final shown = top._shown;
    try {
      do {
        top._rereadSubs = false;
        final String output;
        try {
          output = utf8.decode(
            await _readAll(subAgentsCommand(id), const Duration(seconds: 15)),
            allowMalformed: true,
          );
        } catch (_) {
          return;
        }
        if (shown != top._shown) return;
        final read = SubAgent.allIn(output);
        if (read.isNotEmpty) {
          top._subAgents
            ..clear()
            ..addEntries([for (final agent in read) MapEntry(agent.toolUseId, agent)]);
          top.notifyListeners();
          if (top != this) notifyListeners();
        }
      } while (top._rereadSubs);
    } finally {
      top._readingSubs = false;
    }
    _askAgainForMissing();
  }

  /// The row for an Agent call arrives before the sub-agent's files do — Claude
  /// Code writes the tool_use, then starts the sub-agent — so a call still
  /// running whose sub-agent the host has not listed is asked about again in a
  /// couple of seconds, a handful of times, and then left to the next call or
  /// result.
  void _askAgainForMissing() {
    final top = _top;
    final running = {..._runningAgentCalls, ...top._runningAgentCalls};
    final missing = {
      for (final id in running)
        if (!top._subAgents.containsKey(id)) id,
    };
    // A call's count goes when it is found or has its result.
    top._subTries.removeWhere((id, _) => !missing.contains(id));
    // Each call has its own eight: one that never appears holds nothing back
    // from the next.
    final due = [
      for (final id in missing)
        if ((top._subTries[id] ?? 0) < 8) id,
    ];
    if (due.isEmpty || _disposed) return;
    for (final id in due) {
      top._subTries[id] = (top._subTries[id] ?? 0) + 1;
    }
    final generation = top._shown;
    late final Timer timer;
    timer = Timer(subAgentRetry, () {
      _timers.remove(timer);
      // Not for a session that has been replaced meanwhile, nor, as for the
      // re-read of a sub-agent's work, while nobody can see it: it is asked
      // once when it is seen again.
      if (top._shown != generation || _disposed) return;
      if (!_canAskForSubAgents) {
        top._askWhenSeen = true;
        return;
      }
      unawaited(refreshSubAgents());
    });
    _timers.add(timer);
  }

  /// Whether the host may be asked about sub-agents now: the chat is on show
  /// with the app in front — [setSeen]. A sub-agent's view covered by another
  /// is no reason to wait: the listing is one command for the whole session,
  /// its answer is shared through the top chat, and the view comes back to it
  /// found.
  bool get _canAskForSubAgents => _top._seen;

  bool _seen = true;
  bool _askWhenSeen = false;

  /// The page tells whether the chat can be seen: its tab in front and the app
  /// too. A retry that came due while it could not be waits for it to be.
  void setSeen(bool seen) {
    if (_sub != null || seen == _seen) return;
    _seen = seen;
    if (seen && _askWhenSeen && !_disposed) {
      _askWhenSeen = false;
      unawaited(refreshSubAgents());
    }
  }

  /// How many times each Agent call still without its sub-agent has been asked
  /// about again, by tool_use id.
  final Map<String, int> _subTries = {};

  /// How long before a missing sub-agent is asked about again.
  @visibleForTesting
  static Duration subAgentRetry = const Duration(seconds: 2);

  /// The ids of the Agent and Task calls of this chat's own still waiting for
  /// their result, wherever they are among its entries.
  Iterable<String> get _runningAgentCalls => [
    for (final run in _running.values)
      if (run.isSubAgentCall) run.id,
  ];

  /// Opens a sub-agent view: its transcript's end, then the rest of what it
  /// writes while it runs. Only the view's own business, never a session's.
  Future<void> openSubAgent() async {
    final sub = _sub;
    final sessionId = _top._sessionId;
    if (sub == null || sessionId == null) return;
    _sessionId = sessionId;
    _pickedFrom = sessionId;
    final read = await _loadHistory(sessionId, keepRunning: _subRunning!());
    if (read == null || _disposed) return;
    _subFrom = read.from - read.carry.length;
    _subStarted = true;
    if (_subVisible) _startPoll();
    // Its own sub-agents, for its rows to open.
    unawaited(refreshSubAgents());
  }

  void _startPoll() {
    _poll?.cancel();
    _poll = Timer.periodic(subAgentEvery, (_) => unawaited(_readMoreOfSub()));
  }

  bool _subStarted = false;
  bool _subVisible = true;
  bool _subDone = false;

  /// Whether anyone can see this view: the page on top, its tab shown and the
  /// app in front. Hidden, nothing is asked of the host; shown again, what was
  /// missed is read at once and the regular reading goes on.
  void setSubVisible(bool visible) {
    if (_sub == null || _disposed || visible == _subVisible) return;
    _subVisible = visible;
    if (!visible) {
      _poll?.cancel();
      _poll = null;
    } else if (_subStarted && !_subDone) {
      _startPoll();
      unawaited(_readMoreOfSub());
    }
  }

  /// How often a running sub-agent's transcript is read for what it has added.
  static const subAgentEvery = Duration(seconds: 3);

  Timer? _poll;
  int _subFrom = 0;
  bool _readingSub = false;

  /// What the host runs to hand over a sub-agent transcript from byte [from]
  /// to its end now: that size on the first line, then those bytes.
  static String subAgentTailCommand(
    String sessionId,
    String file, {
    required int from,
  }) => 'sh -c '
      '${_shellQuote('${_findTranscript(sessionId, agent: file)}'
          r's=$(wc -c < "$f" | tr -d " "); echo "$s"; '
          'tail -c +${from + 1} "\$f" | head -c \$((s - $from))')}';

  Future<void> _readMoreOfSub() async {
    final sub = _sub;
    final sessionId = _sessionId;
    if (sub == null || sessionId == null || _readingSub || _disposed) return;
    if (!_subVisible) return;
    if (subReplaced) {
      // The session under this view is gone: no row will say when the
      // sub-agent ends, so nothing goes on being asked for.
      _poll?.cancel();
      _poll = null;
      _subDone = true;
      notifyListeners();
      return;
    }
    _readingSub = true;
    // Asked before reading: a read that began after the end is the last.
    final running = _subRunning!();
    try {
      final bytes = await _readAll(
        subAgentTailCommand(sessionId, sub.file, from: _subFrom),
        const Duration(seconds: 15),
      );
      final firstLine = bytes.indexOf(10);
      final size = firstLine < 0
          ? null
          : int.tryParse(latin1.decode(bytes.sublist(0, firstLine)).trim());
      if (size == null || _disposed) return;
      final body = bytes.sublist(firstLine + 1);
      // Only whole lines: what follows the last break is a line still being
      // written, read again from where it starts.
      final whole = body.lastIndexOf(10) + 1;
      if (whole > 0) {
        _subFrom += whole;
        for (final line in const LineSplitter().convert(
          const Utf8Decoder(allowMalformed: true).convert(body.sublist(0, whole)),
        )) {
          _replay(line);
        }
        notifyListeners();
      }
    } catch (_) {
      // The next look.
    } finally {
      _readingSub = false;
      if (!running) {
        _poll?.cancel();
        _poll = null;
        _subDone = true;
        // What was left running when it ended is history now.
        for (final run in _running.values) {
          run.result = '';
        }
        _running.clear();
        if (!_disposed) notifyListeners();
      }
    }
  }

  /// The most Claude Code is asked how much of the plan is used: once a
  /// minute for a host, when the popup opens and when a turn ends in a chat on
  /// show, never in a loop and never for a chat nobody is looking at. Between
  /// those the last answer is shown with its age.
  static const quotaEvery = Duration(minutes: 1);

  static final Map<String, ChatQuota> _quotaOfHost = {};
  static final Map<String, DateTime> _quotaAsked = {};

  /// Forgets what is known of every host's plan, for a test to start clean.
  @visibleForTesting
  static void forgetQuotas() {
    _quotaOfHost.clear();
    _quotaAsked.clear();
  }
  ChatQuota? _ownQuota;
  DateTime? _ownQuotaAsked;
  bool _askingQuota = false;

  /// Set once Claude Code has answered and had no limit to report, so the popup
  /// can say so; cleared by a later answer that has some.
  bool _quotaNotReported = false;
  bool get quotaNotReported => _quotaNotReported;

  ChatQuota? get quota => hostKey == null ? _ownQuota : _quotaOfHost[hostKey];

  /// When the plan's limit that has been reached lifts, while it has not yet;
  /// null otherwise. The composer is shut until then.
  DateTime? get limitReachedUntil {
    final until = quota?.reachedUntil;
    return until != null && until.isAfter(chatNow()) ? until : null;
  }

  void _setQuota(ChatQuota quota) {
    if (hostKey == null) {
      _ownQuota = quota;
    } else {
      _quotaOfHost[hostKey!] = quota;
    }
    _quotaNotReported = false;
  }

  /// What the host runs for the plan's usage: Claude Code's own `/usage`,
  /// which under `-p` is a local command — no model call, no session left,
  /// nothing run, measured on 2.1.300 — and prints plain text. Only that is
  /// read; no credential and no usage endpoint is touched. Found as
  /// [command] finds Claude.
  static String usageCommand() =>
      'sh -c ${_shellQuote('${_findClaude}cd "\$HOME" 2>/dev/null; '
          r'"$c" -p /usage --no-session-persistence --tools "" --max-turns 1 '
          '</dev/null 2>&1')}';

  /// Asks Claude Code on the host for the plan's usage, at most once a minute
  /// for a host unless [force]. A failure, or an answer with no limit in it,
  /// leaves what was known and says Claude Code did not report any.
  Future<void> refreshQuota({bool force = false}) async {
    if (_askingQuota) return;
    final key = hostKey;
    final last = key == null ? _ownQuotaAsked : _quotaAsked[key];
    final now = chatNow();
    if (!force && last != null && now.difference(last) < quotaEvery) return;
    _askingQuota = true;
    if (key == null) {
      _ownQuotaAsked = now;
    } else {
      _quotaAsked[key] = now;
    }
    try {
      final output = utf8.decode(
        await _readAll(usageCommand(), const Duration(seconds: 25)),
        allowMalformed: true,
      );
      final read = ChatQuota.fromUsageText(output, asOf: chatNow());
      if (read != null) {
        _setQuota(read);
      } else {
        _quotaNotReported = true;
      }
    } catch (_) {
      _quotaNotReported = quota == null;
    } finally {
      _askingQuota = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// What the last request this session made used of its context window, for
  /// the chip over the box; null before there is one.
  ChatContext? get context => _context;
  ChatContext? _context;

  /// The window `result.modelUsage` reports for the model, the one place a
  /// stream carries it.
  static int? _windowOf(Object? modelUsage) {
    if (modelUsage is! Map) return null;
    for (final usage in modelUsage.values) {
      final window = usage is Map ? usage['contextWindow'] : null;
      if (window is int && window > 0) return window;
    }
    return null;
  }

  void _onAssistantTurn(Map<String, dynamic> event) {
    final message = event['message'];
    if (_pastOnly || message is! Map<String, dynamic>) return;
    _context = ChatContext.from(message) ?? _context;
    final model = message['model'];
    if (model is String && !model.startsWith('<')) _model = model;
    final stop = message['stop_reason'];
    if (stop is String && stop != 'tool_use') return _endTurn();
    _startTurn(event['timestamp']);
    final usage = message['usage'];
    final id = message['id'];
    final tokens = usage is Map ? usage['output_tokens'] : null;
    if (id is String && tokens is int) _turnTokens[id] = tokens;
  }

  bool _checking = false;

  /// The last look found the session idle: see [checkState].
  bool _seenIdle = false;

  /// Asks the host what the watched session is doing now, for what the
  /// transcript cannot tell: a tool call waiting at a permission prompt
  /// looks, there, just like one still running. The page asks this every
  /// few seconds while a turn is open and the chat is on screen. Anything
  /// going wrong costs only this look.
  Future<void> checkState() async {
    final watching = _watching;
    final turn = _turnStart;
    if (watching == null || turn == null || _checking) return;
    _checking = true;
    try {
      final now = (await agents())
          .where((row) => row.sessionId == watching.sessionId)
          .firstOrNull;
      // The turn looked at may have ended, and another begun, meanwhile.
      if (_watching != watching || _turnStart != turn) return;
      if (now == null || !now.live) return;
      _waitingFor = now.waitingFor;
      // Idle with nothing to wait for, twice running: the turn's end was
      // missed, so it stops spinning rather than spinning for ever. Twice,
      // since a turn just typed into is idle for a moment before the
      // listing catches up.
      final idle = now.status == 'idle' && now.waitingFor == null;
      if (idle && _seenIdle) _endTurn();
      _seenIdle = idle && _turnStart != null;
      notifyListeners();
    } catch (_) {
      // Disconnected, or the host could not list them: the next look.
    } finally {
      _checking = false;
    }
  }

  /// Starts Claude on the host. Safe to call again: a chat already up, or on
  /// its way up, stays as it is.
  Future<void> start() async {
    if (_starting || _ready) return;
    appLog.add('chat: start (${_permission.name})');
    // A Claude of this chat's own: its messages go to it, not into a new
    // session.
    _composing = false;
    _starting = true;
    _ended = false;
    notifyListeners();
    try {
      final channel = await open(
        command(
          cwd: _sessionCwd ?? cwd,
          permission: _permission,
          resume: _sessionId,
          model: _alias,
          effort: _effort,
          resumeAt: _resumeAt,
          fork: _fork,
        ),
      );
      // The tab closed while the host answered: nothing is left to hold it.
      if (_disposed) {
        channel.close();
        return;
      }
      _retarget();
      _channel = channel;
      _settingsProbed = false;
      _ready = true;
      _lines = utf8.decoder
          .bind(channel.output)
          .transform(const LineSplitter())
          .listen(_onLine, onDone: _onDone, onError: (Object error) {
            _say(ChatNotice('$error', failed: true));
            _onDone();
          });
    } catch (error) {
      _say(ChatNotice('$error', failed: true));
      _ended = true;
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// Sends a message and waits for the turn it starts. Before this chat has
  /// a conversation, the message starts one, and what this returns settles
  /// once it has started, or failed to.
  ///
  /// [pictures] go with it, each where its `[Image #N]` is in [text]. To this
  /// chat's own Claude they go as image blocks, read here — measured, an
  /// 8 MB PNG is taken and scaled by Claude Code itself; into a session on
  /// the host they go through [upload], which puts each on the host and
  /// hands back its path there, since a session's input line takes a picture
  /// only as a path pasted into it.
  ///
  /// With an outbox, the message is written to the device before anything
  /// else happens to it, and is deleted only once the session has recorded
  /// it; until then it is shown as not delivered, never as sent.
  Future<void> send(
    String text, {
    List<ChatPicture> pictures = const [],
    PictureUpload? upload,
  }) => _admit_(text, pictures, upload, null);

  /// Messages are admitted one at a time when there is an outbox, since each
  /// is written to disk first and their order must survive the wait.
  Future<void>? _admitTail;

  Future<void> _admit_(
    String text,
    List<ChatPicture> pictures,
    PictureUpload? upload,
    ({String key, String id})? resume,
  ) {
    if (!_outboxOn) return _sendNow(text, pictures, upload, null, null);
    // What the message is for is the session on show as it is sent, not the
    // one on show when its turn comes after the sends before it.
    final origin = (shown: _shown, session: _sessionId, key: _outboxKeyNow);
    // The first goes at once; the next waits for the one before it, so they
    // are written down, and sent, in the order they were asked for.
    final before = _admitTail;
    final run = before == null
        ? _sendNow(text, pictures, upload, resume, origin)
        : before.then((_) => _sendNow(text, pictures, upload, resume, origin));
    late final Future<void> mine;
    mine = run.catchError((Object _) {}).whenComplete(() {
      if (identical(_admitTail, mine)) _admitTail = null;
    });
    _admitTail = mine;
    return run;
  }

  /// [message], sent for [origin], which the chat left or closed before its
  /// turn came: kept in [origin]'s outbox as failed, for Retry when that
  /// session is opened again, and said where the user is looking now.
  Future<void> _keptFor(
    ({int shown, String? session, String key}) origin,
    String message,
    List<ChatPicture> pictures,
    ({String key, String id})? resume,
  ) async {
    final why = _disposed
        ? 'Not sent: the chat closed before it went.'
        : 'Not sent: you moved to another session before it went.';
    String? lost;
    try {
      if (resume == null) {
        final kept = await _outboxAdd(message, pictures, key: origin.key);
        await _outboxMark(kept.key, kept.id, failed: true, why: why);
      } else {
        await _outboxMark(resume.key, resume.id, failed: true, why: why);
        final waiting = _entries
            .whereType<ChatSaid>()
            .where((said) => said.outboxId == resume.id)
            .firstOrNull;
        if (waiting != null) {
          waiting
            ..delivery = Delivery.failed
            ..why = why;
          notifyListeners();
        }
      }
    } on OutboxException catch (error) {
      lost = error.message;
    } catch (error) {
      lost = '$error';
    }
    if (_disposed) {
      if (lost != null) appLog.add('outbox: not kept after close');
      return;
    }
    _say(
      ChatNotice(
        lost == null
            ? '$why It is kept for the session it was written for, to send '
                  'from there. What you wrote: “${_excerpt(message)}”'
            : '$why It could not be kept on this device ($lost). What you '
                  'wrote: “${_excerpt(message)}”',
        failed: true,
      ),
    );
  }

  Future<void> _sendNow(
    String text,
    List<ChatPicture> pictures,
    PictureUpload? upload,
    ({String key, String id})? resume,
    ({int shown, String? session, String key})? origin,
  ) async {
    final message = text.trim();
    if (message.isEmpty && pictures.isEmpty) return;
    // Moved off the session it was sent for while the sends before it went,
    // or closed: kept for that session, never sent to the one on show now.
    if (origin != null &&
        (_disposed ||
            (origin.shown != _shown && origin.session != _sessionId) ||
            (resume != null && resume.key != _outboxKeyNow))) {
      return _keptFor(origin, message, pictures, resume);
    }
    final why = unsendable;
    if (why != null) {
      // Said where the user is looking, with what they wrote, so a message
      // that cannot go is never lost without a word.
      _say(ChatNotice('Not sent: $why What you wrote: “${_excerpt(message)}”',
          failed: true));
      if (resume != null) {
        // The bubble that was waiting to go again fails with it, so it is
        // not left showing as queued with nothing behind it.
        // One that is no longer in the view still has its entry marked.
        final waiting =
            _entries
                .whereType<ChatSaid>()
                .where((said) => said.outboxId == resume.id)
                .firstOrNull ??
            (ChatSaid(message, mine: true)
              ..outboxKey = resume.key
              ..outboxId = resume.id);
        _undelivered(waiting, 'Not sent: $why');
      }
      return;
    }
    upload ??= defaultUpload;
    String? outboxKey;
    String? outboxId;
    if (_outboxOn) {
      // For the session the user is looking at as they send: another picked
      // while the message is being saved leaves it unsent, see [_movedOn].
      final target = _target;
      final sessionId = _sessionId;
      try {
        if (resume == null) {
          final kept = await _outboxAdd(message, pictures);
          outboxKey = kept.key;
          outboxId = kept.id;
          pictures = kept.pictures;
        } else {
          outboxKey = resume.key;
          outboxId = resume.id;
          // Sent again: only if the session does not hold it already.
          var turn = await _recordedTurn(outboxKey, outboxId, sessionId);
          if (turn == null && sessionId != null && settleDelay > Duration.zero) {
            // Not there yet, but an earlier try may have typed it, and the
            // session records a turn some seconds after it is typed — the
            // more so with a connection just back. Looked at again after it
            // has settled; only a message still not recorded goes again, so
            // it is never typed twice.
            await Future<void>.delayed(settleDelay);
            if (_disposed) return;
            turn = await _recordedTurn(outboxKey, outboxId, sessionId);
          }
          if (turn != null) {
            _say(
              ChatSaid(message, mine: true, pictures: pictures)
                ..outboxKey = outboxKey
                ..outboxId = outboxId,
            );
            await _outboxDelivered(outboxKey, outboxId, turn);
            return;
          }
          await _outboxMark(outboxKey, outboxId, failed: false);
        }
      } on OutboxException catch (error) {
        _failedBubble(message, pictures, 'Not sent: ${error.message}', null, null);
        return;
      } catch (error) {
        _failedBubble(
          message,
          pictures,
          'Not sent: it could not be checked whether this already arrived '
          '($error).',
          outboxKey,
          outboxId,
          transient: true,
        );
        return;
      }
      if (!_current(target) || _sessionId != sessionId) {
        _failedBubble(
          message,
          pictures,
          _endedSession != null && _endedSession == sessionId
              ? sessionEndedWhy
              : 'Not sent: this chat moved to another session first.',
          outboxKey,
          outboxId,
        );
        return;
      }
      final nowWhy = unsendable;
      if (nowWhy != null) {
        _failedBubble(message, pictures, 'Not sent: $nowWhy', outboxKey, outboxId);
        return;
      }
    }
    final kept = outboxId == null ? null : (key: outboxKey!, id: outboxId);
    // Its size, never its words.
    final bucket = sizeBucket(message.length);
    // The model id comes from the host: only a name this app knows is logged.
    appLog.add(
      'chat: send $bucket chars, ${pictures.length} pictures, '
      '${_permission.name}, ${ChatModel.logName(_context?.model)}',
    );
    _pictures = math.max(
      _pictures,
      pictures.fold(0, (most, picture) => math.max(most, picture.number)),
    );
    final watching = _watching;
    if (watching != null) {
      _typeInto(watching, message, pictures, upload, kept);
      return;
    }
    if (_composing) {
      await _startInBackground(message, pictures, upload, kept);
      return;
    }
    final List<Map<String, dynamic>> images;
    try {
      images = [
        for (final picture in pictures)
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': pictureType(picture.name),
              'data': base64Encode(await File(picture.path!).readAsBytes()),
            },
          },
      ];
    } catch (error) {
      _failedBubble(
        message,
        pictures,
        'Not sent: a picture could not be read ($error).',
        kept?.key,
        kept?.id,
      );
      return;
    }
    // As Claude Code records a message with pictures pasted into it: the
    // text, `[Image #N]` and all, then the pictures in that order.
    final wrote = _write({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          if (message.isNotEmpty) {'type': 'text', 'text': message},
          ...images,
        ],
      },
    });
    if (!wrote) {
      return _failedBubble(
        message,
        pictures,
        'Not sent: Claude is no longer running on the host.',
        kept?.key,
        kept?.id,
        transient: true,
      );
    }
    final said = ChatSaid(message, mine: true, pictures: pictures);
    if (kept != null) {
      // Written to Claude's input, and delivered only once it answers: a
      // process that goes away first leaves it failed, with Retry.
      said
        ..delivery = Delivery.sending
        ..outboxKey = kept.key
        ..outboxId = kept.id;
      _ownInflight.add(said);
    }
    _forgetOlderBubble(said);
    _entries.add(said);
    _busy = true;
    _startTurn(null);
    notifyListeners();
  }

  /// Messages written to this chat's own Claude that it has not answered.
  final List<ChatSaid> _ownInflight = [];

  /// Claude answered, so the messages it was sent were received.
  void _ownAnswered() {
    if (_ownInflight.isEmpty) return;
    for (final said in [..._ownInflight]) {
      said.delivery = null;
      unawaited(_outboxDelivered(said.outboxKey, said.outboxId, null));
    }
    _ownInflight.clear();
  }

  /// Why a message cannot go anywhere now, or null when it can: what
  /// disables the box's Send, and what [send] says when it is called anyway.
  /// A watched session is typed into message by message, each of which says
  /// for itself if it did not arrive.
  String? get unsendable {
    if (_disposed) return 'This chat is closed.';
    if (_revising) return 'Going back to your earlier message.';
    if (_watching != null) return null;
    final held = _heldLive;
    if (held != null) {
      return '“${held.name}” is running on the host with no process listed '
          'to follow yet. Pick it again in the sessions list.';
    }
    if (_composing) return _busy ? 'A new chat is starting.' : null;
    if (_starting) return 'Claude is starting on the host.';
    if (!_ready) {
      return 'Claude is not running on the host. Restart it from the menu '
          'beside the box.';
    }
    if (_busy) return 'Claude is still answering.';
    return null;
  }

  /// [text] shortened to what a notice can hold.
  static String _excerpt(String text) =>
      text.length > 200 ? '${text.substring(0, 200)}…' : text;

  /// Sends [said], a message that was not delivered, again — to what this
  /// chat writes to now, through [send], which is the one way in, and so
  /// never to a process or session that has been replaced. Null when it was
  /// handed over, and why not otherwise, with the failed message left as it
  /// is.
  ///
  /// Its pictures go again with it, as the same files put on the host by
  /// [upload] afresh: a picture that was put there once is not assumed to be
  /// there still. A picture whose file is gone is said so, with the message
  /// left as it is.
  String? retry(ChatSaid said, {PictureUpload? upload}) {
    final started = said.startedAs;
    if (started != null) {
      return 'This chat started as $started already. Find it in the sessions '
          'list and send it there.';
    }
    if (said.delivery != Delivery.failed || !_entries.contains(said)) {
      return 'That message is no longer here to send again.';
    }
    return _redeliver(said, upload);
  }

  /// [retry]'s work, and the outbox's own: sends [said] again, after the
  /// session has been looked in for it, when it has an entry there.
  String? _redeliver(ChatSaid said, PictureUpload? upload) {
    final why = unsendable;
    if (why != null) return why;
    for (final picture in said.pictures) {
      final path = picture.path;
      if (path == null || !File(path).existsSync()) {
        return '${picture.name.isEmpty ? 'A picture' : picture.name} is no '
            'longer on this device to send again.';
      }
    }
    // With an entry in the outbox the bubble stays until its new one is
    // drawn, so the message is never off the screen while it waits.
    if (said.outboxId == null) _entries.remove(said);
    _dropped.remove(said);
    said
      ..delivery = Delivery.queued
      ..why = null;
    notifyListeners();
    final key = said.outboxKey;
    final id = said.outboxId;
    unawaited(
      _admit_(
        said.text,
        said.pictures,
        upload,
        key == null || id == null ? null : (key: key, id: id),
      ),
    );
    return null;
  }

  /// Drops [said], a message that was not delivered, from the chat — and
  /// from the outbox, so it is not sent after all at the next start.
  void remove(ChatSaid said) {
    if (said.delivery != Delivery.failed) return;
    _dropped.remove(said);
    unawaited(_outboxRemove(said.outboxKey, said.outboxId));
    if (_entries.remove(said)) notifyListeners();
  }

  // ---- The outbox ----------------------------------------------------

  bool get _outboxOn => outbox != null && hostKey != null && _parent == null;

  /// One file per host and session; a chat with no session yet shares one
  /// per host.
  String get _outboxKeyNow =>
      OutboxStore.keyOf(hostKey!, _sessionId ?? OutboxStore.newChat);

  /// What is kept, as the store's one copy every chat changes: see
  /// [OutboxStore.open].
  Future<OutboxBox> _box(String key) => outbox!.open(
    key,
    onCorrupt: () {
      appLog.add('outbox: unreadable file set aside');
      if (!_disposed) {
        _say(
          ChatNotice(
            'Messages kept on this device for this chat could not be read '
            'and were set aside.',
            failed: true,
          ),
        );
      }
    },
  );

  /// The entries this chat has taken to handle, given back when it closes so
  /// another chat on the session can.
  final Set<OutboxEntry> _owned = {};

  void _own(OutboxEntry entry) {
    // A closed chat handles nothing: what it keeps is any chat's to take.
    if (_disposed) return;
    entry.owner = this;
    _owned.add(entry);
  }

  /// [_box], or null when the store cannot be opened: the callers that run
  /// in the background have nothing to say to, and the log says it once.
  Future<OutboxBox?> _boxOrNull(String key) async {
    try {
      return await _box(key);
    } catch (_) {
      appLog.add('outbox: store unavailable');
      return null;
    }
  }

  void _outboxSaveQuietly(String key, OutboxBox box) {
    outbox!.save(key, box).catchError((Object _) {
      appLog.add('outbox: save failed');
    });
  }

  /// Writes the message to the device before anything else is done with it.
  /// Throws [OutboxException] when it cannot be, so nothing is ever accepted
  /// into a queue that is not there.
  Future<({String key, String id, List<ChatPicture> pictures})> _outboxAdd(
    String message,
    List<ChatPicture> pictures, {
    String? key,
  }) async {
    key ??= _outboxKeyNow;
    final id = '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
        '${math.Random().nextInt(1 << 32).toRadixString(36)}';
    _addedHere.add(id);
    final copies = <ChatPicture>[];
    final kept = <OutboxPicture>[];
    try {
      for (final picture in pictures) {
        final path = picture.path;
        if (path == null) {
          copies.add(picture);
          continue;
        }
        final copy = await outbox!.copyPicture(id, picture.name, path);
        copies.add(
          ChatPicture(
            path: copy,
            name: picture.name,
            number: picture.number,
          ),
        );
        kept.add(
          OutboxPicture(name: picture.name, path: copy, number: picture.number),
        );
      }
      final box = await _box(key);
      final entry = OutboxEntry(
        id: id,
        text: message,
        createdAt: DateTime.now().toUtc(),
        pictures: kept,
      );
      _own(entry);
      box.entries.add(entry);
      try {
        await outbox!.save(key, box);
      } catch (_) {
        box.entries.remove(entry);
        rethrow;
      }
    } catch (_) {
      await outbox!.dropPictures(id);
      rethrow;
    }
    appLog.add('outbox: queued');
    return (key: key, id: id, pictures: copies);
  }

  /// Marks the entry failed (or not), with [why].
  Future<void> _outboxMark(
    String? key,
    String? id, {
    required bool failed,
    String? why,
    bool transient = false,
  }) async {
    if (!_outboxOn || key == null || id == null) return;
    final box = await _boxOrNull(key);
    if (box == null) return;
    final entry = box.entries.where((e) => e.id == id).firstOrNull;
    if (entry == null) return;
    entry
      ..failed = failed
      ..transient = failed && transient
      ..why = failed ? why : null;
    _outboxSaveQuietly(key, box);
  }

  Future<void> _outboxFailed(
    String? key,
    String? id,
    String? why, {
    bool transient = false,
  }) async {
    if (!_outboxOn || key == null || id == null) return;
    appLog.add('outbox: failed');
    return _outboxMark(key, id, failed: true, why: why, transient: transient);
  }

  /// The session has the message: it is deleted from the outbox, and [turn],
  /// the transcript turn that proved it, is remembered so no other message
  /// can be proved by it too. With no turn named, the message itself is
  /// remembered as a claim on the first turn of its words, for the same.
  Future<void> _outboxDelivered(String? key, String? id, String? turn) async {
    if (!_outboxOn || key == null || id == null) return;
    final box = await _boxOrNull(key);
    if (box == null) return;
    final entry = box.entries.where((e) => e.id == id).firstOrNull;
    if (entry == null) return;
    box.entries.remove(entry);
    _owned.remove(entry);
    if (turn != null) {
      box.consumed.add(turn);
    } else {
      box.claims.add(
        OutboxClaim.of(
          OutboxMatch.normal(_pasteable(entry.text)),
          entry.createdAt,
        ),
      );
    }
    box.provedAt = DateTime.now().toUtc();
    appLog.add('outbox: delivered');
    _outboxSaveQuietly(key, box);
    // The picture copies stay until this chat closes: the bubble still
    // draws them. See [dispose].
    _doneWithPictures.add(id);
  }

  final Set<String> _doneWithPictures = {};

  /// Messages written down by this chat itself: the restore of an earlier
  /// run's leftovers never takes one of these for a leftover, whatever order
  /// the reads finish in.
  final Set<String> _addedHere = {};

  Future<void> _outboxRemove(String? key, String? id) async {
    if (!_outboxOn || key == null || id == null) return;
    final box = await _boxOrNull(key);
    if (box == null) return;
    final before = box.entries.length;
    box.entries.removeWhere((e) => e.id == id);
    if (box.entries.length == before) return;
    _outboxSaveQuietly(key, box);
    await outbox!.dropPictures(id);
  }

  /// A message that did not go, drawn as such, with its outbox entry marked.
  void _failedBubble(
    String message,
    List<ChatPicture> pictures,
    String why,
    String? key,
    String? id, {
    bool transient = false,
  }) {
    final said = ChatSaid(message, mine: true, pictures: pictures)
      ..outboxKey = key
      ..outboxId = id;
    _say(said);
    _undelivered(said, why, transient: transient);
  }

  /// The transcript turn of the session that already holds the message
  /// [id], or null when it does not. Throws when the transcript cannot be
  /// read: a message is never sent again without having looked.
  Future<String?> _recordedTurn(String key, String id, String? session) async {
    if (session == null || !_sessionIdShape.hasMatch(session)) return null;
    final bytes = await _readAll(
      historyCommand(session),
      const Duration(seconds: 30),
    );
    final text = const Utf8Decoder(allowMalformed: true).convert(bytes);
    final first = text.indexOf('\n');
    final size = first < 0 ? null : int.tryParse(text.substring(0, first).trim());
    if (size == null) {
      if (text.contains('No transcript for this session on the host')) {
        return null;
      }
      throw StateError(
        text.trim().isEmpty ? 'the host said nothing' : text.trim(),
      );
    }
    final box = await _box(key);
    final entry = box.entries.where((e) => e.id == id).firstOrNull;
    if (entry == null) return null;
    final turns = OutboxMatch.turnsIn(
      text,
      (content) => _commandOrText(_userText(content)),
    );
    return OutboxMatch.matched(
      box.entries,
      turns,
      box.consumed,
      textOf: _pasteable,
      claims: box.claims,
    )[id];
  }

  /// Tries a failed message again by itself after the next backoff step,
  /// until the steps run out; then it stays failed, with the reason shown.
  Future<void> _scheduleRetry(ChatSaid said) async {
    final key = said.outboxKey;
    final id = said.outboxId;
    if (!_outboxOn || key == null || id == null) return;
    final box = await _boxOrNull(key);
    if (box == null) return;
    final entry = box.entries.where((e) => e.id == id).firstOrNull;
    if (entry == null || _disposed) return;
    // While the connection is down the wait is for the connection, not for
    // a step of the backoff: it uses none of them, and is over the moment
    // the connection is back (see [_retryNow]).
    final down = _hostDown;
    final wait = down ? hostDownPoll : backoff(entry.attempts);
    if (wait == null) {
      // The steps are spent: it stays failed, for the user's Retry.
      entry.transient = false;
      _outboxSaveQuietly(key, box);
      return;
    }
    if (!down) {
      entry.attempts++;
      _outboxSaveQuietly(key, box);
    }
    final reason = said.why;
    said
      ..delivery = Delivery.queued
      ..why = down
          ? '${reason ?? 'Not delivered.'} Waiting for the connection.'
          : '${reason ?? 'Not delivered'} Trying again in '
                '${wait.inSeconds} s.';
    notifyListeners();
    _retryTimers.remove(said)?.cancel();
    late final Timer timer;
    void run() {
      timer.cancel();
      _timers.remove(timer);
      _retryTimers.remove(said);
      _retryRuns.remove(said);
      if (_disposed ||
          said.delivery != Delivery.queued ||
          !_entries.contains(said)) {
        return;
      }
      // A new process or connection for the same session still takes it,
      // sent to what this chat writes to now once the transcript has been
      // looked in, never left waiting on the one it replaced: a chat moved
      // to another session has had its timers cancelled by [_reset].
      // Still down: keep waiting, with no step used.
      if (_hostDown) {
        said
          ..delivery = Delivery.failed
          ..why = reason;
        unawaited(_scheduleRetry(said));
        return;
      }
      said
        ..delivery = Delivery.failed
        ..why = reason;
      final why = _redeliver(said, defaultUpload);
      // Cannot go now (Claude restarting, a picture gone): the same wait
      // again while the steps last, and the reason on the message after.
      if (why != null) _undelivered(said, 'Not sent: $why', transient: true);
    }

    timer = Timer(wait, run);
    _timers.add(timer);
    _retryTimers[said] = timer;
    _retryRuns[said] = run;
  }

  /// How long a message that may have been typed already waits, after the
  /// transcript did not hold it, before the transcript is read a second time
  /// and it is sent again. Static so a test can shorten it.
  static Duration settleDelay = const Duration(seconds: 4);

  /// How often a message waiting for the connection looks for it again.
  static const hostDownPoll = Duration(seconds: 3);

  /// Messages waiting for their next automatic try, with the timer and what
  /// the timer would do, so the connection coming back can go at once.
  final Map<ChatSaid, Timer> _retryTimers = {};
  final Map<ChatSaid, void Function()> _retryRuns = {};

  /// The connection is back (or Claude was started again): every message
  /// waiting for its next try goes now, each after the transcript has been
  /// looked in for it, rather than when its timer comes round.
  void _retryNow() {
    final waiting = [..._retryRuns.entries];
    for (final entry in waiting) {
      _retryTimers.remove(entry.key)?.cancel();
      _retryRuns.remove(entry.key);
      entry.value();
    }
  }

  /// What was left in the outbox for the session on show, drawn as bubbles:
  /// still waiting ones are sent again, once the session has been looked in
  /// for each — the same session only, since the file is that session's —
  /// and failed ones wait for Retry, never sent on their own after a
  /// restart.
  int _restoreAgain = 0;

  Future<void> restoreOutbox() async {
    if (!_outboxOn) return;
    final key = _outboxKeyNow;
    final target = _target;
    final OutboxBox box;
    try {
      box = await _box(key);
    } catch (error) {
      // Not silent: what may be waiting there cannot be known.
      if (!_disposed && _current(target)) {
        _say(
          ChatNotice(
            'Messages kept on this device for this chat could not be read: '
            '$error',
            failed: true,
          ),
        );
      }
      return;
    }
    if (_disposed) return;
    if (!_current(target) || key != _outboxKeyNow) {
      // The chat moved on while the file was read (its session ended and it
      // was continued, say): look again for where it is now, a few times at
      // most, so nothing waiting is left out of sight.
      if (_restoreAgain++ < 3) unawaited(restoreOutbox());
      return;
    }
    _restoreAgain = 0;
    final shown = {
      for (final said in _entries.whereType<ChatSaid>())
        if (said.outboxId != null) said.outboxId,
    };
    final waiting = <ChatSaid>[];
    for (final entry in [...box.entries]) {
      if (shown.contains(entry.id) || _addedHere.contains(entry.id)) continue;
      // Another chat on this session is handling it.
      if (entry.owner != null && !identical(entry.owner, this)) continue;
      _own(entry);
      final said =
          ChatSaid(
              entry.text,
              mine: true,
              pictures: [
                for (final p in entry.pictures)
                  ChatPicture(path: p.path, name: p.name, number: p.number),
              ],
            )
            ..outboxKey = key
            ..outboxId = entry.id;
      // A failure that may pass by itself is still waiting, not failed.
      final waits = !entry.failed || entry.transient;
      if (!waits || _composing) {
        // A new chat's message that was left waiting may have started a
        // session or not; the user decides.
        said
          ..delivery = Delivery.failed
          ..why = entry.failed
              ? (entry.why ?? 'Not delivered.')
              : 'Not sent: the app closed before this chat had started. '
                    'Check the sessions list before sending it again.';
        if (!entry.failed) {
          entry
            ..failed = true
            ..why = said.why;
        }
      } else {
        said.delivery = Delivery.queued;
        waiting.add(said);
      }
      _entries.add(said);
    }
    if (box.entries.isNotEmpty) _outboxSaveQuietly(key, box);
    notifyListeners();
    for (final said in waiting) {
      final why = _redeliver(said, defaultUpload);
      if (why != null) _undelivered(said, 'Not sent: $why', transient: true);
    }
  }

  /// The media type Claude's API takes for a picture called [name].
  static String pictureType(String name) {
    final extension = name.split('.').last.toLowerCase();
    return switch (extension) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      _ => 'image/png',
    };
  }

  /// Starts Claude again, resuming the same conversation when it got far
  /// enough to have one. What a changed permission mode needs, since the
  /// mode is fixed when the process starts, and what a dropped connection
  /// needs once the session is back.
  Future<void> restart({ChatPermission? permission}) async {
    if (permission != null && permission != _permission) {
      appLog.add('chat: mode ${permission.name}');
    }
    appLog.add('chat: restart');
    // Asked of the process being replaced: no answer will come.
    _modelAsks.clear();
    _modeAsks.clear();
    _appliedEffort = null;
    _settingsProbed = false;
    if (permission != null) _permission = permission;
    // Watching runs no Claude of its own to restart: follow it afresh.
    final watching = _watching;
    if (watching != null) return continueFrom(watching);
    if (_noTranscript != null) return retryTranscript();
    // Running with no process listed: looked for afresh, never resumed.
    final held = _heldLive;
    if (held != null) return _pickUpListed(held.sessionId, id: held.id);
    // Nothing is running yet: the mode goes with the first message.
    if (_composing) return notifyListeners();
    await _stop();
    _busy = false;
    _ended = false;
    await start();
    // What waited to be sent again goes to the new process now.
    if (!_disposed && !_resuming) _retryNow();
  }

  /// What `claude agents` can see on the host: the sessions running there,
  /// background and interactive alike, and with [all] the background ones
  /// that have finished too — which [continueFrom] continues in place, since
  /// the CLI resumes a session once its process has gone.
  ///
  /// In the order the sidebar shows them: pinned ones first, in the order
  /// they were pinned — the order the file keeps them in — then the ones
  /// running, then the finished ones, each newest first. `startedAt` is the
  /// one time every row carries; a finished row says nothing of when it
  /// ended.
  ///
  /// Throws with what the host said when it could not list them — an old
  /// Claude Code with no `agents` command, or none installed at all.
  ///
  /// Gives up after [listingTimeout]: a listing that never answers would
  /// otherwise hold [checkState]'s look for the rest of the turn, and a turn
  /// whose end was missed would spin for ever. Gives up as well once [until]
  /// completes: a page that asked and has gone, while the chat stays.
  /// How each listing under way gives up: what [dispose] calls.
  final Set<void Function(Object why)> _listings = {};

  Future<List<ClaudeAgent>> agents({
    bool all = false,
    Future<void>? until,
  }) async {
    // One timer for opening and reading together, in [_timers] so that a
    // chat disposed meanwhile leaves none behind.
    final expired = Completer<Never>();
    late final Timer timer;
    void giveUp(Object why) {
      timer.cancel();
      _timers.remove(timer);
      if (!expired.isCompleted) expired.completeError(why);
    }

    timer = Timer(
      listingTimeout,
      () => giveUp(
        TimeoutException(
          'The host did not list its Claude sessions in time.',
          listingTimeout,
        ),
      ),
    );
    _timers.add(timer);
    _listings.add(giveUp);
    expired.future.ignore();
    unawaited(
      until?.then(
        (_) => giveUp(StateError('Nobody waits for the listing any more.')),
      ),
    );
    final String output;
    try {
      final opening = open(agentsCommand(all: all));
      final CommandChannel channel;
      try {
        channel = await Future.any([opening, expired.future]);
      } catch (_) {
        if (!expired.isCompleted) rethrow;
        // Opened after all, too late: closed, so nothing is left on the host.
        unawaited(opening.then((late) => late.close(), onError: (_) {}));
        rethrow;
      }
      try {
        output = await Future.any([
          utf8.decoder.bind(channel.output).join(),
          expired.future,
        ]);
      } finally {
        channel.close();
      }
    } finally {
      timer.cancel();
      _timers.remove(timer);
      _listings.remove(giveUp);
    }
    // The listing, then the pins after a line of their own: see
    // [agentsCommand].
    final cut = output.indexOf(_pinsMark);
    final text = cut < 0 ? output : output.substring(0, cut);
    final pins = cut < 0 ? const <String>[] : _pinsIn(output.substring(cut));
    final rows = _arrayIn(text);
    if (rows == null) {
      throw SshSessionException(
        text.trim().isEmpty
            ? 'The host said nothing about its Claude sessions.'
            : text.trim(),
      );
    }
    final agents = [
      for (final row in rows) ?ClaudeAgent.fromJson(row, pins: pins.toSet()),
    ];
    int group(ClaudeAgent agent) => agent.pinned
        ? pins.indexOf(agent.id!)
        : pins.length + (agent.live ? 0 : 1);
    int started(ClaudeAgent agent) =>
        agent.startedAt?.millisecondsSinceEpoch ?? 0;
    // List.sort is not stable, so ties keep the CLI's order by its index.
    final ordered = agents.indexed.toList()
      ..sort((a, b) {
        final byGroup = group(a.$2).compareTo(group(b.$2));
        if (byGroup != 0) return byGroup;
        final byAge = started(b.$2).compareTo(started(a.$2));
        return byAge != 0 ? byAge : a.$1.compareTo(b.$1);
      });
    return [for (final (_, agent) in ordered) agent];
  }

  /// The slash commands a session on the host takes, for the list that
  /// opens at a `/` in the box: see [SlashCommand]. Throws with what the
  /// host said when it gave no list.
  Future<List<SlashCommand>> slashCommands() async {
    final output = const Utf8Decoder(allowMalformed: true).convert(
      await _readAll(
        slashCommandsCommand(cwd: _sessionCwd ?? cwd),
        const Duration(seconds: 30),
      ),
    );
    final commands = SlashCommand.parse(output);
    if (commands != null) return commands;
    final said = output.trim();
    throw SshSessionException(
      said.isEmpty ? 'The host listed no slash commands.' : said,
    );
  }

  /// What the host runs to list its slash commands: the SDK's `initialize`
  /// control request on stdin of a `claude -p` that ends when stdin does —
  /// it asks the model nothing and writes no transcript — in [cwd], where a
  /// project's own commands are; only the line answering it is kept, the
  /// hooks' output beside it being no business of this. Then, after a line
  /// of their own, the user's command files, which tell their commands from
  /// skills. Found and quoted as [command] does it.
  static String slashCommandsCommand({String? cwd}) {
    final start = cwd == null || cwd.trim().isEmpty
        ? ''
        : 'cd ${_shellQuote(cwd)} || exit 1; ';
    final request = jsonEncode({
      'type': 'control_request',
      'request_id': 'sshbox-commands',
      'request': {'subtype': 'initialize'},
    });
    return 'sh -c ${_shellQuote('$_findClaude$start'
    'printf "%s\\n" ${_shellQuote(request)} | "\$c" -p '
    '--input-format stream-json --output-format stream-json --verbose '
    '2>/dev/null | grep -F control_response; '
    r'printf "\n--- yours\n"; '
    r'find "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/commands" .claude/commands '
    "-name '*.md' 2>/dev/null")}';
  }

  /// The line between the listing and the pins.
  static const _pinsMark = '\n--- pins\n';

  /// The short ids pinned on the host, from `jobs/pins.json`: a JSON array of
  /// strings. Missing, unreadable or not an array means nothing is pinned —
  /// never an error, since nobody may have pinned anything yet.
  static List<String> _pinsIn(String text) {
    try {
      final parsed = jsonDecode(text.replaceFirst(_pinsMark, '').trim());
      if (parsed is List) return parsed.whereType<String>().toList();
    } catch (_) {
      // No pins file, or not one this can read.
    }
    return const [];
  }

  /// The JSON array in [text], or null when there is none.
  ///
  /// stderr is folded into stdout, so a warning from the host, or a line a
  /// profile printed, can sit beside the array; the array is taken from the
  /// first `[` to the last `]` when the whole text will not parse.
  static List<Object?>? _arrayIn(String text) {
    for (final candidate in [
      text.trim(),
      if (text.contains('[') && text.lastIndexOf(']') > text.indexOf('['))
        text.substring(text.indexOf('['), text.lastIndexOf(']') + 1),
    ]) {
      try {
        final parsed = jsonDecode(candidate);
        if (parsed is List) return parsed;
      } catch (_) {
        // Not this one; try the array inside it.
      }
    }
    return null;
  }

  /// Picks up [agent] in this chat, with what it has already said.
  ///
  /// A session whose process is still running is watched: its transcript is
  /// followed as it grows, so what it goes on to do shows here as it does it,
  /// and nothing is started or branched off — the CLI refuses to resume a
  /// live session, and a copy would be a different conversation from the one
  /// being watched. A session that has finished is continued in place.
  ///
  /// ponytail: never `claude stop`, which would end somebody's session from a
  /// tap on a phone.
  ///
  /// [waitForTranscript] gives a session this chat has just started a few
  /// seconds to write its first line.
  ///
  /// A session listed as running with no pid ([ClaudeAgent.liveWithoutPid],
  /// or any row with [running], for one the CLI has just said runs) is
  /// neither: there is nothing to follow it by,
  /// and `--resume` of it is refused. Its history is shown, and [restart]
  /// looks for its process again.
  Future<void> continueFrom(
    ClaudeAgent agent, {
    bool waitForTranscript = false,
    bool running = false,
  }) async {
    await _reset();
    _composing = false;
    _sessionId = agent.sessionId;
    _pickedFrom = agent.sessionId;
    // --resume finds a transcript only from the directory it was written
    // under: a continuation or a fork starts there, not in the chat's folder.
    _sessionCwd = agent.cwd.isEmpty ? null : agent.cwd;
    final pid = agent.pid;
    final held = pid == null && (running || agent.liveWithoutPid);
    if (waitForTranscript) {
      final found = await _awaitTranscript(agent.sessionId);
      if (_disposed || _pickedFrom != agent.sessionId) return;
      if (!found) {
        // Started, and nothing written after every look: said, not left
        // silent. What was sent stays in the outbox as not yet answered and
        // is never sent again from here; Retry only waits again.
        _noTranscript = agent;
        _say(
          ChatNotice(
            'Claude started on the host, but its session hasn\'t written '
            'anything yet.',
            failed: true,
            retry: retryTranscript,
          ),
        );
        return;
      }
    }
    if (_disposed || _pickedFrom != agent.sessionId) return;
    final read = await _loadHistory(
      agent.sessionId,
      keepRunning: pid != null,
      wait: waitForTranscript,
    );
    if (_disposed) return;
    // The task list, from the session's own store, whatever the history said.
    unawaited(_readTasks());
    if (held) {
      _heldLive = agent;
      _ended = true;
      final id = agent.id;
      _say(
        ChatNotice(
          '“${agent.name}” is running on the host, but `claude agents` lists '
          'no process for it to follow, so it is not watched here yet. Pick '
          'it again in the sessions list in a moment'
          '${id == null ? '.' : ', or open it with `claude attach $id`.'}',
          failed: true,
        ),
      );
      unawaited(restoreOutbox());
      return;
    }
    if (pid != null) {
      // Unreadable, it has said why; with nothing to follow from, nothing is
      // started either.
      if (read == null) {
        // Nothing to follow, but what waits for this session is still shown,
        // with why it cannot go, rather than being left out of sight.
        unawaited(restoreOutbox());
        return;
      }
      final pane = agent.interactive ? await _findPane(agent, pid) : null;
      if (_disposed) return;
      _retarget();
      _watching = agent;
      _waitingFor = agent.waitingFor;
      _say(
        ChatNotice(
          !agent.interactive
              ? 'Watching “${agent.name}” live.'
              : pane != null
              ? 'Watching “${agent.name}” live, in tmux pane $pane.'
              : 'Watching “${agent.name}”, read-only: $_readOnly',
        ),
      );
      await _follow(agent, pid: pid, from: read.from, carry: read.carry);
      // What was left unsent for this very session goes now that it is
      // followed; each message is looked for in its transcript first.
      unawaited(restoreOutbox());
      return;
    }
    _say(ChatNotice('Continuing “${agent.name}”.'));
    await start();
    unawaited(restoreOutbox());
  }

  /// How many times, ten seconds each, a session this chat has just started
  /// is waited for to write its transcript. A session with a prompt writes it
  /// at once; one given a picture writes it once the picture has been taken in,
  /// which under load can be well past one wait, and giving up after the first
  /// left the chat with no transcript and nothing watching.
  static int transcriptRounds = 12;

  /// The session a new chat started whose transcript never appeared in
  /// [transcriptRounds] looks: waited for again by [retryTranscript].
  ClaudeAgent? _noTranscript;

  /// Whether the chat is out of looks for a started session's transcript.
  bool get waitingForTranscript => _noTranscript != null;

  /// Waits for the started session's transcript again, and picks it up once
  /// it is there. Sends nothing.
  Future<void> retryTranscript() async {
    final agent = _noTranscript;
    if (agent == null || _disposed) return;
    return continueFrom(agent, waitForTranscript: true);
  }

  /// Waits, without drawing anything, for [sessionId]'s transcript to exist,
  /// for up to [transcriptRounds] looks of the host's own ten-second wait. It
  /// stops at once when the tab closes or another session is picked.
  Future<bool> _awaitTranscript(String sessionId) async {
    if (!_sessionIdShape.hasMatch(sessionId)) return true;
    for (var round = 0; round < transcriptRounds; round++) {
      if (_disposed || _pickedFrom != sessionId) return true;
      try {
        final bytes = await _readAll(
          historyCommand(sessionId, wait: true),
          const Duration(seconds: 40),
        );
        final first = bytes.indexOf(10);
        if (first > 0 &&
            int.tryParse(latin1.decode(bytes.sublist(0, first)).trim()) !=
                null) {
          return true;
        }
      } catch (_) {
        // Said by the history read that follows, if it still cannot.
        return true;
      }
    }
    return false;
  }

  /// Leaves whatever this chat shows for a new conversation, which the next
  /// message starts. Nothing is lost by it: a session being watched carries
  /// on untouched on the host, and one continued here is still listed there
  /// under its own id, with everything said in it.
  Future<void> newChat() async {
    await _reset();
    _sessionId = null;
    _pickedFrom = null;
    _composing = true;
    notifyListeners();
    unawaited(restoreOutbox());
  }

  Future<void> _reset() async {
    // What was typed for the session being left and not recorded yet: its
    // entry goes with the rest of the view, so it is said again, once the
    // view is new, where the user will see it.
    final unsent = [..._pending, for (final held in _held) held.said];
    _held.clear();
    _holdTimer?.cancel();
    _holdTimer = null;
    final leaving = _watching;
    await _stop();
    // Those still in the view as it goes: a message the session recorded in
    // the meantime has been replaced there by its own line, and was sent.
    final gone = [
      for (final said in unsent)
        if (_entries.contains(said)) said,
    ];
    _entries.clear();
    _running.clear();
    _orphans.clear();
    _asks.clear();
    _orphanAnswers.clear();
    _tasks.clear();
    _parked.clear();
    _context = null;
    _costUsd = null;
    _tokensIn = null;
    _tokensOut = null;
    _appliedEffort = null;
    _settingsProbed = false;
    _sessionCwd = null;
    _model = null;
    // A model picked was for the chat left, not for the next session.
    _alias = null;
    _effort = null;
    _watchedEffort = null;
    _effortTyped = false;
    // What was waiting to ask about the session being left, and how often it
    // had asked, is of no use to the one that replaces it.
    _askWhenSeen = false;
    // A revision's cut and fork were for the session left, not the next.
    _resumeAt = null;
    _fork = false;
    _subTries.clear();
    _shown++;
    _earlier = 0;
    _shownFrom = 0;
    _skipping = false;
    _read = 0;
    _loadingEarlier = false;
    _busy = false;
    _ended = false;
    _watching = null;
    _readOnly = null;
    _heldLive = null;
    _noTranscript = null;
    _refusedLive = null;
    _pending.clear();
    _dropped.clear();
    _pictures = 0;
    _endTurn();
    // The view is new, and so are the timers' targets: what waited to be
    // sent again is drawn again from the outbox, and no entry is lost track
    // of for having been added here.
    for (final timer in _retryTimers.values) {
      timer.cancel();
    }
    _retryTimers.clear();
    _retryRuns.clear();
    _addedHere.clear();
    if (_resuming) {
      // The same session on a new connection: its unsent messages are not
      // "moved off". They stay in the outbox, waiting, and are sent again
      // once the session is followed, after its transcript is looked in.
      for (final said in unsent) {
        said.keepInOutbox = true;
      }
      return;
    }
    for (final said in gone) {
      // Told it was not sent, so it is kept as failed, to be sent again by
      // hand if the user comes back to the session it was written for.
      unawaited(
        _outboxFailed(
          said.outboxKey,
          said.outboxId,
          'Not sent: you moved to another session before it was delivered.',
        ),
      );
      _toldGone.add(said);
      _say(ChatNotice(
        leaving == null
            ? 'Not sent: you moved to another session before it was '
                  'delivered. What you wrote: “${_excerpt(said.text)}”'
            : 'Not sent to “${leaving.name}”: you moved to another session '
                  'before it was delivered. What you wrote: '
                  '“${_excerpt(said.text)}”',
        failed: true,
      ));
    }
  }

  /// Messages [_reset] has already said were not sent, so [_movedOn] does
  /// not say it twice.
  final Set<ChatSaid> _toldGone = {};

  /// The tmux pane [agent], an interactive session, runs in — or null, with
  /// [_readOnly] saying why it cannot be typed into.
  Future<String?> _findPane(ClaudeAgent agent, int pid) async {
    final String answer;
    try {
      answer = utf8.decode(
        await _readAll(
          paneCommand(agent.sessionId, pid: pid),
          const Duration(seconds: 20),
        ),
        allowMalformed: true,
      );
    } catch (error) {
      _readOnly = 'where it runs could not be found out ($error), so it is '
          'not typed into from here.';
      return null;
    }
    final pane = RegExp(
      r'^sshbox:pane (%\d+)$',
      multiLine: true,
    ).firstMatch(answer)?.group(1);
    if (pane != null) return pane;
    final why = answer.trim();
    _readOnly = why.startsWith('sshbox:no ') || why.isEmpty
        ? 'it runs in a terminal outside tmux, or in a tmux this app does '
              'not use, so there is no way to type into it from here.'
        // The host's own words: tmux not installed, most likely.
        : 'it is in no tmux pane this app can reach — $why — so there is no '
              'way to type into it from here.';
    return null;
  }

  /// Starts a new conversation on the host as a background session, with
  /// [message] as its first, and watches it as any running session is
  /// watched: so it is listed with the others, can be pinned, carries on
  /// when the app closes, and is found again in the list. A chat started
  /// any other way, as a `claude -p` of this app's own, is listed only while
  /// its process lives, and would be lost from here the moment it ended.
  ///
  /// The first message goes on the command line rather than being typed in,
  /// so it arrives in one round trip and is never taken for a paste.
  ///
  /// Not with [pictures]: a path on `claude --bg`'s command line stays text,
  /// which Claude then reads as a file, measured on 2.1.286. So that session
  /// starts with no prompt — idle, `blocked`, waiting for one — and the
  /// message is pasted into it as into any running session, which makes its
  /// pictures pictures.
  Future<void> _startInBackground(
    String message, [
    List<ChatPicture> pictures = const [],
    PictureUpload? upload,
    ({String key, String id})? kept,
  ]) async {
    final said = ChatSaid(message, mine: true, pictures: pictures)
      ..delivery = Delivery.sending
      ..outboxKey = kept?.key
      ..outboxId = kept?.id;
    _busy = true;
    _say(said);
    // The session's short id once `--bg` has started one: from then on the
    // message is in a session, and a failure after it is not a start that
    // failed.
    String? started;
    try {
      final channel = await open(
        backgroundCommand(
          pictures.isEmpty ? message : '',
          cwd: startFolder,
          permission: _permission,
          model: _alias,
          effort: _effort,
        ),
      );
      final String output;
      try {
        output = await utf8.decoder
            .bind(channel.output)
            .join()
            .timeout(startTimeout);
      } finally {
        channel.close();
      }
      final id = backgroundId(output);
      started = id;
      // A session with the prompt on its command line exists: the host took
      // the message, and the transcript the session writes next holds it.
      if (id != null && pictures.isEmpty) {
        unawaited(_outboxDelivered(said.outboxKey, said.outboxId, null));
      }
      if (id == null) {
        final why = _plain(output).trim();
        throw SshSessionException(
          why.isEmpty ? 'The host started no session.' : why,
        );
      }
      // The tab closed while `--bg` answered: the session carries on, listed
      // on the host, and nothing more is asked of it from here.
      if (_disposed) return;
      // Listed the moment `--bg` returns, measured; a slow host gets a few
      // more looks. A user's host listed it running with no pid at first, and
      // a row with no pid was resumed, which the CLI refuses as running in
      // the background: so while it is listed running the looks go on, as
      // many again, until it has one. One listed finished, as `--resume`
      // takes, is continued.
      ClaudeAgent? agent;
      for (var look = 0; look < 10; look++) {
        if (look > 0) await Future<void>.delayed(startLook);
        if (_disposed) return;
        agent =
            (await agents()).where((row) => row.id == id).firstOrNull ?? agent;
        if (agent == null ? look == 4 : !agent.liveWithoutPid) break;
      }
      if (agent == null) {
        throw SshSessionException(
          'It started as $id, but `claude agents` does not list it. Open it '
          'in a terminal with `claude attach $id`.',
        );
      }
      // Something else was picked meanwhile, or the tab closed: the new
      // session stays on the host, in the list, and this chat shows what was
      // picked, if anything.
      if (!_composing || _disposed) return;
      if (pictures.isNotEmpty) {
        // Nothing to follow yet, a session writing its transcript only once
        // it has a prompt: what it records of this is drawn once it does.
        // The target here is the session just started, which nothing has
        // replaced: the gate is passed with the target as it stands, and
        // still checked inside after each wait.
        await _deliver(
          said,
          agent,
          _target,
          _replaced.future,
          upload: upload,
          confirm: false,
          hold: false,
        );
        if (said.delivery == Delivery.failed) {
          // The session is there: its pictures go to it, not to another.
          said.startedAs = id;
          return;
        }
        unawaited(_outboxDelivered(said.outboxKey, said.outboxId, null));
      }
      _busy = false;
      // Still running with no pid after every look: held, not resumed.
      await continueFrom(agent, waitForTranscript: true);
    } catch (error) {
      if (started != null) return _startedButNot(said, started, error);
      final refused = '$error'.contains('Workspace not trusted');
      said
        ..delivery = Delivery.failed
        ..why = refused
            ? 'Not started in ${startFolder ?? 'the login folder'}: $error '
                  'Trusting a folder is done in Claude Code itself; or choose '
                  'another folder.'
            : error is TimeoutException
            ? 'Not known whether it started: the host did not answer within '
                  '${startTimeout.inSeconds} s. Check the sessions list '
                  'before sending it again.'
            : 'Not started: $error'
        ..refusedFolder = refused ? (startFolder ?? '') : null;
      // Kept as failed, for the user to send again.
      unawaited(_outboxFailed(said.outboxKey, said.outboxId, said.why));
    } finally {
      if (_composing) _busy = false;
      notifyListeners();
    }
  }

  /// How long `claude --bg` has to say which session it started.
  static Duration startTimeout = const Duration(seconds: 60);

  /// [said], a new chat's first message, whose session [id] did start but
  /// could then not be opened here. It is never started again by a Retry:
  /// without pictures the session holds it, so it is sent and the chat says
  /// where to find the session; with pictures it stays failed, and a Retry
  /// says to send it in that session.
  void _startedButNot(ChatSaid said, String id, Object error) {
    final where = 'Find it in the sessions list, or open it with '
        '`claude attach $id`.';
    final text = '$error'.contains(id) ? '$error' : 'It started as $id, but '
        '$error $where';
    if (said.pictures.isEmpty) {
      said
        ..delivery = null
        ..why = null;
      _say(ChatNotice(text, failed: true));
      return;
    }
    said
      ..delivery = Delivery.failed
      ..why = 'Not sent: $text'
      ..startedAs = id;
    unawaited(_outboxFailed(said.outboxKey, said.outboxId, said.why));
  }

  /// What the page does when the connection comes (back): a watched session
  /// is picked up again — its follow went with the old connection — one
  /// continued here is started again, or restarted if it had ended, and a
  /// chat not yet begun waits for its first message.
  Future<void> resume() async {
    final watching = _watching;
    // Same session, new connection: what was waiting to be sent for it is
    // not left behind (see [_reset]) and goes again as soon as it can.
    _resuming = true;
    try {
      if (watching != null) {
        await continueFrom(watching);
      } else if (!_composing) {
        await (_ended ? restart() : start());
      }
    } finally {
      _resuming = false;
    }
    if (!_disposed) _retryNow();
  }

  /// Set while [resume] picks the same session up again on a new connection.
  bool _resuming = false;

  /// Follows [agent]'s transcript from byte [from], starting with [carry] —
  /// the start of a line the history read stopped in the middle of, which the
  /// follow's first bytes finish.
  Future<void> _follow(
    ClaudeAgent agent, {
    required int pid,
    required int from,
    required List<int> carry,
  }) async {
    if (_disposed) return;
    final CommandChannel channel;
    try {
      channel = await open(
        followCommand(agent.sessionId, from: from, pid: pid),
      );
    } catch (error) {
      _say(ChatNotice('It could not be followed live: $error', failed: true));
      return;
    }
    // The tab closed while the host answered: the tail is ended at once.
    if (_disposed) {
      channel.close();
      return;
    }
    _follower = channel;
    _sessionGone = false;
    Stream<List<int>> bytes() async* {
      if (carry.isNotEmpty) yield carry;
      yield* channel.output;
    }

    _followed = const Utf8Decoder(allowMalformed: true)
        .bind(bytes())
        .transform(const LineSplitter())
        .listen(_onFollowed, onDone: () => _followDone(agent));
  }

  /// One line the watched session wrote, drawn as a live turn is.
  void _onFollowed(String line) {
    final text = line.trim();
    if (text.isEmpty) return;
    if (text == 'sshbox:ended') {
      _sessionGone = true;
      return;
    }
    // Not a transcript line: the host saying why it cannot follow.
    if (!text.startsWith('{')) {
      _say(ChatNotice(text, failed: true));
      return;
    }
    var consumed = false;
    try {
      final event = jsonDecode(text);
      if (event is Map<String, dynamic>) consumed = _confirm(event);
    } catch (_) {
      // Drawn or not by the replay, which reads it again.
    }
    if (!consumed) _replay(text);
    notifyListeners();
  }

  void _followDone(ClaudeAgent agent) {
    _followed = null;
    _follower = null;
    // Not followed, nothing here can tell how the turn goes on.
    _endTurn();
    if (!_sessionGone) {
      _say(
        ChatNotice(
          'Stopped following “${agent.name}”. It picks up again when the '
          'connection is back, or tap it in the list.',
        ),
      );
      return;
    }
    _sessionGone = false;
    _continueEnded(agent);
  }

  /// Why a message did not go to a session that has ended. Plain, and the same
  /// wherever that is found out: the bubble keeps its text and its entry in
  /// the outbox, and Retry sends it to the session continued.
  /// The session [_continueEnded] last found gone: what then fails for the
  /// chat having moved says that it ended, not that the user moved.
  String? _endedSession;

  static const sessionEndedWhy = 'The session ended before this was sent.';

  /// [agent], which this chat was watching, is no longer running — the host
  /// restarted, or it was stopped. The chat goes on in the same conversation,
  /// continued in place, which is where what is sent from here now goes.
  /// Does nothing when the chat is no longer on that session.
  void _continueEnded(ClaudeAgent agent) {
    final watching = _watching;
    if (_disposed || watching == null || watching.sessionId != agent.sessionId) {
      return;
    }
    _endedSession = agent.sessionId;
    _watching = null;
    _retarget();
    // What was in flight when it stopped is history now, not a spinner.
    for (final run in _running.values) {
      run.result = '';
    }
    _running.clear();
    _say(
      ChatNotice(
        '“${agent.name}” is no longer running on the host. What you send '
        'from here now continues it.',
      ),
    );
    // No longer live, so it resumes in place: the same conversation.
    unawaited(_stopFollowing());
    unawaited(start());
  }

  /// Whether [agent] is safe to type into, by what `claude agents` says of
  /// it, every case measured on throwaway sessions:
  /// - `done`, waiting for its next message: taken as the next turn.
  /// - `working`, mid-turn: queued behind the turn and answered after it.
  /// - `blocked` while `idle`, with nothing in `waitingFor`: its turn ended
  ///   on a question for the user, or it was started with no prompt and
  ///   waits for one. What is typed is the answer.
  ///
  /// A session at a dialog is `blocked` too, but `waiting`, with what it is
  /// waiting on in `waitingFor` — `permission prompt` for a tool to approve.
  /// That, a state a later CLI adds, or none at all is refused, since a
  /// keystroke there could answer a prompt nobody meant to answer.
  static bool _typeable(ClaudeAgent agent) => switch (agent.state) {
    'done' || 'working' => true,
    'blocked' => agent.status == 'idle' && agent.waitingFor == null,
    _ => false,
  };

  /// Messages typed into the watched session that it has not recorded yet.
  final List<ChatSaid> _pending = [];

  /// Settled when the session records the message it is keyed by.
  final Map<ChatSaid, Completer<void>> _recorded = {};

  /// One message at a time goes into the session: two attaches typing at
  /// once would interleave their keystrokes.
  Future<void> _typing = Future.value();

  /// Types [message] into [agent], the session being watched, rather than
  /// into a Claude of this chat's own: shown at once as being sent, and as
  /// sent only when the session's own transcript has it.
  void _typeInto(
    ClaudeAgent agent,
    String message, [
    List<ChatPicture> pictures = const [],
    PictureUpload? upload,
    ({String key, String id})? kept,
  ]) {
    final said = ChatSaid(message, mine: true, pictures: pictures)
      ..delivery = Delivery.sending
      ..outboxKey = kept?.key
      ..outboxId = kept?.id;
    _pending.add(said);
    _recorded[said] = Completer<void>();
    _say(said);
    // For the session the user is looking at as they send: another picked
    // before it goes in leaves it unsent, see [_movedOn].
    final target = _target;
    final replaced = _replaced.future;
    // Whatever goes wrong, the message says it was not delivered rather than
    // sitting at "sending", and the next one still gets its turn.
    _typing = _typing.then(
      (_) => _deliver(said, agent, target, replaced, upload: upload)
          .catchError(
        (Object error) => _undelivered(said, 'Not delivered: $error'),
      ),
    );
  }

  /// [said] was meant for [agent], and this chat has gone to another session
  /// or process since: it is not typed anywhere. Told where the user now
  /// looks, with what they wrote, since the view it was in may be gone.
  ///
  /// [typed] says it had already been typed into the session's input line,
  /// and only the Enter that sends it was held back.
  void _movedOn(ChatSaid said, ClaudeAgent agent, {bool typed = false}) {
    final name = '“${agent.name}”';
    _undelivered(
      said,
      typed
          ? 'Typed into $name but not sent: this chat moved off it first. It '
                'is in its input line at the terminal.'
          : 'Not sent: this chat moved off $name first.',
    );
    // Left behind by a reconnect, not by moving to another session: it
    // waits in the outbox, and is drawn again with the session.
    if (_disposed || said.keepInOutbox) return;
    // Said by [_reset] already, unless this adds what it could not know: that
    // the text was typed into the session's input line.
    if (_toldGone.remove(said) && !typed) return;
    if (_entries.contains(said) && !typed) return;
    _say(ChatNotice(
      typed
          ? 'Typed into $name but not sent: you moved to another session '
                'first. It is in its input line at the terminal. What you '
                'wrote: “${_excerpt(said.text)}”'
          : 'Not sent to $name: you moved to another session before it was '
                'delivered. What you wrote: “${_excerpt(said.text)}”',
      failed: true,
    ));
  }

  /// [said]'s pictures put on the host by [upload], by their number — or
  /// null, with [said] saying why not.
  Future<Map<int, String>?> _uploaded(
    ChatSaid said,
    PictureUpload? upload,
  ) async {
    if (said.pictures.isEmpty) return const {};
    if (upload == null) {
      _undelivered(
        said,
        'Not sent: this connection cannot put a picture on '
        'the host, which a session there needs to be sent one.',
      );
      return null;
    }
    final paths = <int, String>{};
    for (final picture in said.pictures) {
      try {
        paths[picture.number] = await upload(picture);
      } catch (error) {
        _undelivered(
          said,
          'Not sent: ${picture.name} could not be put on '
          'the host ($error).',
        );
        return null;
      }
    }
    return paths;
  }

  /// Messages sent to a session that was mid-turn, kept here until it is
  /// idle: Claude Code would queue them itself, but a message queued there
  /// cannot be taken back from here, and one held here can.
  final List<_Held> _held = [];
  Timer? _holdTimer;
  bool _draining = false;

  /// How often a held message looks for the session to be idle.
  Duration holdEvery = const Duration(seconds: 3);

  /// Whether [said] is held here, and so can be taken back.
  bool isHeld(ChatSaid said) => _held.any((held) => held.said == said);

  /// A session in a tmux pane that is not waiting for a message: mid-turn, or
  /// asking something at its terminal. Nothing is typed into it, and a
  /// message for it waits.
  static bool _paneNotReady(ClaudeAgent agent) =>
      agent.interactive && (agent.waitingFor != null || agent.status != 'idle');

  /// Mid-turn, with nothing asked of the user: what the session's list row
  /// says, whichever kind of session it is.
  ///
  /// A background session whose turn is over while a shell it started with
  /// `run_in_background` still runs is not mid-turn, though `claude agents`
  /// calls it `busy`. Measured on 2.1.287 with a throwaway `claude --bg`
  /// that started `sleep 600` that way and ended its turn: its row read
  /// `"status":"busy","state":"done"`, its `~/.claude/sessions/<pid>.json`
  /// `"status":"shell"`, with no `waitingFor` in either, and the attach drew
  /// `done … · 1 shell still running` over an empty `❯`. A message typed
  /// into it through `claude attach` then was taken at once as a new turn
  /// and answered, the row going `working` and back to `busy`, `done`. So
  /// `done` wins over `busy`: held, a message waited for the shell — hours,
  /// for a polling loop — where Claude Code itself takes it.
  static bool _busyNow(ClaudeAgent agent) =>
      agent.waitingFor == null &&
      (agent.state == 'working' ||
          (agent.status == 'busy' && agent.state != 'done'));

  void _hold(
    ChatSaid said,
    ClaudeAgent agent,
    int target,
    Future<void> replaced,
    PictureUpload? upload,
  ) {
    // Not pending: nothing is typed, so nothing is to be recorded yet.
    _pending.remove(said);
    final recorded = _recorded.remove(said);
    if (recorded != null && !recorded.isCompleted) recorded.complete();
    said.delivery = Delivery.queued;
    _held.add(_Held(said, agent, target, replaced, upload));
    _holdTimer ??= Timer.periodic(
      holdEvery,
      (_) => unawaited(_drainHeld()),
    );
    if (!_disposed) notifyListeners();
  }

  /// Types the oldest held message once the session is idle, one at a time;
  /// the next waits for the turn that one starts to end.
  Future<void> _drainHeld() async {
    if (_draining || _held.isEmpty || _disposed) return;
    _draining = true;
    try {
      final first = _held.first;
      void failAll(String why, {bool transient = false}) {
        for (final held in [..._held]) {
          _undelivered(held.said, why, transient: transient);
        }
        _held.clear();
      }

      if (!_current(first.target)) {
        _held.remove(first);
        _movedOn(first.said, first.agent);
        return;
      }
      final ClaudeAgent? now;
      try {
        now = (await agents())
            .where((row) => row.sessionId == first.agent.sessionId)
            .firstOrNull;
      } catch (error) {
        return failAll('Not sent: could not check on “${first.agent.name}”: '
            '$error', transient: true);
      }
      // Taken back, or the chat moved off, while the host answered.
      if (_disposed || !_held.contains(first)) return;
      if (now == null || !now.live) {
        failAll(sessionEndedWhy);
        _continueEnded(first.agent);
        return;
      }
      if (_busyNow(now) || _paneNotReady(now)) return;
      _held.remove(first);
      first.said.delivery = Delivery.sending;
      _pending.add(first.said);
      _recorded[first.said] = Completer<void>();
      notifyListeners();
      await _deliver(
        first.said,
        first.agent,
        first.target,
        first.replaced,
        upload: first.upload,
        hold: false,
      ).catchError(
        (Object error) => _undelivered(first.said, 'Not delivered: $error'),
      );
    } finally {
      _draining = false;
      if (_held.isEmpty) {
        _holdTimer?.cancel();
        _holdTimer = null;
      }
    }
  }

  /// With [confirm] false, done once it is typed: a session that has just
  /// started, which nothing follows yet.
  Future<void> _deliver(
    ChatSaid said,
    ClaudeAgent agent,
    int target,
    Future<void> replaced, {
    PictureUpload? upload,
    bool confirm = true,
    bool hold = true,
  }) async {
    // What it is doing now, not what the list said when it was picked.
    final ClaudeAgent? now;
    try {
      now = (await agents())
          .where((row) => row.sessionId == agent.sessionId)
          .firstOrNull;
    } catch (error) {
      return _undelivered(said, 'Could not check on it first: $error',
          transient: true);
    }
    if (!_current(target)) return _movedOn(said, agent);
    if (now == null || !now.live) {
      _undelivered(said, sessionEndedWhy);
      // What the chat watches is gone: it goes on in the session continued
      // from where it ended, which is where Retry then sends this.
      _continueEnded(agent);
      return;
    }
    // Busy, or older messages are still held: kept here, nothing typed, so
    // they go one turn each and in the order they were sent.
    if (hold &&
        (_held.isNotEmpty ||
            _draining ||
            _busyNow(now) ||
            _paneNotReady(now))) {
      return _hold(said, agent, target, replaced, upload);
    }
    if (now.interactive) return _typeIntoPane(said, agent, now, target, upload);
    final openTerminal = this.openTerminal;
    if (openTerminal == null) {
      return _undelivered(said, 'This connection cannot open a terminal on '
          'the host, which typing into a session needs.');
    }
    final id = now.id;
    if (id == null) {
      return _undelivered(said, 'This session has no id that can be '
          'attached to.');
    }
    if (!_typeable(now)) {
      return _undelivered(said, '“${agent.name}” is waiting for '
          '${now.waitingText ?? 'something'} on the host'
          '${now.state == null ? '' : ' (${now.state})'}. Open it in a '
          'terminal with `claude attach $id` to answer it.');
    }
    if (!_sessionIdShape.hasMatch(id)) {
      return _undelivered(said, 'This session has no id that can be '
          'attached to.');
    }
    final paths = await _uploaded(said, upload);
    if (paths == null) return;
    // The upload is a long wait, and what it put on the host is for the
    // session this was sent for: nothing is opened for another.
    if (!_current(target)) return _movedOn(said, agent);
    final CommandChannel terminal;
    try {
      terminal = await openTerminal(attachCommand(id));
    } catch (error) {
      return _undelivered(said, 'Could not open it on the host: $error',
          transient: true);
    }
    final drawn = Completer<void>();
    // What the attach shows, kept as a terminal would, to see each picture
    // become its chip; the size is the one [openTerminal] gives.
    final shown = Terminal(maxLines: 200)..resize(120, 40);
    final screen = const Utf8Decoder(allowMalformed: true)
        .bind(terminal.output)
        .listen(
          (chunk) {
            shown.write(chunk);
            // Its input line: the TUI is up and a paste lands in it.
            if (chunk.contains('❯') && !drawn.isCompleted) drawn.complete();
          },
          onDone: () {
            if (!drawn.isCompleted) drawn.completeError('closed');
          },
          onError: (Object _) {},
        );
    try {
      try {
        // Until its input line is drawn, or the chat moves on: an attach to
        // a session nobody is looking at is not held for the timeout.
        await Future.any([drawn.future, replaced]).timeout(deliveryTimeout);
      } catch (_) {
        return _undelivered(said, '“${agent.name}” did not come up to type '
            'into. Open it in a terminal with `claude attach $id`.',
            transient: true);
      }
      if (!_current(target)) return _movedOn(said, agent);
      // A moment for the rest of the screen to settle under the prompt.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!_current(target)) return _movedOn(said, agent);
      // Somebody's draft at a terminal attached to it: typed after, this
      // would go as one message with it. Nothing is typed, no Enter.
      if (inputLine(shown)?.isNotEmpty ?? false) {
        return _undelivered(said, 'Not typed: ${_draftWhy(agent)}');
      }
      final parts = segments(said.text, paths);
      // Counted from what the line already shows, and with every
      // `[Image #N]` typed as text: a picture goes on once there is one more
      // than those, never at a count text of the user's own could make.
      var chips = chipsIn(_screenLines(shown));
      var wrote = false;
      for (final part in parts) {
        // Before each part, not once: a picture waits for its chip, and a
        // chat that moved on meanwhile writes no more of it. What was written
        // before is in the session's input line, which is what is said.
        if (!_current(target)) return _movedOn(said, agent, typed: wrote);
        terminal.write(Uint8List.fromList(utf8.encode(part.keys)));
        wrote = true;
        if (part.picture) {
          await _chipShown(shown, ++chips);
        } else {
          chips += _anyChip.allMatches(part.keys).length;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // Typed, and the chat has moved on since: not sent with Enter, which
      // would answer in a session nobody is looking at.
      if (!_current(target)) return _movedOn(said, agent, typed: true);
      // Again right before Enter, as [paneCommand] does: what was typed at
      // the terminal meanwhile is in the same line, and Enter would send
      // both. A paste is not checked, Claude Code drawing it as a
      // placeholder of its own, and chips are left out on both sides, a
      // picture whose chip never came having gone on without it.
      final typed = typedLine(parts);
      if (typed != null &&
          inputLine(shown)?.replaceAll('[Image]', '') != typed) {
        return _undelivered(said, 'Typed into “${agent.name}” but not sent — '
            '${_draftWhy(agent, meanwhile: true)} It is in its input line at '
            'the terminal.');
      }
      terminal.write(Uint8List.fromList(const [13]));
      if (!confirm) {
        said.delivery = null;
        return;
      }
      // Sent only once the session has it: recorded as its next turn, or
      // queued behind the one it is running.
      try {
        await _recorded[said]!.future.timeout(deliveryTimeout);
      } on TimeoutException {
        _undelivered(said, 'Not delivered: “${agent.name}” did not record it '
            'within ${deliveryTimeout.inSeconds} s. It may be waiting for '
            'something on the host — open it in a terminal with '
            '`claude attach $id` to see.', transient: true);
      }
    } finally {
      await screen.cancel();
      // The attach goes; the session keeps running either way.
      terminal.close();
    }
  }

  /// Types [said] into the tmux pane [agent], an interactive session, runs
  /// in: the way in that a terminal somebody typed `claude` into has, the
  /// CLI giving it no id to attach to. [now] is what `claude agents` says of
  /// it this moment; the host checks again right before each keystroke, see
  /// [paneCommand].
  ///
  /// Only between turns: mid-turn a permission prompt can come up at any
  /// moment, and a digit alone answers one. A message sent then is held in
  /// the outbox and typed once the turn is over and nothing is asked at the
  /// terminal (see [_paneNotReady]); the refusals below are the backstop for
  /// a session that changed between that look and the keys.
  Future<void> _typeIntoPane(
    ChatSaid said,
    ClaudeAgent agent,
    ClaudeAgent now,
    int target,
    PictureUpload? upload,
  ) async {
    final name = '“${agent.name}”';
    final readOnly = _readOnly;
    if (readOnly != null) return _undelivered(said, 'Not typed: $readOnly');
    final waitingFor = now.waitingFor;
    if (waitingFor != null) {
      return _undelivered(said, '$name is waiting for ${now.waitingText} at '
          'its terminal. Answer it there, then send this again.');
    }
    if (now.status != 'idle') {
      return _undelivered(said, '$name is in the middle of a turn. Send this '
          'again once it has finished: typed now, it could land in a '
          'question the turn asks at its terminal.');
    }
    // Taken now: the session can record it before the host has finished
    // saying it typed it, and recording it lets this go.
    final recorded = _recorded[said]?.future;
    final paths = await _uploaded(said, upload);
    if (paths == null) return;
    if (!_current(target)) return _movedOn(said, agent);
    final parts = [
      for (final part in segments(said.text, paths))
        (
          keys: utf8.encode(part.keys),
          picture: part.picture,
          tokens: part.picture
              ? 0
              : _anyChip.allMatches(part.keys).length,
        ),
    ];
    final keys = Uint8List.fromList([for (final part in parts) ...part.keys]);
    final String answer;
    try {
      final channel = await open(
        paneCommand(
          agent.sessionId,
          pid: now.pid!,
          parts: [
            for (final part in parts)
              (
                length: part.keys.length,
                picture: part.picture,
                tokens: part.tokens,
              ),
          ],
          chipWait: chipTimeout,
        ),
      );
      try {
        // Opened, and the chat moved on meanwhile: nothing is written, so the
        // host's script gets no keys and types none.
        if (!_current(target)) {
          _movedOn(said, agent);
          return;
        }
        channel.write(keys);
        answer = await utf8.decoder
            .bind(channel.output)
            .join()
            .timeout(const Duration(seconds: 30));
      } finally {
        channel.close();
      }
    } catch (error) {
      return _undelivered(said, 'Not delivered: $error', transient: true);
    }
    if (!RegExp(r'^sshbox:typed ', multiLine: true).hasMatch(answer)) {
      final code = RegExp(
        r'^sshbox:no (\w+)',
        multiLine: true,
      ).firstMatch(answer)?.group(1);
      final why = switch (code) {
        'terminal' || 'pane' => '$name is no longer in a tmux pane here.',
        'gone' => '$name is no longer running.',
        'busy' => '$name has started a turn, or is asking something at its '
            'terminal. Send this again once it is waiting for a message.',
        'foreground' => 'Something is in front of $name in its pane: it is '
            'suspended, or another program runs there. Bring it back at that '
            'terminal first.',
        'dialog' => '$name is showing a question or a picker at its '
            'terminal. Answer it there first.',
        'draft' => _draftWhy(agent),
        _ => answer.trim().isEmpty
            ? 'The host said nothing.'
            : 'tmux would not take it: ${answer.trim()}',
      };
      return _undelivered(
        said,
        answer.contains('sshbox:pasted')
            ? 'Typed into $name but not sent — $why It is in its input line '
                  'at the terminal.'
            : 'Not typed: $why',
        // The session started a turn between the check and the keys, or a
        // question is up at its terminal that the listing did not show yet:
        // nothing was typed, so it goes again, slowly, once that is over.
        transient:
            (code == 'busy' || code == 'dialog') &&
            !answer.contains('sshbox:pasted'),
      );
    }
    try {
      await recorded?.timeout(deliveryTimeout);
    } on TimeoutException {
      _undelivered(said, 'Not delivered: $name did not record it within '
          '${deliveryTimeout.inSeconds} s. Look at its terminal to see why.',
          transient: true);
    }
  }

  /// [said] did not arrive. Kept as failed in the outbox, with [why], and
  /// when the cause is [transient] — a connection coming back, a session
  /// busy — tried again by itself, a few times and slowly (see
  /// [outboxBackoff]); anything else waits for the user's Retry.
  void _undelivered(ChatSaid said, String why, {bool transient = false}) {
    said
      ..delivery = Delivery.failed
      ..why = why;
    _pending.remove(said);
    final recorded = _recorded.remove(said);
    if (recorded != null && !recorded.isCompleted) recorded.complete();
    // A message left behind by a reconnect's reset is still waiting in the
    // outbox for the same session: that is not a failure to record.
    if (!said.keepInOutbox) {
      unawaited(
        _outboxFailed(said.outboxKey, said.outboxId, why, transient: transient),
      );
      if (transient && !_disposed) unawaited(_scheduleRetry(said));
    }
    if (!_disposed) notifyListeners();
  }

  /// Whether the connection to the host is known to be down or being made
  /// again, as the session says it. Null [connected] knows nothing.
  bool get _hostDown {
    final connected = this.connected;
    return connected != null && !connected();
  }

  /// Up to this many characters are typed into the session as keys; more
  /// are pasted. Measured on 2.1.277: 695 characters written at once went in
  /// as typed, and 1868 were taken for a paste.
  static const _typedLimit = 600;

  /// What goes into the session's input line for [text].
  ///
  /// Typed, not pasted, when it is short enough to be taken for typing:
  /// from 2.1.277 the CLI records a paste as `<pasted_content>`, and Claude
  /// reads a message that is nothing but pasted text as something to ask
  /// about before following — measured, it answered "Should I follow it?"
  /// where the same words typed were simply done. Typed, a newline is
  /// Ctrl+J, which the input line takes as a new line (measured), and a tab
  /// becomes spaces, since Tab there takes a suggestion. A `!` first
  /// switches the input to bash mode and runs the rest as a shell command on
  /// the host — measured, even in plan mode — so a space goes before it,
  /// which keeps it a message (measured too).
  ///
  /// ponytail: longer than [_typedLimit] it is still a paste, which Claude
  /// may ask about first; typing it in pieces was tried, and a 1.8 KB message
  /// in 200-character pieces never arrived at all.
  ///
  /// Each `[Image #N]` in [text] with a path in [paths] is that path pasted
  /// on its own: measured on 2.1.286, a path pasted as a bracketed paste
  /// becomes the CLI's own `[Image #N]`, while one typed stays text. One
  /// with no path is typed as it reads.
  @visibleForTesting
  static List<({String keys, bool picture})> segments(
    String text, [
    Map<int, String> paths = const {},
  ]) {
    final parts = <({String text, String? path})>[];
    var at = 0;
    for (final match in pictureToken.allMatches(text)) {
      final path = paths[int.parse(match[1]!)];
      if (path == null) continue;
      parts.add((text: text.substring(at, match.start), path: path));
      at = match.end;
    }
    parts.add((text: text.substring(at), path: null));
    final pasted =
        parts.fold(0, (length, part) => length + _pasteable(part.text).length) >
        _typedLimit;
    final keys = <({String keys, bool picture})>[];
    for (final part in parts) {
      final clean = _pasteable(part.text);
      if (clean.isNotEmpty) {
        final typed = clean.replaceAll('\t', '  ');
        keys.add((
          keys: pasted
              ? '\x1b[200~$clean\x1b[201~'
              : keys.isEmpty && typed.startsWith('!')
              ? ' $typed'
              : typed,
          picture: false,
        ));
      }
      final path = part.path;
      if (path != null) {
        // No control at all in a path, a newline included: it is one line.
        final safe = path.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), '');
        keys.add((keys: '\x1b[200~$safe\x1b[201~', picture: true));
      }
    }
    return keys;
  }

  /// Waits, up to [chipTimeout], for [shown] — what an attach draws — to
  /// hold [count] pictures in its input line.
  Future<void> _chipShown(Terminal shown, int count) async {
    final deadline = DateTime.now().add(chipTimeout);
    while (chipsIn(_screenLines(shown)) < count) {
      if (DateTime.now().isAfter(deadline)) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  static List<String> _screenLines(Terminal shown) => [
    for (var line = 0; line < shown.buffer.height; line++)
      shown.buffer.lines[line].getText(),
  ];

  /// What [shown] has on screen now, its scrollback left out: a dialog that
  /// was cleared away is no longer in it.
  static List<String> _viewLines(Terminal shown) {
    final from = math.max(0, shown.buffer.height - shown.viewHeight);
    return [
      for (var line = from; line < shown.buffer.height; line++)
        shown.buffer.lines[line].getText(),
    ];
  }

  /// How many `[Image #N]` chips Claude Code's input line holds, in a screen
  /// of [lines]: from the last line that starts with its `❯`, the line
  /// before it holding the turns already sent.
  @visibleForTesting
  static int chipsIn(List<String> lines) {
    final at = lines.lastIndexWhere((line) => line.startsWith('❯'));
    if (at < 0) return 0;
    return lines
        .skip(at)
        .fold(0, (count, line) => count + _anyChip.allMatches(line).length);
  }

  /// Why nothing went into [agent]: text of somebody's at its terminal was
  /// in its input line — there already, or, with [meanwhile], typed there
  /// while this went in.
  static String _draftWhy(ClaudeAgent agent, {bool meanwhile = false}) =>
      meanwhile
      ? 'something was typed into “${agent.name}” at its terminal while '
            'this went in. Send or clear it there, so the two do not go as '
            'one.'
      : 'Something is typed into “${agent.name}” at its terminal and not '
            'sent yet. Send or clear it there first, so the two do not go as '
            'one.';

  /// What Claude Code's input line holds on [shown], an attach's screen:
  /// from its last line starting with `❯` down to the rule under the box,
  /// with no whitespace and every `[Image #N]` read as `[Image]`. Empty when
  /// nothing is typed there; null when no input line shows.
  ///
  /// The input line is one for every attach to a session, measured on
  /// 2.1.287: a draft typed at one terminal showed in an attach opened after
  /// it, and what that attach typed went on the end of it. So a draft of the
  /// user's at a terminal is read here before anything is typed, and the
  /// line again before Enter.
  @visibleForTesting
  static String? inputLine(Terminal shown) {
    final lines = _screenLines(shown);
    final at = lines.lastIndexWhere(
      (line) => line.trimLeft().startsWith('❯'),
    );
    if (at < 0) return null;
    final first = lines[at];
    final prompt = first.indexOf('❯');
    // A suggestion Claude Code shows in an empty line is drawn after the
    // cursor, which stays just after the `❯` (measured on 2.1.287: column 2
    // with the line empty, 9 with `abc def` in it): not a draft.
    final buffer = shown.buffer;
    if (buffer.absoluteCursorY == at && buffer.cursorX <= prompt + 2) {
      return '';
    }
    final text = StringBuffer(first.substring(prompt + 1));
    for (final line in lines.skip(at + 1)) {
      if (line.startsWith('─')) break;
      text.write(line);
    }
    return text
        .toString()
        .replaceAll(_anyChip, '[Image]')
        .replaceAll(RegExp(r'\s'), '');
  }

  /// What [inputLine] reads once [parts] are typed into an empty line, with
  /// no chips, or null when that cannot be said: a part pasted shows as
  /// Claude Code's own `[Pasted text #N]`, not as itself.
  @visibleForTesting
  static String? typedLine(List<({String keys, bool picture})> parts) {
    final line = StringBuffer();
    for (final part in parts) {
      if (part.picture) continue;
      if (part.keys.startsWith('\x1b[200~')) return null;
      line.write(part.keys);
    }
    return line
        .toString()
        .replaceAll(_anyChip, '')
        .replaceAll(RegExp(r'\s'), '');
  }

  /// Text as it may go into a paste: no escape, and no control but a newline
  /// or a tab. A paste ends at `ESC[201~`, so an escape left in it would end
  /// it early and let the rest be read as keys; the C1 controls go too, since
  /// some terminals read U+009B as an escape sequence of its own.
  static String _pasteable(String text) =>
      text.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '');

  /// What the session writing [event] says about a message typed into it:
  /// that it has taken it as a turn, or queued it behind the one it is on.
  ///
  /// True when the line is that message's delivery and nothing more, so it is
  /// not drawn again as a turn of the user's: a `queued_command`.
  bool _confirm(Map<String, dynamic> event) {
    if (_pending.isEmpty && _dropped.isEmpty) return false;
    final String? text;
    var queued = false;
    var delivered = false;
    switch (event['type']) {
      case 'queue-operation' when event['operation'] == 'enqueue':
        text = event['content'] as String?;
        queued = true;
      case 'queue-operation' when event['operation'] == 'remove':
        // Off the queue: delivered next, or dropped. Which, the record that
        // follows says; none within the timeout is a drop. See [_dequeued].
        _dequeued();
        return false;
      case 'attachment':
        // How a message sent while the session is mid-turn is recorded once
        // it is delivered into that turn: not as a user line, but as this.
        final attachment = event['attachment'];
        if (attachment is Map<String, dynamic> &&
            attachment['type'] == 'queued_command' &&
            attachment['prompt'] is String) {
          text = (attachment['prompt'] as String).replaceAll(_pasteTag, '');
          delivered = true;
        } else {
          text = null;
        }
      case 'user' when event['isMeta'] != true:
        final message = event['message'];
        text = message is Map<String, dynamic>
            ? _commandOrText(_userText(message['content']))
            : null;
      case 'system' when event['subtype'] == 'local_command':
        text = _commandOrText(event['content'] as String?);
      default:
        text = null;
    }
    if (text == null) return false;
    final key = _normal(text);
    // What reached the session is what was sent less what [_pasteable] took
    // out, so that is what is compared.
    final turn = event['uuid'] is String
        ? event['uuid'] as String
        : event['timestamp'] is String
        ? event['timestamp'] as String
        : null;
    var said = _pending
        .where((said) => _normal(_pasteable(said.text)) == key)
        .firstOrNull;
    if (said == null && delivered) {
      // One given up for dropped, whose delivery came after all, a slow tail
      // or a busy host: the failure is taken back, and it is the same
      // bubble that is delivered, without Retry, which would send it twice.
      said = _dropped
          .where((said) => _normal(_pasteable(said.text)) == key)
          .firstOrNull;
      if (said != null) {
        _dropped.remove(said);
        said
          ..delivery = null
          ..why = null;
        unawaited(_outboxDelivered(said.outboxKey, said.outboxId, turn));
        return true;
      }
    }
    if (said == null) return false;
    // Either way the session has it, and the attach can go.
    _recorded.remove(said)?.complete();
    // The transcript holds it as a turn of its own, or as delivered into the
    // running one: the only thing that makes it sent, so the outbox lets go
    // of it, remembering which turn was its proof. A message only queued by
    // the session is not yet: the session could still drop it.
    if (!queued) {
      unawaited(_outboxDelivered(said.outboxKey, said.outboxId, turn));
    }
    if (queued) {
      // Still pending: it moves to where the session puts it once taken.
      said.delivery = Delivery.queued;
      return false;
    }
    if (delivered) {
      // Delivered into the running turn, and shown where it was sent from:
      // no longer waiting.
      _pending.remove(said);
      said
        ..delivery = null
        ..why = null;
      return true;
    }
    // Taken as a turn: the session's own line is drawn in its place, where
    // the session put it.
    _pending.remove(said);
    _entries.remove(said);
    return false;
  }

  /// How long after the queue gave a message up, with no record that it was
  /// delivered, it is taken as dropped.
  final Duration dropGrace;

  /// A message sat in the session's queue and the queue gave it up. It runs
  /// next, which its own record says, or it was dropped. The record of a
  /// delivery follows the removal closely, so a message still queued after
  /// [dropGrace] is taken as dropped, and said not to have arrived.
  void _dequeued() {
    final said = _pending
        .where((said) => said.delivery == Delivery.queued)
        .firstOrNull;
    if (said == null) return;
    late final Timer timer;
    timer = Timer(dropGrace, () {
      _timers.remove(timer);
      if (_disposed || !_pending.contains(said)) return;
      _undelivered(
        said,
        'Not delivered: the session took it off its queue without running '
        'it. It may have been dropped when its turn ended.',
      );
      // Final for Retry, but not for the record: until its turn ends, a
      // delivery of it that comes late still resolves it.
      _dropped.add(said);
    });
    _timers.add(timer);
  }

  final Set<Timer> _timers = {};

  /// Messages given up for dropped, still matched by a late delivery until
  /// the turn ends.
  final Set<ChatSaid> _dropped = {};

  /// A command line in a transcript as it was typed, `/name args`, so a
  /// command typed from this chat is recognised; any other text as it is.
  static String? _commandOrText(String? text) {
    if (text == null) return null;
    final command = CommandTags.command(text);
    if (command == null) return text;
    return '/${command.name} ${command.args}'.trim();
  }

  /// [text] as two messages are compared: its pictures by place alone, since
  /// Claude numbers the chips a paste makes itself, and spaces as one.
  static String _normal(String text) => text
      .replaceAll(RegExp(r'\s*\[Image #\d+\]\s*'), ' [Image] ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');

  Future<void> _stopFollowing() async {
    final followed = _followed;
    final follower = _follower;
    _followed = null;
    _follower = null;
    // Cancelled first, so a follow stopped on purpose says nothing about it.
    await followed?.cancel();
    follower?.close();
  }

  /// What a session id looks like: a UUID, or the short form. Anything else
  /// is not looked for — the id comes from the host, and `find -name` would
  /// read a `*` in it as a pattern however it was quoted.
  static final _sessionIdShape = RegExp(r'^[0-9A-Za-z-]{8,64}$');

  /// Reads the end of [sessionId]'s transcript into the chat, drawn as a live
  /// turn is drawn, and says where it stopped: the byte a follow takes up
  /// from, and the start of a line it cut, which the follow finishes. A
  /// transcript that cannot be read costs its history, never the pick-up: it
  /// says why, and hands back null.
  ///
  /// [keepRunning] leaves a tool call whose result has not come yet
  /// spinning, for a session being followed, whose result is still to come;
  /// otherwise it is history, and marked done.
  Future<({int from, List<int> carry})?> _loadHistory(
    String sessionId, {
    bool keepRunning = false,
    bool wait = false,
  }) async {
    if (!_sessionIdShape.hasMatch(sessionId)) {
      _say(ChatNotice('This session has no id that can be looked up.'));
      return null;
    }
    final Uint8List bytes;
    try {
      bytes = await _readAll(
        historyCommand(sessionId, wait: wait, agent: _sub?.file),
        Duration(seconds: wait ? 40 : 20),
      );
    } catch (error) {
      _say(ChatNotice('Its earlier turns could not be read: $error'));
      return null;
    }
    // Malformed allowed: a cut by bytes can land inside a character.
    const text = Utf8Decoder(allowMalformed: true);
    final firstLine = bytes.indexOf(10);
    final size = firstLine < 0
        ? null
        : int.tryParse(latin1.decode(bytes.sublist(0, firstLine)).trim());
    if (size == null) {
      // Not a size: the host saying why there is nothing, as it said it.
      final reason = text.convert(bytes).trim();
      _say(
        ChatNotice(
          reason.isEmpty ? 'Its earlier turns could not be read.' : reason,
        ),
      );
      return null;
    }
    var body = bytes.sublist(firstLine + 1);
    _read = body.length;
    if (size > historyLimit) {
      // Read from the middle of a line; that line is only its end, and
      // [loadEarlier] reads it whole, from where it starts. [hasEarlier]
      // says there is more, for the page to offer it.
      final from = size - body.length;
      final cut = body.indexOf(10);
      if (cut < 0) {
        // All of it one event still being written, bigger than the read.
        body = Uint8List(0);
        _shownFrom = from;
        _skipping = true;
      } else {
        body = body.sublist(cut + 1);
        _shownFrom = from + cut + 1;
      }
    }
    // Only whole lines are drawn; what follows the last one is a line still
    // being written, for the follow to finish.
    final whole = body.lastIndexOf(10) + 1;
    _replayingHistory = true;
    try {
      for (final line in const LineSplitter().convert(
        text.convert(body.sublist(0, whole)),
      )) {
        _replay(line);
      }
    } finally {
      _replayingHistory = false;
    }
    if (!keepRunning) {
      for (final run in _running.values) {
        run.result = '';
      }
      _running.clear();
      _endTurn();
    }
    notifyListeners();
    return (from: size, carry: body.sublist(whole));
  }

  /// What [command] prints, whole, once the host closes it. A host that
  /// never closes the channel costs what was being read, not the chat.
  Future<Uint8List> _readAll(String command, Duration timeout) async {
    final channel = await open(command);
    try {
      return await channel.output
          .fold(BytesBuilder(copy: false), (all, chunk) => all..add(chunk))
          .then((all) => all.takeBytes())
          .timeout(timeout);
    } finally {
      channel.close();
    }
  }

  /// Reads the transcript from before what is shown and draws it above,
  /// through the same handlers the history and the follow go through:
  /// [earlierChunk] at a time, going on until something to show turns up or
  /// the start is reached, and never much past [transcriptBudget] in all.
  ///
  /// Every chunk ends where a line starts, so no event is read in halves: a
  /// line a chunk cut into is not drawn from it, and the next chunk ends where
  /// that line starts and reads it whole. One event bigger than a whole chunk
  /// cannot be held that way; it is left out, and the chat says so where it
  /// was.
  ///
  /// Throws with why, when the host could not hand it over.
  Future<void> loadEarlier() async {
    final sessionId = _pickedFrom;
    if (sessionId == null || _loadingEarlier || !canLoadEarlier) return;
    final shown = _shown;
    _loadingEarlier = true;
    notifyListeners();
    final older = <ChatEntry>[];
    // Calls in what is read whose result is not in it, nor in anything read
    // before: still running, for a session being watched.
    final running = <String, ChatToolRun>{};
    var drew = false;
    try {
      while (!drew && canLoadEarlier) {
        final end = _shownFrom;
        final start = math.max(0, end - earlierChunk);
        final body = await _readAll(
          earlierCommand(sessionId, from: start, to: end, agent: _sub?.file),
          const Duration(seconds: 30),
        );
        // Another session picked meanwhile: this one's turns are not its.
        if (shown != _shown) return;
        if (body.length != end - start) {
          throw SshSessionException(
            'The transcript is not what it was on the host. Pick the '
            'session again to read it afresh.',
          );
        }
        _read += body.length;
        var lineEnd = body.length;
        if (_skipping) {
          // What follows the last line break is more of the event given up
          // on; before it, lines again.
          lineEnd = body.lastIndexOf(10) + 1;
          if (lineEnd == 0) {
            _shownFrom = start;
            continue;
          }
          _skipping = false;
        }
        final whole = start == 0 ? 0 : body.indexOf(10) + 1;
        if (start > 0 && whole == lineEnd && lineEnd == body.length) {
          // One line, all of this chunk and more before it.
          _skipping = true;
          _shownFrom = start;
          older.insert(
            0,
            ChatNotice(
              'An event bigger than ${earlierChunk ~/ (1024 * 1024)} MB is '
              'left out here; it is on the host.',
            ),
          );
          continue;
        }
        _shownFrom = start + whole;
        final shownEntries = _entries;
        final shownRunning = _running;
        _entries = [];
        _running = running;
        _pastOnly = true;
        try {
          for (final line in const LineSplitter().convert(
            const Utf8Decoder(
              allowMalformed: true,
            ).convert(body.sublist(whole, lineEnd)),
          )) {
            _replay(line);
          }
          drew = _entries.isNotEmpty;
          older.insertAll(0, _entries);
        } finally {
          _entries = shownEntries;
          _running = shownRunning;
          _pastOnly = false;
        }
      }
    } finally {
      if (shown == _shown) {
        if (_watching != null) {
          _running.addAll(running);
        } else {
          for (final run in running.values) {
            run.result = '';
          }
        }
        _entries.insertAll(0, older);
        _earlier += older.length;
        _loadingEarlier = false;
        notifyListeners();
      }
    }
  }

  /// One line of a transcript. Only the conversation is kept: a transcript
  /// is mostly other things — modes, titles, costs, snapshots — and even its
  /// `user` lines are often not the user: a tool's result, which folds into
  /// its call; a line Claude Code put there itself (`isMeta`, or a string
  /// that opens with a tag such as `<task-notification>`); or a subagent's
  /// own exchange (`isSidechain`), which the session's own view leaves out.
  void _replay(String line) {
    final Object? event;
    try {
      event = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (event is! Map<String, dynamic>) return;
    // A sub-agent's own exchange is left out of the session's view, and is
    // all there is in a sub-agent's.
    if (event['isMeta'] == true) return;
    if (event['isSidechain'] == true && _sub == null) return;
    final message = event['message'];
    switch (event['type']) {
      case 'assistant':
        _onAssistantTurn(event);
        _onAssistant(message);
      // Written once the turn is over, measured; an assistant line that
      // ends the turn has usually said so already.
      case 'system' when event['subtype'] == 'turn_duration':
        _endTurn();
      case 'attachment':
        _onQueuedCommand(event['attachment']);
      case 'system' when event['subtype'] == 'local_command':
        if (event['content'] case final String text) _onCommandLine(text);
      case 'system' when event['subtype'] == 'compact_boundary':
        _onCompacted(event['compactMetadata']);
      case 'user' when event['isCompactSummary'] == true:
        if (message is Map<String, dynamic>) {
          _onCompactSummary(_userText(message['content']));
        }
      case 'user' when message is Map<String, dynamic>:
        final said = _userText(message['content']);
        if (said == null) {
          _onToolResults(message, structured: event['toolUseResult']);
          return;
        }
        final text = said.trim();
        if (_onCommandLine(text)) return;
        final numbers = [
          for (final id in event['imagePasteIds'] as List? ?? const [])
            if (id is int) id,
        ];
        for (final id in numbers) {
          _pictures = math.max(_pictures, id);
        }
        final pictures = _picturesIn(message['content'], numbers);
        // ponytail: a message the user typed that itself opens with `<` is
        // taken for one Claude Code wrote, and left out.
        if ((text.isEmpty && pictures.isEmpty) || text.startsWith('<')) {
          return;
        }
        if (text.startsWith('[Request interrupted')) {
          _endTurn();
        } else {
          _startTurn(event['timestamp']);
        }
        _entries.add(
          text.startsWith('[Request interrupted')
              ? ChatNotice('The user interrupted this turn.')
              : ChatSaid(text, mine: true, pictures: pictures),
        );
    }
  }

  /// A message that was sent while the session was mid-turn, as it is
  /// recorded once delivered into the turn: a turn of the user's, as an
  /// ordinary user line is. Nothing is drawn for one the user did not type
  /// (`humanTurn: false`) or that opens with `<`, a tag Claude Code wrote.
  void _onQueuedCommand(Object? attachment) {
    if (attachment is! Map<String, dynamic> ||
        attachment['type'] != 'queued_command' ||
        attachment['humanTurn'] == false) {
      return;
    }
    final prompt = attachment['prompt'];
    if (prompt is! String) return;
    final text = prompt.replaceAll(_pasteTag, '').trim();
    if (text.isEmpty || text.startsWith('<')) return;
    _entries.add(ChatSaid(text, mine: true));
  }

  /// A compact boundary: its marker, and the context ring told the count it
  /// shows is from before — unless this is older history, which says nothing
  /// about the context now.
  void _onCompacted(Object? metadata) {
    _entries.add(ChatCompacted.from(metadata));
    if (!_pastOnly) _context = _context?.compacted;
  }

  /// The last entry is a compaction's marker its summary has not reached.
  bool get _awaitingSummary => switch (_entries.lastOrNull) {
    ChatCompacted(summary: null) => true,
    _ => false,
  };

  /// The summary a compaction left Claude with, which follows its boundary:
  /// it goes under that marker. One with no marker before it, its boundary
  /// cut off by where the history was read from, gets a marker of its own.
  void _onCompactSummary(String? text) {
    final summary = text?.trim();
    if (summary == null || summary.isEmpty) return;
    final last = _entries.lastOrNull;
    if (last is ChatCompacted && last.summary == null) {
      last.summary = summary;
    } else {
      _entries.add(ChatCompacted()..summary = summary);
    }
  }

  /// A command the session ran, or what one printed, drawn as such: see
  /// [CommandTags]. False for any other line.
  bool _onCommandLine(String text) {
    if (CommandTags.output(text) case final output?) {
      final last = _entries.lastOrNull;
      if (last is ChatCommand && last.output == null) {
        last.output = output;
        // A model set by /model shows on the chip now, not at the next reply.
        if (last.name == 'model' && output.startsWith('Set model to')) {
          _model = ChatModel.known(last.args) ?? _model;
        }
        if (last.name == 'effort') {
          final level = ChatEffort.fromOutput(output);
          _watchedEffort = level ?? _watchedEffort;
          if (level != null && _effortTyped) {
            _effortTyped = false;
            _entries.add(ChatNotice(effortDefaultNotice));
          }
        }
      } else if (output.isNotEmpty) {
        _entries.add(ChatNotice(output));
      }
      return true;
    }
    if (CommandTags.command(text) case final command?) {
      _entries.add(ChatCommand(command.name, args: command.args));
      return true;
    }
    return false;
  }

  /// What a `user` line's content says the user typed: a plain string, as a
  /// terminal records it, or the text blocks this chat sends. Null for a
  /// line that is a tool's result instead.
  static String? _userText(Object? content) => switch (content) {
    final String text => text.replaceAll(_pasteTag, ''),
    final List blocks
        when !blocks.any(
          (block) => block is Map && block['type'] == 'tool_result',
        ) =>
      blocks
          .whereType<Map<String, dynamic>>()
          .where((block) => block['type'] == 'text')
          .map((block) => block['text'] as String? ?? '')
          .join('\n'),
    _ => null,
  };

  /// The pictures a `user` line's content holds, as the transcript keeps
  /// them: inline, base64 — measured on 2.1.286, a pasted 8 MB PNG kept as a
  /// 434 KB JPEG Claude Code scaled it to. [numbers] are its
  /// `imagePasteIds`, in the same order.
  ///
  /// ponytail: one bigger than [pictureLimit] in the transcript is left out
  /// of the bubble rather than held in memory; its `[Image #N]` still says
  /// it was there.
  static List<ChatPicture> _picturesIn(Object? content, List<int> numbers) {
    if (content is! List) return const [];
    final pictures = <ChatPicture>[];
    var index = -1;
    for (final block in content.whereType<Map<String, dynamic>>()) {
      if (block['type'] != 'image') continue;
      index++;
      final source = block['source'];
      final data = source is Map ? source['data'] : null;
      if (data is! String || data.length > pictureLimit * 4 / 3) continue;
      try {
        pictures.add(
          ChatPicture(
            bytes: base64Decode(data),
            number: index < numbers.length ? numbers[index] : index + 1,
          ),
        );
      } on FormatException {
        // Not base64 after all: nothing to draw.
      }
    }
    return pictures;
  }

  /// The most of one picture in a transcript a chat holds to draw.
  static const pictureLimit = 4 * 1024 * 1024;

  /// How 2.1.277 marks what was pasted into a message:
  /// `<pasted_content id="…">` and `</pasted_content id="…">` around it.
  /// Taken out, so a paste reads as what was pasted, and a message this chat
  /// pasted is recognised as the one it sent.
  static final _pasteTag = RegExp(r'</?pasted_content id="[^"]*">');

  /// THE INVARIANT, kept here and in [_current]: nothing this chat writes
  /// reaches a process or session that has been replaced, and no write is
  /// dropped without saying so.
  ///
  /// What a write is for is a number, [_target], that goes up whenever the
  /// thing writes go to changes: the process stopped or restarted (a ⋮ mode
  /// change, a reconnect), a new one started, another session picked or a
  /// new chat begun, a watched session picked up or finished, the process
  /// ending, the tab closing. A write is made for the target the user acted
  /// on, which it captures when they act, and checks again right before it
  /// goes out, after every wait in between: [_current] says no once the
  /// target is another, and the write is told to the user instead
  /// ([_movedOn], [send]).
  ///
  /// The writes that pass through it: a message, an answer or a dismissal
  /// into this chat's own `claude -p` ([_write]); keys typed into a watched
  /// session through `claude attach`, and into a tmux pane ([_deliver],
  /// [_typeIntoPane]). A new chat's first message starts a session of its
  /// own with `claude --bg`, which is not a write to an old one.
  int _target = 0;

  bool _current(int target) => !_disposed && target == _target;

  /// Completes the next time the target changes, for a wait that has nothing
  /// else to wake it: see [_deliver].
  Completer<void> _replaced = Completer<void>();

  /// The target is another from here on: whatever was captured before is
  /// stale, and a question the old process asked can no longer be answered.
  void _retarget() {
    _target++;
    final woken = _replaced;
    _replaced = Completer<void>();
    if (!woken.isCompleted) woken.complete();
    for (final ask in _asks.values) {
      ask.requestId = null;
    }
  }

  /// Writes [message] to this chat's own process, for [target] — now, by
  /// default. False, and nothing written, when that is no longer the process
  /// there is.
  bool _write(Map<String, dynamic> message, {int? target}) {
    final channel = _channel;
    if (channel == null || !_current(target ?? _target)) return false;
    channel.write(Uint8List.fromList(utf8.encode('${jsonEncode(message)}\n')));
    return true;
  }

  void _say(ChatEntry entry) {
    _forgetOlderBubble(entry);
    _entries.add(entry);
    notifyListeners();
  }

  /// A message sent again from the outbox is drawn once: the bubble it had
  /// stays on show while the session is looked in for it, and goes when its
  /// new one is drawn.
  void _forgetOlderBubble(ChatEntry entry) {
    final id = entry is ChatSaid ? entry.outboxId : null;
    if (id == null) return;
    _entries.removeWhere(
      (other) => other is ChatSaid && other != entry && other.outboxId == id,
    );
  }

  /// One event, or one line the host wrote that is not an event at all —
  /// `claude: not found`, or whatever a profile printed. Those show as they
  /// came rather than being dropped, because they are usually the reason
  /// nothing else is happening.
  void _onLine(String line) {
    final text = line.trim();
    if (text.isEmpty) return;
    if (!text.startsWith('{')) {
      // `--resume` of a session still running, refused in the CLI's words:
      // "That session is running in the background (7204e8df). …". When the
      // process ends, that session is looked up and watched instead.
      final refused = _runningElsewhere.firstMatch(text)?.group(1);
      if (refused != null) _refusedLive = refused;
      _say(ChatNotice(text, failed: true));
      return;
    }
    final Object? event;
    try {
      event = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (event is! Map<String, dynamic>) return;
    switch (event['type']) {
      case 'system' when event['subtype'] == 'init':
        _sessionId = event['session_id'] as String?;
        // A revision's fork is the session now: later starts resume it whole.
        _resumeAt = null;
        _fork = false;
        final model = event['model'];
        if (model is String && model.isNotEmpty) _model = model;
        _permission =
            ChatPermission.reported(event['permissionMode']) ?? _permission;
        notifyListeners();
        unawaited(_readTasks());
      case 'system' when event['subtype'] == 'status':
        final mode = ChatPermission.reported(event['permissionMode']);
        if (mode != null && mode != _permission) {
          _permission = mode;
          notifyListeners();
        }
      case 'assistant':
        _ownAnswered();
        _onAssistantTurn(event);
        _onAssistant(event['message']);
        notifyListeners();
      case 'system' when event['subtype'] == 'compact_boundary':
        _onCompacted(event['compact_metadata']);
        notifyListeners();
      // The summary, which the stream marks only as not the user's: under
      // the boundary it follows, and nowhere else.
      case 'user' when event['isSynthetic'] == true && _awaitingSummary:
        final message = event['message'];
        if (message is Map<String, dynamic>) {
          _onCompactSummary(_userText(message['content']));
          notifyListeners();
        }
      case 'user':
        if (_onToolResults(
          event['message'],
          structured: event['tool_use_result'],
        )) {
          notifyListeners();
        }
      case 'control_request':
        _onControlRequest(event);
      case 'control_response':
        final response = event['response'];
        final asked = response is Map
            ? _modelAsks.remove(response['request_id'])
            : null;
        if (asked != null) {
          if (response['subtype'] == 'success') {
            _model = asked;
            _alias = asked == ChatModel.defaultAlias ? null : asked;
          } else {
            _say(
              ChatNotice(
                'The model was not changed: ${response['error'] ?? 'refused'}',
                failed: true,
              ),
            );
          }
          notifyListeners();
        }
        if (response is Map && _modeAsks.containsKey(response['request_id'])) {
          final mode = _modeAsks.remove(response['request_id'])!;
          if (response['subtype'] == 'success') {
            _permission = mode;
            appLog.add('chat: mode ${mode.name}');
          } else {
            _say(
              ChatNotice(
                'The mode was not changed: ${response['error'] ?? 'refused'}. '
                'Restart Claude to apply it.',
                failed: true,
              ),
            );
          }
          notifyListeners();
        }
        if (response is Map && response['request_id'] == _settingsAsk) {
          _settingsAsk = null;
          final inner = response['response'];
          final applied = inner is Map ? inner['applied'] : null;
          final raw = applied is Map ? applied['effort'] : null;
          final level = ChatEffort.known(raw is String ? raw : null);
          if (level != null) {
            _appliedEffort = level;
            notifyListeners();
          }
        }
        if (response is Map &&
            _effortAsks.containsKey(response['request_id'])) {
          final level = _effortAsks.remove(response['request_id']);
          if (response['subtype'] == 'success') {
            _effort = level;
          } else {
            _say(
              ChatNotice(
                'The effort was not changed: '
                '${response['error'] ?? 'refused'}',
                failed: true,
              ),
            );
          }
          notifyListeners();
        }
      case 'control_cancel_request':
        _onControlCancel(event);
      case 'rate_limit_event':
        // Free with a turn of this chat's own: the account's windows, as the
        // CLI sends them, with their reset as epoch seconds.
        final read = ChatQuota.fromRateLimitEvent(event, asOf: chatNow());
        if (read != null) {
          _setQuota(read);
          notifyListeners();
        }
      case 'result':
        _ownAnswered();
        _onResultTotals(event);
        final window = _windowOf(event['modelUsage']);
        if (window != null && _context != null) {
          _context = ChatContext(
            tokens: _context!.tokens,
            model: _context!.model,
            reportedWindow: window,
            recounting: _context!.recounting,
          );
        }
        _busy = false;
        _endTurn();
        final subtype = event['subtype'];
        if (subtype is String && subtype != 'success') {
          _entries.add(ChatNotice(_resultReason(subtype), failed: true));
        }
        notifyListeners();
    }
  }

  /// The cost and the tokens a `result` reports; a field it leaves out leaves
  /// what was known, and a number that is not one is not read.
  void _onResultTotals(Map<String, dynamic> event) {
    final cost = event['total_cost_usd'];
    if (cost is num && cost.isFinite && cost >= 0) _costUsd = cost.toDouble();
    final usage = event['usage'];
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
  }

  static String _resultReason(String subtype) => switch (subtype) {
    'error_max_turns' => 'Claude stopped: it hit its limit on tool calls.',
    'error_during_execution' => 'Claude stopped: something went wrong.',
    _ => 'Claude stopped: $subtype.',
  };

  /// Claude's side of a turn, into the transcript. True when it added
  /// anything, for the caller to redraw.
  bool _onAssistant(Object? message) {
    if (message is! Map<String, dynamic>) return false;
    final content = message['content'];
    if (content is! List) return false;
    var changed = false;
    for (final block in content) {
      if (block is! Map<String, dynamic>) continue;
      switch (block['type']) {
        // Thinking is left out: it is Claude's working, not its answer, and
        // it arrives with the signature blob that carries it.
        case 'text':
          final text = (block['text'] as String? ?? '').trim();
          if (text.isEmpty) break;
          _entries.add(ChatSaid(text, mine: false));
          changed = true;
        case 'tool_use' when block['name'] == askTool:
          final id = block['id'] as String? ?? '';
          // The CLI's request for the answer may have come first.
          if (_asks.containsKey(id)) break;
          final ask = ChatAsk.parse(id, block['input']);
          if (ask == null) break;
          _asks[id] = ask;
          _entries.add(ChatQuestion(ask));
          if (_orphans.remove(id) case final orphan?) {
            _settle(ask, _orphanAnswers.remove(id), failed: orphan.failed);
          }
          changed = true;
        case 'tool_use':
          final run = ChatToolRun(
            id: block['id'] as String? ?? '',
            name: block['name'] as String? ?? 'tool',
            input: switch (block['input']) {
              final Map<String, dynamic> input => trimToolInput(input),
              _ => const {},
            },
          );
          _entries.add(run);
          _noteTaskCall(run.name, run.input, run.id);
          if (run.isSubAgentCall) _wantSubAgents();
          // Its result may have been read already, before this call was.
          if (_orphans.remove(run.id) case final orphan?) {
            run
              ..result = orphan.result
              ..failed = orphan.failed;
            // Its result was read before it was: a task call takes effect now.
            _noteTaskResult(run.id, orphan.result, orphan.failed);
          } else {
            _running[run.id] = run;
          }
          changed = true;
      }
    }
    return changed;
  }

  /// A `user` event is not the user: it is what the tools Claude ran gave
  /// back, which folds into the call that asked for it.
  ///
  /// [structured] is the event's own `tool_use_result`, which is where a
  /// question's answers are.
  bool _onToolResults(Object? message, {Object? structured}) {
    if (message is! Map<String, dynamic>) return false;
    final content = message['content'];
    if (content is! List) return false;
    var changed = false;
    for (final block in content) {
      if (block is! Map<String, dynamic>) continue;
      if (block['type'] != 'tool_result') continue;
      final id = block['tool_use_id'];
      final result = _resultText(block['content']);
      final failed = block['is_error'] == true;
      _noteTaskResult(id, result, failed);
      if (_asks[id] case final ask?) {
        _settle(ask, structured, failed: failed);
        changed = true;
        continue;
      }
      final run = _running.remove(id);
      if (run == null) {
        // Its call is further back than anything read yet: kept for when
        // [loadEarlier] reaches it.
        if (id is String) {
          _orphans[id] = (result: result, failed: failed);
          _orphanAnswers[id] = structured;
        }
        continue;
      }
      run
        ..result = result
        ..failed = failed;
      if (run.isSubAgentCall) _wantSubAgents();
      changed = true;
    }
    return changed;
  }

  /// A question's end: answered, with [structured] holding the answers, or
  /// dismissed. Nothing asks for it any more either way.
  void _settle(ChatAsk ask, Object? structured, {required bool failed}) {
    ask.requestId = null;
    final answers = ChatAsk.answersIn(structured);
    if (answers != null && !failed) {
      ask.answers = answers;
    } else {
      ask.declined = true;
    }
    final waiting = _askWaits.remove(ask);
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  /// Answers typed at a session's dialog, waiting for its transcript to say
  /// what was taken: see [answerAtTerminal].
  final Map<ChatAsk, Completer<void>> _askWaits = {};

  /// The only tool this chat ever allows, matched by exactly this name.
  static const askTool = 'AskUserQuestion';

  /// A request from the CLI for the host to decide. Only `can_use_tool` is
  /// known, and every one gets an answer: the CLI waits for it, so a request
  /// left alone stops the turn.
  ///
  /// THE PERMISSION POLICY, all of it in this method and [answer]:
  /// - `allow` is sent in one place only, [answer]: for a question the CLI
  ///   asked about as [askTool], spelt exactly so, once, and the user
  ///   answered. Its `updatedInput` is that call's own input with `answers`
  ///   added, and nothing else.
  /// - Everything else is refused or errored here: any other tool, a
  ///   lookalike name, a question this chat cannot show or that was settled
  ///   already, a request kind it does not know. This chat has no way to ask
  ///   about a tool; what Claude may do without being asked is the ⋮ menu's.
  void _onControlRequest(Map<String, dynamic> event) {
    final id = event['request_id'];
    if (id is! String) return;
    final request = event['request'];
    // The CLI waits for every request it sends: one this chat cannot read is
    // answered with an error, not left.
    if (request is! Map<String, dynamic>) {
      _respondError(id, 'Not a request this chat can read.');
      return;
    }
    if (request['subtype'] != 'can_use_tool') {
      _respondError(id, 'Not a request this chat answers.');
      return;
    }
    final tool = request['tool_name'];
    if (tool == askTool) {
      final callId = request['tool_use_id'];
      var ask = callId is String ? _asks[callId] : null;
      if (ask == null && callId is String) {
        ask = ChatAsk.parse(callId, request['input']);
        if (ask != null) {
          _asks[callId] = ask;
          _entries.add(ChatQuestion(ask));
        }
      }
      // One that is open: a question settled already is not asked again.
      if (ask != null && ask.open) {
        // Asked again while still open: the newer request is the one the
        // CLI waits on, and the older is answered with an error rather than
        // left waiting.
        final older = ask.requestId;
        if (older != null && older != id) {
          _respondError(older, 'The question was asked again.');
        }
        ask
          ..requestId = id
          ..target = _target;
        notifyListeners();
        return;
      }
    }
    final name = _nameOf(tool);
    // Claude gets the refusal as a tool result; the user would otherwise only
    // learn of it if Claude chose to say so.
    if (_refused.add(name)) {
      _say(
        ChatNotice(
          '$name was refused: this chat cannot approve a tool. Pick what '
          'Claude may do without asking in the ⋮ menu beside the box.',
          failed: true,
        ),
      );
    }
    _respond(id, {
      'behavior': 'deny',
      'message':
          'This chat cannot approve a tool, so $name was '
          'refused. What Claude may do without being asked is set in the '
          'menu beside the box.',
    });
  }

  /// A tool's name as host text, for a message: bounded, with control
  /// characters out.
  static String _nameOf(Object? tool) {
    if (tool is! String || tool.isEmpty) return 'the tool';
    final clean = tool.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), '');
    return clean.length > 64 ? '${clean.substring(0, 64)}…' : clean;
  }

  bool _respond(
    String requestId,
    Map<String, Object?> response, {
    int? target,
  }) => _write({
    'type': 'control_response',
    'response': {
      'subtype': 'success',
      'request_id': requestId,
      'response': response,
    },
  }, target: target);

  void _respondError(String requestId, String message) => _write({
    'type': 'control_response',
    'response': {
      'subtype': 'error',
      'request_id': requestId,
      'error': message,
    },
  });

  /// The CLI withdrew a request, as it does when the turn is interrupted: a
  /// question it no longer waits on cannot be answered.
  void _onControlCancel(Map<String, dynamic> event) {
    for (final ask in _asks.values) {
      if (ask.requestId != null && ask.requestId == event['request_id']) {
        ask.requestId = null;
        notifyListeners();
      }
    }
  }

  /// Answers [ask] with [answers], by question text, and goes on with the
  /// turn. False when it cannot be answered — it was, or the CLI no longer
  /// waits, or the process is gone — and nothing was sent.
  bool answer(ChatAsk ask, Map<String, String> answers) {
    final id = ask.requestId;
    if (id == null || ask.target == null || !ask.answerable) return false;
    // An answer for each question and for nothing else.
    final texts = {for (final q in ask.questions) q.question};
    if (answers.length != texts.length || !texts.containsAll(answers.keys)) {
      return false;
    }
    // The one `allow` this chat sends: see [_onControlRequest]. To the
    // process that asked, and to no other.
    final sent = _respond(id, {
      'behavior': 'allow',
      'updatedInput': {...ask.input, 'answers': answers},
    }, target: ask.target);
    if (!sent) return false;
    ask
      ..requestId = null
      ..answers = Map.of(answers);
    notifyListeners();
    return true;
  }

  /// Whether [ask] can be answered from here by typing into the dialog of
  /// the session this chat watches: it is still open, no process of this
  /// chat's own asked it (that one is [answer]ed), it is the newest open
  /// question, and the session is not one there is no way into.
  bool canAnswerAtTerminal(ChatAsk ask) {
    if (_watching == null || readOnly != null) return false;
    if (!ask.open || ask.requestId != null) return false;
    final newest = _entries
        .whereType<ChatQuestion>()
        .map((question) => question.ask)
        .where((ask) => ask.open)
        .lastOrNull;
    return identical(newest, ask);
  }

  /// Between one key of an answer and the next, for the dialog to redraw:
  /// Enter on a question moves the dialog on to the next one.
  ///
  /// ponytail: the probe left a second between keys; this is shorter, with
  /// the post-check in [answerAtTerminal] catching a key read too early.
  static const _askStepGap = Duration(milliseconds: 400);

  /// Answers [ask], a question the session this chat watches is waiting on,
  /// with [picks], by typing them into the session's own dialog: through
  /// `claude attach` for a background session, into its tmux pane for an
  /// interactive one. Null once the session's transcript records exactly
  /// those answers; otherwise why not, which is also left on [ask] for its
  /// card to say.
  ///
  /// Nothing is typed unless the session says this moment it waits for an
  /// answer and its screen shows this question; and an answer counts only
  /// once the transcript has it. Anything else is "Not answered", never a
  /// quiet success.
  Future<String?> answerAtTerminal(ChatAsk ask, List<AskPick> picks) async {
    if (ask.sending) return 'An answer to it is being typed already.';
    final agent = _watching;
    final name = '“${agent?.name ?? 'The session'}”';
    String fail(String why) {
      final said = 'Not answered: $why';
      ask
        ..sending = false
        ..failure = said;
      if (!_disposed) notifyListeners();
      return said;
    }

    if (agent == null || !canAnswerAtTerminal(ask)) {
      return fail('this chat is not watching a session waiting on it.');
    }
    final answers = answersFor(ask, picks);
    if (answers == null) {
      return fail('each question needs one answer, or for a question that '
          'takes several, at least one.');
    }
    final target = _target;
    ask
      ..sending = true
      ..failure = null;
    notifyListeners();
    final ClaudeAgent? now;
    try {
      now = (await agents())
          .where((row) => row.sessionId == agent.sessionId)
          .firstOrNull;
    } catch (error) {
      return fail('could not check on $name first: $error');
    }
    if (!_current(target)) {
      return fail('the chat moved to another session first.');
    }
    if (now == null || !now.live) return fail('$name is no longer running.');
    final where = now.interactive
        ? 'its terminal'
        : now.id == null
        ? 'its terminal'
        : '`claude attach ${now.id}`';
    if (!now.asking) {
      return fail('$name is not waiting for an answer'
          '${now.waitingText == null ? '' : ' but for ${now.waitingText}'}, '
          'so nothing was typed.');
    }
    final steps = askKeys(ask, picks);
    if (steps == null || steps.isEmpty) {
      return fail('Jeansh cannot type this answer into Claude Code\'s '
          'question dialog — words of your own beside several choices — so '
          'nothing was typed. Answer it at $where.');
    }
    final settled = _askWaits.putIfAbsent(ask, Completer.new);
    final typed = now.interactive
        ? await _askIntoPane(ask, now, steps)
        : await _askIntoAttach(ask, now, steps, target);
    if (typed != null) {
      _askWaits.remove(ask);
      return fail(typed);
    }
    try {
      await settled.future.timeout(deliveryTimeout);
    } on TimeoutException {
      _askWaits.remove(ask);
      return fail('$name did not record an answer within '
          '${deliveryTimeout.inSeconds} s. Look at it at $where.');
    }
    final got = ask.answers;
    if (got == null) {
      return fail('$name recorded the question as dismissed.');
    }
    if (!mapEquals(got, answers)) {
      return fail('$name recorded '
          '${got.values.map((value) => '“$value”').join(', ')}, not what '
          'was picked.');
    }
    ask.sending = false;
    if (!_disposed) notifyListeners();
    return null;
  }

  /// Types [steps] into the dialog of [now], a background session, through
  /// `claude attach`, once its screen shows [ask]'s first question. Null
  /// when they were all written; why not otherwise.
  Future<String?> _askIntoAttach(
    ChatAsk ask,
    ClaudeAgent now,
    List<AskStep> steps,
    int target,
  ) async {
    final openTerminal = this.openTerminal;
    if (openTerminal == null) {
      return 'this connection cannot open a terminal on the host, which '
          'answering needs.';
    }
    final id = now.id;
    if (id == null || !_sessionIdShape.hasMatch(id)) {
      return 'this session has no id that can be attached to.';
    }
    final CommandChannel terminal;
    try {
      terminal = await openTerminal(attachCommand(id));
    } catch (error) {
      return 'could not open it on the host: $error';
    }
    final shown = Terminal(maxLines: 200)..resize(120, 40);
    final shows = Completer<void>();
    final screen = const Utf8Decoder(allowMalformed: true)
        .bind(terminal.output)
        .listen(
          (chunk) {
            shown.write(chunk);
            if (!shows.isCompleted &&
                dialogShows(_screenLines(shown), ask.questions.first)) {
              shows.complete();
            }
          },
          onDone: () {
            if (!shows.isCompleted) shows.completeError('closed');
          },
          onError: (Object _) {},
        );
    try {
      try {
        await shows.future.timeout(deliveryTimeout);
      } catch (_) {
        return 'its question did not come up on its screen, so nothing was '
            'typed. Answer it with `claude attach $id`.';
      }
      for (final (index, step) in steps.indexed) {
        await Future<void>.delayed(_askStepGap);
        if (!_current(target)) {
          return index == 0
              ? 'the chat moved to another session first.'
              : 'the chat moved to another session while it was typed; '
                    'what was typed is in the dialog at `claude attach $id`.';
        }
        // The dialog can close while this types, answered or dismissed
        // elsewhere: a key meant for it then goes to whatever comes up next.
        // So each one goes only while the screen still shows it.
        if (!dialogStillShows(_viewLines(shown), ask)) {
          return 'the question\'s dialog closed while the answer was typed, '
              'after $index ${index == 1 ? 'key' : 'keys'}, so nothing more '
              'was typed. Look at it with `claude attach $id`.';
        }
        terminal.write(Uint8List.fromList(utf8.encode(step.bytes)));
      }
      // For the last key to be read before the attach goes.
      await Future<void>.delayed(_askStepGap);
      return null;
    } finally {
      await screen.cancel();
      terminal.close();
    }
  }

  /// Types [steps] into the tmux pane [now], an interactive session, runs
  /// in, through [askPaneCommand]: the host shows the pane's screen first,
  /// and the keys go only if it shows [ask]'s first question. Null when they
  /// were all typed; why not otherwise.
  Future<String?> _askIntoPane(
    ChatAsk ask,
    ClaudeAgent now,
    List<AskStep> steps,
  ) async {
    final pieces = [for (final step in steps) utf8.encode(step.bytes)];
    final CommandChannel channel;
    try {
      channel = await open(
        askPaneCommand(
          now.sessionId,
          pid: now.pid!,
          lengths: [for (final piece in pieces) piece.length],
        ),
      );
    } catch (error) {
      return 'could not reach its pane: $error';
    }
    final lines = <String>[];
    var ended = false;
    var heard = Completer<void>();
    final listening = const Utf8Decoder(allowMalformed: true)
        .bind(channel.output)
        .transform(const LineSplitter())
        .listen(
          (line) {
            lines.add(line);
            if (!heard.isCompleted) heard.complete();
          },
          onDone: () {
            ended = true;
            if (!heard.isCompleted) heard.complete();
          },
          onError: (Object _) {},
        );
    // Where a line [stop] takes turns up, from line [at] on; null once the
    // host is done or has taken too long without one.
    Future<int?> until(bool Function(String line) stop, [int at = 0]) async {
      final deadline = DateTime.now().add(deliveryTimeout);
      while (true) {
        for (; at < lines.length; at++) {
          if (stop(lines[at])) return at;
        }
        if (ended) return null;
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) return null;
        heard = Completer<void>();
        await heard.future.timeout(left, onTimeout: () {});
      }
    }

    String refused(String? line) {
      final code = line?.startsWith('sshbox:no ') ?? false
          ? line!.substring(10).trim()
          : null;
      return switch (code) {
        'terminal' || 'pane' => '“${now.name}” is no longer in a tmux pane '
            'here.',
        'gone' => '“${now.name}” is no longer running.',
        'asking' => '“${now.name}” is no longer waiting for an answer.',
        'foreground' => 'something is in front of “${now.name}” in its '
            'pane.',
        'paste' => 'its pane would not take the keys.',
        _ => 'its pane did not answer. Look at it there.',
      };
    }

    try {
      final top = await until(
        (line) => line == 'sshbox:screen' || line.startsWith('sshbox:no '),
      );
      if (top == null || lines[top] != 'sshbox:screen') {
        return refused(top == null ? null : lines[top]);
      }
      final end = await until((line) => line == 'sshbox:screen-end', top + 1);
      if (end == null) return refused(null);
      final screen = lines.sublist(top + 1, end);
      if (!dialogShows(screen, ask.questions.first)) {
        channel.write(Uint8List.fromList(const [0x6e])); // n
        return 'its question is not on its screen, so nothing was typed. '
            'Answer it at its terminal.';
      }
      channel.write(
        Uint8List.fromList([0x79, for (final piece in pieces) ...piece]), // y
      );
      final done = await until(
        (line) => line.startsWith('sshbox:typed') ||
            line.startsWith('sshbox:no '),
        end + 1,
      );
      final said = done == null ? null : lines[done];
      if (said == null || !said.startsWith('sshbox:typed')) {
        return refused(said);
      }
      return null;
    } finally {
      await listening.cancel();
      channel.close();
    }
  }

  /// What the host runs to answer a question in the dialog of an
  /// interactive session — process [pid], session [sessionId] — in its tmux
  /// pane: found as [paneCommand] finds it, and only while the session's
  /// own state file says it waits for an answer and Claude is the
  /// foreground of its terminal.
  ///
  /// It prints the pane's screen between `sshbox:screen` and
  /// `sshbox:screen-end` and then reads one byte: `y` to go on, anything
  /// else to stop with nothing typed. Then it reads each of [lengths] bytes
  /// in turn from stdin and pastes them into that one pane with
  /// `paste-buffer -r`, as [paneCommand] types a message — never on the
  /// command line, never through `send-keys` — checking again before each.
  /// [pid] is a number and [sessionId] quoted once for sh, the whole script
  /// once more.
  static String askPaneCommand(
    String sessionId, {
    required int pid,
    required List<int> lengths,
  }) {
    final pieces = StringBuffer();
    for (final length in lengths) {
      pieces.write(
        'ready; dd bs=1 count=$length 2>/dev/null | '
        r'"$t" load-buffer -b "$b" - && '
        r'"$t" paste-buffer $S -r -d -b "$b" -t "$w" </dev/null || '
        r'{ "$t" delete-buffer -b "$b" </dev/null 2>/dev/null; '
        'no paste; }; sleep 0.4; ',
      );
    }
    return 'sh -c '
        '${_shellQuote('${TmuxSession.findTmux}'
            'p=$pid; s=${_shellQuote(sessionId)}; '
            r'no() { echo "sshbox:no $1"; exit 0; }; '
            '$_pasteRaw'
            r'y=$(ps -o tty= -p $p </dev/null 2>/dev/null | tr -d " "); '
            r'case $y in ""|"?"|"??") no terminal;; esac; '
            r'w=$("$t" list-panes -a -F "#{pane_tty} #{pane_id}" </dev/null '
            r'2>/dev/null | awk -v y="/dev/$y" '
            r"'$1 == y { n++; w = $2 } END { if (n == 1) print w }'); "
            r'[ -n "$w" ] || no pane; '
            r'j="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions/$p.json"; '
            'ready() { '
            r'grep -q "\"sessionId\":\"$s\"" "$j" </dev/null 2>/dev/null '
            '|| no gone; '
            r'grep -q "\"waitingFor\":\"input needed\"" "$j" </dev/null '
            '|| no asking; '
            r'set -- $(ps -o pgid=,tpgid= -p $p </dev/null 2>/dev/null); '
            r'[ -n "$1" ] && [ "$1" = "$2" ] || no foreground; }; '
            'ready; echo sshbox:screen; '
            r'"$t" -u capture-pane -p -t "$w" </dev/null 2>/dev/null; '
            'echo; echo sshbox:screen-end; '
            r'g=$(dd bs=1 count=1 2>/dev/null); [ "$g" = y ] || no stopped; '
            r'b=sshbox-ask-$$; '
            '$pieces'
            r'echo "sshbox:typed $w"')}';
  }

  /// Dismisses [ask] without an answer, and tells Claude so.
  bool decline(ChatAsk ask) {
    final id = ask.requestId;
    if (id == null || ask.target == null || !ask.answerable) return false;
    final sent = _respond(id, {
      'behavior': 'deny',
      'message': 'The user dismissed the question without answering.',
    }, target: ask.target);
    if (!sent) return false;
    ask
      ..requestId = null
      ..declined = true;
    notifyListeners();
    return true;
  }

  /// The most of one string in a tool's input a chat holds: a Write of a big
  /// file would otherwise stay in memory, whole, for as long as the chat lives.
  static const inputStringLimit = 32 * 1024;

  /// [input] with each string value cut to [inputStringLimit], as a result is
  /// cut to [_resultLimit]. A map with nothing long comes back as it is.
  static Map<String, dynamic> trimToolInput(Map<String, dynamic> input) {
    if (!input.values.any(
      (value) => value is String && value.length > inputStringLimit,
    )) {
      return input;
    }
    return {
      for (final entry in input.entries)
        entry.key: switch (entry.value) {
          final String value when value.length > inputStringLimit =>
            '${value.substring(0, inputStringLimit)}'
                '\n… ${value.length - inputStringLimit} more characters',
          final other => other,
        },
    };
  }

  /// A result is a string, or the blocks a tool answered with. Either way
  /// what the row shows is text, cut to [_resultLimit].
  static String _resultText(Object? content) {
    final text = switch (content) {
      final String value => value,
      final List blocks => blocks
          .whereType<Map<String, dynamic>>()
          .map(
            (block) => switch (block['type']) {
              'text' => block['text'] as String? ?? '',
              'tool_reference' => block['tool_name'] as String? ?? '',
              final other => '[$other]',
            },
          )
          .join('\n'),
      _ => '',
    };
    if (text.length <= _resultLimit) return text;
    final rest = text.length - _resultLimit;
    return '${text.substring(0, _resultLimit)}\n… $rest more characters';
  }

  void _onDone() {
    // An error on the stream is followed by its close, and the run has only
    // ended once.
    if (_ended) return;
    _modelAsks.clear();
    _ready = false;
    _busy = false;
    _ended = true;
    for (final run in _running.values) {
      run
        ..result = 'Claude went away before this finished.'
        ..failed = true;
    }
    _running.clear();
    // What it was sent and never answered did not arrive, as far as anyone
    // can tell: said on the message, with Retry, which looks in the
    // transcript before sending it again.
    for (final said in [..._ownInflight]) {
      _undelivered(
        said,
        'Not delivered: Claude went away before it answered this.',
        transient: true,
      );
    }
    _ownInflight.clear();
    _retarget();
    _endTurn();
    final refused = _refusedLive;
    _refusedLive = null;
    final session = _sessionId;
    if (refused != null && session != null) {
      // It never ran: the session it was to resume is running already.
      notifyListeners();
      unawaited(_pickUpListed(session, id: refused, running: true));
      return;
    }
    _entries.add(ChatNotice('Claude is no longer running on this host.'));
    notifyListeners();
  }

  /// The short id in the CLI's refusal to resume a session that is running.
  static final _runningElsewhere = RegExp(
    r'is running in the background \(([0-9a-f]{8})\)',
  );

  /// Set from the CLI's refusal to resume a running session, until this
  /// chat's own process ends.
  String? _refusedLive;

  /// Looks [sessionId] up in `claude agents` afresh and picks it up from
  /// that row: watched with a pid, held without one, continued once it has
  /// finished — unless [running], when the CLI has just said it runs, and a
  /// row with no pid is held whatever else it says, so a refusal is never
  /// answered with the same `--resume` again. Never stopped and never
  /// forked: the session goes on as it is.
  Future<void> _pickUpListed(
    String sessionId, {
    String? id,
    bool running = false,
  }) async {
    final List<ClaudeAgent> rows;
    try {
      rows = await agents(all: true);
    } catch (error) {
      if (_disposed) return;
      _say(
        ChatNotice(
          'It is running on the host, but the sessions there could not be '
          'listed to watch it: $error',
          failed: true,
        ),
      );
      return;
    }
    if (_disposed || _sessionId != sessionId) return;
    final row = rows
        .where((r) => r.sessionId == sessionId || (id != null && r.id == id))
        .firstOrNull;
    if (row == null) {
      _say(
        ChatNotice(
          'It is running on the host, but `claude agents` does not list it'
          '${id == null ? '.' : '. Open it with `claude attach $id`.'}',
          failed: true,
        ),
      );
      return;
    }
    await continueFrom(row, running: running);
  }

  Future<void> _stop() async {
    _retarget();
    await _stopFollowing();
    final lines = _lines;
    final channel = _channel;
    _lines = null;
    _channel = null;
    _ready = false;
    // Cancelled first: closing the channel ends the stream, and _onDone has
    // nothing to say about a chat that was stopped on purpose.
    await lines?.cancel();
    channel?.close();
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _holdTimer?.cancel();
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    // A listing under way ends now, its channel closed, rather than waiting
    // for a timer that no longer runs.
    for (final giveUp in [..._listings]) {
      giveUp(StateError('This chat is closed.'));
    }
    _listings.clear();
    // What it was handling is another chat's to take on this session now.
    for (final entry in _owned) {
      if (identical(entry.owner, this)) entry.owner = null;
    }
    _owned.clear();
    // The picture copies of what was delivered; the bubbles that drew them
    // are gone with the chat.
    for (final id in _doneWithPictures) {
      unawaited(outbox?.dropPictures(id) ?? Future<void>.value());
    }
    unawaited(_stop());
    super.dispose();
  }

  bool _disposed = false;

  /// Nothing once the tab has closed. What was under way when it did — a
  /// new chat's start, a line Claude was still writing, a message's
  /// delivery — finishes on the host's time, not the tab's, and telling a
  /// disposed notifier threw: on a Mac it leaked past the test that closed
  /// the tab and failed the ones after it (run 36879651063).
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// What the host runs.
  ///
  /// An exec channel's shell is not a login shell, so its PATH lacks what a
  /// profile adds — the same trouble tmux had, and the same answer: PATH,
  /// then where Claude Code's own installer puts it, then the login shell's
  /// PATH, asked with nothing on stdin so whatever a profile prints never
  /// reaches the protocol.
  ///
  /// stderr is folded into stdout because [ChannelCapable.open] carries only
  /// stdout, and without it the host saying Claude is not installed would be
  /// silence. A line that is not an event shows as a notice.
  ///
  /// Permission prompts go to this chat over stdio, as the SDK's hosts get
  /// them, rather than being turned off with `--permission-prompts none`:
  /// measured, `none` also withholds the AskUserQuestion tool, which only a
  /// host that can answer it is given. So every `can_use_tool` request must
  /// be answered, or the CLI waits for ever: [_onControlRequest] shows the
  /// question and refuses everything else, as `none` did.
  static String command({
    String? cwd,
    ChatPermission permission = ChatPermission.acceptEdits,
    String? resume,
    String? model,
    String? effort,
    String? resumeAt,
    bool fork = false,
  }) {
    final start = cwd == null || cwd.trim().isEmpty
        ? ''
        : 'cd ${_shellQuote(cwd)} || exit 1; ';
    final at = resume != null && resumeAt != null && _uuid.hasMatch(resumeAt)
        ? ' --resume-session-at $resumeAt${fork ? ' --fork-session' : ''}'
        : '';
    final again =
        '${resume == null ? '' : ' --resume ${_shellQuote(resume)}'}$at';
    final picked = '${_modelFlag(model)}${_effortFlag(effort)}';
    // Quoted once for each shell it passes through: the directory and the
    // session for sh, then the whole script for the login shell that runs sh.
    // Splicing a quoted value into an outer '…' closes that quote instead, so
    // the value reached sh bare: a space split the directory, and a $( ) ran.
    final script = '$_findClaude$start'
        r'exec "$c" -p --input-format stream-json --output-format stream-json '
        '--verbose --permission-mode ${permission.flag} '
        '--permission-prompt-tool stdio$again$picked 2>&1';
    return 'sh -c ${_shellQuote(script)}';
  }

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );

  /// ` --model <alias>` for an alias [ChatModel.choices] offers; nothing for
  /// the default or for any other text, which never reaches the shell.
  static String _modelFlag(String? alias) {
    final known = ChatModel.known(alias);
    return known == null || known == ChatModel.defaultAlias
        ? ''
        : ' --model $known';
  }

  /// ` --effort <level>` for a level [ChatEffort.levels] offers; nothing for
  /// none or for any other text, which never reaches the shell.
  static String _effortFlag(String? level) {
    final known = ChatEffort.known(level);
    return known == null ? '' : ' --effort $known';
  }

  /// What the host runs to list its Claude sessions.
  ///
  /// `--json` is the one that does not want a terminal, which is what makes
  /// this possible over an exec channel at all. Without `--all` it lists the
  /// sessions still running; with it, the finished background ones as well
  /// (80 rows, 21 KB, on a working machine). Claude is found and the whole
  /// script quoted exactly as [command] does it.
  ///
  /// The pins follow it after a line of their own, so one round trip brings
  /// both: `jobs/pins.json` beside the CLI's other state, a JSON array of the
  /// short ids pinned in `claude agents` — found by watching which file
  /// changed when a session was pinned, since the listing itself never says.
  static String agentsCommand({bool all = false}) => 'sh -c '
      '${_shellQuote('$_findClaude'
          '"\$c" agents --json${all ? ' --all' : ''} 2>&1; '
          r'printf "\n--- pins\n"; '
          r'cat "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/jobs/pins.json" '
          '2>/dev/null')}';

  /// How much of a transcript is read, from its end.
  ///
  /// ponytail: the last 512 KB. Transcripts measured on a working machine run
  /// to 1 MB at the median, 11 MB at the 90th percentile and past 100 MB at
  /// the top, and a single line can be 12 MB — a tool's whole answer, or a
  /// picture — so the cut is by bytes, never by lines. [loadEarlier] pages
  /// further back.
  static const historyLimit = 512 * 1024;

  /// How much [loadEarlier] reads in one go: a few minutes of the busiest
  /// hour measured, and more of an ordinary one. Held only while it is drawn.
  static const earlierChunk = 2 * 1024 * 1024;

  /// ponytail: at most about 32 MB of one transcript is read into a chat,
  /// the tail and every earlier chunk together; past it the rest stays on the
  /// host. Measured on this machine's transcripts, the busiest hour wrote
  /// 30 MB and the p90 hour 2–23 MB, and what the chat keeps of them — text,
  /// tool inputs, results cut to 4000 characters — is 2–9 % of what is read,
  /// so about 3 MB at most. A transcript that is nothing but text would keep
  /// all of it. Let the oldest entries go as earlier ones come in, if a chat
  /// has to reach further back than that.
  static const transcriptBudget = 32 * 1024 * 1024;

  /// What the host runs to hand over bytes [from] to [to] of a session's
  /// transcript, for [loadEarlier]: the transcript found and quoted as
  /// [historyCommand] does it, and then only numbers, so nothing from the
  /// host reaches the command. `tail -c +N` seeks in a file rather than
  /// reading up to it, so a chunk near the start of 100 MB costs what one
  /// near the end does.
  static String earlierCommand(
    String sessionId, {
    required int from,
    required int to,
    String? agent,
  }) => 'sh -c '
      '${_shellQuote('${_findTranscript(sessionId, agent: agent)}'
          'tail -c +${from + 1} "\$f" | head -c ${to - from}')}';

  /// What the host runs to hand over the end of a session's transcript: its
  /// size in bytes on the first line, then the last [historyLimit] bytes.
  ///
  /// Found by its id with `find`, not by working out the directory Claude
  /// Code files it under: that naming is the CLI's own business and can
  /// change between versions, and the id is the one thing that names the
  /// file. Where the projects live follows CLAUDE_CONFIG_DIR, as the CLI
  /// does. The id is quoted for sh, and the whole script once more for the
  /// login shell, as [command] quotes its values.
  ///
  /// [wait] gives a transcript that is not there yet up to 10 s to appear.
  static String historyCommand(
    String sessionId, {
    bool wait = false,
    String? agent,
  }) =>
      'sh -c '
      '${_shellQuote('${_findTranscript(sessionId, wait: wait, agent: agent)}'
          // The size is read once, and the read stops there: a session
          // still writing must not have its newest bytes handed over twice,
          // here and again by the follow that starts at this size.
          r's=$(wc -c < "$f" | tr -d " "); echo "$s"; '
          'if [ "\$s" -gt $historyLimit ]; then '
          'tail -c +\$((s - $historyLimit + 1)) "\$f" | head -c $historyLimit; '
          r'else head -c "$s" "$f"; fi')}';

  /// What the host runs to hand over what a running session goes on to write,
  /// from byte [from] of its transcript — where the history read stopped —
  /// for as long as its process, [pid], is alive.
  ///
  /// Measured: a background session's transcript grows an event at a time
  /// while its turn runs, each tool call as it is issued and each result as
  /// it returns, so following the file is live, not turn by turn.
  ///
  /// Three things end it, and none leaves anything behind on the host:
  /// - The session's process going, checked every 2 s with `kill -0`. Then
  ///   the tail is given a second to hand over the last lines, and a line of
  ///   its own saying so, `sshbox:ended`, follows them.
  /// - The channel closing, when the tab closes or the connection goes. An
  ///   exec channel with no pty hangs up nothing, so the shell reads its own
  ///   stdin in the foreground, and the end of it is the channel gone.
  /// - The tail dying on its own.
  ///
  /// The id is found and quoted as [historyCommand] does it; [from] and
  /// [pid] are numbers, and nothing else from the host reaches the command.
  static String followCommand(
    String sessionId, {
    required int from,
    required int pid,
  }) => 'sh -c '
      '${_shellQuote('${_findTranscript(sessionId)}'
          'tail -c +${from + 1} -f "\$f" & t=\$!; '
          '( while kill -0 $pid 2>/dev/null && kill -0 \$t 2>/dev/null; '
          'do sleep 2; done; '
          'if ! kill -0 $pid 2>/dev/null; then sleep 1; kill \$t 2>/dev/null; '
          'echo; echo sshbox:ended; fi; '
          r'kill $$ 2>/dev/null ) & w=$!; '
          r'cat >/dev/null 2>&1; kill $t $w 2>/dev/null')}';

  /// What the host runs to start a new conversation as a background session
  /// with [prompt] as its first message: `claude --bg`, in [cwd] as [command]
  /// runs, with the chat's permission mode.
  ///
  /// The prompt is what the user typed, so it is quoted once for sh and the
  /// whole script once more, and it comes after `--`, so a message that
  /// opens with a dash is a message and not an option — measured, a prompt
  /// of `--help: …` was taken as said. Measured too: `--bg` starts a session
  /// with no prompt at all, but one that is then `blocked`; `--session-id` is
  /// ignored with `--bg`, which is why the id is read back from what it
  /// prints; and `--permission-prompts none` changes nothing there, a tool
  /// needing approval still waiting at its dialog.
  ///
  /// ponytail: a message is one argument, so past the host's limit on one
  /// (128 KB on Linux) the shell refuses it, and says so in the chat.
  static String backgroundCommand(
    String prompt, {
    String? cwd,
    ChatPermission permission = ChatPermission.acceptEdits,
    String? model,
    String? effort,
  }) {
    final start = cwd == null || cwd.trim().isEmpty
        ? ''
        : 'cd ${_shellQuote(cwd)} || exit 1; ';
    final script = '$_findClaude$start'
        '"\$c" --bg --permission-mode ${permission.flag}${_modelFlag(model)}'
        '${_effortFlag(effort)}'
        // With none, the session waits for its first message.
        '${prompt.isEmpty ? '' : ' -- ${_shellQuote(_pasteable(prompt))}'}'
        ' </dev/null 2>&1';
    return 'sh -c ${_shellQuote(script)}';
  }

  /// The short id `claude --bg` printed for the session it started, from
  /// its first line: `backgrounded · e02182f4 · name`, coloured. Null when
  /// it printed no such line — the host saying why instead.
  static String? backgroundId(String output) {
    final id = RegExp(
      r'^backgrounded · ([0-9A-Za-z-]+)',
      multiLine: true,
    ).firstMatch(_plain(output))?.group(1);
    return id != null && _sessionIdShape.hasMatch(id) ? id : null;
  }

  /// [text] without the colours a terminal program writes.
  static String _plain(String text) =>
      text.replaceAll(RegExp(r'\x1b\[[0-9;?]*[A-Za-z]'), '');

  /// The oldest Claude Code that has everything chat mode uses, read off the
  /// CLI's own changelog (CHANGELOG.md in github.com/anthropics/claude-code):
  /// - `--permission-prompts none`, which this chat's `claude --bg` sessions
  ///   no longer need and its `claude -p` once started with: 2.1.259. The
  ///   newest of them all, so it stays the minimum.
  /// - `claude agents --json`: 2.1.145; its `waitingFor`: 2.1.162; its `id`,
  ///   `state` and `--all`: 2.1.169.
  /// - `claude --bg`: 2.1.140 names it; `claude attach`: 2.1.198 is the
  ///   first to, so it may be older. Both older than the minimum either way.
  /// - `-p` with stream-json out: 0.2.66, and in: 1.0.18. `--resume`: 0.2.93.
  ///   `--fork-session` is no longer used.
  /// - `jobs/pins.json` is not in the changelog, only pinning itself, in
  ///   2.1.147; a host without the file only shows nothing pinned.
  static const minimumVersion = (2, 1, 259);

  /// What the host runs to say which Claude Code it has: `--version`, with
  /// Claude found as [command] finds it and the script quoted as it quotes.
  static String versionCommand() =>
      'sh -c ${_shellQuote('$_findClaude"\$c" --version 2>&1')}';

  /// The version in what `claude --version` printed — `2.1.277 (Claude
  /// Code)` — or null for anything else. Its last line, since stderr comes
  /// along and a warning can go before it, must be three numbers and after
  /// them, if anything, only the CLI's own name: a pre-release tag, a build
  /// of some other program, or nothing at all is not taken for a version.
  static (int, int, int)? parseVersion(String output) {
    final lines = output.trim().split('\n');
    final match = RegExp(
      r'^(\d{1,6})\.(\d{1,6})\.(\d{1,6})(?: \(Claude Code\))?$',
    ).firstMatch(lines.last.trim());
    if (match == null) return null;
    return (int.parse(match[1]!), int.parse(match[2]!), int.parse(match[3]!));
  }

  /// Whether [version] is [minimum] or newer, compared part by part as
  /// numbers: 2.1.100 is newer than 2.1.99.
  static bool meetsMinimum(
    (int, int, int) version, [
    (int, int, int) minimum = minimumVersion,
  ]) {
    final (major, minor, patch) = version;
    final (needMajor, needMinor, needPatch) = minimum;
    if (major != needMajor) return major > needMajor;
    if (minor != needMinor) return minor > needMinor;
    return patch >= needPatch;
  }

  static String _versionName((int, int, int) version) =>
      '${version.$1}.${version.$2}.${version.$3}';

  /// Why chat cannot run with the Claude Code that answered [output] to
  /// [versionCommand], or null when it can. An answer that is not a version
  /// is not taken as new enough: chat stays shut, and says what came back.
  static String? versionRefusal(String output) {
    final text = output.trim();
    if (text.startsWith(_notInstalled)) return text;
    final needs = _versionName(minimumVersion);
    final version = parseVersion(text);
    if (version == null) {
      final said = text.length > 120 ? '${text.substring(0, 120)}…' : text;
      return 'Could not tell which Claude Code this host has — chat needs '
          '$needs or newer, and the host answered '
          '${said.isEmpty ? 'nothing' : '“$said”'}.';
    }
    if (meetsMinimum(version)) return null;
    return 'Claude Code ${_versionName(version)} on this host is too old for '
        'chat — it needs $needs or newer.';
  }

  /// What the host runs to type into a running background session: `claude
  /// attach` with its short [id], on the pty [openTerminal] gives it. Claude
  /// is found as [command] finds it, and the id quoted once for sh, the whole
  /// script once more.
  static String attachCommand(String id) => 'sh -c '
      '${_shellQuote('$_findClaude'
          'exec "\$c" attach ${_shellQuote(id)}')}';

  /// What the host runs to find the tmux pane an interactive session runs in
  /// — process [pid], session [sessionId] — and, given the length of what to
  /// type, to type it there: that many bytes read from stdin, then Enter.
  ///
  /// The CLI gives an interactive session no id to attach to, so the pane is
  /// the only way in. It is found by the session's terminal, never guessed:
  /// the pane whose tty is the one `ps` says the process has, on the tmux
  /// server the tabs use. A tty belongs to one pane and nothing else, so
  /// there is no near miss — a Claude run in a plain terminal, inside
  /// `script`, or over ssh from the pane has a tty no pane holds, and is
  /// said to be in none.
  ///
  /// Every check runs again right before the text goes in, and again before
  /// Enter, since the listing the chat read may be a second old. Measured on
  /// 2.1.278: a digit alone answers a permission prompt, no Enter needed, and
  /// a dialog swallows what is typed and takes Enter as yes — so nothing is
  /// typed unless all of these hold, and each failure says which:
  /// - `~/.claude/sessions/<pid>.json`, the file `claude agents` is read
  ///   from, still names this session, `idle`, and waiting for nothing. An
  ///   interactive session has no `state`, but a permission prompt turns it
  ///   `waiting`, measured. Not `busy` either: mid-turn, a prompt can come up
  ///   at any moment, and between turns none can come without a turn.
  /// - Claude is the foreground of its terminal, not suspended with a shell
  ///   in front of it, where Enter would run the message as a command.
  /// - Its input line has the keyboard: the cursor is showing, on the `❯`
  ///   line, just after it — so no draft of somebody's at that terminal is
  ///   sent along. Measured: a permission prompt or a picker hides the
  ///   cursor.
  /// - Nothing on screen says `Esc to cancel` or `Enter to confirm`, as
  ///   every dialog measured did: one of them, "Teach auto mode about your
  ///   environment?", came up after a turn with the session still `idle`.
  ///
  /// ponytail: the checks read Claude Code's own screen and state file, so a
  /// release that redraws the prompt or renames a field makes them refuse,
  /// never type blind; a dialog that says neither phrase and leaves the
  /// cursor on the input line would get through, and none was found.
  ///
  /// The text never touches the command line or tmux's parser: it comes on
  /// stdin into `load-buffer`, and `paste-buffer -r` writes it to that one
  /// pane's terminal as it is — not `send-keys`, which would copy it into
  /// every pane of a window with `synchronize-panes` on, and hand it to a
  /// pane's copy mode as key bindings. Every command before `head` reads
  /// /dev/null, so none of them eats it. [pid] is a number and [sessionId]
  /// is quoted once for sh, the whole script once more.
  ///
  /// [parts] are what to type in pieces, read from stdin one after another,
  /// each a picture's path or the text between them: after a picture the
  /// host waits, up to [chipWait], for the pane's input line to hold one chip
  /// more before typing on, as [chipTimeout] says why. Each piece is read by
  /// `dd` a byte at a time, since a `head` may read on past its count from a
  /// pipe and swallow the next. [typing] is one piece of text.
  static String paneCommand(
    String sessionId, {
    required int pid,
    int typing = 0,
    List<({int length, bool picture, int tokens})> parts = const [],
    Duration chipWait = const Duration(seconds: 15),
  }) {
    if (parts.isEmpty && typing > 0) {
      parts = [(length: typing, picture: false, tokens: 0)];
    }
    // As [_deliver] counts: from the chips the line held before, and the
    // `[Image #N]` typed as text — each part's [tokens] — on the way.
    var chips = 0;
    final pieces = StringBuffer();
    for (final part in parts) {
      pieces.write(
        'dd bs=1 count=${part.length} 2>/dev/null | '
        r'"$t" load-buffer -b "$b" - && '
        r'"$t" paste-buffer $S -r -d -b "$b" -t "$w" </dev/null || '
        r'{ "$t" delete-buffer -b "$b" </dev/null 2>/dev/null; '
        'no paste; }; ',
      );
      chips += part.tokens;
      if (part.picture) pieces.write('chip ${++chips}; ');
    }
    // The chips in the input line: on the screen from its last line that
    // starts with ❯, as [chipsIn] counts them.
    final chip =
        r'chips() { "$t" -u capture-pane -p -t "$w" </dev/null 2>/dev/null | '
        r"""awk '/^❯/ { n = 0 } { n += gsub(/\[Image #[0-9]+\]/, "") } """
        r"""END { print n + 0 }'; }; """
        r'chip() { i=0; while [ "$(chips)" -lt $((c0 + $1)) ] && '
        '[ \$i -lt ${(chipWait.inMilliseconds / 200).ceil()} ]; '
        r'do sleep 0.2; i=$((i + 1)); done; }; '
        r'c0=$(chips); ';
    final type = parts.isEmpty
        ? r'echo "sshbox:pane $w"'
        : r'j="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions/$p.json"; '
              'ready() { '
              r'grep -q "\"sessionId\":\"$s\"" "$j" </dev/null 2>/dev/null '
              '|| no gone; '
              r'grep -q "\"status\":\"idle\"" "$j" </dev/null && '
              r'! grep -q "\"waitingFor\"" "$j" </dev/null || no busy; '
              r'set -- $(ps -o pgid=,tpgid= -p $p </dev/null 2>/dev/null); '
              r'[ -n "$1" ] && [ "$1" = "$2" ] || no foreground; '
              r'"$t" -u capture-pane -p -t "$w" </dev/null 2>/dev/null | '
              'grep -q -e "Esc to cancel" -e "Enter to confirm" && no dialog; '
              r'c=$("$t" display -p -t "$w" '
              r'"#{cursor_flag} #{cursor_x} #{cursor_y}" </dev/null '
              '2>/dev/null); '
              r'set -- $c; [ "$1" = 1 ] || no dialog; }; '
              'ready; set -- \$c; '
              r'[ "$2" = 2 ] && "$t" -u capture-pane -p -t "$w" -S "$3" -E "$3" '
              '</dev/null 2>/dev/null | grep -q "^❯" || no draft; '
              r'b=sshbox-chat-$$; '
              '$chip$pieces'
              'echo sshbox:pasted; sleep 1; ready; '
              r'printf "\r" | "$t" load-buffer -b "$b" - && '
              r'"$t" paste-buffer $S -r -d -b "$b" -t "$w" </dev/null || '
              'no enter; '
              r'echo "sshbox:typed $w"';
    return 'sh -c '
        '${_shellQuote('${TmuxSession.findTmux}'
            'p=$pid; s=${_shellQuote(sessionId)}; '
            r'no() { echo "sshbox:no $1"; exit 0; }; '
            '$_pasteRaw'
            r'y=$(ps -o tty= -p $p </dev/null 2>/dev/null | tr -d " "); '
            r'case $y in ""|"?"|"??") no terminal;; esac; '
            r'w=$("$t" list-panes -a -F "#{pane_tty} #{pane_id}" </dev/null '
            r'2>/dev/null | awk -v y="/dev/$y" '
            r"'$1 == y { n++; w = $2 } END { if (n == 1) print w }'); "
            r'[ -n "$w" ] || no pane; '
            '$type')}';
  }

  /// Sets `$S` to `-S` where this tmux has it, for [paneCommand] and
  /// [askPaneCommand] to paste with. From tmux 3.7 `paste-buffer` shows every
  /// control character it pastes as text, an ESC as the two characters `^[`,
  /// unless told `-S`; so the `ESC[200~` that makes a picture's path a paste,
  /// and the `ESC[B` of an answer's arrow key, reached a pane as words. An
  /// older tmux does not know `-S` and would refuse it, so it is asked for by
  /// what `list-commands` says the command takes. Measured on 3.4 (neither)
  /// and 3.7c (both).
  @visibleForTesting
  static const pasteRaw = _pasteRaw;
  static const _pasteRaw =
      r'S=; "$t" list-commands paste-buffer </dev/null 2>/dev/null | '
      r"grep -q '\[-[a-zA-Z]*S' && S=-S; ";

  /// Finds [sessionId]'s transcript into `$f`, or says there is none and
  /// stops — by its id, not by the directory the CLI files it under. With
  /// [wait], a transcript not there yet is looked for once a second for
  /// 10 s: a session just started writes its first line a moment later.
  static String _findTranscript(
    String sessionId, {
    bool wait = false,
    bool quiet = false,
    String? agent,
  }) {
    final find =
        'f=\$(find "\$d" -type f -name ${_shellQuote('$sessionId.jsonl')} '
        '2>/dev/null | head -n 1); ';
    final again = wait
        ? 'i=0; while [ -z "\$f" ] && [ \$i -lt 10 ]; do sleep 1; '
              'i=\$((i + 1)); ${find}done; '
        : '';
    // A sub-agent's transcript is beside the session's, in a folder of the
    // session's name, under `agent-<id>.jsonl`; [agent] is checked before it
    // is quoted, and nothing else from the host is in the path.
    final String inAgent;
    if (agent == null) {
      inAgent = '';
    } else if (!agent.startsWith('agent-') ||
        !SubAgent.shape.hasMatch(agent.substring(6))) {
      // Not a name of a sub-agent's file: nothing is read, and above all not
      // the session's own transcript in its place.
      inAgent = r'echo "No transcript for this sub-agent on the host."; exit 1; ';
    } else {
      inAgent =
          r'g="${f%.jsonl}"; '
          'f="\$g/subagents/"${_shellQuote('$agent.jsonl')}; '
          // Not through a link either: the session's folder, its subagents
          // folder and the file must all be what they say.
          r'[ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "$g" ] && '
          r'[ ! -L "$g/subagents" ] || { echo "No transcript for this '
          r'sub-agent on the host."; exit 1; }; ';
    }
    return r'd="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"; '
        '$find$again'
        '${quiet ? r'[ -n "$f" ] || exit 0; ' : r'[ -n "$f" ] || { echo "No transcript for this session on the host."; exit 1; }; '}'
        '$inAgent';
  }

  /// Finds Claude Code into `$c`, or says it is not there and stops.
  static const _findClaude =
      r'ok() { case $1 in /*) [ -x "$1" ];; *) return 1;; esac; }; '
      r'c=$(command -v claude 2>/dev/null); '
      r'ok "$c" || for c in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" '
      r'/opt/homebrew/bin/claude /usr/local/bin/claude "$HOME/.bun/bin/claude"; '
      r'do ok "$c" && break; c=; done; '
      r'ok "$c" || c=$("$SHELL" -lc "command -v claude" </dev/null 2>/dev/null '
      r'| tail -n 1); '
      r'ok "$c" || { echo "'
      '$_notInstalled'
      r' (looked on PATH, in ~/.local/bin, ~/.claude/local and the usual '
      r'package managers)"; exit 1; }; ';

  /// How the host says it has no Claude Code, which the version check passes
  /// on as it is.
  static const _notInstalled = 'Claude Code is not installed on this host';

  /// Wraps a value so the remote shell sees exactly these bytes.
  static String _shellQuote(String value) =>
      "'${value.replaceAll("'", r"'\''")}'";
}

/// A message kept here for a session that was mid-turn: where it was meant to
/// go, so it is typed nowhere else.
class _Held {
  _Held(this.said, this.agent, this.target, this.replaced, this.upload);

  final ChatSaid said;
  final ClaudeAgent agent;
  final int target;
  final Future<void> replaced;
  final PictureUpload? upload;
}
