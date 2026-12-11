// ignore_for_file: sort_child_properties_last

import 'dart:async';

import 'package:flutter/material.dart';

import '../../agent/agent_files.dart';
import '../../agent/agent_git.dart';
import '../../agent/agent_layout.dart';
import '../../files/file_browser.dart';
import '../tui.dart';

/// Asks the panel to peek at a file, from a path tapped in the conversation.
class PeekRequest {
  const PeekRequest(this.path, this.line, this.nonce);
  final String path;
  final int? line;

  /// A new request for the same file is a new nonce.
  final int nonce;
}

enum _Kind { file, diff }

enum _View { changes, full, diff }

class _Peek {
  _Peek(this.kind, this.path, {this.line, this.git, required this.view});

  final _Kind kind;
  final String path;
  int? line;
  final GitFile? git;
  _View view;

  /// How many edits of the agent's the file had when it was read: more now
  /// is what the banner is for.
  int seenEdits = 0;
  Future<RemoteText>? full;
  Future<String>? diff;

  String get id => '${kind.name}:$path';
  String get name => path.split('/').last;
}

/// The right panel of an agent: File (changed by the agent, recently opened)
/// and, in a git work tree, Git (read-only status), with a peek viewer that
/// widens the panel. Minimized it is a rail of icons with badges.
class AgentRightPanel extends StatefulWidget {
  const AgentRightPanel({
    super.key,
    required this.browser,
    required this.root,
    required this.changed,
    required this.recent,
    required this.onOpenFull,
    required this.onPeeked,
    this.git,
    this.request,
    this.fullPage = false,
  });

  final FileBrowser browser;

  /// The project's folder, which relative paths are taken from.
  final String root;
  final List<ChangedFile> changed;
  final List<String> recent;
  final AgentGit? git;
  final PeekRequest? request;

  /// Opens the file in the editor, as a tab or a page.
  final void Function(String path, int? line) onOpenFull;

  /// A file was peeked: for the recently opened list.
  final void Function(String path) onPeeked;

  /// Fills a page of its own, as on a phone: no rail, no resizing.
  final bool fullPage;

  @override
  State<AgentRightPanel> createState() => _AgentRightPanelState();
}

class _AgentRightPanelState extends State<AgentRightPanel> {
  final List<_Peek> _peeks = [];
  String? _current;
  int _handled = 0;

  _Peek? get _peek {
    for (final p in _peeks) {
      if (p.id == _current) return p;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    agentLayout.addListener(_changed);
    widget.git?.addListener(_changed);
    _take(widget.request);
  }

  @override
  void didUpdateWidget(AgentRightPanel old) {
    super.didUpdateWidget(old);
    if (old.git != widget.git) {
      old.git?.removeListener(_changed);
      widget.git?.addListener(_changed);
    }
    _take(widget.request);
  }

  @override
  void dispose() {
    agentLayout.removeListener(_changed);
    widget.git?.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _take(PeekRequest? r) {
    if (r == null || r.nonce == _handled) return;
    _handled = r.nonce;
    final path = resolveAgentPath(r.path, widget.root);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _openFile(path, line: r.line);
    });
  }

  ChangedFile? _changedFor(String path) {
    for (final c in widget.changed) {
      if (c.path == path) return c;
    }
    return null;
  }

  void _openFile(String path, {int? line}) {
    final change = _changedFor(path);
    final existing = _peeks.where((p) => p.id == 'file:$path').firstOrNull;
    final peek =
        existing ??
        (_Peek(
          _Kind.file,
          path,
          line: line,
          view: change != null && line == null ? _View.changes : _View.full,
        )..seenEdits = change?.edits.length ?? 0);
    if (existing == null) {
      _peeks.add(peek);
    } else if (line != null) {
      peek
        ..line = line
        ..view = _View.full;
    }
    _show(peek);
    widget.onPeeked(path);
  }

  void _openDiff(GitFile file) {
    final path = resolveAgentPath(file.path, widget.root);
    if (file.untracked) return _openFile(path);
    final id = 'diff:$path';
    final peek =
        _peeks.where((p) => p.id == id).firstOrNull ??
        (_Peek(_Kind.diff, path, git: file, view: _View.diff)
          ..diff = widget.git?.diff(file.path));
    if (!_peeks.contains(peek)) _peeks.add(peek);
    _show(peek);
  }

  void _show(_Peek peek) {
    setState(() => _current = peek.id);
    // From the rail the panel comes back at its normal width.
    if (agentLayout.panel == AgentPanelState.minimized && !widget.fullPage) {
      unawaited(agentLayout.setPanel(AgentPanelState.normal));
    }
  }

  void _close(_Peek peek) {
    setState(() {
      final i = _peeks.indexOf(peek);
      _peeks.remove(peek);
      if (_current == peek.id) {
        _current = _peeks.isEmpty
            ? null
            : _peeks[(i - 1).clamp(0, _peeks.length - 1)].id;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final state = agentLayout.panel;
    if (!widget.fullPage && state == AgentPanelState.minimized) {
      return _rail(p);
    }
    final peeking = _peek != null;
    final screen = MediaQuery.sizeOf(context).width;
    final width = widget.fullPage
        ? null
        : state == AgentPanelState.expanded
        ? screen * 0.5
        : peeking
        ? agentLayout.panelWidth.clamp(520.0, screen * 0.5)
        : agentLayout.panelWidth;
    final body = Container(
      decoration: BoxDecoration(
        color: p.sidebar,
        border: widget.fullPage
            ? null
            : Border(left: BorderSide(color: p.border)),
      ),
      child: Column(
        children: [
          _header(p, peeking),
          Expanded(child: peeking ? _peekBody(p) : _sections(p)),
        ],
      ),
    );
    if (widget.fullPage) return body;
    return SizedBox(
      key: const ValueKey('agent-panel'),
      width: width,
      child: Stack(
        children: [
          Positioned.fill(child: body),
          if (state == AgentPanelState.normal)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: 6,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  key: const ValueKey('agent-panel-resize'),
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (d) => agentLayout.dragPanelWidth(
                    agentLayout.panelWidth - d.delta.dx,
                  ),
                  onHorizontalDragEnd: (_) => agentLayout.savePanelWidth(),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ---- rail -----------------------------------------------------------------

  Widget _rail(TermulPalette p) {
    final git = widget.git;
    Widget icon(
      String key,
      IconData icon,
      String tip,
      int count,
      VoidCallback onTap,
    ) => Tooltip(
      message: tip,
      child: InkWell(
        key: ValueKey(key),
        onTap: onTap,
        child: SizedBox(
          width: 36,
          height: 44,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(icon, size: 18, color: p.muted),
              if (count > 0)
                Positioned(
                  right: 2,
                  top: 4,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(
                      color: p.accent,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '$count',
                      style: TextStyle(
                        fontSize: 9,
                        color: p.bg,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    return Container(
      key: const ValueKey('agent-panel-rail'),
      width: 36,
      decoration: BoxDecoration(
        color: p.sidebar,
        border: Border(left: BorderSide(color: p.border)),
      ),
      child: Column(
        children: [
          icon(
            'rail-file',
            Icons.description_outlined,
            'File',
            widget.changed.length,
            () {
              unawaited(agentLayout.setFileCollapsed(false));
              unawaited(agentLayout.setPanel(AgentPanelState.normal));
            },
          ),
          if (git?.isRepo == true)
            icon(
              'rail-git',
              Icons.commit,
              'Git',
              git!.status!.files.length,
              () {
                unawaited(agentLayout.setGitCollapsed(false));
                unawaited(agentLayout.setPanel(AgentPanelState.normal));
              },
            ),
        ],
      ),
    );
  }

  // ---- header ---------------------------------------------------------------

  Widget _header(TermulPalette p, bool peeking) {
    final expanded = agentLayout.panel == AgentPanelState.expanded;
    return Container(
      height: 36,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: peeking
                ? ListView(
                    scrollDirection: Axis.horizontal,
                    children: [for (final peek in _peeks) _peekTab(p, peek)],
                  )
                : const Padding(
                    padding: EdgeInsets.only(left: 12),
                    child: TuiText('FILES', tone: TuiTextTone.muted, size: 11),
                  ),
          ),
          if (peeking)
            IconButton(
              tooltip: 'Back to the list',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.list, size: 16),
              onPressed: () => setState(() => _current = null),
            ),
          if (!widget.fullPage) ...[
            IconButton(
              key: const ValueKey('panel-expand'),
              tooltip: expanded ? 'Restore the panel' : 'Expand the panel',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                expanded ? Icons.close_fullscreen : Icons.open_in_full,
                size: 15,
              ),
              onPressed: () => agentLayout.setPanel(
                expanded ? AgentPanelState.normal : AgentPanelState.expanded,
              ),
            ),
            IconButton(
              key: const ValueKey('panel-minimize'),
              tooltip: 'Minimize the panel',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.chevron_right, size: 18),
              onPressed: () => agentLayout.setPanel(AgentPanelState.minimized),
            ),
          ],
        ],
      ),
    );
  }

  Widget _peekTab(TermulPalette p, _Peek peek) {
    final selected = peek.id == _current;
    return InkWell(
      key: ValueKey('peek-tab-${peek.id}'),
      onTap: () => setState(() => _current = peek.id),
      child: Container(
        padding: const EdgeInsets.only(left: 10, right: 2),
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
          children: [
            TuiText(
              peek.kind == _Kind.diff ? '${peek.name} · diff' : peek.name,
              size: 12,
            ),
            IconButton(
              tooltip: 'Close ${peek.name}',
              visualDensity: VisualDensity.compact,
              iconSize: 13,
              icon: const Icon(Icons.close),
              onPressed: () => _close(peek),
            ),
          ],
        ),
      ),
    );
  }

  // ---- the two sections -----------------------------------------------------

  Widget _sections(TermulPalette p) {
    final git = widget.git;
    final showGit = git?.isRepo == true;
    final file = _fileSection(p);
    if (!showGit) return file;
    return LayoutBuilder(
      builder: (context, box) {
        const head = 32.0;
        const handle = 9.0;
        final h = box.maxHeight;
        final fc = agentLayout.fileCollapsed;
        final gc = agentLayout.gitCollapsed;
        final double fileH;
        if (fc && gc) {
          fileH = head;
        } else if (fc) {
          fileH = head;
        } else if (gc) {
          fileH = h - head - handle;
        } else {
          fileH = (h * agentLayout.panelSplit).clamp(
            head * 2,
            h - head * 2 - handle,
          );
        }
        return Column(
          children: [
            SizedBox(height: fileH, child: file),
            if (!fc && !gc)
              MouseRegion(
                cursor: SystemMouseCursors.resizeRow,
                child: GestureDetector(
                  key: const ValueKey('agent-panel-split'),
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (d) =>
                      agentLayout.dragPanelSplit((fileH + d.delta.dy) / h),
                  onVerticalDragEnd: (_) => agentLayout.savePanelSplit(),
                  child: SizedBox(
                    height: handle,
                    child: Center(child: Container(height: 1, color: p.border)),
                  ),
                ),
              )
            else
              Divider(height: 1, color: p.border),
            Expanded(child: _gitSection(p, git!)),
          ],
        );
      },
    );
  }

  Widget _sectionHead(
    TermulPalette p,
    String title,
    bool collapsed,
    ValueChanged<bool> onCollapse, {
    String? detail,
    List<Widget> actions = const [],
    Key? key,
  }) => InkWell(
    key: key,
    onTap: () => onCollapse(!collapsed),
    child: Container(
      height: 32,
      padding: const EdgeInsets.only(left: 10, right: 2),
      child: Row(
        children: [
          TuiText(collapsed ? '▸' : '▾', size: 12, tone: TuiTextTone.muted),
          const SizedBox(width: 8),
          TuiText(title, size: 11, tone: TuiTextTone.muted),
          if (detail != null) ...[
            const SizedBox(width: 8),
            Expanded(
              child: TuiText(detail, size: 11, overflow: TextOverflow.ellipsis),
            ),
          ] else
            const Spacer(),
          ...actions,
        ],
      ),
    ),
  );

  Widget _fileSection(TermulPalette p) {
    final collapsed = agentLayout.fileCollapsed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionHead(
          p,
          'FILE',
          collapsed,
          (v) => agentLayout.setFileCollapsed(v),
          key: const ValueKey('section-file'),
        ),
        if (!collapsed)
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: 8),
              children: [
                _label('Changed by the agent'),
                if (widget.changed.isEmpty) _empty('Nothing yet.'),
                for (final c in widget.changed)
                  _row(
                    key: ValueKey('changed-${c.path}'),
                    name: c.name,
                    dir: _dir(c.path),
                    onTap: () => _openFile(c.path),
                    trailing: _counts(c.added, c.removed),
                  ),
                _label('Recently opened'),
                if (widget.recent.isEmpty) _empty('Nothing opened yet.'),
                for (final r in widget.recent)
                  _row(
                    key: ValueKey('recent-$r'),
                    name: r.split('/').last,
                    dir: _dir(r),
                    onTap: () => _openFile(r),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _gitSection(TermulPalette p, AgentGit git) {
    final collapsed = agentLayout.gitCollapsed;
    final s = git.status!;
    final sync = [
      if (s.ahead > 0) '↑${s.ahead}',
      if (s.behind > 0) '↓${s.behind}',
    ].join(' ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _sectionHead(
          p,
          'GIT',
          collapsed,
          (v) => agentLayout.setGitCollapsed(v),
          key: const ValueKey('section-git'),
          detail: '${s.branch}${sync.isEmpty ? '' : '  $sync'}',
          actions: [
            IconButton(
              key: const ValueKey('git-refresh'),
              tooltip: 'Refresh',
              visualDensity: VisualDensity.compact,
              iconSize: 15,
              icon: git.loading
                  ? const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    )
                  : const Icon(Icons.refresh),
              onPressed: git.refresh,
            ),
          ],
        ),
        if (!collapsed)
          Expanded(
            child: s.files.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(12),
                    child: _empty('Working tree clean.'),
                  )
                : ListView(
                    children: [
                      for (final f in s.files)
                        _row(
                          key: ValueKey('git-${f.path}'),
                          name: f.name,
                          dir: _dir(f.path),
                          lead: f.mark,
                          onTap: () => _openDiff(f),
                          trailing: f.untracked
                              ? const TuiText(
                                  'new',
                                  size: 10,
                                  tone: TuiTextTone.cyan,
                                )
                              : _counts(f.added, f.removed),
                        ),
                    ],
                  ),
          ),
      ],
    );
  }

  String _dir(String path) {
    final i = path.lastIndexOf('/');
    return i <= 0 ? '' : path.substring(0, i);
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
    child: TuiText(text, size: 11, tone: TuiTextTone.muted),
  );

  Widget _empty(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
    child: TuiText(text, size: 11, tone: TuiTextTone.dim),
  );

  Widget _counts(int? a, int? r) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (a != null) TuiText('+$a', size: 11, tone: TuiTextTone.green),
      if (a != null && r != null) const SizedBox(width: 4),
      if (r != null) TuiText('−$r', size: 11, tone: TuiTextTone.red),
    ],
  );

  Widget _row({
    required Key key,
    required String name,
    required String dir,
    required VoidCallback onTap,
    Widget? trailing,
    String? lead,
  }) => InkWell(
    key: key,
    onTap: onTap,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          if (lead != null) ...[
            SizedBox(
              width: 14,
              child: TuiText(lead, size: 11, tone: TuiTextTone.yellow),
            ),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TuiText(name, size: 12, overflow: TextOverflow.ellipsis),
                if (dir.isNotEmpty)
                  TuiText(
                    dir,
                    size: 10,
                    tone: TuiTextTone.muted,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    ),
  );

  // ---- the peek -------------------------------------------------------------

  Widget _peekBody(TermulPalette p) {
    final peek = _peek!;
    final change = peek.kind == _Kind.file ? _changedFor(peek.path) : null;
    final stale = change != null && change.edits.length > peek.seenEdits;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      key: ValueKey('peek-${peek.id}'),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: p.border)),
          ),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (change != null)
                _toggle('Agent changes', peek.view == _View.changes, () {
                  setState(() => peek.view = _View.changes);
                }),
              if (peek.kind == _Kind.diff)
                _toggle('Diff', peek.view == _View.diff, () {
                  setState(() => peek.view = _View.diff);
                }),
              _toggle(
                'Full file',
                peek.view == _View.full,
                () => setState(() => peek.view = _View.full),
              ),
              TuiButton(
                label: 'Open full',
                variant: TuiButtonVariant.ghost,
                logName: 'Agent open full',
                onPressed: () => widget.onOpenFull(peek.path, peek.line),
              ),
            ],
          ),
        ),
        if (stale)
          Container(
            key: const ValueKey('peek-banner'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: p.selection,
            child: Row(
              children: [
                const Expanded(
                  child: TuiText(
                    'Changed by the agent · reload',
                    size: 11,
                    tone: TuiTextTone.yellow,
                  ),
                ),
                TuiButton(
                  label: 'Reload',
                  variant: TuiButtonVariant.ghost,
                  logName: 'Agent reload peek',
                  onPressed: () => setState(() {
                    peek
                      ..seenEdits = change.edits.length
                      ..full = null;
                  }),
                ),
              ],
            ),
          ),
        Expanded(child: _viewOf(p, peek, change)),
      ],
    );
  }

  Widget _toggle(String label, bool on, VoidCallback onTap) => TuiButton(
    label: label,
    variant: on ? TuiButtonVariant.primary : TuiButtonVariant.ghost,
    logName: 'Agent peek view',
    onPressed: onTap,
  );

  Widget _viewOf(TermulPalette p, _Peek peek, ChangedFile? change) {
    switch (peek.view) {
      case _View.changes:
        return _ChangesView(edits: change?.edits ?? const []);
      case _View.diff:
        return FutureBuilder<String>(
          future: peek.diff,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Center(
                child: TuiText('Reading the diff…', tone: TuiTextTone.muted),
              );
            }
            if (snap.hasError) {
              return Center(
                child: TuiText('${snap.error}', tone: TuiTextTone.red),
              );
            }
            final text = snap.data ?? '';
            return text.trim().isEmpty
                ? const Center(
                    child: TuiText(
                      'No changes against HEAD.',
                      tone: TuiTextTone.muted,
                    ),
                  )
                : _DiffText(text: text);
          },
        );
      case _View.full:
        peek.full ??= widget.browser.readText(peek.path);
        return FutureBuilder<RemoteText>(
          key: ValueKey('${peek.id}-${identityHashCode(peek.full)}'),
          future: peek.full,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Center(
                child: TuiText('Reading the file…', tone: TuiTextTone.muted),
              );
            }
            if (snap.hasError) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: TuiText('${snap.error}', tone: TuiTextTone.red),
                ),
              );
            }
            return _FileText(text: snap.data!.text, line: peek.line);
          },
        );
    }
  }
}

const _lineHeight = 18.0;

TextStyle _mono(BuildContext context, {Color? color}) => TextStyle(
  fontFamily: TermulFonts.mono,
  fontSize: 12,
  height: _lineHeight / 12,
  color: color ?? TermulThemeData.of(context).palette.text,
);

/// A file read-only with line numbers, scrolled to [line] and marking it.
class _FileText extends StatefulWidget {
  const _FileText({required this.text, this.line});
  final String text;
  final int? line;

  @override
  State<_FileText> createState() => _FileTextState();
}

class _FileTextState extends State<_FileText> {
  late final List<String> _lines = widget.text.split('\n');
  late final ScrollController _scroll = ScrollController(
    initialScrollOffset: widget.line == null
        ? 0
        : ((widget.line! - 6).clamp(0, _lines.length) * _lineHeight),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final width = '${_lines.length}'.length;
    return Scrollbar(
      controller: _scroll,
      child: ListView.builder(
        key: const ValueKey('peek-file'),
        controller: _scroll,
        itemExtent: _lineHeight,
        itemCount: _lines.length,
        itemBuilder: (context, i) {
          final at = widget.line == i + 1;
          return Container(
            color: at ? p.selection : null,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                SizedBox(
                  width: width * 8.0 + 10,
                  child: Text(
                    '${i + 1}',
                    textAlign: TextAlign.right,
                    style: _mono(context, color: p.dim),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _lines[i],
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.clip,
                    style: _mono(context),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// What the agent changed in a file, edit by edit: what was there in red, what
/// is there now in green.
class _ChangesView extends StatelessWidget {
  const _ChangesView({required this.edits});
  final List<FileEdit> edits;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    if (edits.isEmpty) {
      return const Center(
        child: TuiText('No changes.', tone: TuiTextTone.muted),
      );
    }
    return ListView(
      key: const ValueKey('peek-changes'),
      padding: const EdgeInsets.all(8),
      children: [
        for (final (i, e) in edits.indexed) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
            child: TuiText(
              edits.length == 1
                  ? 'Change'
                  : 'Change ${i + 1} of ${edits.length}',
              size: 11,
              tone: TuiTextTone.muted,
            ),
          ),
          for (final l
              in e.before.isEmpty ? const <String>[] : e.before.split('\n'))
            _line('-', l, p.red, context),
          for (final l
              in e.after.isEmpty ? const <String>[] : e.after.split('\n'))
            _line('+', l, p.green, context),
        ],
      ],
    );
  }

  Widget _line(String mark, String text, Color color, BuildContext context) =>
      Container(
        color: color.withValues(alpha: 0.12),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 14,
              child: Text(mark, style: _mono(context, color: color)),
            ),
            Expanded(child: Text(text, style: _mono(context))),
          ],
        ),
      );
}

/// A unified diff as git printed it, its lines coloured.
class _DiffText extends StatelessWidget {
  const _DiffText({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final lines = text.split('\n');
    return ListView.builder(
      key: const ValueKey('peek-diff'),
      padding: const EdgeInsets.all(8),
      itemCount: lines.length,
      itemBuilder: (context, i) {
        final l = lines[i];
        final color = l.startsWith('+') && !l.startsWith('+++')
            ? p.green
            : l.startsWith('-') && !l.startsWith('---')
            ? p.red
            : l.startsWith('@@')
            ? p.cyan
            : null;
        return Container(
          color: color?.withValues(alpha: 0.12),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Text(
            l.isEmpty ? ' ' : l,
            style: _mono(
              context,
              color: color != null && l.startsWith('@@') ? color : null,
            ),
          ),
        );
      },
    );
  }
}
