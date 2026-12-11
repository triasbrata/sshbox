import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../db/redis.dart' show redisPattern;
import '../../db/redis_ops.dart';
import '../../db/safety/safety_gate.dart' hide SqlDialect;
import '../toast.dart';
import '../tui.dart';
import 'redis_model.dart';
import 'redis_support.dart';

/// What a key shows on the right of the browser: the header (name, type,
/// time to live, size, length; rename and delete) and the editor for its
/// type. [dirty] is true while the editor holds changes not saved, so the
/// browser can ask before it leaves them.
class RedisKeyPanel extends StatefulWidget {
  const RedisKeyPanel({
    super.key,
    required this.ops,
    required this.gate,
    required this.keyName,
    required this.dirty,
    required this.onChanged,
    required this.onGone,
    this.onBack,
  });

  final RedisOps ops;
  final DbSafetyGate? gate;
  final String keyName;
  final ValueNotifier<bool> dirty;

  /// The key was written or its time to live changed.
  final VoidCallback onChanged;

  /// The key was deleted, or renamed to the name given.
  final void Function({String? renamedTo}) onGone;

  /// A back arrow, on a narrow screen.
  final VoidCallback? onBack;

  @override
  State<RedisKeyPanel> createState() => _RedisKeyPanelState();
}

class _RedisKeyPanelState extends State<RedisKeyPanel> {
  RedisKeyInfo? _info;
  Object? _error;
  var _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(RedisKeyPanel old) {
    super.didUpdateWidget(old);
    if (old.keyName != widget.keyName) unawaited(_load());
  }

  Future<void> _load() async {
    final mine = ++_generation;
    setState(() {
      _info = null;
      _error = null;
    });
    widget.dirty.value = false;
    try {
      final info = await widget.ops.info(widget.keyName);
      if (mounted && mine == _generation) setState(() => _info = info);
    } catch (error) {
      if (mounted && mine == _generation) setState(() => _error = error);
    }
  }

  Future<void> _run(List<List<String>> commands, {VoidCallback? after}) async {
    final ok = await commitRedis(
      context,
      ops: widget.ops,
      gate: widget.gate,
      commands: commands,
    );
    if (!ok || !mounted) return;
    after?.call();
  }

  Future<void> _editTtl() async {
    final text = await askText(
      context,
      title: 'Time to live',
      label: 'Seconds, or 5m, 2h, 1d. Empty keeps it for ever',
      initial: _info?.ttlMs == null ? '' : '${_info!.ttlMs! ~/ 1000}',
      hint: 'No limit',
      confirm: 'Set',
    );
    if (text == null || !mounted) return;
    final key = widget.keyName;
    if (text.trim().isEmpty || text.trim().toLowerCase() == 'persist') {
      await _run([
        ['PERSIST', key],
      ], after: _reloadAfterWrite);
      return;
    }
    final seconds = parseTtlSeconds(text);
    if (seconds == null || seconds <= 0) {
      showToast(context, 'Not a time: $text', type: TuiToastType.warning);
      return;
    }
    await _run([
      ['EXPIRE', key, '$seconds'],
    ], after: _reloadAfterWrite);
  }

  void _reloadAfterWrite() {
    widget.onChanged();
    unawaited(_load());
  }

  Future<void> _rename() async {
    final name = await askText(
      context,
      title: 'Rename key',
      label: 'New name',
      initial: widget.keyName,
      confirm: 'Rename',
    );
    if (name == null || name.isEmpty || name == widget.keyName || !mounted) {
      return;
    }
    if (await widget.ops.client.command(['EXISTS', name]) == 1) {
      if (mounted) {
        showToast(
          context,
          'A key named $name already exists.',
          type: TuiToastType.warning,
        );
      }
      return;
    }
    await _run([
      ['RENAMENX', widget.keyName, name],
    ], after: () => widget.onGone(renamedTo: name));
  }

  Future<void> _delete() async {
    await _run([
      ['DEL', widget.keyName],
    ], after: () => widget.onGone());
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final info = _info;
    if (_error != null) {
      return Center(
        child: Text('$_error', style: TextStyle(color: p.red)),
      );
    }
    if (info == null) return const Center(child: CircularProgressIndicator());
    if (info.type == 'none') {
      return Center(
        child: Text(
          '${widget.keyName} is gone.',
          style: TextStyle(color: p.muted),
        ),
      );
    }
    final mono = TextStyle(fontFamily: TermulFonts.mono, fontSize: 12);
    Widget stat(String label, String value, {VoidCallback? onTap}) => InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Text.rich(
          TextSpan(
            style: mono.copyWith(color: p.muted),
            children: [
              TextSpan(text: '$label '),
              TextSpan(
                text: value,
                style: TextStyle(
                  color: onTap == null ? p.text : p.accent,
                  decoration: onTap == null ? null : TextDecoration.underline,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (widget.onBack != null)
                    IconButton(
                      tooltip: 'Back to keys',
                      onPressed: widget.onBack,
                      icon: const Icon(Icons.arrow_back),
                    ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      border: Border.all(color: p.border),
                    ),
                    child: Text(
                      info.type.toUpperCase(),
                      style: mono.copyWith(color: p.accent),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SelectableText(
                      widget.keyName,
                      style: mono.copyWith(
                        color: p.text,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy name',
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: widget.keyName));
                      showToast(
                        context,
                        'Name copied',
                        type: TuiToastType.success,
                      );
                    },
                    icon: const Icon(Icons.copy, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Refresh',
                    onPressed: () async {
                      if (widget.dirty.value &&
                          !await askYes(
                            context,
                            title: 'Discard changes?',
                            message: 'Reloading drops what is not saved.',
                            confirm: 'Discard',
                          )) {
                        return;
                      }
                      unawaited(_load());
                    },
                    icon: const Icon(Icons.refresh, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Rename',
                    onPressed: _rename,
                    icon: const Icon(Icons.drive_file_rename_outline, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Delete key',
                    onPressed: _delete,
                    icon: Icon(Icons.delete_outline, size: 18, color: p.red),
                  ),
                ],
              ),
              Wrap(
                spacing: 16,
                children: [
                  stat('TTL', showTtl(info.ttlMs), onTap: _editTtl),
                  stat('Size', showBytes(info.bytes)),
                  if (info.length != null)
                    stat(
                      info.type == 'string' ? 'Length' : 'Items',
                      '${info.length}',
                    ),
                ],
              ),
            ],
          ),
        ),
        Divider(height: 1, color: p.border),
        Expanded(
          child: switch (info.type) {
            'string' => StringEditor(
              key: ValueKey('s${widget.keyName}$_generation'),
              ops: widget.ops,
              gate: widget.gate,
              keyName: widget.keyName,
              dirty: widget.dirty,
              onSaved: _reloadAfterWrite,
            ),
            'hash' || 'list' || 'set' || 'zset' => TableEditor(
              key: ValueKey('t${widget.keyName}$_generation'),
              ops: widget.ops,
              gate: widget.gate,
              keyName: widget.keyName,
              kind: TableKind.of(info.type),
              dirty: widget.dirty,
              onSaved: _reloadAfterWrite,
            ),
            _ => Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'This kind of key (${info.type}) is shown read-only in '
                  'the CLI for now: try TYPE and the commands of its module.',
                  style: TextStyle(color: p.muted),
                ),
              ),
            ),
          },
        ),
      ],
    );
  }
}

/// A string, shown as text, JSON, hex or base64, edited and saved with SET …
/// KEEPTTL.
class StringEditor extends StatefulWidget {
  const StringEditor({
    super.key,
    required this.ops,
    required this.gate,
    required this.keyName,
    required this.dirty,
    required this.onSaved,
  });

  final RedisOps ops;
  final DbSafetyGate? gate;
  final String keyName;
  final ValueNotifier<bool> dirty;
  final VoidCallback onSaved;

  @override
  State<StringEditor> createState() => _StringEditorState();
}

class _StringEditorState extends State<StringEditor> {
  final _text = TextEditingController();
  String? _original;
  var _format = ValueFormat.text;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    _text.addListener(_changed);
    unawaited(_load());
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final value = await widget.ops.getString(widget.keyName) ?? '';
    if (!mounted) return;
    _original = value;
    _format = isJson(value) ? ValueFormat.json : ValueFormat.text;
    _text.text = showValue(value, _format);
    setState(() {});
    _changed();
  }

  /// What the box stands for, or null when it cannot be read in [_format].
  String? get _value => hideValue(_text.text, _format);

  void _changed() {
    if (_original == null) return;
    widget.dirty.value = _value != _original;
    if (mounted) setState(() {});
  }

  void _pick(ValueFormat format) {
    final value = _value;
    if (value == null) {
      showToast(
        context,
        'Not valid ${_format.label}: fix it first.',
        type: TuiToastType.warning,
      );
      return;
    }
    _format = format;
    _text.text = showValue(value, format);
  }

  List<List<String>> get _commands {
    final value = _value;
    return value == null
        ? const []
        : [
            ['SET', widget.keyName, value, 'KEEPTTL'],
          ];
  }

  Future<void> _save() async {
    if (_value == null) {
      showToast(
        context,
        'Not valid ${_format.label}.',
        type: TuiToastType.warning,
      );
      return;
    }
    setState(() => _busy = true);
    final ok = await commitRedis(
      context,
      ops: widget.ops,
      gate: widget.gate,
      commands: _commands,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) {
      widget.dirty.value = false;
      widget.onSaved();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_original == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final dirty = widget.dirty.value;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Row(
            children: [
              Expanded(
                child: TuiSelect<ValueFormat>(
                  options: [for (final f in ValueFormat.values) (f, f.label)],
                  value: _format,
                  onChanged: _pick,
                ),
              ),
              IconButton(
                tooltip: 'Copy value',
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: _text.text));
                  showToast(context, 'Copied', type: TuiToastType.success);
                },
                icon: const Icon(Icons.copy, size: 18),
              ),
              if (dirty)
                TuiButton(label: 'Save now', onPressed: _busy ? null : _save),
            ],
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _text,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              autocorrect: false,
              enableSuggestions: false,
              style: TextStyle(fontFamily: TermulFonts.mono, fontSize: 13),
              decoration: const InputDecoration(border: OutlineInputBorder()),
            ),
          ),
        ),
        if (dirty)
          TuiPendingBar(
            previewLabel: 'Preview commands',
            message: '1 unsaved change',
            busy: _busy,
            onPreview: _value == null
                ? null
                : () => previewRedis(context, _commands),
            onDiscard: () {
              _text.text = showValue(_original!, _format);
              _changed();
            },
            onSave: _save,
          ),
      ],
    );
  }
}

enum TableKind {
  hash('Field', 'Value'),
  list('Index', 'Value'),
  set('Member', null),
  zset('Member', 'Score');

  const TableKind(this.first, this.second);
  final String first;
  final String? second;

  static TableKind of(String type) => values.firstWhere((k) => k.name == type);
}

class _Row {
  _Row(this.a, this.b, {this.isNew = false, this.head = false})
    : origA = a,
      origB = b;

  String a;
  String b;
  final String origA;
  final String origB;
  final bool isNew;
  bool deleted = false;

  /// A list element added at the head rather than the tail.
  final bool head;

  bool get changed => isNew || deleted || a != origA || b != origB;
}

/// Hash fields, list elements, set members or sorted-set members with their
/// scores: a grid whose edits stay pending until Save.
class TableEditor extends StatefulWidget {
  const TableEditor({
    super.key,
    required this.ops,
    required this.gate,
    required this.keyName,
    required this.kind,
    required this.dirty,
    required this.onSaved,
  });

  final RedisOps ops;
  final DbSafetyGate? gate;
  final String keyName;
  final TableKind kind;
  final ValueNotifier<bool> dirty;
  final VoidCallback onSaved;

  @override
  State<TableEditor> createState() => _TableEditorState();
}

class _TableEditorState extends State<TableEditor> {
  static const _page = 100;

  var _rows = <_Row>[];
  var _cursor = '0';
  var _more = false;
  var _loading = true;
  Object? _error;
  var _busy = false;
  int? _selected;
  final _search = TextEditingController();
  Timer? _debounce;

  TableKind get _kind => widget.kind;
  String get _key => widget.keyName;

  @override
  void initState() {
    super.initState();
    unawaited(_load(reset: true));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  bool get _searchable => _kind == TableKind.hash || _kind == TableKind.set;

  int get _pending => _rows.where((r) => r.changed).length;

  void _touch() {
    widget.dirty.value = _pending > 0;
    if (mounted) setState(() {});
  }

  Future<void> _load({bool reset = false}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final ops = widget.ops;
      final loaded = reset ? 0 : _rows.where((r) => !r.isNew).length;
      final match = redisPattern(_search.text);
      final fresh = <_Row>[];
      switch (_kind) {
        case TableKind.hash:
          final page = await ops.hashPage(
            _key,
            cursor: reset ? '0' : _cursor,
            match: match,
          );
          _cursor = page.cursor;
          _more = page.cursor != '0';
          fresh.addAll([for (final (f, v) in page.items) _Row(f, v)]);
        case TableKind.set:
          final page = await ops.setPage(
            _key,
            cursor: reset ? '0' : _cursor,
            match: match,
          );
          _cursor = page.cursor;
          _more = page.cursor != '0';
          fresh.addAll([for (final m in page.items) _Row(m, '')]);
        case TableKind.list:
          final items = await ops.listRange(_key, loaded, _page);
          _more = items.length == _page;
          fresh.addAll([
            for (final (i, v) in items.indexed) _Row('${loaded + i}', v),
          ]);
        case TableKind.zset:
          final items = await ops.zsetRange(_key, loaded, _page);
          _more = items.length == _page;
          fresh.addAll([for (final (m, s) in items) _Row(m, s)]);
      }
      if (!mounted) return;
      setState(() {
        _rows = reset ? fresh : [..._rows, ...fresh];
        _loading = false;
      });
      _touch();
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error;
          _loading = false;
        });
      }
    }
  }

  /// Row [row] as JSON: field and value, index and value, member, or
  /// member and score.
  String _rowJson(_Row r) =>
      const JsonEncoder.withIndent('  ').convert(switch (_kind) {
        TableKind.hash => {'field': r.a, 'value': r.b},
        TableKind.list => {'index': int.tryParse(r.a) ?? r.a, 'value': r.b},
        TableKind.set => {'member': r.a},
        TableKind.zset => {'member': r.a, 'score': num.tryParse(r.b) ?? r.b},
      });

  Future<void> _rowMenu(int row, Offset at) async {
    final r = _rows[row];
    final picked = await showTuiMenu<VoidCallback>(
      context,
      at: at,
      entries: [
        menuAction('Copy row', () {
          unawaited(Clipboard.setData(ClipboardData(text: _rowJson(r))));
          showToast(context, 'Copied', type: TuiToastType.success);
        }),
      ],
    );
    picked?.call();
  }

  Future<void> _edit(int row, int column) async {
    final r = _rows[row];
    if (_kind == TableKind.list && column == 0) return;
    final isScore = _kind == TableKind.zset && column == 1;
    final current = column == 0 ? r.a : r.b;
    // One edit and nothing else pending can be written at once.
    final answer = await askEdit(
      context,
      title: isScore ? 'Score' : (column == 0 ? _kind.first : 'Value'),
      label: isScore ? 'A number, like 1.5' : 'New value',
      initial: current,
      offerNow: _pending == 0 || (r.changed && _pending == 1),
    );
    if (answer == null || !mounted) return;
    final text = answer.text;
    if (isScore && double.tryParse(text.trim()) == null) {
      showToast(
        context,
        'A score is a number: $text',
        type: TuiToastType.warning,
      );
      return;
    }
    if (column == 0 && text.isEmpty) return;
    if (column == 0) {
      r.a = text;
    } else {
      r.b = isScore ? text.trim() : text;
    }
    _touch();
    if (answer.now && _pending == 1) await _save();
  }

  Future<void> _add({bool head = false}) async {
    final a = await askText(
      context,
      title: 'Add',
      label: _kind == TableKind.list ? 'Value' : _kind.first,
      confirm: _kind.second == null || _kind == TableKind.list ? 'Add' : 'Next',
    );
    if (a == null || a.isEmpty || !mounted) return;
    var b = '';
    if (_kind == TableKind.hash || _kind == TableKind.zset) {
      final second = await askText(
        context,
        title: 'Add',
        label: _kind == TableKind.zset ? 'Score' : 'Value',
        confirm: 'Add',
      );
      if (second == null || !mounted) return;
      if (_kind == TableKind.zset && double.tryParse(second.trim()) == null) {
        showToast(
          context,
          'A score is a number: $second',
          type: TuiToastType.warning,
        );
        return;
      }
      b = second.trim();
    }
    setState(() {
      _rows.add(
        _kind == TableKind.list
            ? (_Row('new', a, isNew: true, head: head))
            : _Row(a, b, isNew: true),
      );
    });
    _touch();
  }

  void _delete() {
    final i = _selected;
    if (i == null || i >= _rows.length) return;
    final r = _rows[i];
    setState(() {
      if (r.isNew) {
        _rows.removeAt(i);
        _selected = null;
      } else {
        r.deleted = !r.deleted;
      }
    });
    _touch();
  }

  /// What Save sends.
  List<List<String>> get _commands {
    final k = _key;
    final out = <List<String>>[];
    final tomb = '__jeansh_removed_${DateTime.now().microsecondsSinceEpoch}__';
    var tombs = false;
    for (final r in _rows) {
      if (!r.changed) continue;
      switch (_kind) {
        case TableKind.hash:
          if (r.isNew && r.deleted) break;
          if (r.deleted) {
            out.add(['HDEL', k, r.origA]);
          } else if (r.isNew) {
            out.add(['HSET', k, r.a, r.b]);
          } else {
            if (r.a != r.origA) out.add(['HDEL', k, r.origA]);
            out.add(['HSET', k, r.a, r.b]);
          }
        case TableKind.list:
          if (r.isNew) {
            out.add([r.head ? 'LPUSH' : 'RPUSH', k, r.b]);
          } else if (r.deleted) {
            out.add(['LSET', k, r.a, tomb]);
            tombs = true;
          } else if (r.b != r.origB) {
            out.add(['LSET', k, r.a, r.b]);
          }
        case TableKind.set:
          if (r.isNew) {
            out.add(['SADD', k, r.a]);
          } else if (r.deleted) {
            out.add(['SREM', k, r.origA]);
          } else if (r.a != r.origA) {
            out
              ..add(['SREM', k, r.origA])
              ..add(['SADD', k, r.a]);
          }
        case TableKind.zset:
          if (r.isNew) {
            out.add(['ZADD', k, r.b, r.a]);
          } else if (r.deleted) {
            out.add(['ZREM', k, r.origA]);
          } else {
            if (r.a != r.origA) out.add(['ZREM', k, r.origA]);
            out.add(['ZADD', k, r.b, r.a]);
          }
      }
    }
    if (tombs) out.add(['LREM', k, '0', tomb]);
    return out;
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    final ok = await commitRedis(
      context,
      ops: widget.ops,
      gate: widget.gate,
      commands: _commands,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) {
      widget.dirty.value = false;
      widget.onSaved();
    }
  }

  Future<void> _searchNow() async {
    if (_pending > 0) {
      showToast(
        context,
        'Save or discard the changes first.',
        type: TuiToastType.warning,
      );
      return;
    }
    await _load(reset: true);
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final two = _kind.second != null;
    final columns = [
      TuiDataGridColumn(id: 'a', label: _kind.first, width: two ? 200 : 360),
      if (two) TuiDataGridColumn(id: 'b', label: _kind.second!, width: 300),
    ];
    final rows = [
      for (final (i, r) in _rows.indexed)
        TuiDataGridRow(
          id: '$i',
          isNew: r.isNew,
          deleted: r.deleted,
          cells: [
            TuiDataGridCell(
              value: _kind == TableKind.list && r.isNew
                  ? (r.head ? 'head' : 'tail')
                  : r.a,
              dirty: !r.isNew && r.a != r.origA,
            ),
            if (two)
              TuiDataGridCell(value: r.b, dirty: !r.isNew && r.b != r.origB),
          ],
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_searchable)
                SizedBox(
                  width: 220,
                  child: TuiField(
                    label: 'Search',
                    controller: _search,
                    hint: 'text or pattern',
                    autocorrect: false,
                    onSubmitted: (_) => _searchNow(),
                  ),
                ),
              if (_kind == TableKind.list) ...[
                TuiButton(
                  label: 'Push head',
                  variant: TuiButtonVariant.ghost,
                  onPressed: () => _add(head: true),
                ),
                TuiButton(
                  label: 'Push tail',
                  variant: TuiButtonVariant.ghost,
                  onPressed: _add,
                ),
              ] else
                TuiButton(
                  label: 'Add',
                  prefix: '+',
                  variant: TuiButtonVariant.ghost,
                  onPressed: _add,
                ),
              TuiButton(
                label: 'Delete',
                variant: TuiButtonVariant.ghost,
                onPressed: _selected == null ? null : _delete,
              ),
            ],
          ),
        ),
        Expanded(
          child: _error != null
              ? Center(
                  child: Text('$_error', style: TextStyle(color: p.red)),
                )
              : TuiDataGrid(
                  columns: columns,
                  rows: rows,
                  selected: _selected == null ? null : (_selected!, 0),
                  onSelect: (cell) => setState(() => _selected = cell.$1),
                  onRowMenu: (r, at) => unawaited(_rowMenu(r, at)),
                  onCellTap: (r, c) {
                    setState(() => _selected = r);
                    unawaited(_edit(r, c));
                  },
                ),
        ),
        if (_more || _loading)
          Padding(
            padding: const EdgeInsets.all(6),
            child: Center(
              child: _loading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : TuiButton(
                      label: 'Load more',
                      variant: TuiButtonVariant.ghost,
                      onPressed: () => _load(),
                    ),
            ),
          ),
        if (_pending > 0)
          TuiPendingBar(
            previewLabel: 'Preview commands',
            message: '$_pending unsaved change${_pending == 1 ? '' : 's'}',
            busy: _busy,
            onPreview: () => previewRedis(context, _commands),
            onDiscard: () {
              _rows = [
                for (final r in _rows)
                  if (!r.isNew) r..deleted = false,
              ];
              for (final r in _rows) {
                r
                  ..a = r.origA
                  ..b = r.origB;
              }
              _touch();
            },
            onSave: _save,
          ),
      ],
    );
  }
}
