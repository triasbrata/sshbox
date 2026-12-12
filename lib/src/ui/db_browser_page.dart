import 'dart:async';

import 'package:flutter/material.dart';

import '../data/known_host_store.dart' show HostKeyCheck;
import '../db/db_session.dart';
import 'connect_sheet.dart';
import 'mongo/mongo_workspace.dart';
import '../db/history/last_used.dart';
import '../db/history/query_history.dart';
import 'redis/redis_workspace.dart';
import 'sql/sql_editor.dart';
import 'sql/sql_workspace.dart';
import '../db/safety/safety_gate.dart' hide SqlDialect;
import 'db_editor_page.dart' show DbBadge;
import 'db_safety_dialogs.dart';
import 'db_safety_ui.dart';
import 'terminal_page.dart' show ConnectionError, openUrl;
import 'tui.dart';

/// Opens [db], asking about a host key through [confirmHostKey] and
/// telling of a sign-in to finish through [onSignIn]: [DbSession.open], or
/// a test's.
typedef DbOpener = Future<DbSession> Function(
  DbConnection db, {
  required Future<bool> Function(HostKeyCheck check) confirmHostKey,
  required void Function(Uri url) onSignIn,
});

/// How each kind of database's side list reads: the SQL view's tables by
/// schema, the NoSQL view's collections by database, and the KV view's keys,
/// and how its filter is typed. [types] names each type of object as the
/// database reports it ([DbObject.type]), in the order its chips go, with
/// its icon; a key's type has none and shows as the word TYPE gives.
typedef _ObjectView = ({
  String label,
  String hint,
  IconData group,
  Map<String, (String, IconData?)> types,
});

/// MySQL and MariaDB: a database holds the tables, as a schema does in
/// PostgreSQL.
const _ObjectView _mysqlView = (
  label: 'Tables',
  hint: 'Filter tables, or database.table',
  group: Icons.storage_outlined,
  types: {
    'BASE TABLE': ('Tables', Icons.table_chart_outlined),
    'VIEW': ('Views', Icons.visibility_outlined),
    'SEQUENCE': ('Sequences', Icons.format_list_numbered),
  },
);

const _views = <DbKind, _ObjectView>{
  DbKind.postgres: (
    label: 'Tables',
    hint: 'Filter tables, or schema.table',
    group: Icons.folder_outlined,
    types: {
      'BASE TABLE': ('Tables', Icons.table_chart_outlined),
      'VIEW': ('Views', Icons.visibility_outlined),
      'MATERIALIZED VIEW': ('Materialized views', Icons.layers_outlined),
      'FOREIGN': ('Foreign tables', Icons.link),
      'LOCAL TEMPORARY': ('Temporary tables', Icons.timer_outlined),
    },
  ),
  DbKind.mysql: _mysqlView,
  DbKind.mariadb: _mysqlView,
  DbKind.sqlite: (
    label: 'Tables',
    hint: 'Filter tables',
    group: Icons.storage_outlined,
    types: {
      'BASE TABLE': ('Tables', Icons.table_chart_outlined),
      'VIEW': ('Views', Icons.visibility_outlined),
    },
  ),
  DbKind.mongo: (
    label: 'Collections',
    hint: 'Filter collections, or database.collection',
    group: Icons.storage_outlined,
    types: {
      'collection': ('Collections', Icons.description_outlined),
      'view': ('Views', Icons.visibility_outlined),
      'timeseries': ('Time series', Icons.timeline),
    },
  ),
  DbKind.redis: (
    label: 'Keys',
    hint: 'Filter keys, or a pattern like user:*',
    group: Icons.key,
    types: {
      'string': ('String', null),
      'hash': ('Hash', null),
      'list': ('List', null),
      'set': ('Set', null),
      'zset': ('Sorted set', null),
      'stream': ('Stream', null),
    },
  ),
};

/// The SQL connection's two tabs: the table browser and the SQL box.
enum _SqlTab { data, sql }

/// One database, open: its tables, collections or keys at the side (in a
/// drawer on a phone), browsed by the workspace of its kind: SQL's table
/// browser and editor, MongoDB's, or Redis's. The page owns the connection,
/// the safety gate and the side list of tables.
class DbBrowserPage extends StatefulWidget {
  const DbBrowserPage({
    super.key,
    required this.db,
    required this.title,
    required this.open,
  });

  final DbConnection db;
  final String title;
  final DbOpener open;

  @override
  State<DbBrowserPage> createState() => DbBrowserPageState();
}

/// Public so the tab strip can ask [DbBrowserPageState.mayDrop] before it
/// closes the tab out from under changes not saved.
class DbBrowserPageState extends State<DbBrowserPage> {
  final _scaffold = GlobalKey<ScaffoldState>();
  final _filter = TextEditingController();
  Timer? _filtering;

  DbSession? _session;
  Object? _error;
  Uri? _signIn;

  /// Bumped by each connect, so one that finishes after another has begun
  /// lets its session go.
  var _attempt = 0;

  /// The whole side list as last read, or null while it is read. The filter
  /// narrows it here, without asking the database again; only Refresh and
  /// Reconnect read it anew.
  Map<String, List<DbObject>>? _objects;
  String? _objectsError;

  /// Whether [_objects] stopped at the most keys a list reads, so a filter
  /// still asks the server for what it would otherwise miss.
  var _capped = false;

  /// The one type of object the side list shows, when one is picked.
  String? _type;

  /// Schemas and databases folded shut, showing their name alone.
  final _collapsed = <String>{};

  /// Which of a SQL connection's tabs is shown.
  var _sqlTab = _SqlTab.data;

  /// Redis is browsed by its own workspace: keys by SCAN, a key's editor
  /// and the CLI.
  bool get _redisUi =>
      widget.db.kind == DbKind.redis && _session?.redis != null;

  /// Whether SQL is browsed by the SQL workspace: any engine behind
  /// [DbSession.sql].
  bool get _sqlUi => widget.db.kind.isSql && _session?.sql != null;

  final _sqlKey = GlobalKey<SqlWorkspaceState>();
  final _mongoKey = GlobalKey<MongoWorkspaceState>();

  /// On a phone, a SQL connection is a flow of one panel at a time: the
  /// tables, then a table, then a row's detail over it. Whether the tables
  /// are the panel on show.
  var _phoneList = true;

  /// One step back in that flow: out of the detail, then to the tables.
  Future<void> _phoneBack() async {
    if (_sqlKey.currentState?.closeDetail() ?? false) return;
    if (!await mayDrop()) return;
    if (mounted) setState(() => _phoneList = true);
  }

  /// Every run of the SQL box is kept here, on this device.
  static final QueryHistory _history = PrefsQueryHistory();

  /// What stands between the user and a command that changes data. One per
  /// tab; its dialogs are db-safe's, and until they land it lets through
  /// what the classifier lets through.
  late final DbSafetyGate _gate = SafetyGate(
    connection: widget.db,
    label: widget.title,
    prompter: DialogGatePrompter(() => context),
    audit: _history,
  );

  /// What the session was last told about writing, so a change in the gate
  /// is passed on once.
  bool? _toldReadOnly;

  /// Passes the gate's read-only state to the session, which an engine with a
  /// switch of its own (SQLite's file) acts on.
  void _syncReadOnly() {
    final session = _session;
    if (session == null || _toldReadOnly == _gate.readOnly) return;
    _toldReadOnly = _gate.readOnly;
    session.setReadOnly(_gate.readOnly);
  }

  @override
  void initState() {
    super.initState();
    _gate.addListener(_syncReadOnly);
    unawaited(_connect());
  }

  @override
  void dispose() {
    _attempt++;
    _gate.removeListener(_syncReadOnly);
    _gate.dispose();
    _filtering?.cancel();
    unawaited(_session?.close());
    _filter.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    if (!await mayDrop()) return;
    final attempt = ++_attempt;
    final old = _session;
    setState(() {
      _session = null;
      _error = null;
      _signIn = null;
      _capped = false;
    });
    unawaited(old?.close());
    try {
      final session = await widget.open(
        widget.db,
        confirmHostKey: (check) async {
          if (!mounted) return false;
          return confirmHostKey(context, check);
        },
        onSignIn: (url) {
          if (mounted && attempt == _attempt) setState(() => _signIn = url);
        },
      );
      if (!mounted || attempt != _attempt) {
        await session.close();
        return;
      }
      setState(() => _session = session);
      unawaited(const DbLastUsed().stamp(widget.db.id));
      _syncReadOnly();
      await _loadObjects();
    } catch (error) {
      if (mounted && attempt == _attempt) setState(() => _error = error);
    }
  }

  Future<void> _loadObjects() async {
    final session = _session;
    if (session == null) return;
    final filter = _capped ? _filter.text : '';
    final type = _capped ? _type : null;
    final whole = filter.isEmpty && type == null;
    setState(() {
      _objects = null;
      _objectsError = null;
    });
    try {
      final objects = await session.objects(filter, type: type);
      if (mounted && identical(session, _session)) {
        setState(() {
          _objects = objects;
          if (whole) _capped = session.capped(objects);
        });
        // Found too long just now, with a filter already typed or picked.
        if (whole && _capped && (_filter.text.isNotEmpty || _type != null)) {
          await _loadObjects();
        }
      }
    } catch (error) {
      if (mounted && identical(session, _session)) {
        setState(() => _objectsError = '$error');
      }
    }
  }

  /// What [name] under [group] shows. Only SQL has a side list to open from.
  Future<void> _open(String group, String name) async {
    if (_session == null || !_sqlUi || !await mayDrop()) return;
    _scaffold.currentState?.closeEndDrawer();
    setState(() {
      _sqlTab = _SqlTab.data;
      _phoneList = false;
    });
    await _sqlKey.currentState?.openTable(group, name);
  }

  /// Whether the changes not saved may go: there are none, or the user said
  /// so. Asked before another table, a reconnect and the tab's close, each
  /// of which reads the rows afresh and leaves nothing of them.
  Future<bool> mayDrop() async {
    if (!await (_sqlKey.currentState?.mayDrop() ?? Future.value(true))) {
      return false;
    }
    return await (_mongoKey.currentState?.mayDrop() ?? Future.value(true));
  }

  /// Shows [type] alone, or every type for null. Past the cap the server
  /// picks them out.
  void _pickType(String? type) {
    setState(() => _type = type);
    if (_capped) {
      _filtering?.cancel();
      unawaited(_loadObjects());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = _session;
    final objectsLabel = _views[widget.db.kind]!.label;

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 720;
        // A phone's SQL connection: tables, then a table, one at a time.
        final flow = !wide && _sqlUi && session != null;
        return Scaffold(
          key: _scaffold,
          appBar: TuiAppBar(
            leading: flow && !_phoneList
                ? TermulTextAction(
                    label: 'Back',
                    text: '←',
                    onTap: () => unawaited(_phoneBack()),
                  )
                : null,
            title: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  '${widget.db.kind.label} · ${widget.db.summary}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            actions: [
              if (session != null &&
                  !wide &&
                  !flow &&
                  session.mongo == null &&
                  !_redisUi)
                IconButton(
                  tooltip: objectsLabel,
                  onPressed: () => _scaffold.currentState?.openEndDrawer(),
                  icon: const Icon(Icons.list),
                ),
              IconButton(
                tooltip: 'Reconnect',
                onPressed: _connect,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          endDrawer:
              session != null &&
                  !wide &&
                  !flow &&
                  session.mongo == null &&
                  !_redisUi
              ? Drawer(child: SafeArea(child: _objectsPane(objectsLabel)))
              : null,
          body: session == null
              ? _connecting()
              : flow
              ? IndexedStack(
                  index: _phoneList ? 0 : 1,
                  children: [_phoneTables(objectsLabel), _workspace(session)],
                )
              : session.mongo != null
              // MongoDB's browser has its own tree, views and editor.
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    DbEnvBar(gate: _gate),
                    Expanded(
                      child: MongoWorkspace(
                        key: _mongoKey,
                        engine: session.mongo!,
                        gate: _gate,
                        prefsKey: widget.db.id,
                      ),
                    ),
                  ],
                )
              : _redisUi
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    DbEnvBar(gate: _gate),
                    Expanded(
                      child: RedisWorkspace(
                        key: ValueKey(session),
                        ops: session.redis!,
                        gate: _gate,
                        history: _history,
                      ),
                    ),
                  ],
                )
              : wide
              ? Row(
                  children: [
                    SizedBox(width: 300, child: _objectsPane(objectsLabel)),
                    const VerticalDivider(width: 1),
                    Expanded(child: _workspace(session)),
                  ],
                )
              : _workspace(session),
        );
      },
    );
  }

  /// The tables as a phone's first panel: the engine and where it is reached,
  /// over the list.
  Widget _phoneTables(String label) {
    final host = widget.db.summary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: TuiEngineTile(
            key: const ValueKey('phone-engine'),
            mark: DbBadge(widget.db.kind, size: 28),
            name: widget.db.kind.label,
            subtitle: host,
          ),
        ),
        Expanded(child: _objectsPane(label)),
      ],
    );
  }

  Widget _connecting() {
    final error = _error;
    final signIn = _signIn;
    if (error != null) {
      return ConnectionError(message: '$error', onRetry: _connect);
    }
    if (signIn != null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: AuthCheckPrompt(
            url: signIn,
            onOpen: () => openUrl(context, signIn),
          ),
        ),
      );
    }
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [TuiSpinner(), SizedBox(height: 16), Text('Connecting…')],
      ),
    );
  }

  /// The side list, as its kind of database reads: the SQL view's tables
  /// by schema, the NoSQL view's collections by database, and the KV view's
  /// keys by pattern, each narrowed by type too.
  Widget _objectsPane(String label) {
    final theme = Theme.of(context);
    final view = _views[widget.db.kind]!;
    final all = _objects;
    final objects = all == null
        ? null
        : filterObjects(widget.db.kind, all, _filter.text, type: _type);
    final error = _objectsError;
    // A filter shows every match, folded or not.
    final filtering = _filter.text.trim().isNotEmpty || _type != null;
    // A header row per group that has a name, then its names, unless it is
    // folded.
    final entries = <(String, DbObject?)>[
      for (final MapEntry(key: group, value: names)
          in (objects ?? {}).entries) ...[
        if (group.isNotEmpty) (group, null),
        if (group.isEmpty || filtering || !_collapsed.contains(group))
          for (final name in names) (group, name),
      ],
    ];
    // How many of each type were read. Past the cap they are only some, so
    // every type is offered, uncounted.
    final counts = <String, int>{};
    for (final names in (all ?? {}).values) {
      for (final object in names) {
        counts.update(object.type, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final types = {
      for (final type in view.types.keys)
        if (_capped || counts.containsKey(type)) type,
      ...counts.keys.where((type) => type.isNotEmpty),
      ?_type,
    };
    final mark = theme.colorScheme.onSurfaceVariant;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: TextField(
            controller: _filter,
            decoration: InputDecoration(
              isDense: true,
              hintText: view.hint,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(
                tooltip: 'Refresh',
                onPressed: _loadObjects,
                icon: const Icon(Icons.refresh),
              ),
            ),
            autocorrect: false,
            onChanged: (_) {
              setState(() {});
              if (!_capped) return;
              _filtering?.cancel();
              _filtering = Timer(
                const Duration(milliseconds: 400),
                _loadObjects,
              );
            },
          ),
        ),
        if (types.length > 1 || _type != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final type in types)
                  TuiFilterChip(
                    label: view.types[type]?.$1 ?? type,
                    count: _capped ? null : counts[type] ?? 0,
                    selected: _type == type,
                    onSelected: (on) => _pickType(on ? type : null),
                  ),
              ],
            ),
          ),
        if (_capped)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              'Too many ${label.toLowerCase()} to list them all: the filter '
              'and type are matched by the server.',
              style: theme.textTheme.bodySmall?.copyWith(color: mark),
            ),
          ),
        const SizedBox(height: 4),
        Expanded(
          child: error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    error,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                )
              : objects == null
              ? const Center(child: TuiSpinner())
              : entries.isEmpty
              ? Center(child: Text('No ${label.toLowerCase()}'))
              : ListView.builder(
                  itemCount: entries.length,
                  itemBuilder: (context, i) {
                    final (group, object) = entries[i];
                    if (object == null) {
                      return ListTile(
                        dense: true,
                        leading: Icon(view.group),
                        title: Text(
                          group,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${objects[group]!.length}',
                              style: TextStyle(color: mark),
                            ),
                            if (!filtering)
                              Icon(
                                _collapsed.contains(group)
                                    ? Icons.expand_more
                                    : Icons.expand_less,
                                color: mark,
                              ),
                          ],
                        ),
                        onTap: filtering
                            ? null
                            : () => setState(() {
                                if (!_collapsed.remove(group)) {
                                  _collapsed.add(group);
                                }
                              }),
                      );
                    }
                    // A table's or a collection's type shows as its icon, a
                    // key's as the word TYPE gives.
                    final icon = view.types[object.type]?.$2;
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsetsDirectional.only(
                        start: group.isEmpty ? 16 : 32,
                        end: 16,
                      ),
                      leading: icon == null ? null : Icon(icon, size: 18),
                      title: Text(
                        object.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: icon != null || object.type.isEmpty
                          ? null
                          : Text(
                              object.type,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: mark,
                                fontFamily: TermulFonts.mono,
                              ),
                            ),
                      onTap: () => _open(group, object.name),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _workspace(DbSession session) {
    // The workspace stays built under the SQL tab, so what is pending in it
    // is still there when the user comes back.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DbEnvBar(gate: _gate),
        Expanded(child: _sqlUi ? _sqlStack(session) : const SizedBox()),
      ],
    );
  }

  Widget _sqlStack(DbSession session) {
    return IndexedStack(
      index: _sqlTab == _SqlTab.data ? 0 : 1,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _sqlTabs(setTab: (tab) => setState(() => _sqlTab = tab)),
            Expanded(
              child: SqlWorkspace(
                key: _sqlKey,
                engine: session.sql!,
                gate: _gate,
              ),
            ),
          ],
        ),
        SqlEditor(
          engine: session.sql!,
          connectionId: widget.db.id,
          connectionName: widget.title,
          gate: _gate,
          history: _history,
        ),
      ],
    );
  }

  Widget _sqlTabs({required void Function(_SqlTab) setTab}) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
    child: Align(
      alignment: Alignment.centerLeft,
      child: TuiTabs(
        tabs: const ['Data', 'SQL'],
        index: _SqlTab.values.indexOf(_sqlTab),
        onChanged: (i) => setTab(_SqlTab.values[i]),
      ),
    ),
  );
}
