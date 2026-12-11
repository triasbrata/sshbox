import 'package:shared_preferences/shared_preferences.dart';

import '../chat/claude_chat.dart';

/// One change a tool made to a file: what was there and what is there now.
/// A whole-file write has nothing for [before].
class FileEdit {
  const FileEdit({required this.before, required this.after});
  final String before;
  final String after;
}

/// A file the agent wrote or edited, with what it did to it.
class ChangedFile {
  ChangedFile({required this.path}) : edits = [];

  final String path;
  final List<FileEdit> edits;
  int added = 0;
  int removed = 0;

  /// Where in the conversation the last change was, which orders the list.
  int lastIndex = 0;

  String get name => path.split('/').last;
}

int _lines(String s) {
  if (s.isEmpty) return 0;
  final n = '\n'.allMatches(s).length;
  return s.endsWith('\n') ? n : n + 1;
}

/// A path as the host will read it: kept as it is when absolute or `~`,
/// otherwise taken from [root], with `.` and `..` folded.
String resolveAgentPath(String path, String root) {
  if (path.startsWith('/') || path == '~' || path.startsWith('~/')) {
    return _fold(path);
  }
  final base = root.endsWith('/') ? root.substring(0, root.length - 1) : root;
  return _fold('$base/$path');
}

String _fold(String path) {
  final home = path.startsWith('~');
  final abs = path.startsWith('/');
  final out = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (out.isNotEmpty && out.last != '~') out.removeLast();
      continue;
    }
    out.add(part);
  }
  final joined = out.join('/');
  if (home) return joined;
  return abs ? '/$joined' : joined;
}

/// What the tool calls of a conversation did to files: the files written or
/// edited by Write, Edit, MultiEdit and NotebookEdit, newest first, with
/// their before and after and the lines added and removed. Only a call that
/// came back without an error counts: a refused or failed one changed nothing.
List<ChangedFile> changedFiles(List<ChatEntry> entries, {String root = '/'}) {
  final byPath = <String, ChangedFile>{};
  for (final (i, e) in entries.indexed) {
    if (e is! ChatToolRun || !e.done || e.failed) continue;
    final input = e.input;
    String? file;
    final edits = <FileEdit>[];
    switch (e.name) {
      case 'Write':
        file = _str(input['file_path']);
        edits.add(FileEdit(before: '', after: _str(input['content']) ?? ''));
      case 'Edit':
        file = _str(input['file_path']);
        edits.add(
          FileEdit(
            before: _str(input['old_string']) ?? '',
            after: _str(input['new_string']) ?? '',
          ),
        );
      case 'MultiEdit':
        file = _str(input['file_path']);
        if (input['edits'] case final List list) {
          for (final x in list) {
            if (x is Map) {
              edits.add(
                FileEdit(
                  before: _str(x['old_string']) ?? '',
                  after: _str(x['new_string']) ?? '',
                ),
              );
            }
          }
        }
      case 'NotebookEdit':
        file = _str(input['notebook_path']);
        edits.add(FileEdit(before: '', after: _str(input['new_source']) ?? ''));
    }
    if (file == null || file.isEmpty || edits.isEmpty) continue;
    final path = resolveAgentPath(file, root);
    final c = byPath.putIfAbsent(path, () => ChangedFile(path: path));
    for (final edit in edits) {
      c.edits.add(edit);
      c.added += _lines(edit.after);
      c.removed += _lines(edit.before);
    }
    c.lastIndex = i;
  }
  return byPath.values.toList()
    ..sort((a, b) => b.lastIndex.compareTo(a.lastIndex));
}

String? _str(Object? v) => v is String ? v : null;

/// A file path found in text, and the line after a colon when it has one.
class PathMention {
  const PathMention(this.start, this.end, this.path, this.line);
  final int start;
  final int end;
  final String path;
  final int? line;
}

const _extensions =
    'dart|go|rs|ts|tsx|js|jsx|mjs|cjs|py|rb|java|kt|kts|swift|c|h|cc|cpp|hpp|cs|'
    'php|sh|bash|zsh|md|mdx|json|yaml|yml|toml|xml|html|css|scss|sql|txt|lock|'
    'mod|sum|gradle|proto|vue|svelte|ini|conf|env|cfg|ex|exs|erl|lua|zig|nix|tf';

final _pathPattern = RegExp(
  r'(?<![\w/.~@:\-])@?((?:~/|\.{1,2}/|/)?(?:[\w.\-]+/)*[\w\-]+(?:\.[\w\-]+)*\.(?:'
  '$_extensions'
  r'))(?::(\d{1,7}))?(?![\w/])',
);

/// The file paths in [text], as Claude writes them: `src/auth.go`,
/// `src/auth.go:42`, `@lib/main.dart`, `~/notes.md`, `/etc/hosts.conf`.
/// URLs and version numbers are not paths.
List<PathMention> findPaths(String text) => [
  for (final m in _pathPattern.allMatches(text))
    PathMention(
      m.start,
      m.end,
      m.group(1)!,
      m.group(2) == null ? null : int.tryParse(m.group(2)!),
    ),
];

/// The scheme of the links [linkifyPaths] makes.
const fileLinkScheme = 'jeansh-file';

/// [text] with each file path in its prose made a Markdown link that the
/// conversation turns into a peek: `[src/auth.go:42](jeansh-file:…)`. Fenced
/// code and inline code stay as they are, and so does a path already inside a
/// link.
String linkifyPaths(String text) {
  final out = StringBuffer();
  final fence = RegExp(r'^(```|~~~)', multiLine: true);
  var inFence = false;
  for (final line in text.split('\n')) {
    if (fence.hasMatch(line.trimLeft())) {
      inFence = !inFence;
      out.writeln(line);
      continue;
    }
    out.writeln(inFence ? line : _linkifyLine(line));
  }
  final s = out.toString();
  return text.endsWith('\n') ? s : s.substring(0, s.length - 1);
}

String _linkifyLine(String line) {
  // Split on inline code spans and existing links; only the prose between
  // them is looked at.
  final skip = RegExp(r'`[^`]*`|\[[^\]]*\]\([^)]*\)|<[^>]*>');
  final out = StringBuffer();
  var at = 0;
  for (final m in skip.allMatches(line)) {
    out.write(_linkifyProse(line.substring(at, m.start)));
    out.write(m.group(0));
    at = m.end;
  }
  out.write(_linkifyProse(line.substring(at)));
  return out.toString();
}

String _linkifyProse(String s) {
  if (s.isEmpty) return s;
  final out = StringBuffer();
  var at = 0;
  for (final m in findPaths(s)) {
    out.write(s.substring(at, m.start));
    final shown = s.substring(m.start, m.end);
    final href =
        '$fileLinkScheme:${Uri.encodeComponent(m.path)}'
        '${m.line == null ? '' : '#L${m.line}'}';
    out.write('[${shown.replaceAll(']', r'\]')}]($href)');
    at = m.end;
  }
  out.write(s.substring(at));
  return out.toString();
}

/// A tapped link of [linkifyPaths], back as a path and a line; null for any
/// other link.
({String path, int? line})? parseFileLink(String? href) {
  if (href == null || !href.startsWith('$fileLinkScheme:')) return null;
  final rest = href.substring(fileLinkScheme.length + 1);
  final hash = rest.indexOf('#L');
  final enc = hash < 0 ? rest : rest.substring(0, hash);
  final line = hash < 0 ? null : int.tryParse(rest.substring(hash + 2));
  try {
    return (path: Uri.decodeComponent(enc), line: line);
  } on FormatException {
    return null;
  }
}

/// The files opened lately from one agent, newest first, kept on this device.
class AgentRecentFiles {
  AgentRecentFiles(this.hostId, this.ws, this.tab, {this.keep = 12});

  final String hostId;
  final String ws;
  final String tab;
  final int keep;

  String get _key => 'sshbox.agent.files.recent.$hostId.$ws.$tab';

  Future<List<String>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList(_key) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  Future<List<String>> touch(String path) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = [
        path,
        for (final e in prefs.getStringList(_key) ?? const <String>[])
          if (e != path) e,
      ].take(keep).toList();
      await prefs.setStringList(_key, list);
      return list;
    } catch (_) {
      return [path];
    }
  }
}
