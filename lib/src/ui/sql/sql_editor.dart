import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../db/history/query_history.dart';
import '../../db/row_json.dart';
import '../../db/safety/risk.dart' as risk show SqlDialect;
import '../../db/safety/safety_gate.dart' hide SqlDialect;
import '../../db/sql_complete.dart';
import '../../db/sql_engine.dart';
import '../../db/sql_script.dart';
import '../../db/wire.dart' show DbException;
import '../../telemetry/app_log.dart';
import 'sql_export_dialog.dart';
import '../text_size.dart';
import '../toast.dart';
import '../tui.dart';

/// One statement's outcome, shown as a result tab.
class _Ran {
  _Ran(this.sql, {this.set, this.error, this.ms = 0, this.range});
  final String sql;
  final SqlResultSet? set;
  final String? error;
  final int ms;

  /// Where the error points in [sql].
  final ({int start, int end})? range;
}

/// The SQL box: type, complete, run the statement at the cursor, the
/// selection or the whole script, read each result in a tab of its own, and
/// see where an error points. What is run passes the safety [gate] first and
/// is written to the [history] after.
class SqlEditor extends StatefulWidget {
  const SqlEditor({
    super.key,
    required this.engine,
    required this.connectionId,
    required this.connectionName,
    this.gate,
    this.history,
    this.initialText = '',
  });

  final SqlEngine engine;
  final String connectionId;
  final String connectionName;
  final DbSafetyGate? gate;
  final QueryHistory? history;
  final String initialText;

  @override
  State<SqlEditor> createState() => SqlEditorState();
}

class SqlEditorState extends State<SqlEditor> {
  late final TextEditingController _text = TextEditingController(
    text: widget.initialText,
  );
  final _focus = FocusNode();
  var _ran = <_Ran>[];
  var _tab = 0;
  var _running = false;

  /// Table name → its schema, and the columns read so far for each.
  final _schemaOf = <String, String>{};
  final _columns = <String, List<String>>{};
  final _loading = <String>{};
  var _hints = <String>[];

  risk.SqlDialect get _riskDialect => switch (widget.engine.dialect) {
    SqlDialect.postgres => risk.SqlDialect.postgres,
    SqlDialect.sqlite => risk.SqlDialect.sqlite,
    _ => risk.SqlDialect.mysql,
  };

  @override
  void initState() {
    super.initState();
    _text.addListener(_onChange);
    unawaited(_loadTables());
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _loadTables() async {
    try {
      final all = await widget.engine.relations();
      if (!mounted) return;
      setState(() {
        for (final r in all) {
          _schemaOf.putIfAbsent(r.name, () => r.schema);
        }
      });
    } on Object {
      // Without the list, completion offers keywords alone.
    }
  }

  /// The columns of [table], read once when a statement names it.
  void _need(String table) {
    final schema = _schemaOf[table];
    if (schema == null || _columns.containsKey(table) || !_loading.add(table)) {
      return;
    }
    unawaited(
      widget.engine
          .describe(schema, table)
          .then((info) {
            if (mounted) {
              setState(() {
                _columns[table] = [for (final c in info.columns) c.name];
                _hints = _suggest();
              });
            }
          })
          .catchError((Object _) {
            if (mounted) setState(() => _columns[table] = const []);
          }),
    );
  }

  List<String> _suggest() {
    final sel = _text.selection;
    if (!sel.isValid || !sel.isCollapsed) return const [];
    final at = sel.baseOffset;
    final statement = statementAt(_text.text, at)?.text ?? '';
    for (final t in aliasesIn(statement).values) {
      _need(t);
    }
    return suggest(
      _text.text,
      at,
      tables: _schemaOf.keys.toList(),
      columnsOf: (t) => _columns[t] ?? const [],
    );
  }

  void _onChange() {
    final next = _suggest();
    if (next.join('\n') != _hints.join('\n')) setState(() => _hints = next);
  }

  /// Puts [word] in place of what is being typed.
  void accept(String word) {
    final at = _text.selection.baseOffset;
    final w = wordAt(_text.text, at);
    final next = _text.text.replaceRange(w.start, at, word);
    _text.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: w.start + word.length),
    );
    _focus.requestFocus();
  }

  /// Runs the selection, the statement at the cursor or, with [all], the
  /// whole script.
  Future<void> run({bool all = false}) async {
    if (_running) return;
    final sel = _text.selection;
    final script = _text.text;
    final List<String> texts;
    if (all) {
      texts = splitSqlStatements(script);
    } else if (sel.isValid && !sel.isCollapsed) {
      texts = splitSqlStatements(script.substring(sel.start, sel.end));
    } else {
      final one = statementAt(script, sel.isValid ? sel.baseOffset : 0);
      texts = one == null ? const [] : [one.text];
    }
    if (texts.isEmpty) {
      showToast(context, 'Nothing to run', type: TuiToastType.warning);
      return;
    }
    appLog.add('action database run ${widget.engine.dialect.name}');
    final gate = widget.gate;
    // MySQL and MariaDB commit each DDL statement by themselves. Where the
    // gate is not going to ask anyway (level 1, 3 or 5, or a trust), say so.
    if (!widget.engine.dialect.transactionalDdl &&
        texts.any(
          (t) =>
              classifyCommand(PlannedCommand.sql(t, dialect: _riskDialect))
                  .risk
                  .index >=
              CommandRisk.ddl.index,
        ) &&
        (gate == null || gate.level.isOdd || gate.trusted.isNotEmpty)) {
      final go = await showTuiConfirmDialog(
        context,
        title: 'Structure change',
        message: "DDL can't be rolled back on MySQL/MariaDB",
        detail: 'Each CREATE, ALTER or DROP is committed as soon as it runs.',
        confirmLabel: 'Run anyway',
        cancelLabel: 'Cancel',
      );
      if (mounted) _focus.requestFocus();
      if (!go || !mounted) return;
    }
    if (gate != null) {
      final result = await gate.check([
        for (final t in texts) PlannedCommand.sql(t, dialect: _riskDialect),
      ]);
      if (!mounted) return;
      // Whatever the gate asked, the user goes on typing in the box.
      _focus.requestFocus();
      if (!result.allowed) {
        if (result.message.isNotEmpty) {
          showToast(context, result.message, type: TuiToastType.warning);
        }
        return;
      }
    }
    setState(() {
      _running = true;
      _ran = [];
      _tab = 0;
    });
    final done = <_Ran>[];
    for (final t in texts) {
      final watch = Stopwatch()..start();
      _Ran ran;
      try {
        final sets = await widget.engine.run(t);
        ran = _Ran(
          t,
          set: sets.isEmpty ? const SqlResultSet(note: 'OK') : sets.last,
          ms: watch.elapsedMilliseconds,
        );
      } on DbException catch (e) {
        ran = _Ran(
          t,
          error: e.message,
          ms: watch.elapsedMilliseconds,
          range: errorRange(e.message, t),
        );
      }
      done.add(ran);
      unawaited(_record(ran));
      if (!mounted) return;
      setState(() => _ran = [...done]);
      if (ran.error != null) {
        _markError(script, texts, t, ran);
        break;
      }
    }
    if (mounted) setState(() => _running = false);
  }

  /// Selects the text an error points at, as the marker.
  void _markError(String script, List<String> texts, String t, _Ran ran) {
    final range = ran.range;
    final at = script.indexOf(t);
    if (range == null || at < 0) return;
    _text.selection = TextSelection(
      baseOffset: at + range.start,
      extentOffset: at + range.end,
    );
  }

  Future<void> _record(_Ran ran) async {
    final h = widget.history;
    if (h == null) return;
    final c = classifyCommand(
      PlannedCommand.sql(ran.sql, dialect: _riskDialect),
    );
    await h.record(
      HistoryEntry(
        at: DateTime.now(),
        connectionId: widget.connectionId,
        connectionName: widget.connectionName,
        command: ran.sql,
        risk: c.risk,
        ms: ran.ms,
        ok: ran.error == null,
        error: ran.error ?? '',
      ),
    );
  }

  Future<void> cancel() async {
    if (widget.engine.canCancel) await widget.engine.cancel();
  }

  Future<void> _history() async {
    final h = widget.history;
    if (h == null) return;
    final all = await h.entries(connectionId: widget.connectionId);
    if (!mounted) return;
    final picked = await showDialog<String>(
      context: context,
      builder: (context) => _HistoryDialog(all),
    );
    if (picked != null) {
      _text.text = picked;
      _focus.requestFocus();
    }
  }

  /// A result row whole, one `column: value` a line, with Copy.
  void _showRow(SqlResultSet set, int index) {
    final text = [
      for (var c = 0; c < set.columns.length; c++)
        '${set.columns[c]}: ${set.rows[index][c] ?? 'NULL'}',
    ].join('\n');
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => TuiDialog(
          key: const ValueKey('row-dialog'),
          title: 'Row ${index + 1}',
          maxWidth: 520,
          actions: [
            TuiButton(
              label: 'Copy',
              logName: 'Copy',
              variant: TuiButtonVariant.ghost,
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: text)));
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
              text,
              style: TextStyle(fontFamily: TermulFonts.mono, fontSize: 13),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final mono = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 13,
      color: p.text,
    );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): run,
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): run,
        const SingleActivator(
          LogicalKeyboardKey.enter,
          control: true,
          shift: true,
        ): () =>
            run(all: true),
        const SingleActivator(
          LogicalKeyboardKey.enter,
          meta: true,
          shift: true,
        ): () =>
            run(all: true),
        const SingleActivator(LogicalKeyboardKey.tab): () {
          if (_hints.isNotEmpty) accept(_hints.first);
        },
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: TextField(
              key: const ValueKey('sql-box'),
              controller: _text,
              focusNode: _focus,
              style: mono,
              minLines: 4,
              maxLines: 10,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.multiline,
              decoration: const InputDecoration(
                hintText: 'SELECT …',
                border: OutlineInputBorder(),
              ),
            ),
          ),
          if (_hints.isNotEmpty)
            SizedBox(
              height: 36,
              child: ListView(
                key: const ValueKey('hints'),
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final h in _hints)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: TuiButton(
                        key: ValueKey('hint-$h'),
                        label: h,
                        logName: 'Complete',
                        variant: TuiButtonVariant.ghost,
                        onPressed: () => accept(h),
                      ),
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Row(
              spacing: 8,
              children: [
                TuiButton(
                  label: 'Run',
                  prefix: '▶',
                  logName: 'Run',
                  onPressed: _running ? null : run,
                ),
                TuiButton(
                  label: 'Run all',
                  logName: 'Run all',
                  variant: TuiButtonVariant.ghost,
                  onPressed: _running ? null : () => run(all: true),
                ),
                if (_running && widget.engine.canCancel)
                  TuiButton(
                    label: 'Cancel',
                    logName: 'Cancel run',
                    variant: TuiButtonVariant.ghost,
                    onPressed: cancel,
                  ),
                const Spacer(),
                if (widget.history != null)
                  TuiButton(
                    label: 'History',
                    logName: 'History',
                    variant: TuiButtonVariant.ghost,
                    onPressed: _history,
                  ),
              ],
            ),
          ),
          Expanded(child: _results(p, mono)),
        ],
      ),
    );
  }

  Widget _results(TermulPalette p, TextStyle mono) {
    if (_ran.isEmpty) return const SizedBox();
    final labels = [
      for (final (i, r) in _ran.indexed)
        '${r.error != null ? '✕' : '✓'} ${i + 1}',
    ];
    final r = _ran[_tab.clamp(0, _ran.length - 1)];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_ran.length > 1)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TuiTabs(
                tabs: labels,
                index: _tab.clamp(0, _ran.length - 1),
                onChanged: (i) => setState(() => _tab = i),
              ),
            ),
          ),
        Expanded(child: _one(r, p, mono)),
      ],
    );
  }

  Widget _one(_Ran r, TermulPalette p, TextStyle mono) {
    final error = r.error;
    if (error != null) {
      final range = r.range;
      final line = range == null
          ? null
          : 'line ${'\n'.allMatches(r.sql.substring(0, range.start)).length + 1}, '
                'column ${range.start - r.sql.lastIndexOf('\n', range.start == 0 ? 0 : range.start - 1)}';
      return Padding(
        padding: const EdgeInsets.all(12),
        child: SelectableText(
          '${line == null ? '' : 'Error at $line\n'}$error',
          key: const ValueKey('sql-error'),
          style: mono.copyWith(color: p.red),
        ),
      );
    }
    final set = r.set!;
    final note = TextStyle(
      fontFamily: TermulFonts.mono,
      fontSize: 12,
      color: p.muted,
    );
    final head = Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${set.columns.isEmpty ? set.note : '${set.rows.length} row${set.rows.length == 1 ? '' : 's'}'}'
              '${set.truncated ? ' (first ${set.rows.length} shown)' : ''}'
              ' · ${r.ms} ms',
              key: const ValueKey('sql-note'),
              style: note,
            ),
          ),
          if (set.columns.isNotEmpty)
            TuiButton(
              label: 'Export',
              logName: 'Export',
              variant: TuiButtonVariant.ghost,
              onPressed: () => unawaited(
                exportResult(
                  context,
                  widget.engine.dialect,
                  set,
                  table: singleTableOf(r.sql),
                ),
              ),
            ),
        ],
      ),
    );
    if (set.columns.isEmpty) {
      return Align(alignment: Alignment.topLeft, child: head);
    }
    final widths = [
      for (var c = 0; c < set.columns.length; c++)
        (set.rows
                        .take(50)
                        .fold<int>(
                          set.columns[c].length,
                          (m, row) => (row[c]?.length ?? 4) > m
                              ? (row[c]?.length ?? 4)
                              : m,
                        ) *
                    8.0 +
                24)
            .clamp(72.0, 360.0),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        head,
        Expanded(
          child: ContentText(
            child: TuiDataGrid(
              readOnly: true,
              minColumnWidth: 64,
              onSelect: (at) => _showRow(set, at.$1),
              onRowMenu: (d, at) async {
                final copy = await showTuiMenu<VoidCallback>(
                  context,
                  at: at,
                  entries: [menuAction('Copy row as JSON', () {})],
                );
                if (copy == null || !mounted) return;
                unawaited(
                  Clipboard.setData(
                    ClipboardData(text: rowJson(set.columns, set.rows[d])),
                  ),
                );
                showToast(context, 'Copied');
              },
              columns: [
                for (var c = 0; c < set.columns.length; c++)
                  TuiDataGridColumn(
                    id: '$c',
                    label: set.columns[c],
                    width: widths[c],
                  ),
              ],
              rows: [
                for (final (i, row) in set.rows.indexed)
                  TuiDataGridRow(
                    id: '$i',
                    cells: [for (final v in row) TuiDataGridCell(value: v)],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _HistoryDialog extends StatefulWidget {
  const _HistoryDialog(this.entries);
  final List<HistoryEntry> entries;

  @override
  State<_HistoryDialog> createState() => _HistoryDialogState();
}

class _HistoryDialogState extends State<_HistoryDialog> {
  final _q = TextEditingController();

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final q = _q.text.toLowerCase();
    final shown = [
      for (final e in widget.entries)
        if (q.isEmpty || e.command.toLowerCase().contains(q)) e,
    ];
    return TuiDialog(
      title: 'History',
      maxWidth: 640,
      actions: [
        TuiButton(
          label: 'Close',
          logName: 'Close',
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
      child: SizedBox(
        height: 360,
        child: Column(
          children: [
            TextField(
              key: const ValueKey('history-search'),
              controller: _q,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(hintText: 'Search'),
            ),
            Expanded(
              child: shown.isEmpty
                  ? Center(
                      child: Text(
                        'Nothing here yet',
                        style: TextStyle(color: p.dim),
                      ),
                    )
                  : ListView(
                      children: [
                        for (final e in shown)
                          ListTile(
                            dense: true,
                            key: ValueKey(
                              'history-${e.at.microsecondsSinceEpoch}-${e.command.hashCode}',
                            ),
                            title: Text(
                              e.command,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: TermulFonts.mono,
                                fontSize: 12,
                                color: e.ok ? p.text : p.red,
                              ),
                            ),
                            subtitle: Text(
                              '${e.at.toLocal().toString().split('.').first} · ${e.ms} ms'
                              '${e.ok ? '' : ' · ${e.error}'}',
                              style: TextStyle(fontSize: 11, color: p.muted),
                            ),
                            onTap: () => Navigator.of(context).pop(e.command),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
