import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../db/history/query_history.dart';
import '../../db/redis.dart' show redisArgs;
import '../../db/redis_ops.dart';
import '../../db/safety/safety_gate.dart' hide SqlDialect;
import '../tui.dart';
import 'redis_support.dart';

/// The longest common start of [names], for Tab.
String commonPrefix(List<String> names) {
  if (names.isEmpty) return '';
  var prefix = names.first;
  for (final n in names.skip(1)) {
    while (!n.startsWith(prefix)) {
      prefix = prefix.substring(0, prefix.length - 1);
    }
  }
  return prefix;
}

/// What Tab does with the first word of [line]: the line with that word
/// completed (all the way when one command starts with it, as far as the
/// commands agree otherwise), and the candidates when there are several.
({String line, List<String> candidates}) completeCommand(
  String line,
  List<String> names,
) {
  final m = RegExp(r'^(\s*)(\S*)$').firstMatch(line);
  if (m == null) return (line: line, candidates: const []);
  final word = m.group(2)!.toLowerCase();
  if (word.isEmpty) return (line: line, candidates: const []);
  final hits = [
    for (final n in names)
      if (n.startsWith(word)) n,
  ];
  if (hits.isEmpty) return (line: line, candidates: const []);
  final done = hits.length == 1
      ? '${hits.single.toUpperCase()} '
      : commonPrefix(hits).toUpperCase();
  return (
    line: '${m.group(1)}$done',
    candidates: hits.length == 1 ? const [] : hits,
  );
}

/// A redis-cli style box: a command line with Tab completion of command
/// names and ↑/↓ history, and the output above it. Reads go straight
/// through (and into [history]); anything that changes data goes through the
/// gate first, which keeps its own record. KEYS asks before it blocks the
/// server.
class RedisCli extends StatefulWidget {
  const RedisCli({
    super.key,
    required this.ops,
    required this.gate,
    this.history,
    this.onWrote,
  });

  final RedisOps ops;
  final DbSafetyGate? gate;
  final QueryHistory? history;

  /// A command that may have changed keys ran.
  final VoidCallback? onWrote;

  @override
  State<RedisCli> createState() => _RedisCliState();
}

class _RedisCliState extends State<RedisCli> {
  final _input = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _out = <(bool, String)>[];
  final _past = <String>[];
  int? _at;
  List<String>? _names;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.ops.commandNames().then((n) => _names = n, onError: (_) {}),
    );
  }

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _print(bool input, String text) {
    setState(() => _out.add((input, text)));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.tab) {
      final result = completeCommand(_input.text, _names ?? const []);
      if (result.line != _input.text) {
        _input.value = TextEditingValue(
          text: result.line,
          selection: TextSelection.collapsed(offset: result.line.length),
        );
      }
      if (result.candidates.isNotEmpty) {
        _print(false, result.candidates.take(30).join('  '));
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp && _past.isNotEmpty) {
      _at = (_at ?? _past.length) - 1;
      if (_at! < 0) _at = 0;
      _set(_past[_at!]);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowDown && _at != null) {
      _at = _at! + 1;
      _set(_at! >= _past.length ? '' : _past[_at!]);
      if (_at! >= _past.length) _at = null;
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _set(String text) => _input.value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
  );

  Future<void> _run(String line) async {
    final text = line.trim();
    if (text.isEmpty || _busy) return;
    _past.add(text);
    _at = null;
    _input.clear();
    _focus.requestFocus();
    _print(true, text);
    List<String> args;
    try {
      args = redisArgs(text);
    } catch (e) {
      _print(false, '(error) $e');
      return;
    }
    if (args.isEmpty) return;
    final risk = classifyRedis(text).risk;
    if (args.first.toUpperCase() == 'KEYS') {
      final go = await askYes(
        context,
        title: 'KEYS blocks the server',
        message:
            'KEYS walks the whole keyspace in one go and stops every other '
            'client while it does. On a big database use the key browser, '
            'which scans in steps. Run it anyway?',
        confirm: 'Run KEYS',
      );
      if (mounted) _focus.requestFocus();
      if (!go || !mounted) {
        _print(false, '(not run)');
        return;
      }
    }
    if (risk != CommandRisk.read && widget.gate != null) {
      final result = await widget.gate!.check([PlannedCommand.redis(text)]);
      // Whatever the gate asked, the user goes on typing in the box.
      if (mounted) _focus.requestFocus();
      if (!result.allowed) {
        if (mounted) _print(false, '(not run) ${result.message}');
        return;
      }
    }
    setState(() => _busy = true);
    final clock = Stopwatch()..start();
    final answer = await widget.ops.cli(text);
    clock.stop();
    if (!mounted) return;
    setState(() => _busy = false);
    _print(false, answer);
    final failed = answer.startsWith('(error)');
    // The gate wrote the line of anything that changes data; a read is the
    // history's to keep.
    final conn = widget.gate?.connection;
    if (risk == CommandRisk.read && conn != null) {
      unawaited(
        widget.history?.add(
          HistoryEntry(
            at: DateTime.now(),
            connectionId: conn.id,
            connectionName: conn.name.isNotEmpty ? conn.name : conn.summary,
            command: text,
            ms: clock.elapsedMilliseconds,
            ok: !failed,
            error: failed ? answer.split('\n').first : '',
            env: widget.gate!.safety.env,
          ),
        ),
      );
    }
    if (risk != CommandRisk.read) widget.onWrote?.call();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final mono = TextStyle(fontFamily: TermulFonts.mono, fontSize: 12);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: _out.isEmpty
              ? Center(
                  child: Text(
                    'Type a command. Tab completes its name, ↑ and ↓ '
                    'bring back earlier ones.',
                    style: mono.copyWith(color: p.muted),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.all(12),
                  itemCount: _out.length,
                  itemBuilder: (_, i) {
                    final (input, text) = _out[i];
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: SelectableText(
                        input ? '❯ $text' : text,
                        style: mono.copyWith(
                          color: input
                              ? p.accent
                              : text.startsWith('(error)') ||
                                    text.startsWith('(not run)')
                              ? p.red
                              : p.text,
                        ),
                      ),
                    );
                  },
                ),
        ),
        Divider(height: 1, color: p.border),
        Padding(
          padding: const EdgeInsets.all(8),
          child: Focus(
            onKeyEvent: _key,
            child: TuiInput(
              controller: _input,
              focusNode: _focus,
              hint: 'HGETALL user:1',
              autofocus: true,
              onSubmitted: _run,
            ),
          ),
        ),
      ],
    );
  }
}
