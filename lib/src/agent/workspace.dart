import 'dart:convert';

/// One agent of a workspace: a Claude Code session kept alive on the host by
/// jeansh-agent, as `ws list` stores it.
class AgentTab {
  const AgentTab({
    required this.id,
    required this.name,
    this.session,
    this.model,
    this.permission,
  });

  /// `[a-z0-9-]{1,64}`: what `--tab` is given.
  final String id;
  final String name;

  /// The Claude session id, once `start` printed one.
  final String? session;
  final String? model;

  /// The `--permission-mode` the agent was made with, passed again when it
  /// is resumed; null asks for each tool.
  final String? permission;

  AgentTab copyWith({String? name, String? session, String? model}) => AgentTab(
    id: id,
    name: name ?? this.name,
    session: session ?? this.session,
    model: model ?? this.model,
    permission: permission,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'session': session,
    'model': ?model,
    'permission': ?permission,
  };

  static AgentTab? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || !validAgentId(id)) return null;
    return AgentTab(
      id: id,
      name: json['name'] is String ? json['name'] as String : id,
      session: json['session'] is String ? json['session'] as String : null,
      model: json['model'] is String ? json['model'] as String : null,
      permission: json['permission'] is String
          ? json['permission'] as String
          : null,
    );
  }
}

/// The ids jeansh-agent takes for workspaces and tabs.
final _idPattern = RegExp(r'^[a-z0-9-]{1,64}$');
bool validAgentId(String id) => _idPattern.hasMatch(id);

/// A name made into an id: lower case, letters, digits and dashes, at most 40
/// long, or [fallback] when nothing is left.
String agentIdFrom(String name, {String fallback = 'item'}) {
  final slug = name
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final cut = slug.length > 40 ? slug.substring(0, 40) : slug;
  final clean = cut.replaceAll(RegExp(r'-+$'), '');
  return clean.isEmpty ? fallback : clean;
}

/// [wanted] when no id in [taken] is it, else `wanted-2`, `wanted-3`…
String uniqueAgentId(String wanted, Iterable<String> taken) {
  final used = taken.toSet();
  if (!used.contains(wanted)) return wanted;
  for (var n = 2; ; n++) {
    final candidate = '$wanted-$n';
    if (!used.contains(candidate)) return candidate;
  }
}

/// A project of a workspace: any folder on the host, and the agents that work
/// in it.
class AgentProject {
  const AgentProject({
    required this.id,
    required this.name,
    required this.path,
    this.tabs = const [],
  });

  final String id;
  final String name;
  final String path;
  final List<AgentTab> tabs;

  AgentProject copyWith({String? name, String? path, List<AgentTab>? tabs}) =>
      AgentProject(
        id: id,
        name: name ?? this.name,
        path: path ?? this.path,
        tabs: tabs ?? this.tabs,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'path': path,
    'tabs': [for (final t in tabs) t.toJson()],
  };

  static AgentProject? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final path = json['path'];
    if (id is! String || !validAgentId(id) || path is! String) return null;
    return AgentProject(
      id: id,
      name: json['name'] is String && (json['name'] as String).isNotEmpty
          ? json['name'] as String
          : id,
      path: path,
      tabs: [
        if (json['tabs'] case final List tabs)
          for (final t in tabs) ?AgentTab.fromJson(t),
      ],
    );
  }
}

/// The last folder name of [path], for a project named after its folder.
String folderName(String path) {
  final parts = path.split('/').where((p) => p.isNotEmpty && p != '~');
  return parts.isEmpty ? 'home' : parts.last;
}

/// A workspace, the host's `~/.local/share/jeansh/workspaces/<id>.json`
/// (schema v2: projects, each with its folder and agents). [updated] is
/// stamped by the host on every put and is what a write names with
/// `--if-updated`. A v1 file, one folder and its tabs, is read as one project
/// named after the folder, and written back as v2.
class Workspace {
  const Workspace({
    required this.id,
    required this.name,
    this.projects = const [],
    this.updated = '',
    this.by = '',
  });

  final String id;
  final String name;
  final List<AgentProject> projects;
  final String updated;
  final String by;

  Iterable<AgentTab> get allTabs sync* {
    for (final p in projects) {
      yield* p.tabs;
    }
  }

  AgentProject? project(String id) {
    for (final p in projects) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// The project that holds the tab [tabId].
  AgentProject? projectOfTab(String tabId) {
    for (final p in projects) {
      if (p.tabs.any((t) => t.id == tabId)) return p;
    }
    return null;
  }

  Workspace copyWith({
    String? name,
    List<AgentProject>? projects,
    String? by,
  }) => Workspace(
    id: id,
    name: name ?? this.name,
    projects: projects ?? this.projects,
    updated: updated,
    by: by ?? this.by,
  );

  Workspace withProject(AgentProject next) => copyWith(
    projects: [for (final p in projects) p.id == next.id ? next : p],
  );

  Map<String, dynamic> toJson() => {
    'v': 2,
    'id': id,
    'name': name,
    'projects': [for (final p in projects) p.toJson()],
    'updated': updated,
    'by': by,
  };

  String encode() => jsonEncode(toJson());

  static Workspace? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || !validAgentId(id)) return null;
    final name = json['name'] is String && (json['name'] as String).isNotEmpty
        ? json['name'] as String
        : id;
    final updated = json['updated'] is String ? json['updated'] as String : '';
    final by = json['by'] is String ? json['by'] as String : '';
    if (json['v'] == 1 ||
        (json['projects'] == null && json['folder'] != null)) {
      final folder = json['folder'];
      if (folder is! String) return null;
      final label = folderName(folder);
      return Workspace(
        id: id,
        name: name,
        projects: [
          AgentProject(
            id: agentIdFrom(label, fallback: 'project'),
            name: label,
            path: folder,
            tabs: [
              if (json['tabs'] case final List tabs)
                for (final t in tabs) ?AgentTab.fromJson(t),
            ],
          ),
        ],
        updated: updated,
        by: by,
      );
    }
    return Workspace(
      id: id,
      name: name,
      projects: [
        if (json['projects'] case final List ps)
          for (final p in ps) ?AgentProject.fromJson(p),
      ],
      updated: updated,
      by: by,
    );
  }
}

/// The tmux session a tab's terminal runs in, the same from every device:
/// `ade-<workspace>-<tab id>`, the tab id being `<project>-<tab>`.
String agentTmuxName(String workspaceId, String tabId) =>
    'ade-$workspaceId-$tabId';

/// A tab's id: the project's, then the tab's own name, unique in the
/// workspace since the agent's state is keyed by workspace and tab.
String newAgentTabId(Workspace ws, AgentProject project, String name) =>
    uniqueAgentId(
      agentIdFrom('${project.id}-${agentIdFrom(name, fallback: 'agent')}'),
      ws.allTabs.map((t) => t.id),
    );
