// ignore_for_file: sort_child_properties_last

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../agent/agent_chat.dart';
import '../../agent/agent_cli.dart';
import '../../agent/agent_ensure.dart' show LiveAgentRemote;
import '../../agent/agent_files.dart';
import '../../agent/agent_git.dart';
import '../../agent/agent_layout.dart';
import '../../agent/agent_search.dart';
import '../../agent/agent_terminals.dart' show TerminalRun;
import '../../agent/agent_workspaces.dart';
import '../../agent/workspace.dart';
import '../../session/session_manager.dart';
import '../chat_page.dart' show FolderPicker;
import '../toast.dart';
import '../tui.dart';
import '../../windows/windows.dart' show WindowKey;
import 'agent_dialogs.dart';
import 'agent_palette.dart';
import 'agent_panel.dart';
import '../../files/file_browser.dart' show FileBrowser;
import '../file_editor_page.dart' show FileEditorPage;

import 'package:flutter/services.dart';

import 'agent_tab_view.dart';
import 'agent_terminal.dart';

/// What a tab chip says its agent is doing.
enum AgentTabStatus { working, running, sleeping, waking, exited, notStarted }

/// A name for this device that other devices read in "answered on …": plain
/// characters only, since it goes to the host as an argument.
String agentDeviceName() {
  String raw;
  try {
    raw = Platform.localHostname;
  } catch (_) {
    raw = defaultTargetPlatform.name;
  }
  final clean = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
  return clean.isEmpty ? defaultTargetPlatform.name : clean;
}

/// The window's body once jeansh-agent is on the host: the workspace rail,
/// the agent tabs, and the picked agent's view.
class AgentWorkspaceView extends StatefulWidget {
  const AgentWorkspaceView({
    super.key,
    required this.session,
    required this.onClose,
    this.onReconnect,
    @visibleForTesting this.workspaces,
    @visibleForTesting this.pickFolder,
    @visibleForTesting this.tabView,
    @visibleForTesting this.chatFor,
    @visibleForTesting this.searchOpen,
    @visibleForTesting this.recent,
    @visibleForTesting this.gitRun,
    @visibleForTesting this.terminalRun,
    @visibleForTesting this.openPty,
    @visibleForTesting this.browser,
    @visibleForTesting this.editor,
    this.pollEvery = const Duration(seconds: 5),
  });

  final LiveSession session;
  final VoidCallback onClose;

  /// Connects the session again after it dropped, in the connect sheet. Null
  /// where nothing can, which then shows no bar.
  final Future<bool> Function()? onReconnect;
  final AgentWorkspaces? workspaces;
  final PickFolder? pickFolder;

  /// Draws the picked agent; the real one by default.
  final Widget Function(BuildContext context, AgentTabContext tab)? tabView;

  /// Makes the attach model of a tab; a test's own.
  final AgentChat Function(String wsId, AgentTab tab, String? session)? chatFor;
  final Duration pollEvery;

  /// Opens a search channel; the host's by default.
  final AgentSearchOpen? searchOpen;
  final AgentRecent? recent;

  /// Runs a git command on the host; the session's own by default.
  final GitRun? gitRun;

  /// Runs a tmux command for the terminals, and opens a pty for one.
  final TerminalRun? terminalRun;
  final OpenPty? openPty;

  /// The files of the host; the session's own by default.
  final FileBrowser? browser;

  /// Draws the editor of a file opened in full; Jeansh's file editor page by
  /// default.
  final Widget Function(
    BuildContext context,
    String path,
    int? line,
    VoidCallback close,
  )?
  editor;

  @override
  State<AgentWorkspaceView> createState() => _AgentWorkspaceViewState();
}

class _AgentWorkspaceViewState extends State<AgentWorkspaceView>
    with WidgetsBindingObserver {
  late final AgentWorkspaces _ws =
      widget.workspaces ??
      AgentWorkspaces(
        AgentCli(
          LiveAgentRemote(widget.session).exec,
          device: agentDeviceName(),
        ),
      );
  final Map<String, AgentChat> _chats = {};
  final Set<String> _expanded = {};
  final Map<String, Future<void>> _starting = {};
  late final AgentRecent _recent =
      widget.recent ?? AgentRecent(widget.session.host.id);
  String? _touched;

  /// Agents opened from a search: not started if they were not running.
  final Set<String> _noWake = {};
  String? _revealKey;
  String? _revealUuid;
  Timer? _poll;

  bool _paletteOpen = false;

  /// The projects whose terminal has been shown: each keeps its own dock, so
  /// going back to one finds its tabs as they were.
  final Map<String, ({Workspace ws, AgentProject project})> _docks = {};

  // The files panel and the files opened in full.
  final List<_FileTab> _fileTabs = [];
  String? _activeFile;
  final Map<String, AgentGit> _gits = {};
  final Map<String, List<String>> _recentFiles = {};
  final Map<String, bool> _wasWorking = {};
  PeekRequest? _peekRequest;
  int _peekNonce = 0;
  final _tick = ValueNotifier<int>(0);

  /// Null where the connection cannot browse files: then there is no panel.
  FileBrowser? get _browser =>
      widget.browser ??
      (widget.session.canBrowseFiles ? widget.session.fileBrowser : null);

  AgentGit _gitFor(AgentProject project) {
    return _gits.putIfAbsent(project.path, () {
      final git = AgentGit(
        widget.gitRun ?? LiveAgentRemote(widget.session).exec,
        project.path,
      );
      git.addListener(_changed);
      // Not now: this is called while building, and a refresh notifies.
      scheduleMicrotask(() {
        if (mounted) unawaited(git.refresh());
      });
      return git;
    });
  }

  void _refreshGit() {
    final project = _ws.selectedTab?.project;
    if (project != null) unawaited(_gitFor(project).refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshGit();
  }

  List<String> _recentOf(String wsId, String tabId) {
    final key = '$wsId/$tabId';
    final known = _recentFiles[key];
    if (known != null) return known;
    _recentFiles[key] = const [];
    unawaited(
      AgentRecentFiles(widget.session.host.id, wsId, tabId).load().then((list) {
        if (mounted) setState(() => _recentFiles[key] = list);
      }),
    );
    return const [];
  }

  void _peeked(String wsId, String tabId, String path) {
    unawaited(
      AgentRecentFiles(widget.session.host.id, wsId, tabId).touch(path).then((
        list,
      ) {
        if (mounted) setState(() => _recentFiles['$wsId/$tabId'] = list);
      }),
    );
  }

  /// A path tapped in the conversation, or a file picked in the panel's list
  /// from the outside: the panel peeks at it.
  void _peekPath(String path, int? line) {
    setState(() => _peekRequest = PeekRequest(path, line, ++_peekNonce));
    if (!_wide(context)) unawaited(_openFilesPage());
  }

  @visibleForTesting
  void peekForTest(String path, int? line) => _peekPath(path, line);

  bool _wide(BuildContext context) =>
      MediaQuery.sizeOf(context).width >= AgentLayoutSetting.narrowBelow;

  /// "Open full": the file in Jeansh's editor. In a wide window it is a tab
  /// beside the agents, one tab to a file: a file already open is shown, not
  /// opened a second time. On a phone it is the editor's own page.
  void _openFull(String path, int? line) {
    if (_browser == null && widget.editor == null) return;
    if (!_wide(context)) {
      unawaited(
        Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (ctx) =>
                _editorFor(ctx, path, line, () => Navigator.of(ctx).pop()),
          ),
        ),
      );
      return;
    }
    final existing = _fileTabs.where((t) => t.path == path).firstOrNull;
    setState(() {
      if (existing == null) {
        _fileTabs.add(_FileTab(path, line));
      } else if (line != null) {
        existing.line = line;
      }
      _activeFile = path;
    });
  }

  Widget _editorFor(
    BuildContext context,
    String path,
    int? line,
    VoidCallback close,
  ) =>
      widget.editor?.call(context, path, line, close) ??
      FileEditorPage(
        browser: _browser!,
        path: path,
        line: line,
        onClose: close,
        draftKey: '${widget.session.host.id}:$path',
        host: widget.session.host.displayName,
      );

  void _closeFile(String path) => setState(() {
    _fileTabs.removeWhere((t) => t.path == path);
    if (_activeFile == path) _activeFile = null;
  });

  void _selectAgentTab(String id) {
    setState(() => _activeFile = null);
    _ws.selectTab(id);
  }

  Future<void> _openFilesPage() => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (ctx) => Scaffold(
        appBar: AppBar(title: const Text('Files')),
        body: ValueListenableBuilder(
          valueListenable: _tick,
          builder: (_, _, _) => _panel(fullPage: true) ?? const SizedBox(),
        ),
      ),
    ),
  );

  /// The right panel for the picked agent; null with none picked.
  Widget? _panel({bool fullPage = false}) {
    final ws = _ws.selected;
    final sel = _ws.selectedTab;
    final browser = _browser;
    if (ws == null || sel == null || browser == null) return null;
    final key = '${ws.id}/${sel.tab.id}';
    final git = _gitFor(sel.project);
    return AgentRightPanel(
      key: ValueKey('panel-$key${fullPage ? '-page' : ''}'),
      browser: browser,
      root: sel.project.path,
      changed: changedFiles(
        _chats[key]?.entries ?? const [],
        root: sel.project.path,
      ),
      recent: _recentOf(ws.id, sel.tab.id),
      git: git,
      request: _peekRequest,
      fullPage: fullPage,
      onOpenFull: _openFull,
      onPeeked: (path) => _peeked(ws.id, sel.tab.id, path),
    );
  }

  /// The end of a turn: the files may have changed under the git status.
  void _turnWatch(String wsId, String tabId, AgentChat chat) {
    final key = '$wsId/$tabId';
    final was = _wasWorking[key] ?? false;
    _wasWorking[key] = chat.working;
    if (was && !chat.working) {
      final project = _ws.workspaces
          .where((w) => w.id == wsId)
          .firstOrNull
          ?.projectOfTab(tabId);
      if (project != null) unawaited(_gitFor(project).refresh());
    }
  }

  /// Cmd+P (Ctrl+P elsewhere), heard whatever has the focus: a shortcut
  /// bound under the page's focus is lost the moment the focused widget goes
  /// (an agent that stops takes its composer along) and the focus falls to
  /// the route's own scope. Only this window's, only its topmost page.
  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.keyP &&
        key != LogicalKeyboardKey.keyB &&
        key != LogicalKeyboardKey.keyJ) {
      return false;
    }
    final keys = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    if (keys.isAltPressed) return false;
    if (mac
        ? !keys.isMetaPressed || keys.isControlPressed
        : !keys.isControlPressed || keys.isMetaPressed) {
      return false;
    }
    // P is the palette, Shift+B the panel, J and Shift+J the terminal; the
    // other pairs are not ours.
    final panel = key == LogicalKeyboardKey.keyB;
    final terminal = key == LogicalKeyboardKey.keyJ;
    if (!terminal && panel != keys.isShiftPressed) return false;
    if (!mounted || !WindowKey.of(context)) return false;
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    if (terminal) {
      final now = agentLayout.terminal;
      unawaited(
        agentLayout.setTerminal(
          keys.isShiftPressed
              ? (now == AgentTerminalSize.maximized
                    ? AgentTerminalSize.normal
                    : AgentTerminalSize.maximized)
              : (now == AgentTerminalSize.normal
                    ? AgentTerminalSize.folded
                    : AgentTerminalSize.normal),
        ),
      );
      return true;
    }
    if (panel) {
      unawaited(
        agentLayout.setPanel(
          agentLayout.panel == AgentPanelState.minimized
              ? AgentPanelState.normal
              : AgentPanelState.minimized,
        ),
      );
      return true;
    }
    if (_paletteOpen) return false;
    unawaited(_palette());
    return true;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    WidgetsBinding.instance.addObserver(this);
    _ws.addListener(_changed);
    widget.session.addListener(_changed);
    agentLayout.addListener(_changed);
    unawaited(agentLayout.load());
    unawaited(_ws.load().then((_) => _openSelected()));
    _poll = Timer.periodic(widget.pollEvery, (_) {
      if (widget.session.isConnected) unawaited(_ws.refreshStates());
    });
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    WidgetsBinding.instance.removeObserver(this);
    for (final g in _gits.values) {
      g.dispose();
    }
    _tick.dispose();
    _poll?.cancel();
    _ws.removeListener(_changed);
    widget.session.removeListener(_changed);
    agentLayout.removeListener(_changed);
    for (final chat in _chats.values) {
      chat.dispose();
    }
    if (widget.workspaces == null) _ws.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    final notice = _ws.notice;
    if (notice != null) {
      _ws.notice = null;
      showToast(context, notice, type: TuiToastType.warning);
    }
    final id = _ws.selectedId;
    if (id != null) _expanded.add(id);
    _tick.value++;
    setState(() {});
    _openSelected();
  }

  /// Starts and attaches the picked agent, once.
  void _openSelected() {
    final sel = _ws.selectedTab;
    final ws = _ws.selected;
    if (sel == null || ws == null) return;
    final key = '${ws.id}/${sel.tab.id}';
    if (_touched != key) {
      _touched = key;
      unawaited(_recent.touch(ws.id, sel.tab.id));
    }
    if (_chats.containsKey(key) || _starting.containsKey(key)) return;
    if (_noWake.contains(key)) {
      final state = _ws.stateOf(ws.id, sel.tab.id);
      if (state != 'running' && state != 'sleeping') return;
    }
    _starting[key] = _attach(ws.id, sel.tab.id).whenComplete(() {
      _starting.remove(key);
    });
  }

  Future<void> _attach(String wsId, String tabId, {String? permission}) async {
    if (_chats.containsKey('$wsId/$tabId')) return;
    try {
      final session = await _ws.ensureStarted(
        wsId,
        tabId,
        permissionMode: permission,
      );
      if (!mounted) return;
      final tab = _ws.workspaces
          .where((w) => w.id == wsId)
          .expand((w) => w.allTabs)
          .where((t) => t.id == tabId)
          .firstOrNull;
      if (tab == null) return;
      final chat =
          widget.chatFor?.call(wsId, tab, session) ??
          AgentChat(
            open: widget.session.openChannel,
            ws: wsId,
            tab: tabId,
            device: agentDeviceName(),
            sessionId: session,
            canReconnect: () => widget.session.isConnected,
          );
      _chats['$wsId/$tabId'] = chat
        ..addListener(_changed)
        ..addListener(() => _turnWatch(wsId, tabId, chat));
      setState(() {});
      unawaited(chat.connect());
    } on AgentCliException catch (e) {
      if (mounted) showToast(context, e.message, type: TuiToastType.warning);
    } catch (_) {
      if (mounted) {
        showToast(
          context,
          'Could not start the agent on the host.',
          type: TuiToastType.warning,
        );
      }
    }
  }

  AgentTabStatus statusOf(String wsId, String tabId) {
    final chat = _chats['$wsId/$tabId'];
    if (chat != null) {
      if (chat.sleep == 'sleeping') return AgentTabStatus.sleeping;
      if (chat.sleep == 'waking') return AgentTabStatus.waking;
      if (chat.working) return AgentTabStatus.working;
    }
    return switch (_ws.stateOf(wsId, tabId)) {
      'running' => AgentTabStatus.running,
      'sleeping' => AgentTabStatus.sleeping,
      'exited' => AgentTabStatus.exited,
      _ => chat != null ? AgentTabStatus.running : AgentTabStatus.notStarted,
    };
  }

  Future<String?> _pickFolder(String start) async {
    final custom = widget.pickFolder;
    if (custom != null) return custom(start);
    final session = widget.session;
    String? home;
    try {
      home = await session.fileBrowser.resolveHome();
    } catch (_) {}
    if (!mounted) return null;
    return showDialog<String>(
      context: context,
      builder: (_) => FolderPicker(
        start: start.isEmpty ? (home ?? '/') : start,
        browser: session.canBrowseFiles ? session.fileBrowser : null,
        recent: [
          for (final w in _ws.workspaces)
            for (final p in w.projects) p.path,
        ].take(8).toList(),
        home: home,
      ),
    );
  }

  Future<void> _newWorkspace() async {
    final made = await askNameAndFolder(
      context,
      title: 'New workspace',
      nameLabel: 'Workspace name',
      confirmLabel: 'Create',
      pickFolder: _pickFolder,
      startFolder: '~',
    );
    if (made == null || !mounted) return;
    await _guard(() => _ws.create(name: made.name, path: made.path));
  }

  Future<void> _newProject(String wsId) async {
    final made = await askNameAndFolder(
      context,
      title: 'New project',
      nameLabel: 'Project name (blank: the folder\'s)',
      confirmLabel: 'Add project',
      pickFolder: _pickFolder,
      startFolder: '~',
      nameRequired: false,
    );
    if (made == null || !mounted) return;
    await _guard(() => _ws.addProject(wsId, name: made.name, path: made.path));
  }

  Future<void> _newAgent() async {
    final ws = _ws.selected;
    if (ws == null) return;
    if (ws.projects.isEmpty) return _newProject(ws.id);
    final made = await askNewAgent(
      context,
      projects: ws.projects,
      project: _ws.selectedProject,
    );
    if (made == null || !mounted) return;
    // addTab selects the new tab, which attaches to it: nothing more here.
    await _guard(
      () => _ws.addTab(
        ws.id,
        made.projectId,
        name: made.name,
        model: made.model,
        permissionMode: made.permission == 'default' ? null : made.permission,
      ),
    );
  }

  /// Runs a change of the workspaces and says what went wrong, rather than
  /// letting the host's refusal reach the framework unhandled.
  Future<void> _guard(Future<Object?> Function() change) async {
    try {
      await change();
    } on AgentCliException catch (e) {
      if (mounted) showToast(context, e.message, type: TuiToastType.warning);
    } catch (_) {
      if (mounted) {
        showToast(
          context,
          'The host did not take that.',
          type: TuiToastType.warning,
        );
      }
    }
  }

  Future<void> _renameWorkspace(Workspace w) async {
    final name = await askText(
      context,
      title: 'Rename workspace',
      label: 'Name',
      initial: w.name,
    );
    if (name == null || name.isEmpty || !mounted) return;
    await _guard(() => _ws.rename(w.id, name));
  }

  Future<void> _deleteWorkspace(Workspace w) async {
    final ok = await showTuiConfirmDialog(
      context,
      title: 'delete workspace',
      message: 'Delete ${w.name}?',
      detail:
          'Its agents are stopped and the workspace is removed from the '
          'server, for every device. The folders and their files stay.',
      confirmLabel: 'Delete',
      cancelLabel: 'Keep it',
    );
    if (!ok || !mounted) return;
    _dropChats(w.id);
    await _guard(() => _ws.delete(w.id));
  }

  Future<void> _removeProject(Workspace w, AgentProject p) async {
    final ok = await showTuiConfirmDialog(
      context,
      title: 'remove project',
      message: 'Remove ${p.name}?',
      detail: 'Its agents are stopped. The folder and its files stay.',
      confirmLabel: 'Remove',
      cancelLabel: 'Keep it',
    );
    if (!ok || !mounted) return;
    for (final t in p.tabs) {
      _dropChat(w.id, t.id);
    }
    await _guard(() => _ws.removeProject(w.id, p.id));
  }

  Future<void> _removeTab(Workspace w, AgentTab t) async {
    final ok = await showTuiConfirmDialog(
      context,
      title: 'remove agent',
      message: 'Remove ${t.name}?',
      detail: 'The agent is stopped and leaves the workspace on every device.',
      confirmLabel: 'Remove',
      cancelLabel: 'Keep it',
    );
    if (!ok || !mounted) return;
    _dropChat(w.id, t.id);
    await _guard(() => _ws.removeTab(w.id, t.id));
  }

  void _dropChat(String wsId, String tabId) {
    _chats.remove('$wsId/$tabId')?.dispose();
  }

  void _dropChats(String wsId) {
    for (final key
        in _chats.keys.where((k) => k.startsWith('$wsId/')).toList()) {
      _chats.remove(key)?.dispose();
    }
  }

  Future<void> _palette() async {
    if (_paletteOpen) return;
    _paletteOpen = true;
    try {
      await _showPalette();
    } finally {
      _paletteOpen = false;
    }
  }

  Future<void> _showPalette() async {
    final search = AgentSearch(widget.searchOpen ?? widget.session.openChannel);
    final recents = <PaletteRecent>[];
    for (final r in await _recent.load()) {
      final ws = _ws.workspaces.where((w) => w.id == r.ws).firstOrNull;
      final project = ws?.projectOfTab(r.tab);
      final tab = project?.tabs.where((t) => t.id == r.tab).firstOrNull;
      if (ws == null || project == null || tab == null) continue;
      recents.add(
        PaletteRecent(
          ws: ws.id,
          tab: tab.id,
          where: '${ws.name} › ${project.name} › ${tab.name}',
          status: _word(statusOf(ws.id, tab.id)),
        ),
      );
    }
    if (!mounted) {
      search.dispose();
      return;
    }
    final choice = await showAgentPalette(
      context,
      search: search,
      recent: recents,
    );
    search.dispose();
    if (choice != null && mounted) {
      openAgent(choice.ws, choice.tab, choice.uuid);
    }
  }

  /// Shows an agent found by search or from the recent list: its workspace
  /// and project picked and unfolded, its tab on show, and the message
  /// scrolled to. An agent that is not running stays so.
  @visibleForTesting
  void openAgent(String wsId, String tabId, String? uuid) {
    final ws = _ws.workspaces.where((w) => w.id == wsId).firstOrNull;
    final project = ws?.projectOfTab(tabId);
    if (ws == null || project == null) {
      showToast(context, 'That agent is gone.', type: TuiToastType.warning);
      return;
    }
    final key = '$wsId/$tabId';
    _noWake.add(key);
    _revealKey = uuid == null ? null : key;
    _revealUuid = uuid;
    _expanded.add(wsId);
    _ws.selectProject(wsId, project.id);
    _ws.selectTab(tabId);
  }

  @visibleForTesting
  void startDormantForTest(String wsId, String tabId) =>
      _startDormant(wsId, tabId);

  void _startDormant(String wsId, String tabId) {
    _noWake.remove('$wsId/$tabId');
    unawaited(_attach(wsId, tabId));
  }

  // ---- drawing --------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final wide =
        MediaQuery.sizeOf(context).width >= AgentLayoutSetting.narrowBelow;
    final side = wide && agentLayout.place == AgentTabsPlace.side;
    return Focus(
      autofocus: true,
      child: Scaffold(
        backgroundColor: p.bg,
        drawer: wide
            ? null
            : Drawer(
                backgroundColor: p.sidebar,
                child: SafeArea(child: _rail(showAgents: false)),
              ),
        body: SafeArea(
          child: Column(
            children: [
              _header(wide),
              if (widget.onReconnect != null && !widget.session.isConnected)
                _reconnectBar(),
              Expanded(
                child: wide
                    ? Row(
                        children: [
                          SizedBox(width: 248, child: _rail(showAgents: side)),
                          VerticalDivider(width: 1, color: p.border),
                          Expanded(child: _main(strip: !side)),
                        ],
                      )
                    : _main(strip: true),
              ),
            ],
          ),
        ),
      ),
    );
  }

  bool _reconnecting = false;

  Widget _reconnectBar() {
    final p = TermulThemeData.of(context).palette;
    return Container(
      key: const ValueKey('agent-reconnect-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      color: p.sidebar,
      child: Row(
        children: [
          const Expanded(
            child: TuiText(
              'Connection to the host lost. The agents keep running there.',
              tone: TuiTextTone.yellow,
              size: 12,
            ),
          ),
          TuiButton(
            label: 'Reconnect',
            logName: 'Agent reconnect',
            onPressed: _reconnecting
                ? null
                : () async {
                    setState(() => _reconnecting = true);
                    final ok = await widget.onReconnect!();
                    if (!mounted) return;
                    setState(() => _reconnecting = false);
                    if (ok) {
                      await _ws.load();
                    }
                  },
          ),
        ],
      ),
    );
  }

  Widget _header(bool wide) {
    final p = TermulThemeData.of(context).palette;
    final agents = _ws.workspaces.fold<int>(0, (n, w) => n + w.allTabs.length);
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: p.sidebar,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          if (!wide)
            Builder(
              builder: (ctx) => IconButton(
                tooltip: 'Workspaces',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.menu, size: 18),
                onPressed: () => Scaffold.of(ctx).openDrawer(),
              ),
            ),
          const TuiText('Jeansh', tone: TuiTextTone.green, bold: true),
          const SizedBox(width: 12),
          Flexible(
            child: TuiText(
              widget.session.host.displayName,
              tone: TuiTextTone.muted,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 10),
          const TuiBadge(label: 'AGENT MODE', tone: TuiTextTone.green),
          const Spacer(),
          if (!wide)
            IconButton(
              tooltip: 'Files',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.folder_outlined, size: 18),
              onPressed: _ws.selectedTab == null ? null : _openFilesPage,
            ),
          IconButton(
            tooltip: 'Search',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.search, size: 18),
            onPressed: () => unawaited(_palette()),
          ),
          if (wide)
            TuiText(
              '1 SSH connection · $agents agents',
              tone: TuiTextTone.muted,
              size: 11,
            ),
          IconButton(
            tooltip: 'Close',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close, size: 16),
            onPressed: widget.onClose,
          ),
        ],
      ),
    );
  }

  // The left column: workspaces, and below them the agents when the tabs
  // are at the side.
  Widget _rail({required bool showAgents}) {
    final p = TermulThemeData.of(context).palette;
    final workspaces = _WorkspaceSection(
      ws: _ws,
      expanded: _expanded,
      statusOf: statusOf,
      onToggle: (id) => setState(
        () => _expanded.contains(id) ? _expanded.remove(id) : _expanded.add(id),
      ),
      onNewWorkspace: _newWorkspace,
      onNewProject: _newProject,
      onRename: _renameWorkspace,
      onDelete: _deleteWorkspace,
      onRemoveProject: _removeProject,
    );
    if (!showAgents) {
      return ColoredBox(color: p.sidebar, child: workspaces);
    }
    return ColoredBox(
      color: p.sidebar,
      child: LayoutBuilder(
        builder: (context, box) {
          final top = box.maxHeight * agentLayout.split;
          return Column(
            children: [
              SizedBox(height: top, child: workspaces),
              _SplitHandle(
                onDrag: (dy) => agentLayout.drag((top + dy) / box.maxHeight),
                onEnd: agentLayout.save,
              ),
              Expanded(
                child: _AgentsSection(
                  entries: _entries(),
                  selectedId: _activeFile == null ? _ws.selectedTabId : null,
                  showProject: _ws.selectedProjectId == null,
                  statusOf: (e) => statusOf(_ws.selectedId!, e.tab.id),
                  onSelect: _selectAgentTab,
                  onNew: _newAgent,
                  onRemove: (e) => _removeTab(_ws.selected!, e.tab),
                  onMoveToTop: () => agentLayout.choose(AgentTabsPlace.top),
                  extra: [for (final f in _fileTabs) _fileChip(f, side: true)],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  List<AgentEntryRef> _entries() => [
    for (final v in _ws.visibleTabs) (project: v.project, tab: v.tab),
  ];

  Widget _main({required bool strip}) {
    final ws = _ws.selected;
    if (!_ws.loaded) {
      return const Center(
        child: TuiText('Reading workspaces…', tone: TuiTextTone.muted),
      );
    }
    if (ws == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TuiText(
              _ws.error ?? 'No workspaces on this host yet.',
              tone: TuiTextTone.muted,
            ),
            const SizedBox(height: 12),
            TuiButton(
              label: '+ New workspace',
              logName: 'Agent new workspace',
              onPressed: _newWorkspace,
            ),
          ],
        ),
      );
    }
    final sel = _ws.selectedTab;
    final agentView = sel == null
        ? Center(
            child: TuiButton(
              label: '+ New agent',
              logName: 'Agent new agent',
              onPressed: _newAgent,
            ),
          )
        : KeyedSubtree(
            key: ValueKey('${ws.id}/${sel.tab.id}'),
            child: (widget.tabView ?? _defaultTabView)(
              context,
              AgentTabContext(
                session: widget.session,
                workspace: ws,
                project: sel.project,
                tab: sel.tab,
                chat: _chats['${ws.id}/${sel.tab.id}'],
                dormant:
                    _noWake.contains('${ws.id}/${sel.tab.id}') &&
                    const {
                          'running',
                          'sleeping',
                        }.contains(_ws.stateOf(ws.id, sel.tab.id)) ==
                        false,
                onStart: () => _startDormant(ws.id, sel.tab.id),
                revealUuid: _revealKey == '${ws.id}/${sel.tab.id}'
                    ? _revealUuid
                    : null,
                onRevealed: () {
                  _revealKey = null;
                  _revealUuid = null;
                },
                onPeek: _peekPath,
              ),
            ),
          );
    final activeIndex = _activeFile == null
        ? -1
        : _fileTabs.indexWhere((t) => t.path == _activeFile);
    final content = _fileTabs.isEmpty
        ? agentView
        : IndexedStack(
            index: activeIndex + 1,
            children: [
              KeyedSubtree(key: const ValueKey('agent-view'), child: agentView),
              for (final f in _fileTabs)
                KeyedSubtree(
                  key: ValueKey('file-${f.path}'),
                  child: _editorFor(
                    context,
                    f.path,
                    f.line,
                    () => _closeFile(f.path),
                  ),
                ),
            ],
          );
    final wide = _wide(context);
    final panel = wide ? _panel() : null;
    if (sel != null) {
      _docks['${ws.id}/${sel.project.id}'] = (ws: ws, project: sel.project);
    }
    final tabs = Column(
      children: [
        if (strip)
          _TabStrip(
            entries: _entries(),
            selectedId: _activeFile == null ? _ws.selectedTabId : null,
            showProject: _ws.selectedProjectId == null,
            statusOf: (e) => statusOf(ws.id, e.tab.id),
            onSelect: _selectAgentTab,
            onNew: _newAgent,
            onRemove: (e) => _removeTab(ws, e.tab),
            onMoveToSide: () => agentLayout.choose(AgentTabsPlace.side),
            modelOf: (e) => e.tab.model,
            extra: [for (final f in _fileTabs) _fileChip(f, side: false)],
          ),
        Expanded(child: _withTerminal(content, ws, sel, wide)),
      ],
    );
    return panel == null
        ? tabs
        : Row(
            children: [
              Expanded(child: tabs),
              panel,
            ],
          );
  }

  /// The agent's view with the project's terminal under it, at the size this
  /// device keeps it: folded to its bar, its own height, or nearly all of the
  /// area with the conversation as a thin bar.
  Widget _withTerminal(
    Widget content,
    Workspace ws,
    ({AgentProject project, AgentTab tab})? sel,
    bool wide,
  ) {
    final current = sel == null ? null : '${ws.id}/${sel.project.id}';
    final chosen = agentLayout.terminalChosen;
    final size = !wide && !chosen
        ? AgentTerminalSize.folded
        : agentLayout.terminal;
    final run = widget.terminalRun ?? LiveAgentRemote(widget.session).exec;
    final open =
        widget.openPty ??
        (command, cols, rows) =>
            widget.session.openPty(command, columns: cols, rows: rows);
    return LayoutBuilder(
      builder: (context, box) {
        const bar = 40.0;
        // The bar and the hairline over it.
        const head = 33.0;
        final maximized = size == AgentTerminalSize.maximized;
        final height = switch (size) {
          AgentTerminalSize.folded => head,
          AgentTerminalSize.normal => agentLayout.terminalHeight.clamp(
            head + 60,
            (box.maxHeight * 0.75).clamp(head + 60, 1e9),
          ),
          AgentTerminalSize.maximized => (box.maxHeight - bar).clamp(head, 1e9),
        };
        final p = TermulThemeData.of(context).palette;
        return Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Kept while the terminal is maximized: the conversation is
                  // where it was when it comes back.
                  Offstage(offstage: maximized, child: content),
                  if (maximized)
                    Container(
                      key: const ValueKey('conversation-bar'),
                      color: p.sidebar,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Row(
                        children: [
                          Expanded(
                            child: TuiText(
                              sel == null
                                  ? 'Conversation'
                                  : '${sel.tab.name} · ${_word(statusOf(ws.id, sel.tab.id))}',
                              tone: TuiTextTone.muted,
                              size: 12,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          TuiButton(
                            label: 'Show conversation',
                            variant: TuiButtonVariant.ghost,
                            logName: 'Agent restore terminal',
                            onPressed: () => agentLayout.setTerminal(
                              AgentTerminalSize.normal,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            if (size == AgentTerminalSize.normal)
              MouseRegion(
                cursor: SystemMouseCursors.resizeRow,
                child: GestureDetector(
                  key: const ValueKey('terminal-resize'),
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (d) => agentLayout.dragTerminalHeight(
                    agentLayout.terminalHeight - d.delta.dy,
                  ),
                  onVerticalDragEnd: (_) => agentLayout.saveTerminalHeight(),
                  child: const SizedBox(height: 5, width: double.infinity),
                ),
              ),
            SizedBox(
              height: height,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  for (final e in _docks.entries)
                    Offstage(
                      offstage: e.key != current,
                      child: AgentTerminalDock(
                        key: ValueKey('dock-${e.key}'),
                        workspace: e.value.ws,
                        project: e.value.project,
                        run: run,
                        open: open,
                        folded: size == AgentTerminalSize.folded,
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  /// A file open in full, as a chip of the tab strip or a row of the side
  /// list: a name, a file mark and a close.
  Widget _fileChip(_FileTab f, {required bool side}) {
    final p = TermulThemeData.of(context).palette;
    final selected = _activeFile == f.path;
    return TuiContextMenuRegion<String>(
      entries: const [TuiMenuItem(value: 'close', label: 'Close file')],
      onSelected: (_) => _closeFile(f.path),
      child: Semantics(
        button: true,
        selected: selected,
        label: 'File ${f.name}',
        child: InkWell(
          key: ValueKey('file-tab-${f.path}'),
          onTap: () => setState(() => _activeFile = f.path),
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: side ? 10 : 12,
              vertical: side ? 6 : 0,
            ),
            decoration: BoxDecoration(
              color: selected ? (side ? p.selection : p.bg) : null,
              border: side
                  ? Border(
                      left: BorderSide(
                        color: selected ? p.green : Colors.transparent,
                        width: 3,
                      ),
                    )
                  : Border(
                      top: BorderSide(
                        color: selected ? p.green : Colors.transparent,
                        width: 2,
                      ),
                      right: BorderSide(color: p.border),
                    ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.description_outlined, size: 13, color: p.muted),
                const SizedBox(width: 6),
                if (side)
                  Expanded(
                    child: TuiText(f.name, overflow: TextOverflow.ellipsis),
                  )
                else
                  TuiText(f.name),
                IconButton(
                  tooltip: 'Close ${f.name}',
                  visualDensity: VisualDensity.compact,
                  iconSize: 13,
                  icon: const Icon(Icons.close),
                  onPressed: () => _closeFile(f.path),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _defaultTabView(BuildContext context, AgentTabContext tab) =>
      AgentTabView(tabContext: tab);
}

typedef AgentEntryRef = ({AgentProject project, AgentTab tab});

String _glyph(AgentTabStatus s) => switch (s) {
  AgentTabStatus.working => '◐',
  AgentTabStatus.running => '●',
  AgentTabStatus.sleeping => '☾',
  AgentTabStatus.waking => '◌',
  AgentTabStatus.exited => '×',
  AgentTabStatus.notStarted => '○',
};

TuiTextTone _tone(AgentTabStatus s) => switch (s) {
  AgentTabStatus.working => TuiTextTone.yellow,
  AgentTabStatus.running => TuiTextTone.green,
  AgentTabStatus.sleeping => TuiTextTone.dim,
  AgentTabStatus.waking => TuiTextTone.yellow,
  AgentTabStatus.exited => TuiTextTone.red,
  AgentTabStatus.notStarted => TuiTextTone.dim,
};

String _word(AgentTabStatus s) => switch (s) {
  AgentTabStatus.working => 'working',
  AgentTabStatus.running => 'running',
  AgentTabStatus.sleeping => 'sleeping',
  AgentTabStatus.waking => 'waking',
  AgentTabStatus.exited => 'stopped',
  AgentTabStatus.notStarted => 'not started',
};

// ---- the tab strip ----------------------------------------------------------

class _TabStrip extends StatelessWidget {
  const _TabStrip({
    required this.entries,
    required this.selectedId,
    required this.showProject,
    required this.statusOf,
    required this.onSelect,
    required this.onNew,
    required this.onRemove,
    required this.onMoveToSide,
    required this.modelOf,
    this.extra = const [],
  });

  /// More chips after the agents': the files open in full.
  final List<Widget> extra;

  final List<AgentEntryRef> entries;
  final String? selectedId;
  final bool showProject;
  final AgentTabStatus Function(AgentEntryRef) statusOf;
  final ValueChanged<String> onSelect;
  final VoidCallback onNew;
  final void Function(AgentEntryRef) onRemove;
  final VoidCallback onMoveToSide;
  final String? Function(AgentEntryRef) modelOf;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Container(
      height: 40,
      decoration: BoxDecoration(
        color: p.sidebar,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: TuiContextMenuRegion<String>(
        entries: const [
          TuiMenuItem(value: 'side', label: 'Move tabs to the side'),
        ],
        onSelected: (_) => onMoveToSide(),
        child: Row(
          children: [
            Expanded(
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final e in entries)
                    _TabChip(
                      key: ValueKey('agent-tab-${e.tab.id}'),
                      label: showProject
                          ? '${e.project.name} · ${e.tab.name}'
                          : e.tab.name,
                      model: modelOf(e),
                      status: statusOf(e),
                      selected: e.tab.id == selectedId,
                      onTap: () => onSelect(e.tab.id),
                      onRemove: () => onRemove(e),
                      onMoveToSide: onMoveToSide,
                    ),
                  ...extra,
                ],
              ),
            ),
            IconButton(
              tooltip: 'New agent',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.add, size: 18),
              onPressed: onNew,
            ),
          ],
        ),
      ),
    );
  }
}

class _TabChip extends StatelessWidget {
  const _TabChip({
    super.key,
    required this.label,
    required this.model,
    required this.status,
    required this.selected,
    required this.onTap,
    required this.onRemove,
    required this.onMoveToSide,
  });

  final String label;
  final String? model;
  final AgentTabStatus status;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onRemove;
  final VoidCallback onMoveToSide;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TuiContextMenuRegion<String>(
      entries: const [
        TuiMenuItem(value: 'remove', label: 'Remove agent…', destructive: true),
        TuiMenuDivider(),
        TuiMenuItem(value: 'side', label: 'Move tabs to the side'),
      ],
      onSelected: (v) => v == 'remove' ? onRemove() : onMoveToSide(),
      child: Semantics(
        button: true,
        selected: selected,
        label: '$label, ${_word(status)}',
        child: InkWell(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: selected ? p.bg : null,
              border: Border(
                top: BorderSide(
                  color: selected ? p.green : Colors.transparent,
                  width: 2,
                ),
                right: BorderSide(color: p.border),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TuiText(_glyph(status), tone: _tone(status), size: 12),
                const SizedBox(width: 8),
                TuiText(
                  label,
                  tone: status == AgentTabStatus.sleeping
                      ? TuiTextTone.muted
                      : TuiTextTone.normal,
                ),
                if (model != null) ...[
                  const SizedBox(width: 6),
                  TuiText(model!, tone: TuiTextTone.muted, size: 10),
                ],
                if (status == AgentTabStatus.sleeping ||
                    status == AgentTabStatus.working ||
                    status == AgentTabStatus.waking) ...[
                  const SizedBox(width: 6),
                  TuiText(_word(status), tone: _tone(status), size: 10),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---- the rail's two sections ------------------------------------------------

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.text, {this.trailing});
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
    child: Row(
      children: [
        Expanded(child: TuiText(text, tone: TuiTextTone.muted, size: 11)),
        ?trailing,
      ],
    ),
  );
}

class _SplitHandle extends StatelessWidget {
  const _SplitHandle({required this.onDrag, required this.onEnd});
  final void Function(double dy) onDrag;
  final VoidCallback onEnd;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      child: GestureDetector(
        key: const ValueKey('agent-split-handle'),
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (d) => onDrag(d.delta.dy),
        onVerticalDragEnd: (_) => onEnd(),
        child: SizedBox(
          height: 9,
          child: Center(child: Container(height: 1, color: p.border)),
        ),
      ),
    );
  }
}

class _WorkspaceSection extends StatelessWidget {
  const _WorkspaceSection({
    required this.ws,
    required this.expanded,
    required this.statusOf,
    required this.onToggle,
    required this.onNewWorkspace,
    required this.onNewProject,
    required this.onRename,
    required this.onDelete,
    required this.onRemoveProject,
  });

  final AgentWorkspaces ws;
  final Set<String> expanded;
  final AgentTabStatus Function(String wsId, String tabId) statusOf;
  final ValueChanged<String> onToggle;
  final VoidCallback onNewWorkspace;
  final ValueChanged<String> onNewProject;
  final ValueChanged<Workspace> onRename;
  final ValueChanged<Workspace> onDelete;
  final void Function(Workspace, AgentProject) onRemoveProject;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHeader('WORKSPACES · on the server'),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            children: [
              for (final w in ws.workspaces) ...[
                _workspaceRow(context, w),
                if (expanded.contains(w.id) || ws.selectedId == w.id) ...[
                  for (final project in w.projects)
                    _projectRow(context, w, project),
                  _plainRow(
                    context,
                    '+ Project',
                    TuiTextTone.green,
                    () => onNewProject(w.id),
                    indent: 24,
                    key: ValueKey('new-project-${w.id}'),
                  ),
                ],
              ],
              const SizedBox(height: 6),
              InkWell(
                key: const ValueKey('new-workspace'),
                onTap: onNewWorkspace,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    border: Border.all(color: p.border),
                  ),
                  child: const TuiText(
                    '+ New workspace',
                    tone: TuiTextTone.green,
                    size: 12,
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(6, 10, 6, 6),
                child: TuiText(
                  'Workspaces live on the server, so every device sees them.',
                  tone: TuiTextTone.muted,
                  size: 11,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _plainRow(
    BuildContext context,
    String text,
    TuiTextTone tone,
    VoidCallback onTap, {
    double indent = 10,
    Key? key,
  }) => InkWell(
    key: key,
    onTap: onTap,
    child: Padding(
      padding: EdgeInsets.fromLTRB(indent, 7, 8, 7),
      child: TuiText(text, tone: tone, size: 12),
    ),
  );

  Widget _workspaceRow(BuildContext context, Workspace w) {
    final p = TermulThemeData.of(context).palette;
    final selected = ws.selectedId == w.id && ws.selectedProjectId == null;
    final open = expanded.contains(w.id) || ws.selectedId == w.id;
    final agents = w.allTabs.length;
    return TuiContextMenuRegion<String>(
      entries: const [
        TuiMenuItem(value: 'rename', label: 'Rename…'),
        TuiMenuItem(value: 'delete', label: 'Delete…', destructive: true),
      ],
      onSelected: (v) => v == 'rename' ? onRename(w) : onDelete(w),
      child: Semantics(
        button: true,
        selected: selected,
        label: 'Workspace ${w.name}',
        child: InkWell(
          key: ValueKey('workspace-${w.id}'),
          onTap: () {
            ws.selectWorkspace(w.id);
            if (!expanded.contains(w.id)) onToggle(w.id);
          },
          child: Container(
            padding: const EdgeInsets.fromLTRB(4, 8, 8, 8),
            decoration: BoxDecoration(
              color: selected ? p.selection : null,
              border: Border(
                left: BorderSide(
                  color: selected ? p.green : Colors.transparent,
                  width: 3,
                ),
              ),
            ),
            child: Row(
              children: [
                InkWell(
                  onTap: () => onToggle(w.id),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: TuiText(
                      open ? '▾' : '▸',
                      tone: TuiTextTone.muted,
                      size: 12,
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TuiText(
                        w.name,
                        bold: selected,
                        overflow: TextOverflow.ellipsis,
                      ),
                      TuiText(
                        '${w.projects.length} projects · $agents agents',
                        tone: TuiTextTone.muted,
                        size: 11,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _projectRow(BuildContext context, Workspace w, AgentProject project) {
    final p = TermulThemeData.of(context).palette;
    final selected =
        ws.selectedId == w.id && ws.selectedProjectId == project.id;
    final counts = ws.counts(w.id, project);
    return TuiContextMenuRegion<String>(
      entries: const [
        TuiMenuItem(
          value: 'remove',
          label: 'Remove project…',
          destructive: true,
        ),
      ],
      onSelected: (_) => onRemoveProject(w, project),
      child: Semantics(
        button: true,
        selected: selected,
        label: 'Project ${project.name}',
        child: InkWell(
          key: ValueKey('project-${w.id}-${project.id}'),
          onTap: () => ws.selectProject(w.id, project.id),
          child: Container(
            padding: const EdgeInsets.fromLTRB(24, 7, 8, 7),
            decoration: BoxDecoration(
              color: selected ? p.selection : null,
              border: Border(
                left: BorderSide(
                  color: selected ? p.green : Colors.transparent,
                  width: 3,
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TuiText(project.name, overflow: TextOverflow.ellipsis),
                TuiText(
                  '${project.path} · ${counts.agents} agents'
                  '${counts.sleeping > 0 ? ' · ${counts.sleeping} sleeping' : ''}',
                  tone: TuiTextTone.muted,
                  size: 11,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AgentsSection extends StatelessWidget {
  const _AgentsSection({
    required this.entries,
    required this.selectedId,
    required this.showProject,
    required this.statusOf,
    required this.onSelect,
    required this.onNew,
    required this.onRemove,
    required this.onMoveToTop,
    this.extra = const [],
  });

  /// More rows after the agents': the files open in full.
  final List<Widget> extra;

  final List<AgentEntryRef> entries;
  final String? selectedId;
  final bool showProject;
  final AgentTabStatus Function(AgentEntryRef) statusOf;
  final ValueChanged<String> onSelect;
  final VoidCallback onNew;
  final void Function(AgentEntryRef) onRemove;
  final VoidCallback onMoveToTop;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return TuiContextMenuRegion<String>(
      entries: const [TuiMenuItem(value: 'top', label: 'Move tabs to the top')],
      onSelected: (_) => onMoveToTop(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHeader(
            'AGENTS',
            trailing: IconButton(
              tooltip: 'New agent',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.add, size: 16),
              onPressed: onNew,
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              children: [
                for (final e in entries)
                  Builder(
                    builder: (context) {
                      final status = statusOf(e);
                      final selected = e.tab.id == selectedId;
                      final label = showProject
                          ? '${e.project.name} · ${e.tab.name}'
                          : e.tab.name;
                      return TuiContextMenuRegion<String>(
                        entries: const [
                          TuiMenuItem(
                            value: 'remove',
                            label: 'Remove agent…',
                            destructive: true,
                          ),
                          TuiMenuDivider(),
                          TuiMenuItem(
                            value: 'top',
                            label: 'Move tabs to the top',
                          ),
                        ],
                        onSelected: (v) =>
                            v == 'remove' ? onRemove(e) : onMoveToTop(),
                        child: Semantics(
                          button: true,
                          selected: selected,
                          label: '$label, ${_word(status)}',
                          child: InkWell(
                            key: ValueKey('agent-tab-${e.tab.id}'),
                            onTap: () => onSelect(e.tab.id),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: selected ? p.selection : null,
                                border: Border(
                                  left: BorderSide(
                                    color: selected
                                        ? p.green
                                        : Colors.transparent,
                                    width: 3,
                                  ),
                                ),
                              ),
                              child: Row(
                                children: [
                                  TuiText(
                                    _glyph(status),
                                    tone: _tone(status),
                                    size: 12,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: TuiText(
                                      label,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (status != AgentTabStatus.running)
                                    TuiText(
                                      _word(status),
                                      tone: _tone(status),
                                      size: 10,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ...extra,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A file opened in full beside the agents.
class _FileTab {
  _FileTab(this.path, this.line);
  final String path;
  int? line;
  String get name => path.split('/').last;
}
