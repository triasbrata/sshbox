import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/host_repository.dart';
import '../data/secret_store.dart';
import '../db/db_session.dart';
import '../files/html_site.dart';
import '../files/transfers.dart';
import '../models/host_profile.dart';
import '../platform.dart';
import '../session/isolate_transport.dart';
import '../session/local_transport.dart'
    show isLocalHostId, localHostId, wslDistros, wslHost;
import '../session/pane_record.dart';
import '../session/port_forwards.dart';
import '../session/session_manager.dart';
import '../session/tmux.dart';
import '../telemetry/app_log.dart';
import '../security/app_lock.dart';
import '../windows/windows.dart';
import 'bug_report.dart';
import 'chat_page.dart';
import 'connect_sheet.dart';
import 'db_browser_page.dart';
import 'db_editor_page.dart' show DbBadge;
import 'file_editor_page.dart';
import 'git_diff_page.dart';
import 'git_page.dart';
import 'host_edit_page.dart';
import 'html_outside.dart';
import 'hosts_page.dart';
import 'pane_ops.dart';
import 'pane_record_page.dart';
import 'settings_page.dart' show askBeforeClosing, closeKeepsTmux;
import 'right_click.dart';
import 'tab_groups.dart';
import 'tab_order.dart';
import 'tab_tag_ui.dart';
import 'tab_tags.dart';
import 'terminal_page.dart';
import 'title_bar.dart';
import 'toast.dart';
import 'transfers_page.dart';
import 'tui.dart';
import 'web_page.dart';

/// One tab, named by what it shows rather than by an index — indices shift
/// every time a tab opens or closes. [path] is set for a file tab, where it is
/// the file's path, and for a diff tab, where it is the diff's key; [web] only
/// for a web tab.
typedef TabRef = ({
  LiveSession session,
  TabKind kind,
  String? path,
  WebTab? web,
});

/// The app's one screen: a pinned host list on the left, then a tab per open
/// session, and beside each session a tab for every file opened from its
/// files drawer and every web page opened from a link in it. After them all,
/// a tab for every database opened from the host list.
///
/// Tabs are a view of [SessionManager] rather than a list of their own —
/// which tab exists, in what order, and which one is showing all come from
/// there, so a notification tap and a tap in the host list still land the same
/// way without this widget knowing about either.
///
/// The pages sit in an [IndexedStack] so switching tabs keeps each terminal's
/// key bar and scroll position, and each file its scroll position, exactly as
/// they were left.
///
/// Tabs can be grouped, and a group shows every page it holds at once, each
/// in a pane: see [TabGroups]. The groups are this widget's, not
/// [SessionManager]'s: a group is only how the tabs are laid out.
class TabsShell extends StatefulWidget {
  const TabsShell({
    super.key,
    required this.repository,
    required this.secrets,
    required this.sessions,
    required this.onOpenHost,
    this.onDuplicate,
    this.onDuplicateTab,
    this.onOpenLocal,
    this.onOpenWsl,
    this.onResumeLocal,
    this.onResumeWsl,
    this.openDatabase,
    this.onCloseWindow,
    this.groups,
    this.moveTargets,
    this.onMove,
    this.reconnect,
  });

  /// What reconnects a tab: the connect sheet, unless a test brings a
  /// stand-in. True once the session is kept.
  @visibleForTesting
  final Future<bool> Function(
    BuildContext context,
    LiveSession session, {
    required SecretStore secrets,
    required void Function(Uri url) inTab,
  })?
  reconnect;

  final HostRepository repository;
  final SecretStore secrets;
  final SessionManager sessions;

  /// A tap on a host's card, or on its row in Logs: see `openHost`.
  final Future<void> Function(String hostId) onOpenHost;

  /// Duplicate session, on a shell tab's long press: another shell on the
  /// host every time, where [onOpenHost] first connects a tab brought back
  /// from an earlier run — which Duplicate, asked on that very tab, would
  /// otherwise connect in place of the copy. [onOpenHost] when not given.
  final Future<void> Function(String hostId)? onDuplicate;

  /// Duplicate session from a tab's menu, which may run again what the tab
  /// runs in the same folder — see `duplicateWithProgram`. [onDuplicate] when
  /// not given.
  final Future<void> Function(LiveSession source)? onDuplicateTab;

  /// Opens a shell on this machine, on the builds that can have one — see
  /// `LocalTransport`. Null elsewhere, and Home draws no card for it.
  final Future<void> Function()? onOpenLocal;

  /// Opens a shell in a WSL distro, on the Windows build alone: see
  /// `wslDistros`. Null elsewhere.
  final Future<void> Function(String distro)? onOpenWsl;

  /// Resume session… on this machine's shell and on a WSL distro's: see
  /// [HostsPage.onResumeLocal].
  final Future<void> Function()? onResumeLocal;
  final Future<void> Function(String distro)? onResumeWsl;

  /// What a database's tab connects with: [DbSession.open], unless a test
  /// brings a stand-in.
  final DbOpener? openDatabase;

  /// What the close chord does once no pane or tab is left to close: closes
  /// this shell's window, which asks first when it must. Null leaves the key
  /// to the platform.
  final Future<void> Function()? onCloseWindow;

  /// The tab groups of this window, kept by the window so a group moved here
  /// from another is waiting. Its own when not given.
  final TabGroups? groups;

  /// The other windows a tab can move to, each with a name. Null, or empty
  /// with [onMove] given, offers only a new window.
  final List<MoveTarget> Function()? moveTargets;

  /// Moves tabs to [to], or to a new window when it is null. Null offers no
  /// Move to window in any tab's menu.
  final Future<void> Function(TabMove move, MoveTarget? to)? onMove;

  @override
  State<TabsShell> createState() => _TabsShellState();
}

class _TabsShellState extends State<TabsShell> {
  late final _groups = widget.groups ?? TabGroups();

  @override
  void initState() {
    super.initState();
    widget.sessions.addListener(_onSessionsChanged);
    _groups.addListener(_onSessionsChanged);
    transfers.addListener(_onTransfers);
    // A port forward has no page of its own on screen to ask about a host
    // key from, or to speak through, and this shell always is.
    portForwards
      ..confirmHostKey = ((check) => confirmHostKey(context, check))
      ..onNotice = _showForwardNotice;
    // Any connection in the app — a session, a port forward, a database
    // tunnel — saying it came up at a host's alternative address.
    IsolateTransport.onNotice = _showNotice;
    // And its keyboard-interactive questions: a password, a one-time code.
    IsolateTransport.onPrompt = (request) => answerAuthPrompt(context, request);
    widget.sessions.closeSmallest = closeSmallest;
  }

  @override
  void dispose() {
    if (widget.sessions.closeSmallest == closeSmallest) {
      widget.sessions.closeSmallest = null;
    }
    widget.sessions.removeListener(_onSessionsChanged);
    _groups.removeListener(_onSessionsChanged);
    if (widget.groups == null) _groups.dispose();
    transfers.removeListener(_onTransfers);
    portForwards
      ..confirmHostKey = null
      ..onNotice = null;
    IsolateTransport.onNotice = null;
    IsolateTransport.onPrompt = null;
    super.dispose();
  }

  /// A remark from a connection, with no page of its own to make it on.
  void _showNotice(String message) {
    if (!mounted) return;
    // Two lines to take in as a session comes up, so a little longer than a
    // remark's second.
    showToast(context, message, duration: const Duration(seconds: 4));
  }

  void _showForwardNotice(ForwardNotice notice) {
    if (!mounted) return;
    final link = notice.link;
    showToast(
      context,
      notice.message,
      type: notice.failed ? TuiToastType.error : TuiToastType.info,
      // Time to read a reason, or to reach for Open.
      duration: Duration(seconds: notice.failed || link != null ? 8 : 3),
      action: link == null
          ? null
          : (label: 'Open', onPressed: () => openUrl(context, link)),
    );
  }

  void _onSessionsChanged() {
    if (mounted) setState(() {});
  }

  /// The newest transfer already seen, so each new one brings the Transfers
  /// tab back once, and closing it until the next one sticks.
  int? _newestTransfer = transfers.items.firstOrNull?.id;

  /// A transfer starting puts the Transfers tab at the end of the strip,
  /// where a browser's downloads button sits, without showing it: the page
  /// it was started from stays in front, and nothing covers the tabs, as a
  /// toast offering to open it would before it went again.
  void _onTransfers() {
    final newest = transfers.items.firstOrNull?.id;
    if (newest == null || newest == _newestTransfer) return;
    _newestTransfer = newest;
    widget.sessions.showTransfers();
  }

  /// Left to right: each session's shell, then the files and the web pages
  /// opened from it. A file tab sits next to its session because it is that
  /// session it is read over, a web tab because it was that session's link —
  /// closing the shell takes them with it.
  List<TabRef> _tabs() => [
    for (final session in widget.sessions.sessions) ...[
      (session: session, kind: TabKind.terminal, path: null, web: null),
      if (session.chatOpen)
        (session: session, kind: TabKind.chat, path: null, web: null),
      if (session.gitOpen)
        (session: session, kind: TabKind.git, path: null, web: null),
      for (final diff in session.diffs)
        (session: session, kind: TabKind.diff, path: diff.key, web: null),
      for (final path in session.openFiles)
        (session: session, kind: TabKind.file, path: path, web: null),
      for (final web in session.webTabs)
        (session: session, kind: TabKind.web, path: null, web: web),
    ],
  ];

  /// Writes a file tree root into the host's saved profile, and hands the
  /// result to the sessions open on it so their next reconnect starts there.
  ///
  /// The profile is read back from storage rather than taken from a session:
  /// writing the session's copy would undo anything edited since.
  Future<void> _saveFileRoot(String hostId, String root) async {
    final hosts = await widget.repository.load();
    final saved = hosts.where((host) => host.id == hostId).firstOrNull;
    if (saved == null) throw StateError('This host is no longer saved.');
    final updated = saved.copyWith(fileRoot: root);
    await widget.repository.upsert(updated);
    widget.sessions.updateHost(updated);
  }

  /// One per page, by what its tab shows, so a tab opened or closed before a
  /// page carries its state along instead of leaving it behind at the old
  /// index. Global, because every page sits under wrappers with no key, the
  /// [IndexedStack]'s own and the [ExcludeFocus] below: a plain key under
  /// them is only compared with whatever page now sits at the same index, so
  /// the page was built afresh, its web page reloaded, its editor read again.
  final Map<String, GlobalKey> _pageKeys = {};

  /// The tabs shown so far, by id. A web or database tab builds its page only
  /// once it has shown, so the tabs brought back from an earlier run do not
  /// all load their pages, or open their connections, as the app starts.
  final Set<String> _shown = {};

  /// The connect sheet over [session]'s tab, as the terminal page's own Try
  /// again opens it; a sign-in opens beside the tab. True once kept.
  Future<bool> _reconnectSession(LiveSession session) =>
      (widget.reconnect ?? connectInSheet)(
        context,
        session,
        secrets: widget.secrets,
        inTab: (url) => widget.sessions.openWeb(session.id, url),
      );

  /// Another shell on [tab]'s host, opened as Duplicate session opens one and
  /// put in a pane beside [tab]: a split, where there is no tmux to split.
  Future<void> _splitIntoGroup(TabRef tab, {required bool stacked}) async {
    final host = tab.session.host.id;
    final before = {for (final s in widget.sessions.sessions) s.id};
    await (widget.onDuplicate ?? widget.onOpenHost)(host);
    final opened = widget.sessions.sessions
        .where((s) => s.host.id == host && !before.contains(s.id))
        .firstOrNull;
    if (opened == null || !mounted) return;
    final id = _idOf(tab);
    _groups.join(
      _idOf((session: opened, kind: TabKind.terminal, path: null, web: null)),
      id,
    );
    final group = _groups.of(id)!;
    if (group.stacked != stacked) _groups.flip(group);
  }

  /// What every tab's menu calls Move to window: the label, null where tabs
  /// cannot move; with no other window to go to, it opens one.
  String? get _moveLabel {
    if (widget.onMove == null) return null;
    return (widget.moveTargets?.call() ?? const []).isEmpty
        ? 'Move to new window'
        : 'Move to window…';
  }

  /// What moving the tab [id] takes along: the shell it hangs off with every
  /// tab of it, and every tab grouped with any of those, so a group moves as
  /// one. The Transfers tab belongs to the app and stays.
  TabMove? _moveOf(String id) {
    final tabs = _tabs();
    final databases = widget.sessions.dbTabs;
    final byId = {for (final tab in tabs) _idOf(tab): tab};
    final dbById = {for (final tab in databases) _dbIdOf(tab): tab};
    if (!byId.containsKey(id) && !dbById.containsKey(id)) return null;
    final ids = <String>{id};
    var grew = true;
    while (grew) {
      grew = false;
      final sessions = {
        for (final i in ids)
          if (byId[i] != null) byId[i]!.session.id,
      };
      for (final tab in tabs) {
        if (sessions.contains(tab.session.id) && ids.add(_idOf(tab))) {
          grew = true;
        }
      }
      for (final i in ids.toList()) {
        for (final member in _groups.of(i)?.ids ?? const <String>[]) {
          if ((byId.containsKey(member) || dbById.containsKey(member)) &&
              ids.add(member)) {
            grew = true;
          }
        }
      }
    }
    final chosen = byId[id];
    // What the tabs that move take along: their titles, and a tag only when
    // every tab of it goes; a tab whose tag stays behind leaves it.
    final sessions = widget.sessions;
    final keyOf = _keyMap(tabs, databases, sessions.transfersTab);
    final moving = {for (final i in ids) ?keyOf[i]};
    final live = keyOf.values.toSet();
    final whole = {
      for (final tag in sessions.tags)
        if (() {
          final members = [
            for (final e in sessions.tabTags.entries)
              if (e.value == tag.id && live.contains(e.key)) e.key,
          ];
          return members.isNotEmpty && members.every(moving.contains);
        }())
          tag.id,
    };
    return TabMove(
      keys: moving.toList(),
      titles: {for (final key in moving) key: ?sessions.tabTitles[key]},
      tags: [
        for (final tag in sessions.tags)
          if (whole.contains(tag.id)) tag.copy(),
      ],
      tagged: {
        for (final e in sessions.tabTags.entries)
          if (moving.contains(e.key) && whole.contains(e.value)) e.key: e.value,
      },
      sessionIds: [
        for (final session in widget.sessions.sessions)
          if (ids.contains(
            _idOf((
              session: session,
              kind: TabKind.terminal,
              path: null,
              web: null,
            )),
          ))
            session.id,
      ],
      databases: [
        for (final tab in databases)
          if (ids.contains(_dbIdOf(tab))) tab,
      ],
      groups: [
        for (final group in {for (final i in ids) ?_groups.of(i)})
          group.copyOnly(ids),
      ],
      show: chosen != null
          ? (
              id: chosen.session.id,
              kind: chosen.kind,
              path: chosen.path,
              web: chosen.web,
              db: null,
            )
          : (
              id: null,
              kind: TabKind.terminal,
              path: null,
              web: null,
              db: dbById[id],
            ),
    );
  }

  /// Move to window: asks which window when there are others, then hands the
  /// tab, its shell and its group over, live.
  Future<void> _moveTabs(String id) async {
    final onMove = widget.onMove;
    if (onMove == null) return;
    final targets = widget.moveTargets?.call() ?? const <MoveTarget>[];
    MoveTarget? to;
    if (targets.isNotEmpty) {
      final picked = await showDialog<int>(
        context: context,
        builder: (context) => TuiDialog(
          title: 'Move to window',
          message: 'Move this tab to',
          actions: [
            TuiButton(
              label: 'Cancel',
              logName: 'Cancel',
              variant: TuiButtonVariant.ghost,
              onPressed: () => Navigator.pop(context),
            ),
          ],
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, target) in targets.indexed) ...[
                  TuiSheetOption(
                    label: target.name,
                    onTap: () => Navigator.pop(context, i),
                  ),
                  const TuiDivider(),
                ],
                TuiSheetOption(
                  label: 'New window',
                  onTap: () => Navigator.pop(context, -1),
                ),
              ],
            ),
          ),
        ),
      );
      if (picked == null || !mounted) return;
      to = picked < 0 ? null : targets[picked];
    }
    final move = _moveOf(id);
    if (move == null) return;
    appLog.add('action tab move window');
    await onMove(move, to);
  }

  /// Where a pane's New tab can open one: the Local shell, each WSL distro
  /// and each saved host, always as a new shell rather than back to one
  /// already open.
  Future<List<(String, VoidCallback)>> _newTabTargets() async {
    final open = widget.onDuplicate ?? widget.onOpenHost;
    final hosts = await widget.repository.load();
    final distros = widget.onOpenWsl == null
        ? const <String>[]
        : await wslDistros();
    return [
      if (widget.onOpenLocal != null)
        ('Local shell', () => unawaited(open(localHostId))),
      for (final distro in distros)
        (distro, () => unawaited(open(wslHost(distro).id))),
      for (final host in hosts) (host.label, () => unawaited(open(host.id))),
    ];
  }

  /// [session]'s saved host in its editor, as Home's card opens it; an open
  /// tab takes what was saved, as there.
  Future<void> _editHost(LiveSession session) async {
    final hosts = await widget.repository.load();
    final existing = hosts.where((h) => h.id == session.host.id).firstOrNull;
    if (!mounted) return;
    if (existing == null) {
      showToast(
        context,
        'That host is no longer saved',
        type: TuiToastType.warning,
      );
      return;
    }
    final saved = await Navigator.of(context).push<HostProfile>(
      MaterialPageRoute(
        builder: (_) => HostEditPage(
          repository: widget.repository,
          secrets: widget.secrets,
          existing: existing,
          notifyKeys: widget.sessions.notifyKeys,
          // Only where there is a connection to put a key on the host over:
          // Home's editor has none.
          installKey: session.isConnected && !isLocalHostId(existing.id)
              ? session.authorizeKey
              : null,
          testKey: session.testKeySignIn,
          agentSession: session,
        ),
      ),
    );
    if (saved != null) widget.sessions.updateHost(saved);
  }

  final _stripKey = GlobalKey<_TabStripState>();
  final _contentKey = GlobalKey();

  /// Every tab's stable key, by its id: what its order, tag and title are
  /// kept under.
  Map<String, String> _keyMap(
    List<TabRef> tabs,
    List<DbTab> databases,
    bool showTransfers,
  ) => uniqueKeys({
    for (final tab in tabs) _idOf(tab): _stableKey(tab),
    for (final tab in databases) _dbIdOf(tab): 'db:${tab.db.id}',
    if (showTransfers) _transfersId: 'transfers',
  });

  /// What the strip is given to show and change tags and titles with, over
  /// the tabs [keys] names.
  TabTagging _tagging(Map<String, String> keys) {
    final sessions = widget.sessions;
    List<String> keysOf(List<String> ids) => [for (final id in ids) ?keys[id]];
    return TabTagging(
      tags: sessions.tags,
      tagOf: {for (final e in keys.entries) e.key: ?sessions.tabTags[e.value]},
      titles: {
        for (final e in keys.entries) e.key: ?sessions.tabTitles[e.value],
      },
      onNewTag: (ids, name, color) => sessions.newTag(keysOf(ids), name, color),
      onSetTag: (ids, tag) => sessions.setTag(keysOf(ids), tag),
      onToggle: sessions.toggleTag,
      onRenameTag: sessions.renameTag,
      onColorTag: sessions.colorTag,
      onUngroup: sessions.ungroupTag,
      onCloseAll: (tagId, ids) => _closeTag(ids, keysOf(ids)),
      onRenameTab: (id, title) {
        final key = keys[id];
        if (key != null) sessions.setTabTitle(key, title);
      },
    );
  }

  /// Close all tabs in a tag: one question for the lot where Settings asks
  /// before closing or a shell in it runs something, then each tab goes the
  /// way its own ✕ sends it.
  Future<void> _closeTag(List<String> ids, List<String> keys) async {
    var running = false;
    for (final id in ids) {
      final tab = _tabs().where((tab) => _idOf(tab) == id).firstOrNull;
      if (tab != null &&
          tab.kind == TabKind.terminal &&
          tab.session.isConnected) {
        final now = await tab.session.foreground();
        if (!mounted) return;
        if (now != null && !now.shellInForeground) running = true;
      }
    }
    if (askBeforeClosing.value || running) {
      final ok = await showTuiConfirmDialog(
        context,
        title: 'close tabs',
        message: ids.length == 1
            ? 'Close this tab?'
            : 'Close ${ids.length} tabs?',
        detail: running ? 'The program running in a shell will end.' : null,
        confirmLabel: 'Close tabs',
        cancelLabel: 'Keep them',
      );
      if (!ok) return;
    }
    if (!mounted) return;
    appLog.add('action tab tag close all');
    for (final id in ids) {
      await _closeById(id);
      if (!mounted) return;
    }
    widget.sessions.forgetTabs(keys);
  }

  /// A tab's name that survives a restart, for the order it was dragged to:
  /// its shell's tmux name, which is saved with it, and what it shows.
  static String _stableKey(TabRef tab) {
    final name = tab.session.tmuxName;
    return switch (tab.kind) {
      TabKind.terminal => 't:$name',
      TabKind.chat => 'c:$name',
      TabKind.git => 'g:$name',
      TabKind.diff => 'd:$name:${tab.path}',
      TabKind.file => 'f:$name:${tab.path}',
      TabKind.web => 'w:$name:${tab.web!.url}',
    };
  }

  /// The title bar's band over a list down the side, where the strip would
  /// have been: the same colour and hairline, and a press on it moves the
  /// window.
  Widget _titleBand() {
    final p = TermulThemeData.of(context).palette;
    return ValueListenableBuilder(
      valueListenable: titleBar,
      builder: (context, measured, _) => Container(
        height: drawsWindowButtons ? windowButtonsHeight : measured.height,
        decoration: BoxDecoration(
          color: p.sidebar,
          border: Border(bottom: BorderSide(color: p.border)),
        ),
        child: const Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: dragWindow,
          child: SizedBox.expand(),
        ),
      ),
    );
  }

  /// [strip] at the side's width, with a handle on its inner edge that
  /// drags the width, kept with the window's tabs.
  Widget _sideStrip(Widget strip, TabPosition side) => _SideStrip(
    width: widget.sessions.sideWidth,
    right: side == TabPosition.right,
    onResized: widget.sessions.setSideWidth,
    child: strip,
  );
  final Map<String, GlobalKey> _menuKeys = {};

  /// [page] with its tab's menu on a desktop right-click: offered to the
  /// terminal's own menu, and opened here for a right-click nothing in the
  /// page took — a file-tree row, a grid row or a text field keeps its own,
  /// being deeper and so first to claim the click.
  Widget _withTabMenu(String id, Widget page) {
    final menu = TabMenu(
      items: () => _stripKey.currentState?.menus[id] ?? const [],
      actions: () => _stripKey.currentState?.actions[id],
      child: page,
    );
    return GestureDetector(
      // Keyed as the page is, so the two move together when a tab goes into
      // a group or out of one.
      key: _menuKeys.putIfAbsent(id, GlobalKey.new),
      behavior: HitTestBehavior.translucent,
      onSecondaryTapUp: rightClick((at) {
        final entries = menu.entries();
        if (entries.isNotEmpty) showActionsAt(context, at, entries);
      }),
      child: menu,
    );
  }

  /// Opens an HTML file: in a web tab where the system has a web view
  /// (Android, iOS and macOS), and in the machine's own browser, with a
  /// notice, where it has none (Linux and Windows).
  void Function(String path)? _onOpenHtml(TabRef tab) => hasWebView
      ? (path) => widget.sessions.openHtml(tab.session.id, path)
      : (path) =>
            unawaited(openHtmlOutside(context, tab.session.fileBrowser, path));

  Widget _pageFor(TabRef tab) => switch (tab.kind) {
    TabKind.terminal => TerminalPage(
      key: _pageKeys.putIfAbsent(_idOf(tab), GlobalKey.new),
      session: tab.session,
      secrets: widget.secrets,
      onOpenFile: (path, {line}) =>
          widget.sessions.openFile(tab.session.id, path, line: line),
      onOpenWeb: (url) => widget.sessions.openWeb(tab.session.id, url),
      onOpenHtml: _onOpenHtml(tab),
      onOpenChat: () => widget.sessions.openChat(tab.session.id),
      onOpenGit: () => widget.sessions.openGit(tab.session.id),
      onOpenDiff: (diff) => widget.sessions.openDiff(tab.session.id, diff),
      onSaveFileRoot: (root) => _saveFileRoot(tab.session.host.id, root),
    ),
    TabKind.file => FileEditorPage(
      key: _pageKeys.putIfAbsent(_idOf(tab), GlobalKey.new),
      browser: tab.session.fileBrowser,
      path: tab.path!,
      // Non-null tells the editor it is embedded rather than a route: leaving
      // it closes this tab instead of popping the whole shell.
      onClose: () => widget.sessions.closeFile(tab.session.id, tab.path!),
      // By host rather than session: a draft is for after the app was killed,
      // when the session it was typed in is long gone.
      draftKey: '${tab.session.host.id}:${tab.path}',
      onOpenWeb: (url) => widget.sessions.openWeb(tab.session.id, url),
      onOpenHtml: _onOpenHtml(tab),
      host: tab.session.fileTabHost,
      line:
          tab.session.id == widget.sessions.activeId &&
              tab.path == widget.sessions.activePath
          ? widget.sessions.activeLine
          : null,
    ),
    // Like a web tab: a chat brought back from an earlier run starts Claude
    // on the host the first time it shows, not as the app starts.
    TabKind.chat when !_shown.contains(_idOf(tab)) => const SizedBox.shrink(),
    TabKind.chat => ChatPage(
      key: _pageKeys.putIfAbsent(_idOf(tab), GlobalKey.new),
      session: tab.session,
      onOpenWeb: (url) => widget.sessions.openWeb(tab.session.id, url),
    ),
    // Like the chat: a git tab brought back from an earlier run asks the host
    // what it has the first time it shows, not as the app starts.
    TabKind.git when !_shown.contains(_idOf(tab)) => const SizedBox.shrink(),
    TabKind.git => GitPage(
      key: _pageKeys.putIfAbsent(_idOf(tab), GlobalKey.new),
      session: tab.session,
      onOpenDiff: (diff) => widget.sessions.openDiff(tab.session.id, diff),
    ),
    // What git printed, drawn side by side: see [GitDiffPage]. It is built as
    // soon as the tab is, because the command is the session's own and costs
    // one round trip.
    TabKind.diff => _diffPage(tab),
    TabKind.web when !_shown.contains(_idOf(tab)) => const SizedBox.shrink(),
    TabKind.web => WebPage(
      key: _pageKeys.putIfAbsent(_idOf(tab), GlobalKey.new),
      initialUrl: tab.web!.url,
      site: tab.web!.htmlPath == null
          ? null
          : () => HtmlSite.start(
              browser: tab.session.fileBrowser,
              htmlPath: tab.web!.htmlPath!,
            ),
      onChanged: (url, title) =>
          tab.session.updateWeb(tab.web!, url: url, title: title),
    ),
  };

  /// A diff's page. The diff is looked up by the key its tab carries, so the
  /// page and the strip cannot disagree about which it is.
  Widget _diffPage(TabRef tab) {
    final diff = tab.session.diffs
        .where((open) => open.key == tab.path)
        .firstOrNull;
    if (diff == null) return const SizedBox.shrink();
    return GitDiffPage(
      key: _pageKeys.putIfAbsent(_idOf(tab), GlobalKey.new),
      diff: diff,
      onClose: () => widget.sessions.closeDiff(tab.session.id, diff.key),
    );
  }

  /// Closes [tab], once its page says the changes not saved in its grid may
  /// go: closing it takes the page, and them, with it.
  Future<bool> _closeDatabase(DbTab tab) async {
    final page = _pageKeys[_dbIdOf(tab)]?.currentState;
    if (page is DbBrowserPageState && !await page.mayDrop()) return false;
    widget.sessions.closeDb(tab);
    return true;
  }

  /// Attach: a tmux session already running on [from]'s host, picked in
  /// the connect sheet and opened in a tab of its own — over a connection of
  /// its own, as every tab has, and over the same kind of transport [from]
  /// uses, so a local shell's tab does not reach for SSH.
  ///
  /// A tab of its own rather than this one's: the tab the user was in is
  /// still theirs, and one tab is one tmux session everywhere else in the
  /// app.
  Future<void> _attachTmux(LiveSession from) => openInSheet(
    context,
    widget.sessions,
    from.host,
    secrets: widget.secrets,
    transport: from.transport,
    pickTmux: true,
  );

  bool _closing = false;

  /// The id of the tab showing, null for the host list.
  String? _activeTabId() {
    final sessions = widget.sessions;
    if (sessions.transfersActive && sessions.transfersTab) return _transfersId;
    final db = sessions.activeDb;
    if (db != null && sessions.dbTabs.contains(db)) return _dbIdOf(db);
    final tab = _tabs()
        .where(
          (tab) =>
              tab.session.id == sessions.activeId &&
              tab.kind == sessions.activeKind &&
              tab.path == sessions.activePath &&
              tab.web == sessions.activeWeb,
        )
        .firstOrNull;
    return tab == null ? null : _idOf(tab);
  }

  /// Closes the smallest thing the user is in, as the close chord asks, one
  /// step: a page over the tabs, then the focused tmux pane, then the focused
  /// pane of a group, then the tab, then, with the host list showing, the
  /// window. Where the window's close is asked, it is [TabsShell.onCloseWindow]
  /// that asks. Settings' "Ask before closing" asks before each step.
  Future<void> closeSmallest() async {
    if (!mounted) return;
    final route = ModalRoute.of(context);
    // A page or a question over the tabs is what is in front: it goes first.
    if (route != null && !route.isCurrent) {
      await Navigator.of(context).maybePop();
      return;
    }
    if (_closing) return;
    _closing = true;
    try {
      await _closeStep();
    } finally {
      _closing = false;
    }
  }

  Future<void> _closeStep() async {
    final id = _activeTabId();
    if (id == null) {
      // Home is a place to be, not a thing to close: with tabs still open
      // the chord brings back the one shown last, and the window goes only
      // once none is left.
      if (widget.sessions.showRecentTab()) return;
      return widget.onCloseWindow?.call();
    }
    final always = askBeforeClosing.value;
    final tab = _tabs().where((tab) => _idOf(tab) == id).firstOrNull;
    final session = tab?.session;
    final tmux = tab?.kind == TabKind.terminal && session!.isConnected
        ? session.tmux
        : null;
    final focused = tmux?.focused;
    if (tmux != null && focused != null && tmux.panes.length > 1) {
      await closeTmuxPane(context, tmux, focused, always: always);
      return;
    }
    if (_groups.of(id) != null) {
      await _closePaneOf(id, always: always);
      return;
    }
    if (!await confirmCloseTab(context)) return;
    if (!mounted) return;
    await _closeById(id);
  }

  /// A tab, a database or the Transfers tab by its id, closed as its own
  /// close button does. False when the database's tab kept itself open.
  Future<bool> _closeById(String id) async {
    final tab = _tabs().where((tab) => _idOf(tab) == id).firstOrNull;
    if (tab != null) {
      _closeTab(tab);
      return true;
    }
    final db = widget.sessions.dbTabs
        .where((tab) => _dbIdOf(tab) == id)
        .firstOrNull;
    if (db != null) return _closeDatabase(db);
    if (id == _transfersId) widget.sessions.closeTransfers();
    return true;
  }

  /// Shows the tab or database [id], as a tap on its chip does.
  void _selectId(String id) {
    final tab = _tabs().where((tab) => _idOf(tab) == id).firstOrNull;
    if (tab != null) {
      widget.sessions.select(
        tab.session.id,
        kind: tab.kind,
        path: tab.path,
        web: tab.web,
      );
      return;
    }
    final db = widget.sessions.dbTabs
        .where((tab) => _dbIdOf(tab) == id)
        .firstOrNull;
    if (db != null) {
      widget.sessions.select(null, db: db);
    } else if (id == _transfersId) {
      widget.sessions.showTransfers(select: true);
    }
  }

  /// A tab's ✕ or Close tab: asks first when Settings says so.
  Future<void> _askThenCloseTab(TabRef tab) async {
    if (!await confirmCloseTab(context)) return;
    if (mounted) _closeTab(tab);
  }

  void _closeTab(TabRef tab) => switch (tab.kind) {
    TabKind.terminal => _closeShell(tab.session),
    TabKind.chat => widget.sessions.closeChat(tab.session.id),
    TabKind.git => widget.sessions.closeGit(tab.session.id),
    TabKind.diff => widget.sessions.closeDiff(tab.session.id, tab.path!),
    TabKind.file => widget.sessions.closeFile(tab.session.id, tab.path!),
    TabKind.web => widget.sessions.closeWeb(tab.session.id, tab.web!),
  };

  /// A group's × on one pane: that pane's tab closes, the rest of the group
  /// staying as it was (a group left with one tab is no group). Closing the
  /// tab, rather than only taking it out of the group, is what a pane's ×
  /// means everywhere else, and Take out of group stays for keeping the tab.
  /// Asked first when a shell in it is running something.
  ///
  /// The pane focused before it takes the focus, the one the group's own
  /// order puts beside it when none was. False when the user kept the pane.
  Future<bool> _closePaneOf(String id, {bool always = false}) async {
    final tab = _tabs().where((tab) => _idOf(tab) == id).firstOrNull;
    final next = _groups.of(id)?.recentExcept(id);
    if (tab != null && tab.kind == TabKind.terminal) {
      final now = tab.session.isConnected
          ? await tab.session.foreground()
          : null;
      if (!mounted) return false;
      if (!await confirmClosePane(
        context,
        running: now != null && !now.shellInForeground,
        always: always,
      )) {
        return false;
      }
    } else if (!await confirmClosePane(
      context,
      running: false,
      always: always,
    )) {
      return false;
    }
    if (!mounted) return false;
    final closed = await _closeById(id);
    if (closed && mounted && next != null) _selectId(next);
    return closed;
  }

  /// A shell tab's ✕. It ends the tab's tmux session, as it always has —
  /// except one Jeansh did not start, which it leaves running and says so
  /// (see [LiveSession.ownTmux]), and any one while Settings says closing a
  /// tmux tab keeps its session running.
  void _closeShell(LiveSession session) {
    final tmux = session.tmux != null;
    final foreign = tmux && !session.ownTmux;
    final kept = tmux && !foreign && closeKeepsTmux.value;
    final name = session.tmuxName;
    final host = session.host.displayName;
    widget.sessions.close(session.id);
    if (foreign) {
      showToast(
        context,
        'Left $name running on $host: Jeansh did not start it, so closing '
        'its tab does not end it.',
      );
    } else if (kept) {
      showToast(context, 'Left $name running on $host.');
    }
  }

  /// Lets a tab go and leaves its tmux session running on the host.
  Future<void> _detachTmux(LiveSession session) async {
    final name = session.tmuxName;
    final host = session.host.displayName;
    await widget.sessions.detach(session.id);
    if (!mounted) return;
    showToast(context, 'Detached from $name. It keeps running on $host.');
  }

  /// A database's tab. Its page connects when first built, and lets the
  /// connection go when the tab closes.
  Widget _databasePage(DbTab tab) => !_shown.contains(_dbIdOf(tab))
      ? const SizedBox.shrink()
      : DbBrowserPage(
          key: _pageKeys.putIfAbsent(_dbIdOf(tab), GlobalKey.new),
          db: tab.db,
          title: tab.title,
          open:
              widget.openDatabase ??
              (db, {required confirmHostKey, required onSignIn}) =>
                  DbSession.open(
                    db,
                    secrets: widget.secrets,
                    confirmHostKey: confirmHostKey,
                    onSignIn: onSignIn,
                  ),
        );

  @override
  Widget build(BuildContext context) {
    final tabs = _tabs();
    final databases = widget.sessions.dbTabs;
    final showTransfers = widget.sessions.transfersTab;
    final ids = [
      ...tabs.map(_idOf),
      ...databases.map(_dbIdOf),
      if (showTransfers) _transfersId,
    ];
    _pageKeys.removeWhere((id, _) => !ids.contains(id));
    _menuKeys.removeWhere((id, _) => !ids.contains(id));
    _groups.keepOnly(ids);
    final activeId = widget.sessions.activeId;
    final activeKind = widget.sessions.activeKind;
    final activePath = widget.sessions.activePath;
    final activeWeb = widget.sessions.activeWeb;
    final activeDb = widget.sessions.activeDb;
    // A database's tab comes after every session's, and the Transfers tab
    // after them all. A tab that no longer exists falls back to the host list
    // rather than an out-of-range index.
    final transfersIndex = tabs.length + databases.length + 1;
    final activeIndex = showTransfers && widget.sessions.transfersActive
        ? transfersIndex
        : activeDb != null && databases.contains(activeDb)
        ? tabs.length + 1 + databases.indexOf(activeDb)
        : tabs.indexWhere(
                (tab) =>
                    tab.session.id == activeId &&
                    tab.kind == activeKind &&
                    tab.path == activePath &&
                    tab.web == activeWeb,
              ) +
              1;
    final active = activeIndex == 0 ? null : ids[activeIndex - 1];

    // The tabs as the user dragged them, each named by what survives a
    // restart; two tabs with one name still keep an order apiece.
    final keys = _keyMap(tabs, databases, showTransfers);
    final order = applyTabOrder(
      ids,
      (id) => keys[id]!,
      widget.sessions.tabOrder,
    );

    // What the pages are laid out in: a tab on its own, or a group of them.
    final slots = _groups.slots(order);
    final showing = slots.indexWhere(
      (slot) => slot == active || slot is TabGroup && slot.ids.contains(active),
    );
    final group = showing < 0 ? null : slots[showing];
    if (group is TabGroup) group.noteFocus(active);

    _shown.removeWhere((id) => !ids.contains(id));
    // Every pane of a group is showing, not only the focused one.
    _shown.addAll(group is TabGroup ? group.ids : [?active]);
    if (activeIndex > 0 && activeIndex <= tabs.length) {
      final tab = tabs[activeIndex - 1];
      // A tab brought back from an earlier run connects the first time it
      // shows, in its sheet, as a new one does.
      if (tab.kind == TabKind.terminal && tab.session.takeAutoConnect()) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(
            connectInSheet(
              context,
              tab.session,
              secrets: widget.secrets,
              inTab: (url) => widget.sessions.openWeb(tab.session.id, url),
            ),
          );
        });
      }
    }

    final pages = <String, Widget>{
      for (final tab in tabs) _idOf(tab): _pageFor(tab),
      for (final tab in databases) _dbIdOf(tab): _databasePage(tab),
      if (showTransfers)
        _transfersId: TransfersPage(
          key: _pageKeys.putIfAbsent(_transfersId, GlobalKey.new),
        ),
    }.map((id, page) => MapEntry(id, _withTabMenu(id, page)));
    // What a tap on each tab's chip does, for a touch on its pane.
    final selects = <String, VoidCallback>{
      for (final tab in tabs)
        _idOf(tab): () => widget.sessions.select(
          tab.session.id,
          kind: tab.kind,
          path: tab.path,
          web: tab.web,
        ),
      for (final tab in databases)
        _dbIdOf(tab): () => widget.sessions.select(null, db: tab),
      _transfersId: () => widget.sessions.showTransfers(select: true),
    };

    Widget strip(TabPosition? side) => TabStrip(
      key: _stripKey,
      tabs: tabs,
      databases: databases,
      activeIndex: activeIndex,
      onSelect: widget.sessions.select,
      onSelectDatabase: (tab) => widget.sessions.select(null, db: tab),
      onClose: _askThenCloseTab,
      onClosePane: (id) async {
        await _closePaneOf(id);
      },
      onCloseGroup: (ids) async {
        if (!await confirmCloseTab(context)) return;
        for (final id in ids) {
          if (!mounted) return;
          await _closeById(id);
        }
      },
      onCloseDatabase: (tab) async {
        if (!await confirmCloseTab(context)) return;
        if (mounted) await _closeDatabase(tab);
      },
      showTransfers: showTransfers,
      onSelectTransfers: () => widget.sessions.showTransfers(select: true),
      onCloseTransfers: () async {
        if (!await confirmCloseTab(context)) return;
        widget.sessions.closeTransfers();
      },
      // The connect sheet, over the tab, as the terminal page's own
      // Try again opens it; a sign-in opens beside the tab.
      onReconnect: (session) => unawaited(_reconnectSession(session)),
      onReconnectAwait: _reconnectSession,
      // Another shell on the host, added at the end of the strip and
      // shown.
      onDuplicate: widget.onDuplicate ?? widget.onOpenHost,
      onDuplicateTab: widget.onDuplicateTab,
      onAttach: _attachTmux,
      onDetach: _detachTmux,
      onSplit: _splitIntoGroup,
      onNewTab: _newTabTargets,
      onEditHost: _editHost,
      groups: _groups,
      moveLabel: _moveLabel,
      onMove: widget.onMove == null ? null : (id) => unawaited(_moveTabs(id)),
      order: order,
      side: side,
      onReorder: (ids) =>
          widget.sessions.setTabOrder([for (final id in ids) keys[id]!]),
      tagging: _tagging(keys),
    );
    final content = KeyedSubtree(
      key: _contentKey,
      child: IndexedStack(
        index: showing + 1,
        children: [
          for (final (index, page) in [
            HostsPage(
              repository: widget.repository,
              secrets: widget.secrets,
              sessions: widget.sessions,
              onOpenHost: widget.onOpenHost,
              onOpenLocal: widget.onOpenLocal,
              onOpenWsl: widget.onOpenWsl,
              onResumeLocal: widget.onResumeLocal,
              onResumeWsl: widget.onResumeWsl,
            ),
            for (final slot in slots)
              slot is TabGroup
                  ? TabGroupView(
                      key: slot.key,
                      group: slot,
                      pages: pages,
                      focused: slot == group ? active : null,
                      onFocus: (id) => selects[id]?.call(),
                      groups: _groups,
                      onClosePane: (id) => unawaited(_closePaneOf(id)),
                    )
                  : pages[slot]!,
          ].indexed)
            // Every page stays in the tree so its terminal keeps
            // scroll, key bar and connection — but only the visible
            // one may hold focus. Without this the hidden terminals
            // still have focus nodes, and keystrokes land in whichever
            // one grabbed focus last: typed commands going to the
            // wrong host. Shown again, each page puts the focus back
            // on its own terminal, text or web view. Hidden, a page's
            // tickers stop too, and what it polls the host for by
            // them: a chat's progress line among them.
            TickerMode(
              enabled: index == showing + 1,
              child: ExcludeFocus(excluding: index != showing + 1, child: page),
            ),
        ],
      ),
    );
    final shell = Scaffold(
      body: SafeArea(
        bottom: false,
        child: ValueListenableBuilder(
          valueListenable: tabPosition,
          builder: (context, position, _) => LayoutBuilder(
            builder: (context, box) {
              // A phone-width window keeps the tabs on top.
              final side =
                  position == TabPosition.top ||
                      box.maxWidth < TabPositionSetting.narrowBelow
                  ? null
                  : position;
              if (side == null) {
                return Column(
                  children: [
                    strip(null),
                    Expanded(child: content),
                  ],
                );
              }
              return Column(
                children: [
                  // The strip's own place in the title bar is gone, so the
                  // band is drawn here: it moves the window, and leaves
                  // room for the Mac's buttons at the left and the others'
                  // at the right.
                  if (drawsInTitleBar) _titleBand(),
                  Expanded(
                    child: Row(
                      children: [
                        if (side == TabPosition.left)
                          _sideStrip(strip(side), side),
                        Expanded(child: content),
                        if (side == TabPosition.right)
                          _sideStrip(strip(side), side),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    // On a Mac the strip is the title bar, so it goes up into the band every
    // other page keeps clear of (see TitleBarSpace), and the pages under the
    // strip are clear of it already.
    return drawsInTitleBar
        ? MediaQuery.removePadding(
            context: context,
            removeTop: true,
            child: shell,
          )
        : shell;
  }
}

/// Public only so a test can lay the strip out without the pages under it.
@visibleForTesting
class TabStrip extends StatefulWidget {
  const TabStrip({
    super.key,
    required this.tabs,
    this.databases = const [],
    required this.activeIndex,
    required this.onSelect,
    this.onSelectDatabase,
    required this.onClose,
    this.onClosePane,
    this.onCloseGroup,
    this.onCloseDatabase,
    required this.onReconnect,
    required this.onDuplicate,
    this.onDuplicateTab,
    this.onAttach,
    this.onDetach,
    this.onSplit,
    this.onReconnectAwait,
    this.onNewTab,
    this.onEditHost,
    this.showTransfers = false,
    this.onSelectTransfers,
    this.onCloseTransfers,
    this.groups,
    this.moveLabel,
    this.onMove,
    this.order,
    this.onReorder,
    this.side,
    this.tagging,
  });

  /// The tab tags and titles, and how to change them. Null offers neither.
  final TabTagging? tagging;

  /// What a tab's Move to window says, or null where tabs cannot move.
  final String? moveLabel;

  /// Moves the tab named by id to another window: see `_moveTabs`.
  final void Function(String id)? onMove;

  final List<TabRef> tabs;

  /// Every tab's id in the order to draw them, as the user dragged them; null
  /// draws tabs, databases and Transfers as they come.
  final List<String>? order;

  /// A tab or group dragged to a new place: every id, in the new order. Null
  /// turns dragging off.
  final void Function(List<String> ids)? onReorder;

  /// Null draws the strip along the top; left or right draws it as a list
  /// down that side.
  final TabPosition? side;

  /// The tab groups, each drawn as one tab holding its tabs' chips. Null
  /// offers no grouping at all.
  final TabGroups? groups;

  /// The databases open in tabs of their own, after every session's tabs.
  final List<DbTab> databases;

  /// Whether the Transfers tab is on the strip, after all the others.
  final bool showTransfers;
  final VoidCallback? onSelectTransfers;
  final VoidCallback? onCloseTransfers;
  final int activeIndex;
  final void Function(int? id, {TabKind kind, String? path, WebTab? web})
  onSelect;
  final void Function(DbTab tab)? onSelectDatabase;
  final void Function(TabRef tab) onClose;

  /// Closes the pane of the tab or group member named by id, asking first
  /// when it runs something. Null closes none.
  final Future<void> Function(String id)? onClosePane;

  /// Closes every tab of a split, asking once. Null closes them one by one.
  final Future<void> Function(List<String> ids)? onCloseGroup;
  final void Function(DbTab tab)? onCloseDatabase;
  final void Function(LiveSession session) onReconnect;
  final void Function(String hostId) onDuplicate;

  /// Duplicate session on a shell tab, asked with the tab itself so what runs
  /// in it can run again. [onDuplicate] when not given.
  final Future<void> Function(LiveSession source)? onDuplicateTab;

  void _duplicate(LiveSession session) {
    final tab = onDuplicateTab;
    if (tab != null) {
      unawaited(tab(session));
    } else {
      onDuplicate(session.host.id);
    }
  }

  /// Opens a tmux session already running on the host, picked once
  /// connected, in a tab of its own. Null leaves Attach out of the menu,
  /// which a test that lays out the strip alone wants.
  final Future<void> Function(LiveSession from)? onAttach;

  /// Closes a tab and leaves its tmux session running. Null leaves Detach
  /// out of the menu.
  final Future<void> Function(LiveSession session)? onDetach;

  /// Another shell on [tab]'s host, put in a pane beside it: what a pane's
  /// Split does where there is no tmux to split. Null offers none.
  final Future<void> Function(TabRef tab, {required bool stacked})? onSplit;

  /// [onReconnect] that says whether the session was kept, for the split
  /// that reconnects first. Null leaves that item waiting.
  final Future<bool> Function(LiveSession session)? onReconnectAwait;

  /// Where a new tab can go, for a pane's New tab.
  final Future<List<(String, VoidCallback)>> Function()? onNewTab;

  /// Opens [session]'s saved host in its editor. Null, or a host that is
  /// not saved — the Local shell, WSL — offers none.
  final void Function(LiveSession session)? onEditHost;

  @override
  State<TabStrip> createState() => _TabStripState();
}

/// Names a tab for as long as it is open, whatever index it is at.
String _idOf(TabRef tab) =>
    '${tab.kind.name}:${tab.session.id}:${tab.path ?? tab.web?.id ?? ''}';

/// What [tab]'s chip on the strip says.
String _nameOf(TabRef tab) => switch (tab.kind) {
  // As a file tab reads: the host, then what the tab is.
  TabKind.chat => '${tab.session.fileTabHost} · Claude',
  TabKind.git => 'Git',
  // The diff's own name already says what it is: "main.dart · diff".
  TabKind.diff => tab.session.diffTabTitle(tab.path!),
  TabKind.file => tab.session.fileTabTitle(tab.path!),
  TabKind.web => tab.web!.title,
  TabKind.terminal => tab.session.title,
};

/// What the tab showing in [sessions] is called: how a window is named in the
/// list of windows a tab can move to.
String activeTabName(SessionManager sessions) {
  final db = sessions.activeDb;
  if (db != null) return sessions.tabTitles['db:${db.db.id}'] ?? db.title;
  if (sessions.transfersActive) {
    return sessions.tabTitles['transfers'] ?? 'Transfers';
  }
  final id = sessions.activeId;
  final session = id == null
      ? null
      : sessions.sessions.where((s) => s.id == id).firstOrNull;
  if (session == null) return 'Home';
  final tab = (
    session: session,
    kind: sessions.activeKind,
    path: sessions.activePath,
    web: sessions.activeWeb,
  );
  return sessions.tabTitles[_TabsShellState._stableKey(tab)] ?? _nameOf(tab);
}

/// The same, for a database's tab.
String _dbIdOf(DbTab tab) => 'database:${tab.id}';

/// The same, for the Transfers tab: there is only one.
const _transfersId = 'transfers';

class _TabStripState extends State<TabStrip> {
  /// Each tab's menu, by id, as this strip last drew it: a right-click inside
  /// the tab's page opens the same one (see [TabMenu]).
  final Map<String, List<(String, VoidCallback)>> menus = {};

  /// Each terminal tab's actions, by id, for its pane's own menu.
  final Map<String, TabActions> actions = {};

  /// What the pane chords do now: the showing tab's pane operations, as the
  /// last build drew them.
  ({VoidCallback? close, Map<PaneDirection, VoidCallback?> move}) Function()?
  _activeOps;

  /// One key per tab, so the selected one can be scrolled into view.
  final Map<String, GlobalKey> _keys = {};

  // Reordering by drag: the slot being dragged, where it would land (an index
  // into the slots, counted as they are now) and the pointer that started it.
  final Map<Object, GlobalKey> _slotKeys = {};
  final _scroll = ScrollController();
  final _scrollKey = GlobalKey();
  List<Object> _slotList = const [];

  /// Every slot in the order they sit in, tags' labels in and what a folded
  /// tag hides too; [_slotList] is what of it is drawn.
  List<Object> _fullList = const [];
  Object? _dragging;
  int? _dropAt;
  int? _pointer;
  Offset? _downAt;
  Timer? _armTimer;
  bool _armed = false;

  bool get _vertical => widget.side != null;
  String? _shown;

  /// What the selected tab was called when it was brought into view: a web
  /// page names its tab once it has loaded, and a longer name can push the
  /// close button off the strip's end.
  String? _shownName;

  @override
  void initState() {
    super.initState();
    titleBar.addListener(_onTitleBar);
    FocusManager.instance.addEarlyKeyEventHandler(_onPaneKey);
  }

  @override
  void dispose() {
    _armTimer?.cancel();
    _tappedTimer?.cancel();
    _scroll.dispose();
    titleBar.removeListener(_onTitleBar);
    FocusManager.instance.removeEarlyKeyEventHandler(_onPaneKey);
    super.dispose();
  }

  /// The Mac's buttons hiding in full screen, or coming back from it.
  void _onTitleBar() => setState(() {});

  @override
  void didUpdateWidget(covariant TabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    _revealActive();
  }

  // ---- Reordering. A mouse drags from a press and a small move; a finger
  // from a long press and then a move, as a long press is also what opens a
  // tab's menu, which then opens when the finger lifts without having moved.

  void _slotDown(Object slot, PointerDownEvent event) {
    if (widget.onReorder == null) return;
    // Whatever an earlier press left behind is dropped: a lost release must
    // not leave the next press ignored.
    _armTimer?.cancel();
    _dragging = null;
    _dropAt = null;
    if (event.kind == PointerDeviceKind.mouse &&
        event.buttons != kPrimaryMouseButton) {
      return;
    }
    _pointer = event.pointer;
    _downAt = event.position;
    _armed = event.kind == PointerDeviceKind.mouse;
    _armTimer?.cancel();
    if (!_armed) {
      _armTimer = Timer(kLongPressTimeout, () {
        _armed = true;
        HapticFeedback.selectionClick();
      });
    }
    _dragging = null;
    _dropAt = null;
    _pressed = slot;
  }

  Object? _pressed;

  void _slotMove(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    if (_dragging == null) {
      final moved = (event.position - _downAt!).distance;
      if (!_armed) {
        if (moved > kTouchSlop) _armTimer?.cancel();
        return;
      }
      if (moved <= (event.kind == PointerDeviceKind.mouse ? 8 : kTouchSlop)) {
        return;
      }
      setState(() => _dragging = _pressed);
    }
    _track(event.position);
  }

  /// Where along the strip [at] falls among the slots, and the edge scroll.
  void _track(Offset at) {
    final main = _vertical ? at.dy : at.dx;
    var drop = _slotList.length;
    for (final (i, slot) in _slotList.indexed) {
      final box = _slotKeys[slot]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached) continue;
      final start = box.localToGlobal(Offset.zero);
      final mid = _vertical
          ? start.dy + box.size.height / 2
          : start.dx + box.size.width / 2;
      if (main < mid) {
        drop = i;
        break;
      }
    }
    if (drop != _dropAt) setState(() => _dropAt = drop);
    // Near the strip's end the strip scrolls on, so a far tab can be reached.
    final view = _scrollKey.currentContext?.findRenderObject();
    if (view is RenderBox && _scroll.hasClients) {
      final origin = view.localToGlobal(Offset.zero);
      final from = _vertical ? origin.dy : origin.dx;
      final length = _vertical ? view.size.height : view.size.width;
      final nudge = main < from + 24
          ? -12.0
          : main > from + length - 24
          ? 12.0
          : 0.0;
      if (nudge != 0) {
        _scroll.jumpTo(
          (_scroll.offset + nudge).clamp(0.0, _scroll.position.maxScrollExtent),
        );
      }
    }
  }

  void _slotUp(PointerEvent event) {
    if (event.pointer != _pointer) return;
    _armTimer?.cancel();
    final slot = _dragging;
    final at = _dropAt;
    _pointer = null;
    _pressed = null;
    if (slot == null) return;
    final from = _slotList.indexOf(slot);
    setState(() {
      _dragging = null;
      _dropAt = null;
    });
    if (event is PointerCancelEvent || from < 0 || at == null) return;
    if (at == from || at == from + 1) return;
    appLog.add('action tab reorder');
    final tagging = widget.tagging;
    if (tagging == null) {
      widget.onReorder?.call(moveSlot(_slotList, from, at));
      return;
    }
    // Dropped among tags: where it lands says which tag a tab is in, and a
    // tag's label takes its tabs along.
    final full = _fullList;
    final drop = moveWithTags(
      full,
      full.indexOf(slot),
      at >= _slotList.length ? null : full.indexOf(_slotList[at]),
      _tagOfSlot,
    );
    if (slot is! TagLabel && drop.changed) {
      tagging.onSetTag(_idsOf(slot), drop.tag);
    }
    widget.onReorder?.call([
      for (final s in drop.full)
        if (s is TabGroup) ...s.ids else if (s is String) s,
    ]);
  }

  /// The tag the slot's tab, or its group's, is in.
  String? _tagOfSlot(Object slot) {
    final tagging = widget.tagging;
    if (tagging == null || slot is TagLabel) return null;
    if (slot is TabGroup) {
      for (final id in slot.ids) {
        final tag = tagging.tagOf[id];
        if (tag != null) return tag;
      }
      return null;
    }
    return tagging.tagOf[slot as String];
  }

  /// The tab ids a slot holds: a group's tabs, or the tab itself.
  List<String> _idsOf(Object slot) =>
      slot is TabGroup ? [...slot.ids] : [slot as String];

  /// [id] and the tabs grouped with it, which go in a tag together.
  List<String> _withGroup(String id) => [
    ...widget.groups?.of(id)?.ids ?? [id],
  ];

  /// What a tab is called on the strip: the title the user gave it, else its
  /// own name.
  String _nameFor(TabRef tab) =>
      widget.tagging?.titles[_idOf(tab)] ?? _nameOf(tab);

  /// The tab whose chip was tapped a moment ago, so a second tap on it is a
  /// double-click, which on a desktop asks for Rename tab…. Tracked here and
  /// not left to a double-tap recogniser, which would hold every single tap
  /// back to see whether another follows.
  String? _tappedId;
  Timer? _tappedTimer;

  void _tapChip(String id, VoidCallback select, String auto) {
    if (!isDesktop || widget.tagging == null) return select();
    if (_tappedId == id) {
      _tappedTimer?.cancel();
      _tappedId = null;
      appLog.add('action tab double click');
      unawaited(_renameTab(id, auto));
      return;
    }
    select();
    _tappedId = id;
    _tappedTimer?.cancel();
    _tappedTimer = Timer(kDoubleTapTimeout, () => _tappedId = null);
  }

  Future<void> _addToTag(String id) async {
    final tagging = widget.tagging;
    if (tagging == null) return;
    final ids = _withGroup(id);
    final pick = await showPickTagDialog(
      context,
      tagging.tags,
      except: tagging.tagOf[id],
    );
    if (pick == null || !mounted) return;
    if (pick.isNotEmpty) {
      widget.tagging?.onSetTag(ids, pick);
      return;
    }
    final made = await showTagDialog(
      context,
      title: 'New tag',
      confirm: 'Create',
      name: '',
      color: tagColors.first,
    );
    if (made == null || !mounted) return;
    widget.tagging?.onNewTag(ids, made.name, made.color);
  }

  Future<void> _renameTab(String id, String auto) async {
    final title = await showRenameTabDialog(
      context,
      widget.tagging?.titles[id] ?? '',
      auto,
    );
    if (title == null || !mounted) return;
    widget.tagging?.onRenameTab(id, title);
  }

  /// What a tab's menu offers towards tags and its title.
  List<(String, VoidCallback)> _tagMenu(String id, String auto) {
    final tagging = widget.tagging;
    if (tagging == null) return const [];
    return [
      ('Add to tag…', () => unawaited(_addToTag(id))),
      if (tagging.tagOf[id] != null)
        ('Remove from tag', () => tagging.onSetTag(_withGroup(id), null)),
      ('Rename tab…', () => unawaited(_renameTab(id, auto))),
    ];
  }

  /// A tag label's menu.
  List<(String, VoidCallback)> _tagLabelMenu(TabTag tag) {
    final tagging = widget.tagging!;
    return [
      (
        'Rename tag…',
        () async {
          final r = await showTagDialog(
            context,
            title: 'Rename tag',
            confirm: 'Rename',
            name: tag.name,
          );
          if (r != null && mounted) tagging.onRenameTag(tag.id, r.name);
        },
      ),
      (
        'Colour…',
        () async {
          final r = await showTagDialog(
            context,
            title: 'Tag colour',
            confirm: 'Colour',
            color: tag.color,
          );
          if (r != null && mounted) tagging.onColorTag(tag.id, r.color);
        },
      ),
      ('Ungroup', () => tagging.onUngroup(tag.id)),
      (
        'Close all tabs in tag',
        () => unawaited(
          tagging.onCloseAll(tag.id, [
            for (final slot in _fullList)
              if (slot is! TagLabel && _tagOfSlot(slot) == tag.id)
                ..._idsOf(slot),
          ]),
        ),
      ),
    ];
  }

  /// [child], the slot's chip or group, taking a drag and drawing where it
  /// would drop: a hairline in the accent, before the slot it lands ahead of.
  Widget _draggable(Object slot, int index, Widget child, int count) {
    final p = TermulThemeData.of(context).palette;
    final before = _dragging != null && _dropAt == index;
    final after = _dragging != null && _dropAt == count && index == count - 1;
    BorderSide mark(bool on) =>
        on ? BorderSide(color: p.accent, width: 2) : BorderSide.none;
    return Listener(
      key: _slotKeys.putIfAbsent(slot, GlobalKey.new),
      onPointerDown: (e) => _slotDown(slot, e),
      onPointerMove: _slotMove,
      onPointerUp: _slotUp,
      onPointerCancel: _slotUp,
      child: Opacity(
        opacity: _dragging == slot ? 0.4 : 1,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            border: _vertical
                ? Border(top: mark(before), bottom: mark(after))
                : Border(left: mark(before), right: mark(after)),
          ),
          child: child,
        ),
      ),
    );
  }

  /// The strip scrolls, so selecting a tab has to bring it into view.
  /// Otherwise a notification tap selects a tab that is off the right-hand
  /// edge, and from the strip nothing appears to have happened.
  void _revealActive() {
    final ids = [
      ...widget.tabs.map(_idOf),
      ...widget.databases.map(_dbIdOf),
      if (widget.showTransfers) _transfersId,
    ];
    final names = [
      ...widget.tabs.map(_nameFor),
      ...widget.databases.map(
        (tab) => widget.tagging?.titles[_dbIdOf(tab)] ?? tab.title,
      ),
      if (widget.showTransfers)
        widget.tagging?.titles[_transfersId] ?? 'Transfers',
    ];
    final index = widget.activeIndex - 1;
    if (index < 0 || index >= ids.length) {
      _shown = null;
      _shownName = null;
      return;
    }

    final id = ids[index];
    final name = names[index];
    if (id == _shown && name == _shownName) return;
    _shown = id;
    _shownName = name;

    // After the frame: a tab opened in this same build has no context to
    // scroll to yet.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _keys[id]?.currentContext;
      if (target == null) return;
      Scrollable.ensureVisible(
        target,
        alignment: 0.5,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  /// Runs a pane command from a tab's menu, and says so when tmux turns it
  /// down — on a phone, most often because there is no room for another pane.
  /// Reconnects [tab]'s session through the connect sheet and, once it is up
  /// with tmux, splits it. With no connection, or no tmux after all, it says
  /// so and does nothing else: never a new session in a group.
  Future<void> _reconnectThenSplit(TabRef tab, bool stacked) async {
    final session = tab.session;
    void say(String why, String log) {
      appLog.add('split after reconnect: $log');
      if (mounted) {
        showToast(
          context,
          'Not split: $why',
          type: TuiToastType.error,
          logAs: 'split not done',
        );
      }
    }

    final kept = await widget.onReconnectAwait!(session);
    if (!mounted) return;
    appLog.add('split after reconnect: reconnect kept=$kept');
    // Read now, not before: the tmux session is made by the reconnect.
    final tmux = session.isConnected ? session.tmux : null;
    if (tmux == null) {
      say(
        !kept
            ? 'the tab did not reconnect.'
            : session.connecting
            ? 'the tab is still connecting.'
            : 'tmux is not running in this tab.',
        'no tmux',
      );
      return;
    }
    // tmux has not listed its panes the moment it attaches.
    if (!await tmux.waitForPane()) {
      say('tmux did not show its panes.', 'no pane');
      return;
    }
    if (!mounted) return;
    appLog.add('split after reconnect: splitting');
    await _tmux(() => tmux.split(sideBySide: !stacked));
  }

  Future<void> _tmux(Future<void> Function() command) async {
    try {
      await command();
    } on TmuxException catch (error) {
      if (!mounted) return;
      showToast(context, 'tmux: $error', type: TuiToastType.error);
    }
  }

  /// What closing and moving a pane do for the tab or group member [id], as
  /// the menus and the pane chords share them. A tab holding several tmux
  /// panes acts on its focused tmux pane; otherwise a pane of a group acts as
  /// a pane of the group. Without another pane to act on, nothing: [close]
  /// is null and [move] empty, so the tab's own close stays the way out.
  ({VoidCallback? close, Map<PaneDirection, VoidCallback?> move}) _paneOps(
    String id, {
    TabRef? tab,
  }) {
    final session = tab?.session;
    final tmux = tab?.kind == TabKind.terminal && session!.isConnected
        ? session.tmux
        : null;
    final focused = tmux?.focused;
    if (tmux != null && focused != null && tmux.panes.length > 1) {
      return (
        close: () => unawaited(closeTmuxPane(context, tmux, focused)),
        move: {
          for (final direction in PaneDirection.values)
            direction: tmux.paneToward(focused, direction) == null
                ? null
                : () => unawaited(
                    runPaneCommand(context, () => tmux.movePane(direction)),
                  ),
        },
      );
    }
    final groups = widget.groups;
    if (groups != null && groups.of(id) != null && widget.onClosePane != null) {
      return (
        close: () => unawaited(widget.onClosePane!(id)),
        move: {
          for (final direction in PaneDirection.values)
            direction: groups.canMove(id, direction)
                ? () => groups.move(id, direction)
                : null,
        },
      );
    }
    return (close: null, move: const {});
  }

  /// The pane entries of a long-press menu: Close pane, and a Move in each
  /// direction, greyed where there is nowhere to go. Nothing when the tab
  /// has no other pane.
  List<(String, VoidCallback)> _paneMenu(
    ({VoidCallback? close, Map<PaneDirection, VoidCallback?> move}) ops,
  ) {
    final close = ops.close;
    if (close == null) return const [];
    return [
      ('Close pane', close),
      for (final (label, direction) in [
        ('Move pane left', PaneDirection.left),
        ('Move pane right', PaneDirection.right),
        ('Move pane up', PaneDirection.up),
        ('Move pane down', PaneDirection.down),
      ])
        (label, ops.move[direction] ?? disabledAction),
    ];
  }

  /// The pane chords (see [paneChord]): the focused pane closes or moves, as
  /// from its menu. Taken only where there is another pane to act on, so a
  /// lone terminal still gets every key it gets today.
  KeyEventResult _onPaneKey(KeyEvent event) {
    // Locked: the app's chords do nothing; lockKeyGuard takes the key.
    if (appLock.locked) return KeyEventResult.ignored;
    // The release of a key taken on its press is taken too, even once the
    // pane it acted on has gone: the terminal below must not see half of it.
    if (event is KeyUpEvent) {
      return _taken.remove(event.logicalKey)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    final keys = HardwareKeyboard.instance;
    final direction = paneChord(
      event.logicalKey,
      control: keys.isControlPressed,
      shift: keys.isShiftPressed,
      alt: keys.isAltPressed,
      meta: keys.isMetaPressed,
      platform: defaultTargetPlatform,
    );
    // Asked afresh: tmux moves its panes without this strip being drawn
    // again, and what could move last build is not what can move now.
    final ops = _activeOps?.call();
    if (direction == null || ops == null || ops.close == null) {
      return KeyEventResult.ignored;
    }
    _taken.add(event.logicalKey);
    if (event is KeyDownEvent) {
      appLog.add('action pane move key');
      ops.move[direction]?.call();
    }
    return KeyEventResult.handled;
  }

  /// The keys whose press a pane chord took, until they are let go.
  final Set<LogicalKeyboardKey> _taken = {};

  /// What a long press on a shell's tab offers. The pane entries act on the
  /// focused pane, and are there only while tmux is: a plain shell has no
  /// panes to split. An ended shell's close button has become Reconnect, so
  /// closing it is offered here instead.
  List<(String, VoidCallback)> _menuFor(TabRef tab) {
    final session = tab.session;
    final tmux = session.isConnected ? session.tmux : null;
    return [
      ('Duplicate session', () => widget._duplicate(session)),
      // The pane's right-click has it on a desktop; this is the way in on
      // touch, where the host's editor is the only place to set up a key.
      if (widget.onEditHost != null && !isLocalHostId(session.host.id))
        ('Edit session…', () => widget.onEditHost!(session)),
      if (tmux != null && widget.onAttach != null)
        ('Attach to a session…', () => unawaited(widget.onAttach!(session))),
      // Only where there is a tmux session to leave behind: a plain shell
      // detached from is a shell killed.
      if (tmux != null && widget.onDetach != null)
        ('Detach', () => unawaited(widget.onDetach!(session))),
      if (tmux != null && widget.onDetach != null)
        ('Close and keep running', () => unawaited(widget.onDetach!(session))),
      if (session.ended) ('Close tab', () => widget.onClose(tab)),
      if (tmux != null) ...[
        ('Split right', () => _tmux(() => tmux.split(sideBySide: true))),
        ('Split down', () => _tmux(() => tmux.split(sideBySide: false))),
        // Not on a session somebody made by hand, which the app never sets
        // recording, nor where there is no file browser to read one through:
        // this machine's own shells, which keep none.
        if (tmux.record != null && session.canBrowseFiles)
          ('Pane record', () => _openRecord(session, tmux)),
      ],
    ];
  }

  /// The same as [_menuFor] and [_groupMenu], one action at a time, for a
  /// pane's right-click menu, with what it has besides: a new tab, a split
  /// where there is no tmux, swapping panes, the host's editor, restarting.
  TabActions _actionsFor(
    TabRef tab,
    String id,
    List<Object> slots,
    Map<String, String> names,
    Map<String, VoidCallback> selects,
    ({VoidCallback? close, Map<PaneDirection, VoidCallback?> move}) ops,
  ) {
    final session = tab.session;
    final tmux = session.isConnected ? session.tmux : null;
    final groups = widget.groups;
    final grouped = groups?.of(id) != null;
    // A tab that runs in tmux splits through tmux and nothing else. While its
    // connection is down or coming back there is no tmux to ask, and that is
    // no reason to open a new session in a group beside a dead one: the item
    // waits, with the reason on it. Only a shell with no tmux at all (the
    // host's switch off) splits by opening another session.
    final tmuxTab = session.host.useTmux;
    final waiting = tmuxTab && !session.isConnected;
    // Down and not coming back by itself, the item reconnects the tab and
    // then splits it; coming back, it waits.
    final canReconnect =
        waiting && !session.connecting && widget.onReconnectAwait != null;
    VoidCallback? split(bool stacked) => waiting
        ? (canReconnect
              ? () => unawaited(_reconnectThenSplit(tab, stacked))
              : null)
        : tmux != null
        ? () => _tmux(() => tmux.split(sideBySide: !stacked))
        : widget.onSplit == null || groups == null
        ? null
        : () => unawaited(widget.onSplit!(tab, stacked: stacked));
    return TabActions(
      newTab: widget.onNewTab,
      splitSideBySide: split(false),
      splitStacked: split(true),
      splitWait: waiting && !canReconnect ? 'connecting' : null,
      splitReconnect: canReconnect,
      splitInGroup: !waiting && tmux == null,
      groupWith: groups != null && slots.length > 1
          ? () => _groupWith(id, slots, names, selects)
          : null,
      takeOutOfGroup: grouped ? () => groups!.leave(id) : null,
      moveLabel: widget.moveLabel,
      moveToWindow: widget.onMove == null ? null : () => widget.onMove!(id),
      swap: grouped ? () => groups!.swap(id) : null,
      closePane: ops.close,
      move: ops.move,
      addToTag: widget.tagging == null ? null : () => unawaited(_addToTag(id)),
      removeFromTag: widget.tagging?.tagOf[id] == null
          ? null
          : () => widget.tagging!.onSetTag(_withGroup(id), null),
      renameTab: widget.tagging == null
          ? null
          : () => unawaited(_renameTab(id, _nameOf(tab))),
      editSession: widget.onEditHost == null || isLocalHostId(session.host.id)
          ? null
          : () => widget.onEditHost!(session),
      close: () => widget.onClose(tab),
      restart: session.ended ? () => widget.onReconnect(session) : null,
      duplicate: () => widget._duplicate(session),
      detach: tmux != null && widget.onDetach != null
          ? () => unawaited(widget.onDetach!(session))
          : null,
      closeKeepRunning: tmux != null && widget.onDetach != null
          ? () => unawaited(widget.onDetach!(session))
          : null,
      attach: tmux != null && widget.onAttach != null
          ? () => unawaited(widget.onAttach!(session))
          : null,
      record: tmux != null && tmux.record != null && session.canBrowseFiles
          ? () => _openRecord(session, tmux)
          : null,
    );
  }

  /// Opens the focused pane's record, as the host has kept it.
  Future<void> _openRecord(LiveSession session, TmuxSession tmux) async {
    final pane = tmux.focused;
    final name = pane == null ? null : await tmux.recordName(pane);
    if (!mounted) return;
    if (pane == null || name == null) {
      showToast(
        context,
        'tmux did not say which pane this is.',
        type: TuiToastType.error,
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PaneRecordPage(
          reader: PaneRecordReader(
            session.fileBrowser,
            session: session.tmuxName,
            name: name,
          ),
          columns: pane.cells.width,
          rows: pane.cells.height,
        ),
      ),
    );
  }

  /// What a long press on any tab offers towards grouping: putting it in a
  /// pane beside another tab, or group, and taking it out of its own.
  List<(String, VoidCallback)> _groupMenu(
    String id,
    List<Object> slots,
    Map<String, String> names,
    Map<String, VoidCallback> selects,
  ) {
    final groups = widget.groups;
    if (groups == null) return const [];
    return [
      if (slots.length > 1)
        ('Group with…', () => _groupWith(id, slots, names, selects)),
      if (groups.of(id) case final group?) ...[
        (group.stacked ? 'Side by side' : 'Stacked', () => groups.flip(group)),
        ('Ungroup', () => groups.ungroup(group)),
        ('Take out of group', () => groups.leave(id)),
      ],
    ];
  }

  /// Move to window, for the tab [id], where tabs can move.
  List<(String, VoidCallback)> _moveMenu(String id) {
    final label = widget.moveLabel;
    final move = widget.onMove;
    if (label == null || move == null) return const [];
    return [(label, () => move(id))];
  }

  /// Asks which tab, or group, [id] goes beside, and shows it there.
  Future<void> _groupWith(
    String id,
    List<Object> slots,
    Map<String, String> names,
    Map<String, VoidCallback> selects,
  ) async {
    final groups = widget.groups!;
    final own = groups.of(id);
    final target = await showDialog<String>(
      context: context,
      builder: (context) {
        return TuiDialog(
          title: 'Tab group',
          message: 'Group ${names[id]} with',
          actions: [
            TuiButton(
              label: 'Cancel',
              logName: 'Cancel',
              variant: TuiButtonVariant.ghost,
              onPressed: () => Navigator.pop(context),
            ),
          ],
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final slot in slots)
                  if (slot != id && slot != own) ...[
                    // termul's choice row.
                    TuiSheetOption(
                      label: slot is TabGroup
                          ? slot.ids.map((id) => names[id]).join(' + ')
                          : names[slot]!,
                      onTap: () => Navigator.pop(
                        context,
                        slot is TabGroup ? slot.ids.first : slot as String,
                      ),
                    ),
                    const TuiDivider(),
                  ],
              ],
            ),
          ),
        );
      },
    );
    if (target == null || !mounted) return;
    groups.join(id, target);
    selects[id]?.call();
  }

  /// A tag's label on the strip: its name in its colour, a tap folding and
  /// unfolding its tabs.
  Widget _tagLabel(TagLabel label) {
    final tagging = widget.tagging!;
    final tag = tagging.tags.firstWhere((t) => t.id == label.tagId);
    return _TagChip(
      tag: tag,
      onTap: () => tagging.onToggle(tag.id),
      menu: _tagLabelMenu(tag),
    );
  }

  /// [chip], a tab's or a group's, with a line of its tag's colour along the
  /// edge that is clear of the one marking the tab in front.
  Widget _tagged(Object slot, Widget chip) {
    final tagId = _tagOfSlot(slot);
    final tagging = widget.tagging;
    if (tagId == null || tagging == null) return chip;
    final tag = tagging.tags.where((t) => t.id == tagId).firstOrNull;
    if (tag == null) return chip;
    final color = tagColor(TermulThemeData.of(context).palette, tag.color);
    final line = BorderSide(color: color, width: 2);
    final right = widget.side == TabPosition.right;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: _vertical
            ? Border(
                left: right ? line : BorderSide.none,
                right: right ? BorderSide.none : line,
              )
            : Border(top: line),
      ),
      child: chip,
    );
  }

  /// A group on the strip: its button, then its tabs' own chips in pane
  /// order, in one outline, lit while the group is showing.
  Widget _groupChip(
    TabGroup group,
    Map<String, Widget> chips,
    Map<String, VoidCallback> selects,
    String? active,
  ) {
    final groups = widget.groups!;
    // termul's split chip: one entry, each pane's part inside it. A tap on a
    // part shows the split on that pane; the × at the end closes them all.
    return Builder(
      builder: (context) => TuiTabGroupChip(
        stacked: group.stacked,
        active: group.ids.contains(active),
        axis: _vertical ? Axis.vertical : Axis.horizontal,
        compact: _StripAxis.of(context)?.iconsOnly ?? false,
        onActivate: () => selects[group.focused ?? group.ids.first]?.call(),
        onFlip: () => groups.flip(group),
        onUngroup: () => groups.ungroup(group),
        onClose: () => unawaited(_closeGroup(group)),
        children: [for (final id in group.ids) chips[id]!],
      ),
    );
  }

  /// A split's ×: every pane's tab closes, after one question when Settings
  /// asks before closing. Without the shell's own handler, one by one.
  Future<void> _closeGroup(TabGroup group) async {
    final ids = [...group.ids];
    final close = widget.onCloseGroup;
    if (close != null) {
      await close(ids);
      return;
    }
    for (final tab in [...widget.tabs]) {
      if (ids.contains(_idOf(tab))) widget.onClose(tab);
    }
    for (final tab in [...widget.databases]) {
      if (ids.contains(_dbIdOf(tab))) widget.onCloseDatabase?.call(tab);
    }
    if (ids.contains(_transfersId)) widget.onCloseTransfers?.call();
  }

  /// Below this width the side list shows icons alone.
  static const double _iconsBelow = 110;

  /// The strip as a list down a side of the window: the same chips, one to a
  /// row, in termul's sidebar colour with a hairline on the content's side.
  Widget _sideList(
    TermulPalette p,
    List<Widget> strip,
    bool single,
    String? active,
  ) {
    final right = widget.side == TabPosition.right;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.sidebar,
        border: Border(
          left: right ? BorderSide(color: p.border) : BorderSide.none,
          right: right ? BorderSide.none : BorderSide(color: p.border),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final icons = box.maxWidth < _iconsBelow;
          return _StripAxis(
            vertical: true,
            iconsOnly: icons,
            right: right,
            child: _StripRoom(
              width: box.maxWidth,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _TabChip(
                    icon: Icons.home_outlined,
                    label: icons ? null : 'Home',
                    tooltip: 'Home',
                    selected: widget.activeIndex == 0,
                    onTap: () => widget.onSelect(null),
                  ),
                  // The tabs, then New tab right after the last one, as a
                  // browser's vertical tabs have it. A list longer than the
                  // column scrolls under it, and the row stays at the foot
                  // of the list.
                  Expanded(
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Flexible(
                            child: SingleChildScrollView(
                              key: _scrollKey,
                              controller: _scroll,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: strip,
                              ),
                            ),
                          ),
                          _NewTabRow(
                            iconsOnly: icons,
                            onTap: () => widget.onSelect(null),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Report a bug has the foot of the column to itself.
                  Container(
                    height: _TabChip._height + 1,
                    alignment: right
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    decoration: BoxDecoration(
                      border: Border(top: BorderSide(color: p.border)),
                    ),
                    // Its label slides out over the page beside a column too
                    // narrow for it, so the icon keeps its place.
                    child: OverflowBox(
                      alignment: right
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      minWidth: 0,
                      maxWidth: 200,
                      child: UnconstrainedBox(
                        alignment: right
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: _BugButton(reverse: right),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Below this the strip is too narrow to let the new-tab button wander:
  /// Material's compact breakpoint, which is every phone in portrait.
  static const double _wideStrip = 600;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final tabs = widget.tabs;
    final databases = widget.databases;
    final ids = [
      ...tabs.map(_idOf),
      ...databases.map(_dbIdOf),
      if (widget.showTransfers) _transfersId,
    ];
    _keys.removeWhere((id, _) => !ids.contains(id));
    final active = widget.activeIndex > 0 && widget.activeIndex <= ids.length
        ? ids[widget.activeIndex - 1]
        : null;
    final shown = widget.order ?? ids;
    final List<Object> slots = widget.groups?.slots(shown) ?? shown;
    // Tags gather their tabs behind a label, and a folded one shows nothing
    // but the label and the tab in front.
    final tagging = widget.tagging;
    final activeSlot = slots
        .where(
          (slot) =>
              slot == active || slot is TabGroup && slot.ids.contains(active),
        )
        .firstOrNull;
    final full = tagging == null ? slots : clusterByTag(slots, _tagOfSlot);
    final visible = tagging == null
        ? slots
        : visibleSlots(
            full,
            collapsed: (tag) =>
                tagging.tags.any((t) => t.id == tag && t.collapsed),
            tagOfSlot: _tagOfSlot,
            shown: activeSlot,
          );
    _fullList = full;
    _slotList = visible;
    _slotKeys.removeWhere((slot, _) => !visible.contains(slot));

    // A lone tab takes the whole strip, the way Terminus lays it out: there
    // is nothing to scroll to or to make room for, so capping it would only
    // cut short the one name on the strip.
    final single =
        ids.length == 1 && (tagging == null || tagging.tagOf.isEmpty);

    // + and then the bug button, both at the strip's left, as one unit.
    final addTab = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _AddTab(onTap: () => widget.onSelect(null)),
        const _BugButton(),
      ],
    );

    // Each tab's chip, name and tap, by id: a group gathers its tabs' chips
    // into one, and its menu asks for their names.
    final chips = <String, Widget>{};
    final names = <String, String>{};
    final selects = <String, VoidCallback>{};
    List<(String, VoidCallback)> grouping(String id) =>
        _groupMenu(id, slots, names, selects);
    menus.clear();
    actions.clear();
    _activeOps = null;

    for (final tab in tabs) {
      final id = _idOf(tab);
      final ops = _paneOps(id, tab: tab);
      if (id == active) _activeOps = () => _paneOps(id, tab: tab);
      final auto = _nameOf(tab);
      final name = names[id] = _nameFor(tab);
      final select = selects[id] = () => widget.onSelect(
        tab.session.id,
        kind: tab.kind,
        path: tab.path,
        web: tab.web,
      );
      chips[id] = _TabChip(
        key: _keys.putIfAbsent(id, GlobalKey.new),
        split: widget.groups?.of(id) != null,
        icon: switch (tab.kind) {
          TabKind.chat => Icons.forum_outlined,
          TabKind.git => Icons.account_tree_outlined,
          TabKind.diff => Icons.difference_outlined,
          TabKind.file => Icons.description_outlined,
          TabKind.web => Icons.public,
          // tmux, said quietly: the same chip, split.
          TabKind.terminal when tab.session.tmux != null =>
            Icons.vertical_split_outlined,
          TabKind.terminal => Icons.terminal,
        },
        label: name,
        cutFirst:
            (tab.kind == TabKind.file ||
                    tab.kind == TabKind.chat ||
                    tab.kind == TabKind.diff) &&
                tagging?.titles[id] == null
            ? tab.session.fileTabHost
            : null,
        selected: id == active,
        connected: tab.kind == TabKind.terminal && tab.session.isConnected,
        expand: single,
        onTap: () => _tapChip(id, select, auto),
        onClose: () => widget.onClose(tab),
        // A chat tab too: its messages wait for the connection, and with only
        // the chat showing there would be no way to bring it back.
        onReconnect:
            (tab.kind == TabKind.terminal || tab.kind == TabKind.chat) &&
                tab.session.ended
            ? () => widget.onReconnect(tab.session)
            : null,
        menu: menus[id] = [
          if (tab.kind == TabKind.terminal) ..._menuFor(tab),
          // The chat's close button has become Reconnect: closing it is
          // offered here instead, as for a shell.
          if (tab.kind == TabKind.chat && tab.session.ended)
            ('Close tab', () => widget.onClose(tab)),
          ..._paneMenu(ops),
          ...grouping(id),
          ..._tagMenu(id, auto),
          ..._moveMenu(id),
        ],
      );
      if (tab.kind == TabKind.terminal) {
        actions[id] = _actionsFor(tab, id, slots, names, selects, ops);
      }
    }
    for (final tab in databases) {
      final id = _dbIdOf(tab);
      final dbOps = _paneOps(id);
      if (id == active) _activeOps = () => _paneOps(id);
      final dbName = names[id] = tagging?.titles[id] ?? tab.title;
      final select = selects[id] = () => widget.onSelectDatabase?.call(tab);
      chips[id] = _TabChip(
        key: _keys.putIfAbsent(id, GlobalKey.new),
        split: widget.groups?.of(id) != null,
        icon: Icons.storage,
        mark: _envMarked(
          tab.db.safety.env.color,
          'tab-env-${tab.id}',
          DbBadge(tab.db.kind, size: _TabChip._iconSize),
        ),
        label: dbName,
        selected: id == active,
        expand: single,
        onTap: () => _tapChip(id, select, tab.title),
        onClose: () => widget.onCloseDatabase?.call(tab),
        menu: menus[id] = [
          ..._paneMenu(dbOps),
          ...grouping(id),
          ..._tagMenu(id, tab.title),
          ..._moveMenu(id),
        ],
      );
    }
    if (widget.showTransfers) {
      final transfersName = names[_transfersId] =
          tagging?.titles[_transfersId] ?? 'Transfers';
      final transfersOps = _paneOps(_transfersId);
      if (_transfersId == active) _activeOps = () => _paneOps(_transfersId);
      final menu = menus[_transfersId] = [
        ..._paneMenu(transfersOps),
        ...grouping(_transfersId),
        ..._tagMenu(_transfersId, 'Transfers'),
      ];
      final select = selects[_transfersId] = () =>
          widget.onSelectTransfers?.call();
      // Only this chip follows the transfers, lit while one is on its way
      // as a live shell's is; the strip is built again only as tabs change.
      chips[_transfersId] = ListenableBuilder(
        key: _keys.putIfAbsent(_transfersId, GlobalKey.new),
        listenable: transfers,
        builder: (context, _) => _TabChip(
          split: widget.groups?.of(_transfersId) != null,
          icon: Icons.swap_vert,
          label: transfersName,
          selected: _transfersId == active,
          connected: transfers.anyRunning,
          expand: single,
          onTap: () => _tapChip(_transfersId, select, 'Transfers'),
          onClose: () => widget.onCloseTransfers?.call(),
          menu: menu,
        ),
      );
    }

    final strip = [
      for (final (i, slot) in visible.indexed)
        single
            ? chips[slot]!
            : _draggable(
                slot,
                i,
                slot is TagLabel
                    ? _tagLabel(slot)
                    : _tagged(
                        slot,
                        slot is TabGroup
                            ? _groupChip(slot, chips, selects, active)
                            : chips[slot]!,
                      ),
                visible.length,
              ),
    ];

    if (_vertical) return _sideList(p, strip, single, active);

    // On a Mac the strip is the window's title bar, its buttons at the left,
    // and a little shorter than elsewhere: AppKit keeps them in the middle of
    // its own shorter bar, and this brings the tabs' middle nearer theirs.
    final inset = drawsInTitleBar ? titleBar.value.inset : 0.0;
    // termul's tab bar: 40 high on the sidebar's colour, over a hairline.
    final bar = Container(
      height: 40,
      // On Windows and Linux the window's own buttons sit over its right end
      // (see TitleBarSpace), and leave the tabs this much less room.
      padding: EdgeInsets.only(
        left: inset,
        right: drawsWindowButtons ? WindowButtons.width : 0,
      ),
      // On a Mac the colour and the hairline are the layer's behind, which
      // hears a press on the strip's empty space: a decoration here would
      // take that press for itself.
      decoration: drawsInTitleBar
          ? null
          : BoxDecoration(
              color: p.sidebar,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Wide: the button follows the last tab, the way a desktop browser
          // puts it. Narrow: it stays parked on the right, where a thumb can
          // find it without hunting for the end of a strip that scrolls. A
          // lone tab stretches up to it, so there it is parked either way.
          final followsTabs = !single && constraints.maxWidth >= _wideStrip;

          return Row(
            children: [
              // Pinned: the host list is how a new tab gets opened, so it is never
              // scrolled away or closed. It drops to its icon while you are on a
              // session, handing the room back to the tabs that need it.
              _TabChip(
                icon: Icons.home_outlined,
                label: widget.activeIndex == 0 ? 'Home' : null,
                tooltip: 'Home',
                selected: widget.activeIndex == 0,
                onTap: () => widget.onSelect(null),
              ),
              Expanded(
                child: single
                    ? strip.single
                    // The room the tabs are shown in, so that no chip is
                    // wider than it: a phone's strip is narrower than a
                    // selected tab with a long name, whose close button
                    // would sit past the end, behind +.
                    : LayoutBuilder(
                        builder: (context, room) => _StripRoom(
                          width: room.maxWidth,
                          child: SingleChildScrollView(
                            key: _scrollKey,
                            controller: _scroll,
                            scrollDirection: Axis.horizontal,
                            // What the tabs leave empty passes a press on, to
                            // the title bar behind the strip on a Mac.
                            hitTestBehavior: HitTestBehavior.translucent,
                            child: Row(
                              children: [...strip, if (followsTabs) addTab],
                            ),
                          ),
                        ),
                      ),
              ),
              if (!followsTabs) addTab,
            ],
          );
        },
      ),
    );
    if (!drawsInTitleBar) return bar;
    // Behind the tabs, so it hears only a press they leave: the strip's
    // empty space, which moves the window as a title bar's does.
    return Stack(
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: p.sidebar,
              border: Border(bottom: BorderSide(color: p.border)),
            ),
            child: const Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: dragWindow,
            ),
          ),
        ),
        bar,
      ],
    );
  }
}

/// How wide the strip's visible room is, for each chip to fit in it.
class _StripRoom extends InheritedWidget {
  const _StripRoom({required this.width, required super.child});

  final double width;

  static double? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_StripRoom>()?.width;

  @override
  bool updateShouldNotify(_StripRoom oldWidget) => oldWidget.width != width;
}

/// Tells the chips under it they are rows of a list down a side: full width,
/// the accent on the edge facing the content, and icons alone when narrow.
class _StripAxis extends InheritedWidget {
  const _StripAxis({
    required this.vertical,
    required this.iconsOnly,
    required this.right,
    required super.child,
  });

  final bool vertical;
  final bool iconsOnly;
  final bool right;

  static _StripAxis? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_StripAxis>();

  @override
  bool updateShouldNotify(_StripAxis old) =>
      vertical != old.vertical ||
      iconsOnly != old.iconsOnly ||
      right != old.right;
}

/// [badge] with a line of its connection's environment colour under it, so a
/// production tab is told apart at a glance; null leaves it as it was.
Widget _envMarked(Color? color, String key, Widget badge) => color == null
    ? badge
    : DecoratedBox(
        key: ValueKey(key),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: color, width: 2)),
        ),
        child: badge,
      );

class _TabChip extends StatelessWidget {
  const _TabChip({
    super.key,
    required this.icon,
    this.mark,
    required this.label,
    required this.selected,
    required this.onTap,
    this.tooltip,
    this.connected = false,
    this.expand = false,
    this.onClose,
    this.onReconnect,
    this.cutFirst,
    this.menu = const [],
    this.split = false,
  });

  /// Drawn as one part of a split's chip: icon and short title, no close
  /// button of its own until the pointer is over it.
  final bool split;

  /// null shows the icon alone — the chip still answers to [tooltip], so it
  /// keeps its name for a screen reader.
  final String? label;
  final String? tooltip;
  final IconData icon;

  /// Drawn in [icon]'s place when it isn't null: a database tab's brand mark,
  /// which carries its own colour rather than the chip's.
  final Widget? mark;
  final bool selected;
  final bool connected;

  /// Fill the width the chip is given instead of fitting its name: the name
  /// takes the room and the close button lands at the far end of the pill.
  final bool expand;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  /// Takes the close button's place once a session's shell has ended, which
  /// is when the tab is more use brought back than thrown away. The header
  /// that used to offer this is gone, so the tab is where it lives.
  final VoidCallback? onReconnect;

  /// The start of [label] that gives way first when the chip is too narrow
  /// for all of it: a file tab's host. The ` · main.dart` after it is what
  /// tells two files on one host apart, so that keeps its room. null cuts the
  /// end, as a shell's name is cut.
  final String? cutFirst;

  /// What a long press on the tab offers — a press it had no other use for:
  /// another session on a shell's host, and tmux's pane commands. Empty on a
  /// file, web or database tab, which have nothing of their own to offer.
  final List<(String, VoidCallback)> menu;

  /// How much of a name a tab may show.
  ///
  /// A phone strip fits roughly one and a half tabs, so the room goes where
  /// it is read: the tab you are on gets enough for `host · file.dart`, the
  /// rest get enough to be recognised and are ellipsised. Anything longer
  /// scrolls into view when selected rather than shrinking every other tab.
  static const double _selectedText = 180;
  static const double _idleText = 110;
  static const double _splitText = 96;

  /// Every chip on the strip — the host list, each tab, new tab — is this
  /// tall, and an icon alone gets as much room across as up. The end buttons
  /// come out square and level with the tabs rather than as loose icons of a
  /// different weight beside them.
  static const double _height = 39;
  static const double _iconSize = 14;
  static const double _inset = 12;
  static const double _closeSize = 32;

  /// How wide the close button comes out: its compact density takes from
  /// its size, and on a touch screen it is padded out to the tap target
  /// Material wants, less the same.
  static double _closeWidth(ThemeData theme) {
    final dense = VisualDensity.compact.baseSizeAdjustment.dx;
    final own = _closeSize + dense;
    return theme.materialTapTargetSize == MaterialTapTargetSize.padded
        ? math.max(own, kMinInteractiveDimension + dense)
        : own;
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final theme = Theme.of(context);
    final foreground = selected ? p.accent : p.muted;
    final side = _StripAxis.of(context);
    final vertical = side?.vertical ?? false;
    // Narrow, a list down the side keeps the icon alone, and the tab's name
    // moves to its tooltip, as the host list's does on a session.
    final icons = side?.iconsOnly ?? false;
    final name = icons ? null : label;
    final cut = cutFirst;
    final reconnect = onReconnect != null;
    // A part of a split closes from a hover ×, the chip's own taking the
    // whole split: only a reconnect stays in view.
    final onEnd = icons
        ? null
        : (split ? onReconnect : (onReconnect ?? onClose));
    final entries = [
      ...menu,
      // Without its own button the tab's end is offered in the menu.
      if (icons && (onReconnect ?? onClose) != null)
        (reconnect ? 'Reconnect' : 'Close tab', (onReconnect ?? onClose)!),
    ];
    final expand = split ? vertical : (this.expand || vertical);
    // Never wider than the strip shows: besides its name a chip has its
    // insets, its icon and the gap after it, and its close button.
    final strip = _StripRoom.of(context);
    final rest =
        _inset +
        _iconSize +
        6 +
        (onEnd == null ? _inset : 4 + _closeWidth(theme));
    final room = math.max(
      0.0,
      math.min(
        split ? _splitText : (selected ? _selectedText : _idleText),
        strip == null ? double.infinity : strip - rest,
      ),
    );
    Text text(String data) => Text(
      data,
      overflow: TextOverflow.ellipsis,
      maxLines: 1,
      softWrap: false,
      style: theme.textTheme.bodySmall!.copyWith(
        color: foreground,
        fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
      ),
    );
    final title = name == null
        ? null
        : cut == null || !name.startsWith(cut)
        ? text(name)
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: text(cut)),
              // Capped on its own: a Row lays out what does not flex without
              // a limit, so a file name wider than the chip would run past it
              // instead of being cut in its turn.
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: room),
                child: text(name.substring(cut.length)),
              ),
            ],
          );

    final chip = Material(
      // termul's tab: the panel's colour and the accent under it mark where
      // you are; the rest sit on the bar with nothing under them.
      color: selected ? p.panel : Colors.transparent,
      shape: () {
        final mark = BorderSide(
          color: selected ? p.accent : Colors.transparent,
          width: 2,
        );
        return vertical && !split
            ? Border(
                left: side!.right ? BorderSide.none : mark,
                right: side.right ? mark : BorderSide.none,
              )
            : Border(bottom: mark);
      }(),
      child: InkWell(
        onTap: onTap,
        onSecondaryTapUp: rightClick(
          entries.isEmpty ? null : (at) => _showMenu(context, entries, at),
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            split ? 8 : _inset,
            0,
            onEnd == null ? (split ? 8 : _inset) : 4,
            0,
          ),
          child: Row(
            mainAxisAlignment: icons
                ? MainAxisAlignment.center
                : MainAxisAlignment.start,
            children: [
              mark ??
                  Icon(
                    icon,
                    size: _iconSize,
                    color: connected ? p.accent : foreground,
                  ),
              if (title != null) ...[
                const SizedBox(width: 6),
                if (expand)
                  Expanded(child: title)
                else
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: room),
                    child: title,
                  ),
              ],
              if (onEnd != null)
                IconButton(
                  tooltip: reconnect ? 'Reconnect' : 'Close ${name ?? tooltip}',
                  onPressed: onEnd,
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: _closeSize,
                    minHeight: _closeSize,
                  ),
                  icon: Icon(
                    reconnect ? Icons.cable : Icons.close,
                    size: 14,
                    color: selected ? p.accent : p.dim,
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    // Dropped to its icon — the host list while a session is showing — the chip
    // carries no text at all, so a screen reader announces an unnamed button
    // and there is nothing to tap by name. A Tooltip alone does not fix that:
    // it sets Android's tooltipText, which is not the node's name. The tooltip
    // is the name the chip already has, so say it out loud.
    final named = title == null && (tooltip ?? label) != null
        ? Semantics(label: tooltip ?? label, button: true, child: chip)
        : chip;

    // A long press opens the menu when the finger lifts, rather than when the
    // press is long enough: the same press, held and moved, drags the tab to
    // a new place (see the strip), and a menu already open would stop that.
    Offset? pressed;
    final pressable = entries.isEmpty
        ? named
        : GestureDetector(
            onLongPressStart: (d) => pressed = d.globalPosition,
            onLongPressEnd: (d) {
              final start = pressed;
              if (start == null || (d.globalPosition - start).distance > 18) {
                return;
              }
              _showMenu(context, entries);
            },
            child: Semantics(
              onLongPress: () => _showMenu(context, entries),
              child: named,
            ),
          );

    final tip = tooltip ?? (icons ? label : null);
    final tipped = tip == null
        ? pressable
        : TuiTooltip(message: tip, child: pressable);
    return SizedBox(
      height: vertical ? 36 : _height,
      // An icon alone is a square, as + beside it is.
      width: !vertical && title == null && onEnd == null ? _height : null,
      child: split && onClose != null && !icons
          ? _HoverClose(
              tooltip: 'Close ${name ?? tooltip}',
              onClose: onClose!,
              child: tipped,
            )
          : tipped,
    );
  }

  /// Dropped from the chip's own lower edge rather than from the finger, so
  /// it reads as the pressed tab's menu and leaves the tab itself in view —
  /// or, from a right-click, at the pointer [at], as a context menu opens.
  void _showMenu(
    BuildContext context,
    List<(String, VoidCallback)> entries, [
    Offset? at,
  ]) {
    final chip = context.findRenderObject()! as RenderBox;
    showActionsAt(
      context,
      at ?? chip.localToGlobal(chip.size.bottomLeft(Offset.zero)),
      tabMenuEntries(entries),
    );
  }
}

/// A part of a split chip, with its own × shown while a mouse is over it.
class _HoverClose extends StatefulWidget {
  const _HoverClose({
    required this.tooltip,
    required this.onClose,
    required this.child,
  });

  final String tooltip;
  final VoidCallback onClose;
  final Widget child;

  @override
  State<_HoverClose> createState() => _HoverCloseState();
}

class _HoverCloseState extends State<_HoverClose> {
  bool _over = false;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return MouseRegion(
      onEnter: (_) => setState(() => _over = true),
      onExit: (_) => setState(() => _over = false),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          if (_over)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              child: Material(
                color: p.panel,
                child: InkWell(
                  key: const ValueKey('split part close'),
                  onTap: widget.onClose,
                  child: Tooltip(
                    message: widget.tooltip,
                    child: SizedBox(
                      width: 22,
                      child: Icon(Icons.close, size: 12, color: p.dim),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A tag's label: its name on its colour, a tap folding the tab chips behind
/// it, and its own menu on a right-click or a long press.
class _TagChip extends StatelessWidget {
  const _TagChip({required this.tag, required this.onTap, required this.menu});

  final TabTag tag;
  final VoidCallback onTap;
  final List<(String, VoidCallback)> menu;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final theme = Theme.of(context);
    final side = _StripAxis.of(context);
    final vertical = side?.vertical ?? false;
    final icons = side?.iconsOnly ?? false;
    final color = tagColor(p, tag.color);
    final ink = ThemeData.estimateBrightnessForColor(color) == Brightness.dark
        ? Colors.white
        : Colors.black;
    final state = tag.collapsed ? 'folded' : 'open';
    final chip = Material(
      color: color,
      child: InkWell(
        onTap: onTap,
        onSecondaryTapUp: rightClick((at) => _show(context, at)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisSize: vertical ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: icons
                ? MainAxisAlignment.center
                : MainAxisAlignment.start,
            children: [
              Icon(
                tag.collapsed ? Icons.chevron_right : Icons.expand_more,
                size: 14,
                color: ink,
              ),
              if (!icons) ...[
                const SizedBox(width: 2),
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 140),
                    child: Text(
                      tag.name,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall!.copyWith(
                        color: ink,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    Offset? pressed;
    final pressable = GestureDetector(
      onLongPressStart: (d) => pressed = d.globalPosition,
      onLongPressEnd: (d) {
        final start = pressed;
        if (start == null || (d.globalPosition - start).distance > 18) return;
        _show(context, null);
      },
      child: Semantics(
        button: true,
        label: 'Tag ${tag.name}, $state',
        onLongPress: () => _show(context, null),
        excludeSemantics: true,
        onTap: onTap,
        child: chip,
      ),
    );
    return Padding(
      padding: vertical
          ? const EdgeInsets.symmetric(vertical: 2)
          : const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      child: SizedBox(
        height: vertical ? 32 : _TabChip._height - 12,
        child: icons
            ? TuiTooltip(message: tag.name, child: pressable)
            : pressable,
      ),
    );
  }

  void _show(BuildContext context, Offset? at) {
    final chip = context.findRenderObject()! as RenderBox;
    showActionsAt(
      context,
      at ?? chip.localToGlobal(chip.size.bottomLeft(Offset.zero)),
      tabMenuEntries(menu),
    );
  }
}

/// termul's new-tab button: a + in a square the bar's height, a hairline on
/// its left.
class _AddTab extends StatelessWidget {
  const _AddTab({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TuiTooltip(
      message: 'New tab',
      child: Semantics(
        container: true,
        button: true,
        label: 'New tab',
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: _TabChip._height,
            height: _TabChip._height,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: p.border)),
            ),
            child: Text(
              '+',
              style: Theme.of(context).textTheme.titleMedium!
                  .copyWith(color: p.accent),
            ),
          ),
        ),
      ),
    );
  }
}

/// New tab in a list down the side: a row of its own after the last tab,
/// with a + and its name.
class _NewTabRow extends StatelessWidget {
  const _NewTabRow({required this.iconsOnly, required this.onTap});

  final bool iconsOnly;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TuiTooltip(
      message: 'New tab',
      child: Semantics(
        container: true,
        button: true,
        label: 'New tab',
        onTap: onTap,
        excludeSemantics: true,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 36,
            child: Row(
              mainAxisAlignment: iconsOnly
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                if (!iconsOnly) const SizedBox(width: _TabChip._inset),
                Icon(Icons.add, size: _TabChip._iconSize, color: p.accent),
                if (!iconsOnly) ...[
                  const SizedBox(width: 6),
                  Text(
                    'New tab',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall!
                        .copyWith(color: p.muted),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Report a bug, tucked after +: an icon alone, which on its first press only
/// slides its label out, and which opens the report on the next. It folds
/// back after a few seconds or on a press anywhere else, so it takes no room
/// from the tabs until it is asked for.
///
/// Reachable from the keyboard through Tab, Enter and Space, but never
/// focused by itself, so a terminal keeps every key it is typed.
class _BugButton extends StatefulWidget {
  const _BugButton({this.reverse = false});

  /// The label slides out to the left of the icon, for a column at the right
  /// edge, where the icon must stay put.
  final bool reverse;

  @override
  State<_BugButton> createState() => _BugButtonState();
}

class _BugButtonState extends State<_BugButton> {
  static const _label = 'Report a bug';
  bool _open = false;
  Timer? _fold;

  void _collapse() {
    _fold?.cancel();
    if (_open) setState(() => _open = false);
  }

  void _press() {
    if (!_open) {
      setState(() => _open = true);
      _fold?.cancel();
      _fold = Timer(const Duration(seconds: 4), _collapse);
      return;
    }
    _collapse();
    showBugReport(context);
  }

  @override
  void dispose() {
    _fold?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TapRegion(
      onTapOutside: (_) => _collapse(),
      child: Semantics(
        container: true,
        button: true,
        label: _label,
        hint: _open ? null : 'Tap once to show, again to report',
        onTap: _press,
        excludeSemantics: true,
        child: FocusableActionDetector(
          descendantsAreFocusable: false,
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                _press();
                return null;
              },
            ),
          },
          child: GestureDetector(
            onTap: _press,
            behavior: HitTestBehavior.opaque,
            child: AnimatedSize(
              duration: const Duration(milliseconds: 180),
              alignment: widget.reverse
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: Container(
                height: _TabChip._height,
                constraints: const BoxConstraints(minWidth: _TabChip._height),
                padding: EdgeInsets.symmetric(horizontal: _open ? 12 : 0),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  border: Border(left: BorderSide(color: p.border)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  textDirection: widget.reverse
                      ? TextDirection.rtl
                      : TextDirection.ltr,
                  children: [
                    Icon(Icons.bug_report_outlined, size: 16, color: p.accent),
                    if (_open) ...[
                      const SizedBox(width: 6),
                      Text(
                        _label,
                        maxLines: 1,
                        softWrap: false,
                        textDirection: TextDirection.ltr,
                        style: TextStyle(color: p.text, fontSize: 12),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A strip down a side of the window, [width] wide, with a handle on its
/// inner edge: a drag sets the width, down to an icon-wide column and up to
/// 480, and what it was left at goes to [onResized] when the drag ends.
class _SideStrip extends StatefulWidget {
  const _SideStrip({
    required this.width,
    required this.right,
    required this.onResized,
    required this.child,
  });

  final double width;
  final bool right;
  final ValueChanged<double> onResized;
  final Widget child;

  @override
  State<_SideStrip> createState() => _SideStripState();
}

class _SideStripState extends State<_SideStrip> {
  double? _dragging;
  double? _from;
  double _startWidth = 200;

  void _end() {
    final w = _dragging;
    final held = _from != null;
    _from = null;
    if (!held) return;
    setState(() => _dragging = null);
    if (w != null && w != widget.width) widget.onResized(w);
  }

  static double _clamp(double w) => w.clamp(56.0, 480.0);

  @override
  Widget build(BuildContext context) {
    final width = _clamp(_dragging ?? widget.width);
    // Raw pointer events rather than a drag recogniser: the width follows the
    // pointer's distance from where it went down, so a mouse that jumps in a
    // single step (as a driven one does) still moves it, and no slop or
    // arena decides whether the drag starts. Wider than the hairline it
    // stands for, so a real cursor finds it.
    final handle = MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: Listener(
        key: const ValueKey('tab-strip-handle'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (e.kind == PointerDeviceKind.mouse &&
              e.buttons != kPrimaryMouseButton) {
            return;
          }
          _from = e.position.dx;
          _startWidth = widget.width;
          setState(() => _dragging = _clamp(_startWidth));
        },
        onPointerMove: (e) {
          final from = _from;
          if (from == null) return;
          final dx = e.position.dx - from;
          setState(
            () => _dragging = _clamp(_startWidth + (widget.right ? -dx : dx)),
          );
        },
        onPointerUp: (_) => _end(),
        onPointerCancel: (_) => _end(),
        child: const SizedBox(width: 12),
      ),
    );
    return SizedBox(
      width: width,
      child: Stack(
        children: [
          Positioned.fill(child: widget.child),
          Positioned(
            top: 0,
            bottom: 0,
            left: widget.right ? 0 : null,
            right: widget.right ? null : 0,
            child: handle,
          ),
        ],
      ),
    );
  }
}
