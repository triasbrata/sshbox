import 'dart:convert';

import 'package:flutter/material.dart';

import '../../db/mongo_engine.dart';
import '../../db/mongo_json.dart';
import '../../db/safety/safety_gate.dart';
import '../../db/wire.dart' show DbException;
import '../termul/components.dart';
import '../termul/termul_theme.dart';
import '../toast.dart';
import 'mongo_doc_editor.dart' show MongoProblemSnippet;
import 'mongo_doc_views.dart';

/// A stage the Aggregate tab's Add stage offers, as JSON on one line: the
/// common ones, each arriving as a template to edit.
const mongoStageTemplates = <String>[
  r'{"$match": {}}',
  r'{"$group": {"_id": "$field", "count": {"$sum": 1}}}',
  r'{"$sort": {"field": -1}}',
  r'{"$project": {"field": 1}}',
  r'{"$limit": 20}',
  r'{"$lookup": {"from": "other", "localField": "id", '
      r'"foreignField": "_id", "as": "joined"}}',
  r'{"$unwind": "$field"}',
  r'{"$count": "count"}',
];

/// Sends [command] through the safety [gate] when there is one, then runs it,
/// and says why not when either refuses.
Future<MongoCommandResult?> _gatedRun(
  BuildContext context,
  MongoEngine engine,
  DbSafetyGate? gate,
  String db,
  Map<String, Object?> command, {
  VoidCallback? onChecked,
}) async {
  if (gate != null) {
    final r = await gate.check([PlannedCommand.mongo(jsonEncode(command))]);
    // Whatever the gate asked and however it was answered, the box that ran
    // the command is where the user goes on typing.
    onChecked?.call();
    if (!r.allowed) {
      if (context.mounted && r.message.isNotEmpty) {
        showToast(
          context,
          'Not sent\n${r.message}',
          type: TuiToastType.warning,
        );
      }
      return null;
    }
  }
  return engine.runCommand(db, command);
}

class _Result extends StatelessWidget {
  const _Result({required this.result, required this.error});
  final MongoCommandResult? result;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    if (error != null) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Text(error!, style: TextStyle(color: p.red)),
      );
    }
    final r = result;
    if (r == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
          child: Text(
            '${r.note} · ${r.ms} ms',
            key: const ValueKey('mongo-result-note'),
            style: TextStyle(color: p.muted, fontSize: 12),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            children: [
              for (final d in r.documents)
                MongoDocCard(doc: d, state: DocState.plain, readOnly: true),
            ],
          ),
        ),
      ],
    );
  }
}

/// The Aggregate tab: a pipeline built a stage at a time, each stage a JSON
/// object checked as it is typed, run on the open collection. A pipeline that
/// writes (`$out`, `$merge`) goes through the safety gate like any write.
class MongoAggregate extends StatefulWidget {
  const MongoAggregate({
    super.key,
    required this.engine,
    required this.gate,
    required this.db,
    required this.collection,
  });

  final MongoEngine engine;
  final DbSafetyGate? gate;
  final String db;
  final String collection;

  @override
  State<MongoAggregate> createState() => _MongoAggregateState();
}

class _MongoAggregateState extends State<MongoAggregate> {
  final _stages = <TextEditingController>[];
  final _focuses = <FocusNode>[];

  /// The stage typed in last: where focus goes back to after a run.
  var _lastEdited = 0;
  MongoCommandResult? _result;
  String? _error;
  var _running = false;

  @override
  void dispose() {
    for (final c in _stages) {
      c.dispose();
    }
    for (final f in _focuses) {
      f.dispose();
    }
    super.dispose();
  }

  /// Each stage's problem, or null where it reads; the command when all do.
  ({List<JsonProblem?> problems, Map<String, Object?>? command}) _read() {
    final problems = <JsonProblem?>[];
    final pipeline = <Map<String, Object?>>[];
    for (final c in _stages) {
      if (c.text.trim().isEmpty) {
        problems.add(const JsonProblem('This stage is empty', 0, 1, 1));
        continue;
      }
      try {
        pipeline.add(parseJsonObject(c.text));
        problems.add(null);
      } on JsonProblem catch (e) {
        problems.add(e);
      }
    }
    final ok = _stages.isNotEmpty && problems.every((p) => p == null);
    return (
      problems: problems,
      command: ok
          ? {
              'aggregate': widget.collection,
              'pipeline': pipeline,
              // A cursor is how aggregate answers; without one the server
              // refuses.
              'cursor': <String, Object?>{},
              r'$db': widget.db,
            }
          : null,
    );
  }

  Future<void> _run(Map<String, Object?> command) async {
    setState(() {
      _running = true;
      _error = null;
    });
    try {
      final r = await _gatedRun(
        context,
        widget.engine,
        widget.gate,
        widget.db,
        command,
        onChecked: _refocus,
      );
      if (mounted) setState(() => _result = r ?? _result);
    } on DbException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _running = false);
      _refocus();
    }
  }

  void _refocus() {
    if (!mounted || _focuses.isEmpty) return;
    _focuses[_lastEdited.clamp(0, _focuses.length - 1)].requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final read = _read();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          flex: 0,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.45,
            ),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              children: [
                Text(
                  '${widget.db}.${widget.collection}',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
                if (_stages.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      'No stages yet: add one below.',
                      style: TextStyle(color: p.muted, fontSize: 12),
                    ),
                  ),
                for (final (i, c) in _stages.indexed)
                  Padding(
                    key: ValueKey('stage-$i'),
                    padding: const EdgeInsets.only(top: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              TuiField(
                                label: 'Stage ${i + 1}',
                                controller: c,
                                focusNode: _focuses[i],
                                hint: r'{"$match": {}}',
                                minLines: 2,
                                maxLines: 5,
                                autocorrect: false,
                                enableSuggestions: false,
                                errorText: read.problems[i]?.toString(),
                                onChanged: (_) =>
                                    setState(() => _lastEdited = i),
                              ),
                              if (read.problems[i] != null &&
                                  c.text.trim().isNotEmpty)
                                MongoProblemSnippet(
                                  text: c.text,
                                  problem: read.problems[i]!,
                                ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 22, left: 6),
                          child: TuiButton(
                            label: '✕',
                            logName: 'Remove stage',
                            variant: TuiButtonVariant.ghost,
                            onPressed: () => setState(() {
                              _stages.removeAt(i).dispose();
                              _focuses.removeAt(i).dispose();
                            }),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Row(
            spacing: 8,
            children: [
              Builder(
                builder: (anchor) => TuiButton(
                  key: const ValueKey('mongo-add-stage'),
                  label: 'Add stage',
                  logName: 'Add stage',
                  prefix: '+',
                  variant: TuiButtonVariant.ghost,
                  onPressed: () async {
                    final template = await showTuiMenu<String>(
                      context,
                      anchor: anchor,
                      entries: [
                        for (final t in mongoStageTemplates)
                          TuiMenuItem(
                            value: t,
                            // The operator alone: the template is what it
                            // fills in.
                            label: t.substring(2, t.indexOf('"', 2)),
                          ),
                      ],
                    );
                    if (template != null) {
                      setState(() {
                        _stages.add(TextEditingController(text: template));
                        _focuses.add(FocusNode());
                        _lastEdited = _stages.length - 1;
                      });
                    }
                  },
                ),
              ),
              TuiButton(
                key: const ValueKey('mongo-run-pipeline'),
                label: 'Run',
                logName: 'Mongo run pipeline',
                onPressed: read.command == null || _running
                    ? null
                    : () => _run(read.command!),
              ),
            ],
          ),
        ),
        Expanded(
          child: _Result(result: _result, error: _error),
        ),
      ],
    );
  }
}

/// The Command tab: a database command as JSON, for what the other tabs do
/// not cover (listIndexes, distinct, collStats, a write by hand). It runs on
/// the open collection's database unless the command names a `$db`. Every
/// command goes through the safety gate, which knows reads from writes.
class MongoCommand extends StatefulWidget {
  const MongoCommand({
    super.key,
    required this.engine,
    required this.gate,
    required this.db,
    required this.collection,
  });

  final MongoEngine engine;
  final DbSafetyGate? gate;
  final String db;
  final String collection;

  @override
  State<MongoCommand> createState() => _MongoCommandState();
}

class _MongoCommandState extends State<MongoCommand> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  MongoCommandResult? _result;
  String? _error;
  var _running = false;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  ({JsonProblem? problem, Map<String, Object?>? command}) _read() {
    if (_text.text.trim().isEmpty) {
      return (problem: null, command: null);
    }
    try {
      final c = parseJsonObject(_text.text);
      if (c.isEmpty) {
        return (
          problem: const JsonProblem(
            'A command is a JSON object, like {"find": "users"}',
            0,
            1,
            1,
          ),
          command: null,
        );
      }
      return (problem: null, command: c);
    } on JsonProblem catch (e) {
      return (problem: e, command: null);
    }
  }

  Future<void> _run(Map<String, Object?> command) async {
    final full = {...command, r'$db': command[r'$db'] ?? widget.db};
    setState(() {
      _running = true;
      _error = null;
    });
    try {
      final r = await _gatedRun(
        context,
        widget.engine,
        widget.gate,
        full[r'$db'] as String,
        full,
        onChecked: () {
          if (mounted) _focus.requestFocus();
        },
      );
      if (mounted) setState(() => _result = r ?? _result);
    } on DbException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) {
        setState(() => _running = false);
        _focus.requestFocus();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final read = _read();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TuiField(
                label: 'Command on ${widget.db}',
                controller: _text,
                focusNode: _focus,
                hint:
                    'A database command, as JSON: {"find": "users", '
                    '"filter": {}, "limit": 10}',
                minLines: 4,
                maxLines: 10,
                autocorrect: false,
                enableSuggestions: false,
                errorText: read.problem?.toString(),
                onChanged: (_) => setState(() {}),
              ),
              if (read.problem != null)
                MongoProblemSnippet(text: _text.text, problem: read.problem!),
              const SizedBox(height: 8),
              Row(
                children: [
                  TuiButton(
                    key: const ValueKey('mongo-run-command'),
                    label: 'Run',
                    logName: 'Mongo run command',
                    onPressed: read.command == null || _running
                        ? null
                        : () => _run(read.command!),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Writes and drops ask first, as everywhere.',
                      style: TextStyle(color: p.muted, fontSize: 12),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: _Result(result: _result, error: _error),
        ),
      ],
    );
  }
}
