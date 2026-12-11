import 'dart:async';

import 'package:flutter/foundation.dart';

import 'agent_cli.dart';
import 'workspace.dart';

/// The workspaces of one host as an Agent mode window shows them: read from
/// the host, changed only through `ws put --if-updated`, so two devices never
/// overwrite each other. A write that lost the race reloads and says so in
/// [notice].
class AgentWorkspaces extends ChangeNotifier {
  AgentWorkspaces(this.cli);

  final AgentCli cli;

  List<Workspace> _workspaces = const [];
  List<Workspace> get workspaces => _workspaces;

  Map<String, String> _states = const {};

  /// `running`, `sleeping` or `exited` of a tab's agent, or null when it has
  /// not been started.
  String? stateOf(String ws, String tab) => _states['$ws/$tab'];

  String? _selected;
  String? get selectedId => _selected;
  Workspace? get selected {
    for (final w in _workspaces) {
      if (w.id == _selected) return w;
    }
    return null;
  }

  /// The project picked in the rail; null when the workspace's own name was,
  /// which shows every agent of every project.
  String? _selectedProject;
  String? get selectedProjectId => _selectedProject;
  AgentProject? get selectedProject =>
      _selectedProject == null ? null : selected?.project(_selectedProject!);

  String? _selectedTab;
  String? get selectedTabId => _selectedTab;

  /// The tabs on show: the project's agents, or all the workspace's.
  List<({AgentProject project, AgentTab tab})> get visibleTabs {
    final ws = selected;
    if (ws == null) return const [];
    return [
      for (final p in ws.projects)
        if (_selectedProject == null || p.id == _selectedProject)
          for (final t in p.tabs) (project: p, tab: t),
    ];
  }

  ({AgentProject project, AgentTab tab})? get selectedTab {
    for (final v in visibleTabs) {
      if (v.tab.id == _selectedTab) return v;
    }
    return null;
  }

  /// Said once and cleared by whoever shows it (a toast).
  String? notice;

  bool _loaded = false;
  bool get loaded => _loaded;
  String? error;

  bool _disposed = false;
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _fixTab() {
    final tabs = visibleTabs;
    if (!tabs.any((v) => v.tab.id == _selectedTab)) {
      _selectedTab = tabs.firstOrNull?.tab.id;
    }
  }

  /// The workspace's own name: all its agents.
  void selectWorkspace(String id) {
    _selected = id;
    _selectedProject = null;
    _fixTab();
    _changed();
  }

  void selectProject(String wsId, String projectId) {
    _selected = wsId;
    _selectedProject = projectId;
    _fixTab();
    _changed();
  }

  void selectTab(String id) {
    if (_selectedTab == id) return;
    _selectedTab = id;
    _changed();
  }

  /// A tab shown in the workspace-wide view that belongs to another project
  /// than the one picked: not needed, the view shows all.

  /// Reads the workspaces and the agents' states; keeps the selection where
  /// it still exists.
  Future<void> load() async {
    try {
      final list = await cli.workspaces();
      _workspaces = _workspaces;
      error = null;
      await refreshStates(notify: false);
    } on AgentCliException catch (e) {
      error = e.message;
    } catch (_) {
      error = 'Could not read the workspaces from the host.';
    }
    _loaded = true;
    if (selected == null) {
      _selected = _workspaces.firstOrNull?.id;
      _selectedProject = null;
    } else if (_selectedProject != null && selectedProject == null) {
      _selectedProject = null;
    }
    _fixTab();
    _changed();
  }

  Future<void> refreshStates({bool notify = true}) async {
    try {
      final agents = await cli.agents();
      _states = {for (final a in agents) '${a.ws}/${a.tab}': a.state};
      if (notify) _changed();
    } catch (_) {
      // States are a nicety; the lists stand without them.
    }
  }

  /// A relay told a tab's agent went to sleep, woke or exited.
  void setState(String ws, String tab, String state) {
    _states = {..._states, '$ws/$tab': state};
    _changed();
  }

  Future<void> _conflicted() async {
    notice = 'This workspace was changed from another device. Reloaded.';
    await load();
  }

  /// Applies [change] to the host's workspace [id] and stores it. False when
  /// the host's copy had moved on (it is reloaded and [notice] set).
  Future<Workspace?> _mutate(
    String id,
    Workspace Function(Workspace current) change,
  ) async {
    final current = _workspaces.where((w) => w.id == id).firstOrNull;
    if (current == null) return null;
    try {
      final stored = await cli.put(change(current), ifUpdated: current.updated);
      _workspaces = [for (final w in _workspaces) w.id == id ? stored : w];
      _changed();
      return stored;
    } on WorkspaceConflict {
      await _conflicted();
      return null;
    }
  }

  /// A new workspace with its first project, named after the folder, and
  /// that project's first agent tab, "main"; selected.
  Future<Workspace?> create({
    required String name,
    required String path,
    String? projectName,
  }) async {
    final id = uniqueAgentId(
      agentIdFrom(name, fallback: 'workspace'),
      _workspaces.map((w) => w.id),
    );
    final label = projectName == null || projectName.trim().isEmpty
        ? folderName(path)
        : projectName.trim();
    final pid = agentIdFrom(label, fallback: 'project');
    final base = Workspace(
      id: id,
      name: name,
      projects: [AgentProject(id: pid, name: label, path: path)],
    );
    final first = AgentTab(
      id: newAgentTabId(base, base.projects.first, 'main'),
      name: 'main',
    );
    final ws = base.withProject(base.projects.first.copyWith(tabs: [first]));
    try {
      final stored = await cli.put(ws, ifUpdated: 'new');
      _workspaces = [..._workspaces, stored];
      _selected = id;
      _selectedProject = pid;
      _selectedTab = first.id;
      _changed();
      return stored;
    } on WorkspaceConflict {
      await _conflicted();
      return null;
    }
  }

  Future<bool> rename(String id, String name) async =>
      await _mutate(id, (w) => w.copyWith(name: name)) != null;

  /// Deletes the workspace after stopping its agents.
  Future<bool> delete(String id) async {
    final ws = _workspaces.where((w) => w.id == id).firstOrNull;
    if (ws == null) return false;
    for (final tab in ws.allTabs) {
      try {
        await cli.stop(id, tab.id);
      } catch (_) {
        // Not running: nothing to stop.
      }
    }
    await cli.delete(id);
    _workspaces = [
      for (final w in _workspaces)
        if (w.id != id) w,
    ];
    if (_selected == id) {
      _selected = _workspaces.firstOrNull?.id;
      _selectedProject = null;
      _fixTab();
    }
    _changed();
    return true;
  }

  /// Adds a project (any folder on the host) to [wsId].
  Future<AgentProject?> addProject(
    String wsId, {
    required String name,
    required String path,
  }) async {
    final ws = _workspaces.where((w) => w.id == wsId).firstOrNull;
    if (ws == null) return null;
    final label = name.trim().isEmpty ? folderName(path) : name.trim();
    final project = AgentProject(
      id: uniqueAgentId(
        agentIdFrom(label, fallback: 'project'),
        ws.projects.map((p) => p.id),
      ),
      name: label,
      path: path,
    );
    final stored = await _mutate(
      wsId,
      (w) => w.copyWith(projects: [...w.projects, project]),
    );
    if (stored == null) return null;
    selectProject(wsId, project.id);
    return project;
  }

  /// Removes a project, its agents stopped first.
  Future<bool> removeProject(String wsId, String projectId) async {
    final ws = _workspaces.where((w) => w.id == wsId).firstOrNull;
    final project = ws?.project(projectId);
    if (ws == null || project == null) return false;
    for (final t in project.tabs) {
      try {
        await cli.stop(wsId, t.id);
      } catch (_) {}
    }
    final stored = await _mutate(
      wsId,
      (w) => w.copyWith(
        projects: [
          for (final p in w.projects)
            if (p.id != projectId) p,
        ],
      ),
    );
    if (stored == null) return false;
    if (_selectedProject == projectId) _selectedProject = null;
    _fixTab();
    _changed();
    return true;
  }

  /// Adds the agent [name] to [projectId] of [wsId] and starts it. Null when
  /// the write lost a race.
  Future<AgentTab?> addTab(
    String wsId,
    String projectId, {
    required String name,
    String? model,
    String? permissionMode,
  }) async {
    final ws = _workspaces.where((w) => w.id == wsId).firstOrNull;
    final project = ws?.project(projectId);
    if (ws == null || project == null) return null;
    final tab = AgentTab(
      id: newAgentTabId(ws, project, name),
      name: name,
      model: model == null || model == 'default' ? null : model,
      permission: permissionMode == null || permissionMode == 'default'
          ? null
          : permissionMode,
    );
    final stored = await _mutate(
      wsId,
      (w) => w.withProject(
        (w.project(projectId) ?? project).copyWith(
          tabs: [...(w.project(projectId) ?? project).tabs, tab],
        ),
      ),
    );
    if (stored == null) return null;
    _selected = wsId;
    _selectedTab = tab.id;
    _changed();
    await ensureStarted(wsId, tab.id, permissionMode: permissionMode);
    return tab;
  }

  /// Removes a tab: its agent is stopped first.
  Future<bool> removeTab(String wsId, String tabId) async {
    try {
      await cli.stop(wsId, tabId);
    } catch (_) {}
    final stored = await _mutate(
      wsId,
      (w) => w.copyWith(
        projects: [
          for (final p in w.projects)
            p.copyWith(
              tabs: [
                for (final t in p.tabs)
                  if (t.id != tabId) t,
              ],
            ),
        ],
      ),
    );
    if (stored == null) return false;
    _fixTab();
    _changed();
    return true;
  }

  /// Makes sure the tab's agent runs: a new one, or the saved session
  /// resumed (a no-op where it already runs), in its project's folder. Saves
  /// the session id the first time. Gives the session id.
  Future<String?> ensureStarted(
    String wsId,
    String tabId, {
    String? permissionMode,
  }) {
    // One start of a tab at a time: a second `start` that finds the first
    // still setting the agent up is refused by the host.
    final key = '$wsId/$tabId';
    return _starting[key] ??=
        _ensureStarted(
          wsId,
          tabId,
          permissionMode: permissionMode,
        ).whenComplete(() {
          // A block: a returned future would make this wait for itself.
          _starting.remove(key);
        });
  }

  final Map<String, Future<String?>> _starting = {};

  Future<String?> _ensureStarted(
    String wsId,
    String tabId, {
    String? permissionMode,
  }) async {
    final ws = _workspaces.where((w) => w.id == wsId).firstOrNull;
    final project = ws?.projectOfTab(tabId);
    final tab = project?.tabs.where((t) => t.id == tabId).firstOrNull;
    if (ws == null || project == null || tab == null) return null;
    final session = await cli.start(
      ws: wsId,
      tab: tabId,
      cwd: project.path,
      name: '${project.name} · ${tab.name}',
      model: tab.model,
      permissionMode: _mode(permissionMode ?? tab.permission),
      resume: tab.session,
    );
    // Already running or sleeping stays as it is: start is a no-op then.
    _states = {
      ..._states,
      '$wsId/$tabId': _states['$wsId/$tabId'] ?? 'running',
    };
    if (tab.session != session) {
      await _mutate(wsId, (w) {
        final p = w.projectOfTab(tabId);
        if (p == null) return w;
        return w.withProject(
          p.copyWith(
            tabs: [
              for (final t in p.tabs)
                t.id == tabId ? t.copyWith(session: session) : t,
            ],
          ),
        );
      });
    } else {
      _changed();
    }
    return session;
  }

  /// `default` is the absence of a flag.
  static String? _mode(String? m) => m == null || m == 'default' ? null : m;

  /// Agents of [projectId] by state: (running or working, sleeping).
  ({int agents, int sleeping}) counts(String wsId, AgentProject project) {
    var sleeping = 0;
    for (final t in project.tabs) {
      if (stateOf(wsId, t.id) == 'sleeping') sleeping++;
    }
    return (agents: project.tabs.length, sleeping: sleeping);
  }
}
