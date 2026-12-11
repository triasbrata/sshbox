import 'dart:async';

import 'package:flutter/foundation.dart';

import 'agent_cli.dart' show agentQuote;

/// One changed path of a work tree, as `git status` says it.
class GitFile {
  const GitFile({
    required this.path,
    this.from,
    required this.staged,
    required this.unstaged,
    this.untracked = false,
    this.conflicted = false,
    this.added,
    this.removed,
  });

  final String path;

  /// Where a rename came from.
  final String? from;

  /// The status letters of the index and of the work tree (`M`, `A`, `D`,
  /// `R`, `?`), or null where there is no change on that side.
  final String? staged;
  final String? unstaged;
  final bool untracked;
  final bool conflicted;

  /// Lines added and removed against HEAD, staged and unstaged together;
  /// null for a binary file or an untracked one, which have no diff yet.
  final int? added;
  final int? removed;

  String get name => path.split('/').last;

  /// A one letter mark for the row.
  String get mark => untracked
      ? '?'
      : conflicted
      ? '!'
      : (staged ?? unstaged ?? 'M');

  GitFile withCounts(int? a, int? r) => GitFile(
    path: path,
    from: from,
    staged: staged,
    unstaged: unstaged,
    untracked: untracked,
    conflicted: conflicted,
    added: a,
    removed: r,
  );
}

/// A work tree's branch, how far it is from its upstream, and what changed.
class GitStatus {
  const GitStatus({
    required this.branch,
    this.upstream,
    this.ahead = 0,
    this.behind = 0,
    this.files = const [],
  });
  final String branch;
  final String? upstream;
  final int ahead;
  final int behind;
  final List<GitFile> files;
}

String _unquote(String p) {
  if (p.length < 2 || !p.startsWith('"') || !p.endsWith('"')) return p;
  final body = p.substring(1, p.length - 1);
  final out = StringBuffer();
  for (var i = 0; i < body.length; i++) {
    final c = body[i];
    if (c == r'\' && i + 1 < body.length) {
      final n = body[++i];
      out.write(switch (n) {
        'n' => '\n',
        't' => '\t',
        _ => n,
      });
    } else {
      out.write(c);
    }
  }
  return out.toString();
}

String? _side(String c) => c == '.' ? null : c;

/// Parses `git status --porcelain=v2 -b` and, after it, `git diff --numstat
/// HEAD`, which [parseGitStatus] takes as [numstat].
GitStatus parseGitStatus(String status, {String numstat = ''}) {
  var branch = '';
  String? upstream;
  var ahead = 0;
  var behind = 0;
  final files = <GitFile>[];
  for (final line in status.split('\n')) {
    if (line.isEmpty) continue;
    if (line.startsWith('# branch.head ')) {
      branch = line.substring(14).trim();
    } else if (line.startsWith('# branch.upstream ')) {
      upstream = line.substring(18).trim();
    } else if (line.startsWith('# branch.ab ')) {
      final m = RegExp(r'\+(\d+) -(\d+)').firstMatch(line);
      if (m != null) {
        ahead = int.parse(m.group(1)!);
        behind = int.parse(m.group(2)!);
      }
    } else if (line.startsWith('# ')) {
      continue;
    } else if (line.startsWith('1 ')) {
      // 1 XY sub mH mI mW hH hI path
      final f = line.split(' ');
      if (f.length < 9) continue;
      final xy = f[1];
      files.add(
        GitFile(
          path: _unquote(f.sublist(8).join(' ')),
          staged: _side(xy[0]),
          unstaged: _side(xy[1]),
        ),
      );
    } else if (line.startsWith('2 ')) {
      // 2 XY sub mH mI mW hH hI Xscore path<TAB>orig
      final tab = line.indexOf('\t');
      final head = (tab < 0 ? line : line.substring(0, tab)).split(' ');
      if (head.length < 10) continue;
      final xy = head[1];
      files.add(
        GitFile(
          path: _unquote(head.sublist(9).join(' ')),
          from: tab < 0 ? null : _unquote(line.substring(tab + 1)),
          staged: _side(xy[0]),
          unstaged: _side(xy[1]),
        ),
      );
    } else if (line.startsWith('u ')) {
      // u XY sub m1 m2 m3 mW h1 h2 h3 path
      final f = line.split(' ');
      if (f.length < 11) continue;
      files.add(
        GitFile(
          path: _unquote(f.sublist(10).join(' ')),
          staged: _side(f[1][0]),
          unstaged: _side(f[1][1]),
          conflicted: true,
        ),
      );
    } else if (line.startsWith('? ')) {
      files.add(
        GitFile(
          path: _unquote(line.substring(2)),
          staged: null,
          unstaged: null,
          untracked: true,
        ),
      );
    }
  }
  final counts = parseNumstat(numstat);
  return GitStatus(
    branch: branch.isEmpty ? 'HEAD' : branch,
    upstream: upstream,
    ahead: ahead,
    behind: behind,
    files: [
      for (final f in files)
        counts.containsKey(f.path)
            ? f.withCounts(counts[f.path]!.$1, counts[f.path]!.$2)
            : f,
    ],
  );
}

/// `git diff --numstat` as added and removed lines by path; a binary file
/// (`-` for both) has null counts. A rename's `{a => b}` is expanded to the
/// new path.
Map<String, (int?, int?)> parseNumstat(String out) {
  final result = <String, (int?, int?)>{};
  for (final line in out.split('\n')) {
    final parts = line.split('\t');
    if (parts.length < 3) continue;
    final a = int.tryParse(parts[0]);
    final r = int.tryParse(parts[1]);
    final path = _newPath(_unquote(parts.sublist(2).join('\t')));
    result[path] = (a, r);
  }
  return result;
}

String _newPath(String p) {
  final brace = RegExp(r'^(.*)\{(.*) => (.*)\}(.*)$').firstMatch(p);
  if (brace != null) {
    final joined = '${brace.group(1)}${brace.group(3)}${brace.group(4)}';
    return joined.replaceAll('//', '/');
  }
  final arrow = p.indexOf(' => ');
  return arrow < 0 ? p : p.substring(arrow + 4);
}

/// The folder step shared by the commands that run in a project: `~` is the
/// home folder, and `$1` is the folder.
const _cdFolder =
    r'd=$1; case $d in "~") d=$HOME;; "~/"*) d=$HOME/${d#"~/"};; esac; ';

/// What the host runs to say whether [folder] is in a git work tree and, if
/// so, its status and numstat, in the words [parseGitProbe] reads.
String gitProbeCommand(String folder) =>
    "sh -c '$_cdFolder"
    r'cd "$d" 2>/dev/null || { echo NOGIT; exit 0; }; '
    r'command -v git >/dev/null 2>&1 || { echo NOGIT; exit 0; }; '
    r'[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = true ] || '
    r'{ echo NOGIT; exit 0; }; '
    r'echo GITSTATUS; git -c core.quotePath=false status --porcelain=v2 -b '
    r'2>/dev/null; echo GITNUMSTAT; '
    r'git -c core.quotePath=false diff --numstat HEAD 2>/dev/null; echo GITEND'
    "' sh ${agentQuote(folder)}";

/// The answer of [gitProbeCommand]: null when the folder is in no work tree.
GitStatus? parseGitProbe(String out) {
  final lines = out.split('\n');
  final s = lines.indexWhere((l) => l.trim() == 'GITSTATUS');
  if (s < 0) return null;
  final n = lines.indexWhere((l) => l.trim() == 'GITNUMSTAT');
  final end = lines.indexWhere((l) => l.trim() == 'GITEND');
  if (n < 0) return null;
  return parseGitStatus(
    lines.sublist(s + 1, n).join('\n'),
    numstat: lines.sublist(n + 1, end < 0 ? lines.length : end).join('\n'),
  );
}

/// What the host runs to print the diff of [file] against HEAD, staged and
/// unstaged together, as git writes it, at most 400 KB of it.
String gitDiffCommand(String folder, String file) =>
    "sh -c '$_cdFolder"
    r'cd "$d" 2>/dev/null || exit 1; '
    r'git -c core.quotePath=false diff --no-color --no-ext-diff --no-textconv '
    r'HEAD -- "$2" 2>&1 | head -c 400000'
    "' sh ${agentQuote(folder)} ${agentQuote(file)}";

typedef GitRun = Future<String> Function(String command);

/// The git state of one project's folder, read from the host. Null [status]
/// with [probed] true means the folder is in no work tree.
class AgentGit extends ChangeNotifier {
  AgentGit(this._run, this.folder);

  final GitRun _run;
  final String folder;

  GitStatus? status;
  bool probed = false;
  bool loading = false;
  String? error;
  bool _disposed = false;
  int _gen = 0;

  bool get isRepo => status != null;

  Future<void> refresh() async {
    final gen = ++_gen;
    loading = true;
    notifyListeners();
    try {
      final out = await _run(gitProbeCommand(folder));
      if (_disposed || gen != _gen) return;
      status =
          parseGitProbe(out) ??
          const GitStatus(branch: 'none', upstream: null, ahead: 0, behind: 0, files: []);
      error = null;
    } catch (e) {
      if (_disposed || gen != _gen) return;
      error = '$e';
    }
    probed = true;
    loading = false;
    notifyListeners();
  }

  /// The diff of one file against HEAD, as text.
  Future<String> diff(String file) => _run(gitDiffCommand(folder, file));

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
