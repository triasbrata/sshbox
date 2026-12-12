import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../db/db_session.dart' show DbChanges;
import '../../db/row_json.dart';
import '../../db/safety/risk.dart' as risk show SqlDialect;
import '../../db/safety/safety_gate.dart' hide SqlDialect;
import '../../db/sql_browse.dart';
import '../../db/sql_complete.dart' show sqlKeywords, wordAt;
import '../../db/sql_engine.dart';
import '../../telemetry/app_log.dart';
import '../db_cell_editor.dart';
import '../text_size.dart';
import '../toast.dart';
import '../tui.dart';
import 'sql_export_dialog.dart';

/// The SQL browser for one table at a time, on any relational [SqlEngine]:
/// its rows a page at a time under a filter bar and a header sort, edited in
/// the grid but only ever *pending*, shown in a bar with the exact SQL, and
/// saved together in one transaction once the safety [gate] allows it.
///
/// The host (the database page) owns connecting and the list of tables; it
/// calls [SqlWorkspaceState.openTable] on a tap and
/// [SqlWorkspaceState.mayDrop] before it closes or reconnects.
class SqlWorkspace extends StatefulWidget {
  const SqlWorkspace({super.key, required this.engine, this.gate});

  final SqlEngine engine;

  /// Asked before statements that change data are sent: each one is a
  /// planned command. Null lets them go.
  final DbSafetyGate? gate;

  @override
  State<SqlWorkspace> createState() => SqlWorkspaceState();
}

/// A filter row and the field its value is typed into.
class _Cond {
  final value = TextEditingController();
  String column = '';
  SqlOp op = SqlOp.eq;
  bool on = true;

  SqlFilter get filter => (on: on, column: column, op: op, value: value.text);

  void dispose() => value.dispose();
}

/// Below this width a phone's one-panel flow replaces the grid.
const _phone = 600.0;

enum _Tab { data, structure }

class SqlWorkspaceState extends State<SqlWorkspace> {
  SqlDialect get _d => widget.engine.dialect;

  bool get _isPhone => MediaQuery.sizeOf(context).width < _phone;

  SqlTableView? _view;
  var _size = sqlDefaultPageSize;
  var _index = 0;

  /// The page shown, without the extra row that says there is a next page.
  SqlResultSet? _result;
  var _hasMore = false;
  var _total = const SqlTotal.unknown();
  int? _estimate;
  var _ms = 0;
  String? _error;
  var _running = false;

  /// What the catalog says about the open table, which says whether its rows
  /// can be edited and by which key.
  SqlTableInfo? _info;
  SqlEditTarget? _target;
  String? _readOnly;

  /// Changes not saved, or null while nothing editable is open.
  DbChanges? _changes;

  var _tab = _Tab.data;

  /// The row the detail panel shows (as the grid numbers them, new rows
  /// first), and whether it is open. It opens on demand: the table keeps the
  /// full width until then.
  int? _sel;
  var _detail = false;

  var _filterOpen = false;
  final _conds = <_Cond>[_Cond()];
  var _any = false;

  /// The Raw filter: a WHERE expression typed as it is, in place of the
  /// builder's rows.
  var _raw = false;
  final _rawText = TextEditingController();
  final _rawFocus = FocusNode();

  /// Bumped by every load, so a slow one that finishes after another has
  /// begun is dropped.
  var _attempt = 0;

  /// How wide the detail panel is beside the table, remembered between
  /// openings and runs of the app.
  static const _detailWidthKey = 'sshbox.db.sql.detailWidth';
  var _detailWidth = 340.0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadDetailWidth());
  }

  Future<void> _loadDetailWidth() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getDouble(_detailWidthKey);
    if (saved != null && mounted) setState(() => _detailWidth = saved);
  }

  @override
  void dispose() {
    _attempt++;
    for (final c in _conds) {
      c.dispose();
    }
    _rawText.dispose();
    _rawFocus.dispose();
    super.dispose();
  }

  /// Whether the changes not saved may go: there are none, or the user said
  /// so. Asked before every read of other rows: a page, a sort, a filter,
  /// another table, a reconnect, the tab's close.
  Future<bool> mayDrop() async {
    final changes = _changes;
    if (changes == null || changes.isEmpty || !mounted) return true;
    final go = await showTuiConfirmDialog(
      context,
      title: 'unsaved',
      message: 'Discard ${_count(changes.count)}?',
      detail:
          'They were never saved to the database, and there is no way back '
          'to them.',
      confirmLabel: 'Discard',
      cancelLabel: 'Keep editing',
    );
    // Said yes: they are gone, so the next ask does not ask again.
    if (go && mounted) setState(() => _changes = DbChanges());
    return go;
  }

  static String _count(int n) => '$n change${n == 1 ? '' : 's'}';

  /// Opens [table] of [schema] on its first page, once whatever is not
  /// saved may go.
  /// Closes the row detail if it is open; false when there was none.
  bool closeDetail() {
    if (!_detail) return false;
    setState(() => _detail = false);
    return true;
  }

  Future<void> openTable(
    String schema,
    String table, {
    SqlFilter? filter,
  }) async {
    if (!await mayDrop() || !mounted) return;
    for (final c in _conds) {
      c.dispose();
    }
    setState(() {
      _view = SqlTableView(
        dialect: _d,
        schema: schema,
        table: table,
        filters: [?filter],
      );
      _conds
        ..clear()
        ..add(_Cond());
      _raw = false;
      _rawText.clear();
      if (filter != null) {
        _conds.first
          ..column = filter.column
          ..op = filter.op
          ..value.text = filter.value;
        _filterOpen = true;
      }
      _any = false;
      _sel = null;
      _detail = false;
      _tab = _Tab.data;
      _index = 0;
      _info = null;
      _target = null;
      _estimate = null;
      _result = null;
      _changes = null;
      _readOnly = null;
    });
    final attempt = _attempt;
    // The key first: with no sort the rows are read in key order.
    await _describe(schema, table, attempt);
    if (!mounted || _view?.table != table) return;
    await _load();
  }

  /// The catalog's word on the table, and its row estimate. Neither is
  /// worth failing the page over: without them the grid reads only.
  Future<void> _describe(String schema, String table, int attempt) async {
    SqlTableInfo? info;
    try {
      info = await widget.engine.describe(schema, table);
    } catch (_) {}
    int? estimate;
    try {
      for (final r in await widget.engine.relations(schema: schema)) {
        if (r.name == table) estimate = r.rowEstimate;
      }
    } catch (_) {}
    if (!mounted || _view?.table != table || _view?.schema != schema) return;
    setState(() {
      _info = info;
      _view = _view?.copyWith(key: info?.primaryKey ?? const []);
      _estimate = estimate;
      _settle();
      _targetFor();
    });
  }

  /// What the total reads, from what is known: the page itself where it is
  /// the last, the catalog's estimate for the whole table otherwise.
  void _settle() {
    final result = _result;
    if (result == null) return;
    if (!_hasMore) {
      _total = SqlTotal(_index * _size + result.rows.length, exact: true);
    } else if (_view?.filtered == false && _estimate != null) {
      _total = SqlTotal(_estimate);
    } else if (_total.exact == false && _view?.filtered == true) {
      _total = const SqlTotal.unknown();
    }
  }

  /// Whether the result can be edited, now that the rows and the catalog are
  /// both here: every column is the table's, and its primary key is among
  /// them.
  void _targetFor() {
    final view = _view, info = _info, result = _result;
    if (view == null || result == null || info == null) return;
    final names = [for (final c in info.columns) c.name];
    final key = [for (final k in info.primaryKey) result.columns.indexOf(k)];
    if (info.primaryKey.isEmpty) {
      _readOnly = 'Read-only: this table has no primary key to find a row by.';
      _target = null;
    } else if (key.contains(-1) ||
        result.columns.any((c) => !names.contains(c))) {
      _readOnly = 'Read-only: the rows are not the table\'s own columns.';
      _target = null;
    } else {
      _readOnly = null;
      _target = (
        dialect: _d,
        schema: view.schema,
        table: view.table,
        columns: result.columns,
        key: key,
      );
    }
    _changes = _target == null ? null : (_changes ?? DbChanges());
  }

  /// Reads page [index] (or the one shown) of the view as it now is.
  Future<void> _load({int? index}) async {
    final view = _view;
    if (view == null) return;
    final at = index ?? _index;
    final attempt = ++_attempt;
    setState(() {
      _running = true;
      _error = null;
    });
    final watch = Stopwatch()..start();
    String? sent;
    try {
      final sql = sent = view.pageQuery((size: _size, index: at));
      // One more row than a page, so the next page is known to be there.
      final sets = await widget.engine.run(sql, maxRows: _size + 1);
      if (!mounted || attempt != _attempt) return;
      final shown = sets.lastWhere(
        (s) => s.hasRows,
        orElse: () => sets.isEmpty ? const SqlResultSet() : sets.last,
      );
      setState(() {
        _index = at;
        _hasMore = shown.rows.length > _size;
        _result = SqlResultSet(
          columns: shown.columns,
          columnTypes: shown.columnTypes,
          rows: shown.rows.take(_size).toList(),
          note: shown.note,
        );
        _ms = watch.elapsedMilliseconds;
        _changes = null;
        _sel = null;
        if (_total.exact && _hasMore && !view.filtered) {
          _total = const SqlTotal.unknown();
        }
        _settle();
        _targetFor();
      });
    } catch (error) {
      if (!mounted || attempt != _attempt) return;
      setState(() {
        _result = null;
        _changes = null;
        _error = sent != null && view.raw.trim().isNotEmpty
            ? rawErrorNote('$error', sent, view.raw)
            : '$error';
      });
    } finally {
      if (mounted && attempt == _attempt) setState(() => _running = false);
    }
  }

  Future<void> _countExact() async {
    final view = _view;
    if (view == null) return;
    try {
      final sets = await widget.engine.run(view.countQuery);
      final n = int.tryParse(sets.last.rows.firstOrNull?.firstOrNull ?? '');
      if (mounted && n != null) {
        setState(() => _total = SqlTotal(n, exact: true));
      }
    } catch (error) {
      if (mounted) showToast(context, '$error', type: TuiToastType.error);
    }
  }

  Future<void> _sort(String column) async {
    final view = _view;
    if (view == null || !await mayDrop()) return;
    appLog.add('action database sort');
    setState(
      () => _view = view.copyWith(sort: () => nextSort(view.sort, column)),
    );
    await _load(index: 0);
  }

  Future<void> _go(int index) async {
    if (index < 0 || !await mayDrop()) return;
    appLog.add('action database page');
    await _load(index: index);
  }

  Future<void> _resize(int size) async {
    if (!await mayDrop()) return;
    setState(() => _size = size);
    await _load(index: 0);
  }

  /// The sheet that holds the filter on a phone, to be rebuilt with it.
  StateSetter? _sheetSet;

  /// A change to the filter's state: the page, and the sheet over it.
  void _upd(VoidCallback f) {
    setState(f);
    _sheetSet?.call(() {});
  }

  /// Apply from the filter bar; on a phone the sheet gives way to the rows.
  Future<void> _applyFilter() async {
    if (_sheetSet != null) Navigator.of(context).maybePop();
    await _apply();
  }

  /// A phone's filter is a bottom sheet over the table: column, operator,
  /// value, Builder or Raw, Apply and Clear. What is in it is the page's
  /// own state, so it is there again when the sheet is.
  Future<void> _filterSheet() async {
    final view = _view;
    if (view == null) return;
    final p = TermulThemeData.of(context).palette;
    await showTuiSheet<void>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) {
          _sheetSet = set;
          return Flexible(
            child: SingleChildScrollView(
              key: const ValueKey('filter-sheet'),
              child: _filterBar(_view ?? view, p, stacked: true),
            ),
          );
        },
      ),
    );
    _sheetSet = null;
  }

  Future<void> _apply() async {
    final view = _view;
    if (view == null || !await mayDrop()) return;
    appLog.add('action database filter');
    setState(() {
      _view = _raw
          ? view.copyWith(filters: const [], raw: _rawText.text)
          : view.copyWith(
              filters: [for (final c in _conds) c.filter],
              any: _any,
              raw: '',
            );
      _total = const SqlTotal.unknown();
    });
    await _load(index: 0);
  }

  Future<void> _clearFilters() async {
    final view = _view;
    if (view == null || !await mayDrop()) return;
    setState(() {
      for (final c in _conds) {
        c.dispose();
      }
      _conds
        ..clear()
        ..add(_Cond());
      _rawText.clear();
      _view = view.copyWith(filters: const [], raw: '');
      _total = const SqlTotal.unknown();
    });
    await _load(index: 0);
  }

  // ── pending changes ──────────────────────────────────────────────────

  List<String> get _statements {
    final t = _target, changes = _changes, result = _result;
    if (t == null || changes == null || result == null) return const [];
    return sqlStatements(t, changes, result.rows);
  }

  Future<void> _preview() async {
    final sql = _statements.join('\n');
    if (sql.isEmpty) return;
    await showDialog<void>(
      context: context,
      builder: (context) => TuiDialog(
        title: 'SQL preview',
        maxWidth: 640,
        message: _d.transactionalDdl
            ? 'Sent as one transaction: all of it, or none.'
            : 'Sent as one transaction.',
        actions: [
          TuiButton(
            label: 'Copy',
            logName: 'Copy',
            variant: TuiButtonVariant.ghost,
            onPressed: () {
              unawaited(Clipboard.setData(ClipboardData(text: sql)));
              showToast(context, 'Copied');
            },
          ),
          TuiButton(
            label: 'Close',
            logName: 'Close',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
        child: SingleChildScrollView(
          child: SelectableText(
            sql,
            key: const ValueKey('sql-preview'),
            style: TextStyle(fontFamily: TermulFonts.mono, fontSize: 12),
          ),
        ),
      ),
    );
  }

  Future<void> _save() async {
    final changes = _changes, view = _view;
    final statements = _statements;
    if (changes == null || view == null || changes.isEmpty || _running) return;
    if (statements.isEmpty) return;
    // Nothing that changes data goes out before the safety layer has seen
    // exactly what it is.
    final gate = widget.gate;
    if (gate != null) {
      final dialect = switch (_d) {
        SqlDialect.postgres => risk.SqlDialect.postgres,
        SqlDialect.sqlite => risk.SqlDialect.sqlite,
        _ => risk.SqlDialect.mysql,
      };
      final result = await gate.check([
        for (final s in statements)
          PlannedCommand.sql(s, dialect: dialect, affectedRows: 1),
      ], affectedRows: statements.length);
      if (!mounted) return;
      if (!result.allowed) {
        if (result.message.isNotEmpty) {
          showToast(context, result.message, type: TuiToastType.warning);
        }
        return;
      }
    }
    appLog.add('action database save');
    setState(() => _running = true);
    try {
      await widget.engine.runInTransaction(statements);
    } catch (error) {
      if (mounted) {
        setState(() => _running = false);
        showToast(context, 'Not saved\n$error', type: TuiToastType.error);
      }
      return;
    }
    if (!mounted) return;
    final saved = changes.count;
    setState(() {
      _running = false;
      _changes = DbChanges();
    });
    showToast(context, 'Saved ${_count(saved)}', type: TuiToastType.success);
    await _load();
  }

  void _discard() {
    appLog.add('action database discard');
    setState(() => _changes = DbChanges());
  }

  Future<void> _editCell(int d, int c) async {
    final changes = _changes, result = _result;
    if (changes == null || result == null || _running) return;
    final isNew = d < changes.added.length;
    final r = d - changes.added.length;
    if (!isNew && changes.deleted.contains(r)) return;
    final unset = isNew && !changes.added[d].containsKey(c);
    final picked = await showDialog<(String?,)>(
      context: context,
      builder: (context) => DbCellEditor(
        column: result.columns[c],
        value: isNew ? changes.added[d][c] : changes.value(result.rows, r, c),
        hint: unset ? 'DEFAULT' : 'NULL',
        nulls: true,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (isNew) {
        changes.added[d][c] = picked.$1;
      } else {
        changes.set(result.rows, r, c, picked.$1);
      }
    });
  }

  void _addRow() {
    final changes = _changes;
    if (changes == null) return;
    setState(() => changes.added.insert(0, {}));
  }

  Future<void> _rowMenu(int d, Offset at) async {
    final changes = _changes, result = _result;
    if (result == null) return;
    final added = changes?.added.length ?? 0;
    final isNew = d < added;
    final r = d - added;
    final deleted = !isNew && (changes?.deleted.contains(r) ?? false);
    final picked = await showTuiMenu<VoidCallback>(
      context,
      at: at,
      entries: [
        menuAction('Copy row as JSON', () => _copyRowJson(d)),
        menuAction('Show details', () {
          setState(() {
            _sel = d;
            _detail = true;
          });
        }),
        if (changes != null && !deleted)
          menuAction('Duplicate row', () {
            setState(() {
              changes.added.insert(
                0,
                isNew
                    ? Map.of(changes.added[d])
                    : {
                        for (final c in duplicateOf(
                          result.rows,
                          r,
                          _target!.key,
                        ).keys)
                          c: changes.value(result.rows, r, c),
                      },
              );
            });
          }),
        if (changes != null)
          menuAction(
            isNew
                ? 'Remove new row'
                : deleted
                ? 'Restore row'
                : 'Delete row',
            () => setState(() {
              if (isNew) {
                changes.added.removeAt(d);
              } else if (deleted) {
                changes.deleted.remove(r);
              } else {
                changes.deleted.add(r);
              }
            }),
            destructive: !isNew && !deleted,
          ),
      ],
    );
    if (mounted) picked?.call();
  }

  // ── building ─────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final view = _view;
    final p = TermulThemeData.of(context).palette;
    if (view == null) {
      return Center(
        child: Text(
          'Pick a table in the list',
          style: TextStyle(fontFamily: TermulFonts.mono, color: p.dim),
        ),
      );
    }
    final changes = _changes;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_detail) setState(() => _detail = false);
        },
      },
      child: Focus(
        autofocus: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _toolbar(view, p),
            if (_filterOpen && !_isPhone) _filterBar(view, p),
            if (_running)
              const TuiProgressBar()
            else
              Divider(height: 1, thickness: 1, color: p.border),
            Expanded(
              child: _tab == _Tab.structure
                  ? _structure(view, p)
                  : _dataArea(view, p),
            ),
            if (_tab == _Tab.data && changes != null && !changes.isEmpty)
              TuiPendingBar(
                message: _count(changes.count)
                    .replaceFirst('change', 'unsaved change'),
                busy: _running,
                onPreview: _preview,
                onDiscard: _discard,
                onSave: _save,
              ),
            _statusBar(view, p),
          ],
        ),
      ),
    );
  }

  Widget _toolbar(SqlTableView view, TermulPalette p) {
    final name = view.schema.isEmpty
        ? view.table
        : '${view.schema}.${view.table}';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 6,
        spacing: 8,
        children: [
          Text(
            name,
            style: TextStyle(
              fontFamily: TermulFonts.mono,
              fontSize: 13,
              color: p.text,
            ),
          ),
          if (view.unordered)
            TuiTooltip(
              message:
                  'No primary key: rows come in no fixed order, so a page '
                  'may repeat or skip one.',
              child: Text(
                'unordered',
                key: const ValueKey('unordered'),
                style: TextStyle(fontSize: 11, color: p.dim),
              ),
            ),
          if (_readOnly case final why?)
            TuiTooltip(
              message: why,
              child: Icon(Icons.lock_outline, size: 16, color: p.dim),
            ),
          TuiTabs(
            tabs: const ['Data', 'Structure'],
            index: _tab.index,
            onChanged: (i) => setState(() => _tab = _Tab.values[i]),
          ),
          const SizedBox(width: 8),
          TuiButton(
            label: 'Filter',
            logName: 'Filter',
            variant: (_filterOpen && !_isPhone) || (_isPhone && view.filtered)
                ? TuiButtonVariant.primary
                : TuiButtonVariant.ghost,
            onPressed: () {
              if (_isPhone) {
                unawaited(_filterSheet());
              } else {
                setState(() => _filterOpen = !_filterOpen);
              }
            },
          ),
          TuiButton(
            label: 'Export',
            logName: 'Export',
            variant: TuiButtonVariant.ghost,
            onPressed: _result == null || _result!.rows.isEmpty
                ? null
                : () => unawaited(
                    exportResult(
                      context,
                      _d,
                      SqlResultSet(
                        columns: _result!.columns,
                        rows: _result!.rows,
                      ),
                      table: _view == null
                          ? null
                          : _d.qualified(_view!.schema, _view!.table),
                    ),
                  ),
          ),
          TuiButton(
            label: 'Detail',
            logName: 'Detail',
            variant: _detail
                ? TuiButtonVariant.primary
                : TuiButtonVariant.ghost,
            onPressed: () => setState(() {
              _detail = !_detail;
              // Nothing picked yet: the first row.
              if (_detail &&
                  _sel == null &&
                  (_result?.rows.isNotEmpty ?? false)) {
                _sel = (_changes?.added.length ?? 0);
              }
            }),
          ),
          if (_changes != null)
            TuiButton(
              label: 'Row',
              logName: 'Add row',
              prefix: '+',
              variant: TuiButtonVariant.ghost,
              onPressed: _running ? null : _addRow,
            ),
        ],
      ),
    );
  }

  /// One condition: its tick, column, operator and value. Stacked in a
  /// phone's sheet, where a row of three would be too narrow.
  Widget _condition(
    int i,
    _Cond c,
    List<String> columns,
    TextStyle mono,
    bool stacked,
  ) {
    final tick = TuiCheckbox(
      value: c.on,
      onChanged: (on) => _upd(() => c.on = on ?? true),
    );
    final column = TuiDropdown<String>(
      label: 'Column',
      value: c.column.isEmpty ? null : c.column,
      hint: 'Column',
      options: [for (final n in columns) TuiDropdownOption(value: n, label: n)],
      onChanged: (n) => _upd(() => c.column = n ?? ''),
    );
    final op = TuiDropdown<SqlOp>(
      label: 'Operator',
      value: c.op,
      options: [
        for (final o in SqlOp.values)
          TuiDropdownOption(value: o, label: o.label),
      ],
      onChanged: (o) => _upd(() => c.op = o ?? SqlOp.eq),
    );
    final value = c.op.needsValue
        ? TextField(
            controller: c.value,
            style: mono,
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: (_) => _applyFilter(),
            decoration: InputDecoration(
              labelText: 'Value ${i + 1}',
              hintText: switch (c.op) {
                SqlOp.inList || SqlOp.notInList => 'a, b, c',
                SqlOp.between => 'low, high',
                _ => null,
              },
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          )
        : const SizedBox();
    final remove = IconButton(
      tooltip: 'Remove condition ${i + 1}',
      onPressed: _conds.length == 1
          ? null
          : () => _upd(() => _conds.removeAt(i).dispose()),
      icon: const Icon(Icons.remove_circle_outline),
    );
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          Row(
            children: [
              tick,
              const SizedBox(width: 8),
              Expanded(child: column),
              remove,
            ],
          ),
          op,
          value,
        ],
      );
    }
    return Row(
      children: [
        tick,
        const SizedBox(width: 8),
        Expanded(flex: 3, child: column),
        const SizedBox(width: 8),
        Expanded(flex: 3, child: op),
        const SizedBox(width: 8),
        Expanded(flex: 4, child: value),
        remove,
      ],
    );
  }

  Widget _filterBar(
    SqlTableView view,
    TermulPalette p, {
    bool stacked = false,
  }) {
    final columns = [
      ...?_result?.columns,
      for (final c in _conds)
        if (c.column.isNotEmpty &&
            !(_result?.columns.contains(c.column) ?? false))
          c.column,
    ];
    final mono = TextStyle(fontFamily: TermulFonts.mono, fontSize: 12);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              children: [
                TuiSelect<bool>(
                  key: const ValueKey('filter-mode'),
                  options: const [(false, 'Builder'), (true, 'Raw')],
                  value: _raw,
                  onChanged: (raw) => _upd(() => _raw = raw),
                ),
              ],
            ),
          ),
          if (_raw)
            ..._rawFilter(columns, mono)
          else
            for (final (i, c) in _conds.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: _condition(i, c, columns, mono, stacked),
              ),
          Row(
            children: [
              TuiButton(
                label: 'Apply',
                logName: 'Apply',
                onPressed: _running ? null : _applyFilter,
              ),
              const SizedBox(width: 8),
              if (!_raw)
                TuiButton(
                  label: 'Condition',
                  logName: 'Add condition',
                  prefix: '+',
                  variant: TuiButtonVariant.ghost,
                  onPressed: () => _upd(() => _conds.add(_Cond())),
                ),
              if (!_raw && _conds.length > 1) ...[
                const SizedBox(width: 8),
                TuiSelect<bool>(
                  options: const [(false, 'AND'), (true, 'OR')],
                  value: _any,
                  onChanged: (any) => _upd(() => _any = any),
                ),
              ],
              const Spacer(),
              TuiButton(
                label: 'Clear',
                logName: 'Clear',
                variant: TuiButtonVariant.ghost,
                onPressed: _running ? null : _clearFilters,
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// The Raw filter's box, and the columns and keywords that complete the
  /// word at the end of what is typed.
  List<Widget> _rawFilter(List<String> columns, TextStyle mono) {
    final text = _rawText.text;
    final offset = _rawText.selection.isValid
        ? _rawText.selection.end.clamp(0, text.length)
        : text.length;
    final word = wordAt(text, offset);
    final hints = word.word.isEmpty
        ? const <String>[]
        : [
            for (final n in [...columns, ...sqlKeywords])
              if (n.toLowerCase().startsWith(word.word.toLowerCase()) &&
                  n.toLowerCase() != word.word.toLowerCase())
                n,
          ].take(8).toList();
    void accept(String h) {
      final next = text.replaceRange(word.start, offset, h);
      _rawText.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: word.start + h.length),
      );
      _rawFocus.requestFocus();
      _upd(() {});
    }

    return [
      Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: TextField(
          key: const ValueKey('raw-filter'),
          controller: _rawText,
          focusNode: _rawFocus,
          style: mono,
          minLines: 2,
          maxLines: 5,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => _upd(() {}),
          decoration: const InputDecoration(
            labelText: 'WHERE',
            hintText: "age > 30 AND city = 'Oslo'",
            helperText: 'One expression: no ";" and no comments.',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
      ),
      if (hints.isNotEmpty)
        SizedBox(
          height: 36,
          child: ListView(
            key: const ValueKey('raw-hints'),
            scrollDirection: Axis.horizontal,
            children: [
              for (final h in hints)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: TuiButton(
                    key: ValueKey('raw-hint-$h'),
                    label: h,
                    logName: 'Complete',
                    variant: TuiButtonVariant.ghost,
                    onPressed: () => accept(h),
                  ),
                ),
            ],
          ),
        ),
    ];
  }

  Widget _dataArea(SqlTableView view, TermulPalette p) {
    final body = _body(view, p);
    final sel = _sel;
    if (!_detail || sel == null || _result == null) return body;
    final panel = _detailPanel(view, p, sel);
    return LayoutBuilder(
      builder: (context, box) {
        // A desktop: the panel pushes the table narrower, beside it.
        if (MediaQuery.sizeOf(context).width >= 720) {
          final most = math.max(260.0, box.maxWidth - 220);
          final width = _detailWidth.clamp(260.0, most);
          return Row(
            children: [
              Expanded(child: body),
              MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  key: const ValueKey('detail-divider'),
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (d) => setState(
                    () =>
                        _detailWidth = (width - d.delta.dx).clamp(260.0, most),
                  ),
                  onHorizontalDragEnd: (_) => unawaited(
                    SharedPreferences.getInstance().then(
                      (prefs) => prefs.setDouble(_detailWidthKey, _detailWidth),
                    ),
                  ),
                  child: SizedBox(
                    width: 6,
                    child: VerticalDivider(width: 6, color: p.border),
                  ),
                ),
              ),
              SizedBox(
                key: const ValueKey('detail-slot'),
                width: width,
                child: panel,
              ),
            ],
          );
        }
        // A phone: a drawer slides in over the rows, a scrim behind it; a
        // tap beside it or a swipe toward the edge closes it.
        final width = math.min(box.maxWidth * 0.92, 420.0);
        return Stack(
          children: [
            body,
            Positioned.fill(
              child: GestureDetector(
                key: const ValueKey('detail-scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _detail = false),
                child: ColoredBox(color: p.bg.withValues(alpha: 0.55)),
              ),
            ),
            Positioned(
              top: 0,
              bottom: 0,
              right: 0,
              width: width,
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 1, end: 0),
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                builder: (context, t, child) => Transform.translate(
                  offset: Offset(width * t, 0),
                  child: child,
                ),
                child: GestureDetector(
                  key: const ValueKey('detail-drawer'),
                  onHorizontalDragEnd: (d) {
                    if ((d.primaryVelocity ?? 0) > 300) {
                      setState(() => _detail = false);
                    }
                  },
                  child: panel,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Row [d] as JSON on the clipboard, as the grid shows it now.
  void _copyRowJson(int d) {
    final result = _result;
    if (result == null) return;
    final text = rowJson(result.columns, [
      for (var c = 0; c < result.columns.length; c++) _shown(d, c),
    ]);
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    showToast(context, 'Copied');
  }

  /// The value of column [c] in displayed row [d], as the grid shows it.
  String? _shown(int d, int c) {
    final changes = _changes, result = _result!;
    final added = changes?.added.length ?? 0;
    if (d < added) {
      final cells = changes!.added[d];
      return cells.containsKey(c) ? cells[c] : 'DEFAULT';
    }
    final r = d - added;
    return changes == null
        ? result.rows[r][c]
        : changes.value(result.rows, r, c);
  }

  /// Every column of one row in full, with its type, editable where the
  /// grid is, and a jump where the column is a foreign key.
  Widget _detailPanel(SqlTableView view, TermulPalette p, int d) {
    final result = _result!;
    final added = _changes?.added.length ?? 0;
    final isNew = d < added;
    if (d >= added + result.rows.length) return const SizedBox();
    final key = _target?.key.firstOrNull;
    final title = isNew
        ? '${view.table} · new row'
        : key == null
        ? '${view.table} · row ${d - added + 1 + _index * _size}'
        : '${view.table} · ${result.columns[key]} ${result.rows[d - added][key]}';
    final label = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 10,
      letterSpacing: 0.4,
      color: p.accent,
    );
    final mono = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 12,
      color: p.text,
    );
    return DecoratedBox(
      key: const ValueKey('detail-panel'),
      decoration: BoxDecoration(
        color: p.panel,
        border: Border(left: BorderSide(color: p.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: mono,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: 'Copy JSON',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _copyRowJson(d),
                  icon: const Text('⎘'),
                ),
                IconButton(
                  tooltip: 'Close detail',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() => _detail = false),
                  icon: const Text('×'),
                ),
              ],
            ),
          ),
          Divider(height: 1, thickness: 1, color: p.border),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(12),
              children: [
                for (var c = 0; c < result.columns.length; c++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: _detailField(view, d, c, isNew, label, mono, p),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _detailField(
    SqlTableView view,
    int d,
    int c,
    bool isNew,
    TextStyle label,
    TextStyle mono,
    TermulPalette p,
  ) {
    final result = _result!;
    final name = result.columns[c];
    final type =
        _info?.columns
            .where((col) => col.name == name)
            .map((col) => col.type)
            .firstOrNull ??
        (c < result.columnTypes.length ? result.columnTypes[c] : '');
    final value = _shown(d, c);
    final fk = _info == null ? null : foreignKeyOf(_info!, name);
    final canJump = fk != null && value != null && !isNew;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${name.toUpperCase()}${type.isEmpty ? '' : ' · ${type.toUpperCase()}'}'
          '${fk == null ? '' : ' → ${fk.refTable.toUpperCase()}'}',
          style: label,
        ),
        const SizedBox(height: 4),
        if (canJump)
          TuiButton(
            key: ValueKey('fk-jump-$name'),
            label: value,
            logName: 'Open referenced row',
            variant: TuiButtonVariant.ghost,
            onPressed: () => unawaited(
              openTable(
                fk.refSchema,
                fk.refTable,
                filter: (
                  on: true,
                  column: fk.refColumns.single,
                  op: SqlOp.eq,
                  value: value,
                ),
              ),
            ),
          )
        else
          InkWell(
            onTap: _changes == null ? null : () => unawaited(_editCell(d, c)),
            child: SelectableText(
              value ?? 'NULL',
              key: ValueKey('detail-value-$name'),
              style: value == null
                  ? mono.copyWith(color: p.dim, fontStyle: FontStyle.italic)
                  : mono,
            ),
          ),
      ],
    );
  }

  Widget _structure(SqlTableView view, TermulPalette p) {
    final info = _info;
    if (info == null) {
      return Center(
        child: Text(
          'Structure is not available for this table',
          style: TextStyle(fontFamily: TermulFonts.mono, color: p.dim),
        ),
      );
    }
    Widget section(String title, List<String> heads, List<List<String>> rows) {
      final widths = [
        for (var c = 0; c < heads.length; c++)
          ((rows
                          .map((r) => r[c].length)
                          .fold(heads[c].length, (a, b) => a > b ? a : b)) *
                      8.0 +
                  24)
              .clamp(80.0, 360.0),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: Text(
              title,
              style: TextStyle(
                fontFamily: TermulFonts.mono,
                fontSize: 11,
                letterSpacing: 0.4,
                color: p.accent,
              ),
            ),
          ),
          SizedBox(
            height: 40.0 + 34 * (rows.isEmpty ? 1 : rows.length),
            child: TuiDataGrid(
              readOnly: true,
              minColumnWidth: 80,
              columns: [
                for (var c = 0; c < heads.length; c++)
                  TuiDataGridColumn(
                    id: heads[c],
                    label: heads[c],
                    width: widths[c],
                  ),
              ],
              rows: [
                for (final (i, r) in rows.indexed)
                  TuiDataGridRow(
                    id: '$i',
                    cells: [for (final v in r) TuiDataGridCell(value: v)],
                  ),
              ],
            ),
          ),
        ],
      );
    }

    return ContentText(
      child: ListView(
        key: const ValueKey('structure'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TuiButton(
                label: 'DDL',
                logName: 'DDL',
                variant: TuiButtonVariant.ghost,
                onPressed: () => _showDdl(info),
              ),
            ),
          ),
          section(
            'COLUMNS',
            ['name', 'type', 'null', 'default', 'key'],
            [
              for (final c in info.columns)
                [
                  c.name,
                  c.type,
                  c.nullable ? 'yes' : 'no',
                  c.defaultValue ?? '',
                  c.primaryKey ? 'PK' : '',
                ],
            ],
          ),
          section(
            'INDEXES',
            ['name', 'columns', 'unique', 'method'],
            [
              for (final i in info.indexes)
                [
                  i.name,
                  i.columns.join(', '),
                  i.primary
                      ? 'primary'
                      : i.unique
                      ? 'yes'
                      : 'no',
                  i.method,
                ],
            ],
          ),
          section(
            'FOREIGN KEYS',
            ['name', 'columns', 'references', 'on delete'],
            [
              for (final f in info.foreignKeys)
                [
                  f.name,
                  f.columns.join(', '),
                  '${f.refTable}(${f.refColumns.join(', ')})',
                  f.onDelete,
                ],
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _showDdl(SqlTableInfo info) async {
    final ddl = sqlDdl(_d, info);
    await showDialog<void>(
      context: context,
      builder: (context) => TuiDialog(
        title: 'DDL',
        maxWidth: 640,
        actions: [
          TuiButton(
            label: 'Copy',
            logName: 'Copy',
            variant: TuiButtonVariant.ghost,
            onPressed: () {
              unawaited(Clipboard.setData(ClipboardData(text: ddl)));
              showToast(context, 'Copied');
            },
          ),
          TuiButton(
            label: 'Close',
            logName: 'Close',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
        child: SingleChildScrollView(
          child: SelectableText(
            ddl,
            key: const ValueKey('ddl'),
            style: TextStyle(fontFamily: TermulFonts.mono, fontSize: 12),
          ),
        ),
      ),
    );
  }

  Widget _body(SqlTableView view, TermulPalette p) {
    final error = _error;
    final result = _result;
    if (error != null) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: SelectableText(
          error,
          style: TextStyle(
            fontFamily: TermulFonts.mono,
            fontSize: 13,
            color: Theme.of(context).colorScheme.error,
          ),
        ),
      );
    }
    if (result == null) return const SizedBox();
    final changes = _changes;
    final added = changes?.added ?? const <Map<int, String?>>[];
    final count = added.length + result.rows.length;
    final sort = view.sort;

    // Room for its name and the longest of its first 100 values' first
    // line, between 64 and 320 dp.
    final widths = [
      for (var c = 0; c < result.columns.length; c++)
        ((result.rows
                        .take(100)
                        .map((r) => (r[c] ?? 'NULL').split('\n').first.length)
                        .fold(
                          result.columns[c].length + 2,
                          (a, b) => a > b ? a : b,
                        )) *
                    8.0 +
                24)
            .clamp(64.0, 320.0),
    ];

    TuiDataGridRow row(int d) {
      final r = d - added.length;
      if (changes == null) {
        return TuiDataGridRow(
          id: '$d',
          cells: [for (final v in result.rows[r]) TuiDataGridCell(value: v)],
        );
      }
      final isNew = r < 0;
      final cells = isNew
          ? added[d]
          : changes.edits[r] ?? const <int, String?>{};
      return TuiDataGridRow(
        id: '$d',
        isNew: isNew,
        deleted: !isNew && changes.deleted.contains(r),
        cells: [
          for (var c = 0; c < result.columns.length; c++)
            TuiDataGridCell(
              value: isNew
                  ? (cells.containsKey(c) ? cells[c] : 'DEFAULT')
                  : changes.value(result.rows, r, c),
              dirty: cells.containsKey(c),
            ),
        ],
      );
    }

    // A phone reads rows as cards, one tap to its detail, as the design has.
    if (MediaQuery.sizeOf(context).width < _phone) {
      return ContentText(
        child: ListView.builder(
          key: const ValueKey('row-cards'),
          padding: const EdgeInsets.all(12),
          itemCount: count,
          itemBuilder: (context, d) {
            final cells = row(d);
            final shown = [
              for (var c = 1; c < result.columns.length && c < 4; c++)
                '${result.columns[c]}: ${cells.cells[c].value ?? 'NULL'}',
            ];
            final style = TextStyle(
              fontFamily: TermulFonts.mono,
              fontSize: 12,
              color: cells.deleted ? p.dim : p.muted,
              decoration: cells.deleted ? TextDecoration.lineThrough : null,
            );
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GestureDetector(
                onLongPressStart: (e) =>
                    unawaited(_rowMenu(d, e.globalPosition)),
                child: InkWell(
                  key: ValueKey('row-card-$d'),
                  onTap: () => setState(() {
                    _sel = d;
                    _detail = true;
                  }),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 48),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: cells.isNew ? p.green : p.border,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          cells.cells.first.value ?? 'NULL',
                          style: style.copyWith(
                            fontSize: 14,
                            color: cells.deleted ? p.dim : p.text,
                          ),
                        ),
                        for (final line in shown)
                          Text(
                            line,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: style,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
    }

    return ContentText(
      child: TuiDataGrid(
        minColumnWidth: 64,
        readOnly: changes == null,
        columns: [
          for (var c = 0; c < result.columns.length; c++)
            TuiDataGridColumn(
              id: '$c',
              label: result.columns[c],
              width: widths[c],
            ),
        ],
        rows: [for (var d = 0; d < count; d++) row(d)],
        sortColumn: sort == null ? null : result.columns.indexOf(sort.column),
        sortDesc: sort?.desc ?? false,
        onSort: (c) => unawaited(_sort(result.columns[c])),
        selectedRow: _detail ? _sel : null,
        onCellTap: (d, c) {
          if (_detail) setState(() => _sel = d);
          unawaited(_editCell(d, c));
        },
        onRowMenu: (d, at) => unawaited(_rowMenu(d, at)),
      ),
    );
  }

  Widget _statusBar(SqlTableView view, TermulPalette p) {
    final result = _result;
    final small = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 11,
      color: p.dim,
    );
    final rows = result?.rows.length ?? 0;
    final from = _index * _size;
    final label = result == null
        ? ''
        : rows == 0
        ? '0 rows · $_ms ms'
        : '${from + 1}–${from + rows} of '
              '${_total.rows == null ? '?' : '${_total.exact ? '' : '≈ '}${_total.rows}'}'
              ' rows · $_ms ms';
    // A phone's targets keep their 48 dp.
    final dense = MediaQuery.sizeOf(context).width >= _phone;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            Text(label, style: small, key: const ValueKey('rows-label')),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              children: [
                if (result != null && !_total.exact && _hasMore)
                  TuiButton(
                    label: 'Count',
                    logName: 'Count',
                    variant: TuiButtonVariant.ghost,
                    onPressed: _countExact,
                  ),
                TuiSelect<int>(
                  options: [for (final s in sqlPageSizes) (s, '$s')],
                  value: _size,
                  onChanged: _running ? null : (s) => unawaited(_resize(s)),
                ),
                IconButton(
                  tooltip: 'Previous page',
                  visualDensity: dense ? VisualDensity.compact : null,
                  onPressed: _running || _index == 0
                      ? null
                      : () => unawaited(_go(_index - 1)),
                  icon: const Text('‹'),
                ),
                Text(
                  pageLabel(_index, _size, _total),
                  style: small,
                  key: const ValueKey('page-label'),
                ),
                IconButton(
                  tooltip: 'Next page',
                  visualDensity: dense ? VisualDensity.compact : null,
                  onPressed: _running || !_hasMore
                      ? null
                      : () => unawaited(_go(_index + 1)),
                  icon: const Text('›'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
