import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../db/mongo_engine.dart';
import '../../db/mongo_json.dart';
import '../../db/safety/safety_gate.dart';
import '../../db/wire.dart' show DbException;
import '../termul/components.dart';
import '../termul/termul_palette.dart';
import '../termul/termul_theme.dart';
import '../toast.dart';

const _pretty = JsonEncoder.withIndent('  ');

/// The Indexes tab: the collection's indexes with their keys, properties,
/// size and use, and create and drop through the safety gate, each with the
/// exact command shown first.
class MongoIndexes extends StatefulWidget {
  const MongoIndexes({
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
  State<MongoIndexes> createState() => _MongoIndexesState();
}

class _MongoIndexesState extends State<MongoIndexes> {
  List<MongoIndex>? _list;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final list = await widget.engine.indexes(widget.db, widget.collection);
      if (mounted) setState(() => _list = list);
    } on DbException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  bool get _readOnly => widget.gate?.readOnly ?? false;

  /// Whether the gate will not ask for the object's name itself, so the
  /// dialog does.
  bool get _askName {
    final g = widget.gate;
    if (g == null) return true;
    return !(g.safety.env.isProduction || g.level >= 3);
  }

  Future<bool> _send(Map<String, Object?> command, String done) async {
    final gate = widget.gate;
    if (gate != null) {
      final r = await gate.check([PlannedCommand.mongo(jsonEncode(command))]);
      if (!r.allowed) {
        if (mounted && r.message.isNotEmpty) {
          showToast(
            context,
            'Not sent\n${r.message}',
            type: TuiToastType.warning,
          );
        }
        return false;
      }
    }
    try {
      await widget.engine.command(widget.db, command);
    } on DbException catch (e) {
      if (mounted) {
        showToast(context, 'Failed\n${e.message}', type: TuiToastType.error);
      }
      return false;
    }
    if (mounted) showToast(context, done, type: TuiToastType.success);
    await _load();
    return true;
  }

  Future<void> _create() async {
    final command = await showDialog<Map<String, Object?>>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _CreateIndexDialog(db: widget.db, collection: widget.collection),
    );
    if (command == null || !mounted) return;
    await _send(command, 'Index created');
  }

  Future<void> _drop(MongoIndex index) async {
    final command = dropIndexCommand(widget.db, widget.collection, index.name);
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _DropIndexDialog(index: index, command: command, askName: _askName),
    );
    if (go != true || !mounted) return;
    await _send(command, 'Index dropped');
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final list = _list;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Row(
            children: [
              TuiButton(
                key: const ValueKey('mongo-create-index'),
                label: '+ index',
                logName: 'Mongo create index',
                variant: TuiButtonVariant.ghost,
                onPressed: _readOnly ? null : _create,
              ),
              const SizedBox(width: 8),
              TuiButton(
                label: 'refresh',
                variant: TuiButtonVariant.ghost,
                onPressed: _load,
              ),
              if (_readOnly)
                Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: Text(
                    'Read-only',
                    style: TextStyle(color: p.muted, fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: _error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(_error!, style: TextStyle(color: p.red)),
                )
              : list == null
              ? const Center(child: TuiSpinner())
              : ListView(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  children: [for (final i in list) _card(i, p)],
                ),
        ),
      ],
    );
  }

  Widget _card(MongoIndex i, TermulPalette p) {
    final mono = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 12.5,
      color: p.text,
    );
    return Container(
      key: ValueKey('index-${i.name}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(border: Border.all(color: p.border)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  i.name,
                  style: mono.copyWith(color: p.accent, fontSize: 13.5),
                ),
              ),
              if (!i.isId)
                TuiButton(
                  label: 'drop',
                  logName: 'Mongo drop index',
                  variant: TuiButtonVariant.ghost,
                  onPressed: _readOnly ? null : () => _drop(i),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text('{ ${i.keyText} }', style: mono),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (i.unique) const TuiBadge(label: 'UNIQUE'),
              if (i.sparse) const TuiBadge(label: 'SPARSE'),
              if (i.partial) const TuiBadge(label: 'PARTIAL'),
              if (i.ttlSeconds != null) TuiBadge(label: 'TTL ${i.ttlSeconds}s'),
              if (i.bytes != null)
                Text(
                  _size(i.bytes!),
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
              if (i.ops != null)
                Text(
                  '${i.ops} uses${i.since == null ? '' : ' since ${i.since!.split('T').first}'}',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static String _size(int b) {
    if (b >= 1 << 30) return '${(b / (1 << 30)).toStringAsFixed(1)} GB';
    if (b >= 1 << 20) return '${(b / (1 << 20)).toStringAsFixed(1)} MB';
    if (b >= 1 << 10) return '${(b / (1 << 10)).toStringAsFixed(1)} KB';
    return '$b B';
  }
}

class _CommandPreview extends StatelessWidget {
  const _CommandPreview(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Container(
      key: const ValueKey('index-command'),
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      color: p.surface,
      child: SelectableText(
        text,
        style: TextStyle(
          fontFamily: TermulFonts.mono,
          fontSize: 12,
          color: p.text,
        ),
      ),
    );
  }
}

class _CreateIndexDialog extends StatefulWidget {
  const _CreateIndexDialog({required this.db, required this.collection});
  final String db;
  final String collection;

  @override
  State<_CreateIndexDialog> createState() => _CreateIndexDialogState();
}

class _CreateIndexDialogState extends State<_CreateIndexDialog> {
  final _keys = TextEditingController(text: '{ "field": 1 }');
  final _name = TextEditingController();
  final _ttl = TextEditingController();
  var _unique = false;
  var _sparse = false;

  @override
  void dispose() {
    _keys.dispose();
    _name.dispose();
    _ttl.dispose();
    super.dispose();
  }

  /// The command the fields spell, or why they do not spell one.
  ({Map<String, Object?>? command, String? keyError, String? ttlError})
  _read() {
    Map<String, Object?> key;
    try {
      key = parseJsonObject(_keys.text);
    } on JsonProblem catch (e) {
      return (command: null, keyError: e.toString(), ttlError: null);
    }
    if (key.isEmpty) {
      return (
        command: null,
        keyError: 'Name at least one field, like { "a": 1 }',
        ttlError: null,
      );
    }
    for (final e in key.entries) {
      final v = e.value;
      final ok =
          v == 1 ||
          v == -1 ||
          (v is String &&
              const {'text', '2dsphere', '2d', 'hashed'}.contains(v));
      if (!ok) {
        return (
          command: null,
          keyError: '"${e.key}" is 1, -1, "text", "2dsphere", "2d" or "hashed"',
          ttlError: null,
        );
      }
    }
    int? ttl;
    final t = _ttl.text.trim();
    if (t.isNotEmpty) {
      ttl = int.tryParse(t);
      if (ttl == null || ttl < 0) {
        return (
          command: null,
          keyError: null,
          ttlError: 'Seconds, a whole number',
        );
      }
    }
    return (
      command: createIndexCommand(
        widget.db,
        widget.collection,
        key,
        name: _name.text,
        unique: _unique,
        sparse: _sparse,
        ttlSeconds: ttl,
      ),
      keyError: null,
      ttlError: null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final r = _read();
    return TuiDialog(
      title: 'Create index',
      maxWidth: 560,
      actions: [
        TuiButton(
          label: 'cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        TuiButton(
          label: 'create',
          onPressed: r.command == null
              ? null
              : () => Navigator.of(context).pop(r.command),
        ),
      ],
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TuiField(
              label: 'Keys',
              controller: _keys,
              autocorrect: false,
              enableSuggestions: false,
              errorText: r.keyError,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 10),
            TuiField(
              label: 'Name (optional)',
              controller: _name,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 10),
            TuiCheckbox(
              value: _unique,
              label: 'Unique',
              onChanged: (v) => setState(() => _unique = v ?? false),
            ),
            TuiCheckbox(
              value: _sparse,
              label: 'Sparse',
              onChanged: (v) => setState(() => _sparse = v ?? false),
            ),
            const SizedBox(height: 10),
            TuiField(
              label: 'Expire after seconds (TTL, optional)',
              controller: _ttl,
              keyboardType: TextInputType.number,
              errorText: r.ttlError,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            if (r.command != null) _CommandPreview(_pretty.convert(r.command)),
          ],
        ),
      ),
    );
  }
}

class _DropIndexDialog extends StatefulWidget {
  const _DropIndexDialog({
    required this.index,
    required this.command,
    required this.askName,
  });
  final MongoIndex index;
  final Map<String, Object?> command;

  /// The index name is typed here; the safety gate asks for it otherwise.
  final bool askName;

  @override
  State<_DropIndexDialog> createState() => _DropIndexDialogState();
}

class _DropIndexDialogState extends State<_DropIndexDialog> {
  final _typed = TextEditingController();

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  bool get _ok => !widget.askName || _typed.text.trim() == widget.index.name;

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: 'Drop index',
    maxWidth: 520,
    actions: [
      TuiButton(
        label: 'cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => Navigator.of(context).pop(false),
      ),
      TuiButton(
        label: 'drop',
        variant: TuiButtonVariant.danger,
        onPressed: _ok ? () => Navigator.of(context).pop(true) : null,
      ),
    ],
    child: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _CommandPreview(_pretty.convert(widget.command)),
          if (widget.askName) ...[
            const SizedBox(height: 12),
            TuiField(
              label: 'Type ${widget.index.name} to confirm',
              controller: _typed,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() {}),
            ),
          ],
        ],
      ),
    ),
  );
}
