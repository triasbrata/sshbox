import 'dart:async';

import 'package:flutter/material.dart';

import '../../db/history/query_history.dart';
import '../../db/redis.dart' show redisPattern;
import '../../db/redis_ops.dart';
import '../../db/safety/safety_gate.dart' hide SqlDialect;
import '../toast.dart';
import '../tui.dart';
import 'redis_cli.dart';
import 'redis_key_panel.dart';
import 'redis_model.dart';
import 'redis_support.dart';

const redisTypes = ['string', 'hash', 'list', 'set', 'zset'];

/// The Redis browser: keys by SCAN as a tree (default) or a list, a key's
/// header and editor, a CLI, a new-key dialog and delete by pattern. Writes
/// go through [gate]; CLI reads are recorded in [history].
class RedisWorkspace extends StatefulWidget {
  const RedisWorkspace({super.key, required this.ops, this.gate, this.history});

  final RedisOps ops;
  final DbSafetyGate? gate;
  final QueryHistory? history;

  @override
  State<RedisWorkspace> createState() => RedisWorkspaceState();
}

class RedisWorkspaceState extends State<RedisWorkspace> {
  /// Keys read per "step" before the list is handed back to the user.
  static const _wanted = 200;
  static const _steps = 12;

  final _filter = TextEditingController();
  final _delims = TextEditingController(text: ':');
  Timer? _debounce;
  String _type = '';
  var _tree = true;
  var _keys = <String>[];
  final _types = <String, String>{};
  var _cursor = '0';
  var _scanned = 0;
  var _scanning = false;
  var _total = 0;
  Object? _error;
  var _generation = 0;
  final _open = <String>{};
  String? _selected;
  final _dirty = ValueNotifier(false);
  var _cli = false;

  @override
  void initState() {
    super.initState();
    unawaited(_rescan());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _filter.dispose();
    _delims.dispose();
    _dirty.dispose();
    super.dispose();
  }

  List<String> get _delimiters => [
    for (final d in _delims.text.split(','))
      if (d.isNotEmpty) d,
  ];

  Future<void> _rescan() async {
    final mine = ++_generation;
    setState(() {
      _keys = [];
      _types.clear();
      _cursor = '0';
      _scanned = 0;
      _error = null;
    });
    try {
      _total = await widget.ops.dbSize();
    } catch (_) {}
    if (mounted && mine == _generation) await _more();
  }

  /// Scans on from the cursor until enough keys came, a few steps passed or
  /// the keyspace ended.
  Future<void> _more() async {
    if (_scanning) return;
    final mine = _generation;
    setState(() => _scanning = true);
    try {
      var found = 0;
      var steps = 0;
      final match = redisPattern(_filter.text);
      var first = true;
      while ((first || _cursor != '0') && found < _wanted && steps < _steps) {
        first = false;
        final page = await widget.ops.scan(
          cursor: _cursor,
          match: match,
          type: _type,
        );
        if (!mounted || mine != _generation) return;
        _cursor = page.cursor;
        _scanned++;
        steps++;
        final fresh = [
          for (final k in page.items)
            if (!_types.containsKey(k)) k,
        ];
        if (fresh.isNotEmpty) {
          final types = _type.isNotEmpty
              ? List.filled(fresh.length, _type)
              : await widget.ops.types(fresh);
          for (final (i, k) in fresh.indexed) {
            if (types[i] == 'none') continue;
            _types[k] = types[i];
            _keys.add(k);
            found++;
          }
        }
        if (_cursor == '0') break;
      }
      _keys.sort();
    } catch (error) {
      if (mounted && mine == _generation) _error = error;
    }
    if (mounted && mine == _generation) setState(() => _scanning = false);
  }

  void _filterSoon() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), _rescan);
  }

  Future<bool> _mayLeave() async {
    if (!_dirty.value) return true;
    final ok = await askYes(
      context,
      title: 'Discard changes?',
      message: 'The key has changes that are not saved.',
      confirm: 'Discard',
    );
    if (ok) _dirty.value = false;
    return ok;
  }

  Future<void> _select(String? key) async {
    if (key == _selected) return;
    if (!await _mayLeave() || !mounted) return;
    setState(() {
      _selected = key;
      _cli = false;
    });
  }

  void _gone({String? renamedTo}) {
    setState(() {
      _keys.remove(_selected);
      _types.remove(_selected);
      if (renamedTo != null) {
        _keys.add(renamedTo);
        _types[renamedTo] = _types[_selected] ?? '';
        _keys.sort();
      }
      _selected = renamedTo;
    });
    unawaited(_refreshTotal());
  }

  Future<void> _refreshTotal() async {
    try {
      final n = await widget.ops.dbSize();
      if (mounted) setState(() => _total = n);
    } catch (_) {}
  }

  Future<void> _newKey() async {
    if (!await _mayLeave() || !mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NewKeyDialog(ops: widget.ops, gate: widget.gate),
    );
    if (name == null || !mounted) return;
    unawaited(_rescan());
    setState(() => _selected = name);
  }

  /// Counts what [pattern] names, shows examples, asks the gate (which makes
  /// the user type the count for a destructive one) and unlinks in batches
  /// of 100 with progress and a Cancel.
  Future<void> _deleteMatching(String pattern, {String? type}) async {
    final cancel = ValueNotifier(false);
    final counted = ValueNotifier<int>(0);
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => _ProgressDialog(
          title: 'Counting keys',
          done: counted,
          cancel: cancel,
          label: (n) => '$n keys match $pattern so far…',
        ),
      ),
    );
    List<String> keys;
    try {
      keys = await widget.ops.keysMatching(
        pattern,
        type: type,
        cancelled: () => cancel.value,
        onProgress: (n) => counted.value = n,
      );
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted || cancel.value) return;
    if (keys.isEmpty) {
      showToast(context, 'No key matches $pattern.');
      return;
    }
    final sample = keys.take(20).join('\n');
    final go = await showTuiConfirmDialog(
      context,
      title: 'Delete ${keys.length} keys?',
      message: '${keys.length} keys match $pattern.',
      detail: keys.length > 20
          ? '$sample\n… and ${keys.length - 20} more'
          : sample,
      confirmLabel: 'Continue',
    );
    if (!go || !mounted) return;
    final result = await widget.gate?.check([
      PlannedCommand.redis(
        'UNLINK ${redisQuote(pattern)}',
        bulkCount: keys.length,
      ),
    ]);
    if (result != null && !result.allowed) {
      if (mounted &&
          result.outcome != GateOutcome.cancelled &&
          result.message.isNotEmpty) {
        showToast(context, result.message, type: TuiToastType.warning);
      }
      return;
    }
    if (!mounted) return;
    final stop = ValueNotifier(false);
    final done = ValueNotifier<int>(0);
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => _ProgressDialog(
          title: 'Deleting',
          done: done,
          cancel: stop,
          label: (n) => 'Deleted $n of ${keys.length}…',
        ),
      ),
    );
    var sent = 0;
    try {
      sent = await widget.ops.unlink(
        keys,
        cancelled: () => stop.value,
        onProgress: (n) => done.value = n,
      );
    } catch (error) {
      if (mounted) showToast(context, '$error', type: TuiToastType.error);
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted) return;
    showToast(
      context,
      sent == keys.length
          ? 'Deleted $sent keys.'
          : 'Stopped after $sent of ${keys.length} keys.',
    );
    if (_selected != null && keys.contains(_selected)) _selected = null;
    unawaited(_rescan());
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        final wide = c.maxWidth >= 720;
        final list = _browser();
        final right = _right(back: wide ? null : () => _select(null));
        if (wide) {
          return Row(
            children: [
              SizedBox(width: 340, child: list),
              const VerticalDivider(width: 1),
              Expanded(child: right),
            ],
          );
        }
        return _selected == null && !_cli ? list : right;
      },
    );
  }

  Widget _right({VoidCallback? back}) {
    final p = TermulThemeData.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: TuiTabs(
              tabs: const ['Key', 'CLI'],
              index: _cli ? 1 : 0,
              onChanged: (i) async {
                if (i == 0 || await _mayLeave()) setState(() => _cli = i == 1);
              },
            ),
          ),
        ),
        Expanded(
          child: _cli
              ? RedisCli(
                  ops: widget.ops,
                  gate: widget.gate,
                  history: widget.history,
                  onWrote: () => unawaited(_rescan()),
                )
              : _selected == null
              ? Center(
                  child: Text('Pick a key.', style: TextStyle(color: p.muted)),
                )
              : RedisKeyPanel(
                  key: ValueKey(_selected),
                  ops: widget.ops,
                  gate: widget.gate,
                  keyName: _selected!,
                  dirty: _dirty,
                  onBack: back,
                  onChanged: () => unawaited(_refreshTotal()),
                  onGone: _gone,
                ),
        ),
      ],
    );
  }

  Widget _browser() {
    final p = TermulThemeData.of(context).palette;
    final mono = TextStyle(fontFamily: TermulFonts.mono, fontSize: 12);
    final rows = <Widget>[];
    if (_tree) {
      final root = buildKeyTree(_keys, _delimiters, types: _types);
      void walk(KeyNode node, int depth) {
        for (final child in childrenOf(node)) {
          if (child.isKey) {
            rows.add(_keyRow(child.name, child.path, depth, child.type, mono));
          } else {
            final open = _open.contains(child.path);
            rows.add(
              InkWell(
                onTap: () => setState(
                  () => open ? _open.remove(child.path) : _open.add(child.path),
                ),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(8.0 + depth * 14, 6, 4, 6),
                  child: Row(
                    children: [
                      Text(
                        open ? '▾ ' : '▸ ',
                        style: mono.copyWith(color: p.muted),
                      ),
                      Expanded(
                        child: Text(
                          child.name,
                          overflow: TextOverflow.ellipsis,
                          style: mono.copyWith(color: p.text),
                        ),
                      ),
                      Text(
                        folderShare(child.count, _keys.length),
                        style: mono.copyWith(color: p.muted, fontSize: 11),
                      ),
                      IconButton(
                        tooltip: 'Delete everything under ${child.path}',
                        visualDensity: VisualDensity.compact,
                        iconSize: 16,
                        icon: Icon(Icons.delete_outline, color: p.red),
                        onPressed: () => _deleteMatching(
                          '${_escape(child.path)}*',
                          type: _type.isEmpty ? null : _type,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
            if (open) walk(child, depth + 1);
          }
        }
      }

      walk(root, 0);
    } else {
      for (final k in _keys) {
        rows.add(_keyRow(k, k, 0, _types[k] ?? '', mono));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TuiField(
                label: 'Pattern',
                controller: _filter,
                hint: 'user:*  or a word',
                autocorrect: false,
                onChanged: (_) => _filterSoon(),
                onSubmitted: (_) => _rescan(),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  TuiFilterChip(
                    label: 'All',
                    selected: _type.isEmpty,
                    onSelected: (_) {
                      _type = '';
                      _rescan();
                    },
                  ),
                  for (final t in redisTypes)
                    TuiFilterChip(
                      label: t,
                      selected: _type == t,
                      onSelected: (_) {
                        _type = t;
                        _rescan();
                      },
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  TuiButton(
                    label: _tree ? 'Tree' : 'List',
                    variant: TuiButtonVariant.ghost,
                    onPressed: () => setState(() => _tree = !_tree),
                  ),
                  if (_tree) ...[
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 90,
                      child: TuiField(
                        label: 'Delimiters',
                        controller: _delims,
                        autocorrect: false,
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ],
                  const Spacer(),
                  PopupMenuButton<String>(
                    tooltip: 'More',
                    onSelected: (v) {
                      if (v == 'new') _newKey();
                      if (v == 'bulk') {
                        _deleteMatching(
                          redisPattern(_filter.text),
                          type: _type.isEmpty ? null : _type,
                        );
                      }
                      if (v == 'cli') setState(() => _cli = true);
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'new', child: Text('New key…')),
                      PopupMenuItem(value: 'cli', child: Text('Open CLI')),
                      PopupMenuItem(
                        value: 'bulk',
                        child: Text('Delete keys matching…'),
                      ),
                    ],
                  ),
                  IconButton(
                    tooltip: 'New key',
                    onPressed: _newKey,
                    icon: const Icon(Icons.add),
                  ),
                ],
              ),
            ],
          ),
        ),
        Divider(height: 1, color: p.border),
        Expanded(
          child: _error != null
              ? Center(
                  child: Text('$_error', style: TextStyle(color: p.red)),
                )
              : ListView(children: rows),
        ),
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Keys ${_keys.length} · scanned $_scanned step'
                  '${_scanned == 1 ? '' : 's'} of ~$_total'
                  '${_cursor == '0' && !_scanning ? ' · end' : ''}',
                  style: mono.copyWith(color: p.muted, fontSize: 11),
                ),
              ),
              if (_scanning)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else if (_cursor != '0')
                TuiButton(
                  label: 'Load more',
                  variant: TuiButtonVariant.ghost,
                  onPressed: _more,
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// A prefix as a literal in a MATCH pattern.
  static String _escape(String s) =>
      s.replaceAllMapped(RegExp(r'[\\*?\[\]]'), (m) => '\\${m[0]}');

  Widget _keyRow(
    String name,
    String key,
    int depth,
    String type,
    TextStyle mono,
  ) {
    final p = TermulThemeData.of(context).palette;
    final sel = key == _selected;
    return InkWell(
      onTap: () => _select(key),
      child: Container(
        color: sel ? p.selection : null,
        padding: EdgeInsets.fromLTRB(8.0 + depth * 14, 6, 8, 6),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              child: Text(
                type.isEmpty ? '' : type.toUpperCase(),
                style: mono.copyWith(color: p.accent, fontSize: 10),
              ),
            ),
            Expanded(
              child: Text(
                name,
                overflow: TextOverflow.ellipsis,
                style: mono.copyWith(color: p.text),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProgressDialog extends StatelessWidget {
  const _ProgressDialog({
    required this.title,
    required this.done,
    required this.cancel,
    required this.label,
  });

  final String title;
  final ValueNotifier<int> done;
  final ValueNotifier<bool> cancel;
  final String Function(int) label;

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: title,
    actions: [
      TuiButton(
        label: 'Cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => cancel.value = true,
      ),
    ],
    child: ValueListenableBuilder<int>(
      valueListenable: done,
      builder: (_, n, _) => Text(label(n)),
    ),
  );
}

/// New key: type, name, optional time to live and the first value. The name
/// must not exist. Closes with the name once the key is made.
class _NewKeyDialog extends StatefulWidget {
  const _NewKeyDialog({required this.ops, required this.gate});

  final RedisOps ops;
  final DbSafetyGate? gate;

  @override
  State<_NewKeyDialog> createState() => _NewKeyDialogState();
}

class _NewKeyDialogState extends State<_NewKeyDialog> {
  var _type = 'string';
  final _name = TextEditingController();
  final _ttl = TextEditingController();
  final _a = TextEditingController();
  final _b = TextEditingController();
  String? _error;
  var _busy = false;

  @override
  void dispose() {
    for (final c in [_name, _ttl, _a, _b]) {
      c.dispose();
    }
    super.dispose();
  }

  String get _firstLabel => switch (_type) {
    'string' => 'Value',
    'hash' => 'Field',
    'list' => 'First element',
    'set' => 'First member',
    _ => 'Member',
  };

  String? get _secondLabel => switch (_type) {
    'hash' => 'Value',
    'zset' => 'Score',
    _ => null,
  };

  /// The commands the dialog stands for, or an error.
  (List<List<String>>, String?) plan() {
    final name = _name.text;
    if (name.isEmpty) return (const [], 'Name the key.');
    if (_a.text.isEmpty) return (const [], '$_firstLabel is empty.');
    final ttl = _ttl.text.trim();
    int? seconds;
    if (ttl.isNotEmpty) {
      seconds = parseTtlSeconds(ttl);
      if (seconds == null || seconds <= 0) {
        return (const [], 'Not a time: $ttl');
      }
    }
    final first = switch (_type) {
      'string' => ['SET', name, _a.text],
      'hash' => ['HSET', name, _a.text, _b.text],
      'list' => ['RPUSH', name, _a.text],
      'set' => ['SADD', name, _a.text],
      _ => ['ZADD', name, _b.text.trim(), _a.text],
    };
    if (_type == 'zset' && double.tryParse(_b.text.trim()) == null) {
      return (const [], 'A score is a number.');
    }
    return (
      [
        first,
        if (seconds != null) ['EXPIRE', name, '$seconds'],
      ],
      null,
    );
  }

  Future<void> _create() async {
    final (commands, error) = plan();
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() {
      _error = null;
      _busy = true;
    });
    if (await widget.ops.client.command(['EXISTS', _name.text]) == 1) {
      if (mounted) {
        setState(() {
          _error = 'A key named ${_name.text} already exists.';
          _busy = false;
        });
      }
      return;
    }
    if (!mounted) return;
    final ok = await commitRedis(
      context,
      ops: widget.ops,
      gate: widget.gate,
      commands: commands,
    );
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context, _name.text);
    } else {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final second = _secondLabel;
    return TuiDialog(
      title: 'New key',
      maxWidth: 440,
      actions: [
        TuiButton(
          label: 'Preview',
          variant: TuiButtonVariant.ghost,
          onPressed: _busy
              ? null
              : () {
                  final (commands, error) = plan();
                  if (error != null) {
                    setState(() => _error = error);
                  } else {
                    previewRedis(context, commands);
                  }
                },
        ),
        TuiButton(
          label: 'Cancel',
          variant: TuiButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        TuiButton(label: 'Create', onPressed: _busy ? null : _create),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TuiSelect<String>(
            options: [for (final t in redisTypes) (t, t)],
            value: _type,
            onChanged: (t) => setState(() => _type = t),
          ),
          const SizedBox(height: 8),
          TuiField(label: 'Name', controller: _name, autocorrect: false),
          const SizedBox(height: 8),
          TuiField(
            label: 'Time to live (optional)',
            controller: _ttl,
            hint: '300, 5m, 2h',
          ),
          const SizedBox(height: 8),
          TuiField(label: _firstLabel, controller: _a, autocorrect: false),
          if (second != null) ...[
            const SizedBox(height: 8),
            TuiField(label: second, controller: _b, autocorrect: false),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _error!,
                style: TextStyle(
                  color: TermulThemeData.of(context).palette.red,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
