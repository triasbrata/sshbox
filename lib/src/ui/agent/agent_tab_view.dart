// ignore_for_file: sort_child_properties_last

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../agent/agent_chat.dart';
import '../../agent/agent_files.dart';
import '../../agent/workspace.dart';
import '../../chat/claude_chat.dart';
import '../../session/session_manager.dart';
import '../chat_ask_card.dart';
import '../composer_chips.dart';
import '../chat_page.dart' show drawAgentEntry;
import '../terminal_page.dart' show openUrl;
import '../toast.dart';
import '../tui.dart';

/// What a tab view is told about the tab it shows.
class AgentTabContext {
  const AgentTabContext({
    required this.session,
    required this.workspace,
    required this.project,
    required this.tab,
    required this.chat,
    this.dormant = false,
    this.onStart,
    this.revealUuid,
    this.onRevealed,
    this.onPeek,
  });

  final LiveSession session;
  final Workspace workspace;
  final AgentProject project;
  final AgentTab tab;

  /// Null until the agent is started and attached.
  final AgentChat? chat;

  /// The agent is not running and opening it did not start it (a search hit
  /// opened it): [onStart] resumes it when the user asks.
  final bool dormant;
  final VoidCallback? onStart;

  /// A message to scroll to and flash, by transcript uuid; [onRevealed] says
  /// it was dealt with.
  final String? revealUuid;
  final VoidCallback? onRevealed;

  /// A file path in the conversation was tapped: peek at it, at its line.
  final void Function(String path, int? line)? onPeek;
}

/// The conversation of one agent, its composer and, below, its terminal.
class AgentTabView extends StatefulWidget {
  const AgentTabView({super.key, required this.tabContext, this.terminal});

  final AgentTabContext tabContext;

  /// The collapsible terminal under the composer.
  final Widget Function(BuildContext context, AgentTabContext tab)? terminal;

  @override
  State<AgentTabView> createState() => _AgentTabViewState();
}

class _AgentTabViewState extends State<AgentTabView> {
  final _scroll = ScrollController();
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _follow = true;
  int _seen = 0;
  ChatEntry? _target;
  final _targetKey = GlobalKey();
  ChatEntry? _flash;
  Timer? _flashTimer;
  int _minBuilt = 1 << 30;
  int _maxBuilt = -1;

  AgentChat? get _chat => widget.tabContext.chat;

  @override
  void initState() {
    super.initState();
    _chat?.addListener(_onChat);
    _maybeReveal();
    _scroll.addListener(() {
      if (!_scroll.hasClients) return;
      final p = _scroll.position;
      _follow = p.maxScrollExtent - p.pixels < 80;
    });
  }

  @override
  void didUpdateWidget(AgentTabView old) {
    super.didUpdateWidget(old);
    if (old.tabContext.chat != widget.tabContext.chat) {
      old.tabContext.chat?.removeListener(_onChat);
      _chat?.addListener(_onChat);
      _seen = 0;
    }
    if (old.tabContext.revealUuid != widget.tabContext.revealUuid ||
        old.tabContext.chat != widget.tabContext.chat) {
      _maybeReveal();
    }
  }

  String? _revealing;

  void _maybeReveal() {
    final uuid = widget.tabContext.revealUuid;
    final chat = _chat;
    if (uuid == null || chat == null || _revealing == uuid) return;
    _revealing = uuid;
    unawaited(() async {
      final found = await chat.reveal(uuid);
      if (!mounted) return;
      final entry = chat.entryOfUuid(uuid);
      if (found && entry != null) {
        _follow = false;
        setState(() => _target = entry);
        _seek(entry, 0);
      }
      widget.tabContext.onRevealed?.call();
    }());
  }

  /// Brings [entry] on screen: a list built as it is scrolled does not know
  /// where a row is, so it jumps to where the row should be and walks the way
  /// it was missed until the row is built, then scrolls it into view.
  void _seek(ChatEntry entry, int tries) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || _target != entry) return;
      final ctx = _targetKey.currentContext;
      if (ctx != null) {
        unawaited(
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.15,
            duration: const Duration(milliseconds: 150),
          ),
        );
        setState(() => _flash = entry);
        _flashTimer?.cancel();
        _flashTimer = Timer(const Duration(milliseconds: 1600), () {
          if (mounted) setState(() => _flash = null);
        });
        return;
      }
      if (tries > 60) return;
      final entries = _chat?.entries ?? const <ChatEntry>[];
      final at = entries.indexOf(entry);
      final p = _scroll.position;
      double to;
      if (tries == 0 || _maxBuilt < 0) {
        to = entries.length <= 1
            ? 0
            : p.maxScrollExtent * at / (entries.length - 1);
      } else if (at < _minBuilt) {
        to = p.pixels - p.viewportDimension * 0.8;
      } else {
        to = p.pixels + p.viewportDimension * 0.8;
      }
      _minBuilt = 1 << 30;
      _maxBuilt = -1;
      _scroll.jumpTo(to.clamp(0.0, p.maxScrollExtent));
      setState(() {});
      _seek(entry, tries + 1);
    });
  }

  @override
  void dispose() {
    _chat?.removeListener(_onChat);
    _flashTimer?.cancel();
    _scroll.dispose();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChat() {
    if (!mounted) return;
    setState(() {});
    final n = _chat?.entries.length ?? 0;
    if (_follow && n != _seen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
    _seen = n;
  }

  void _send() {
    final chat = _chat;
    if (chat == null) return;
    final text = _text.text;
    if (text.trim().isEmpty) return;
    if (chat.send(text)) {
      _text.clear();
      _follow = true;
      _focus.requestFocus();
    } else {
      showToast(
        context,
        'Not sent: not attached to the agent yet.',
        type: TuiToastType.warning,
      );
    }
  }

  void _link(String text, String? href, String title) {
    final file = parseFileLink(href);
    if (file != null) {
      widget.tabContext.onPeek?.call(file.path, file.line);
      return;
    }
    final url = Uri.tryParse(href ?? '');
    if (url != null && url.hasScheme) {
      unawaited(openUrl(context, url));
    }
  }

  /// What Claude says, with the file paths in it made links to peek at.
  ChatEntry _linked(ChatEntry e) =>
      e is ChatSaid && !e.mine && widget.tabContext.onPeek != null
      ? ChatSaid(linkifyPaths(e.text), mine: false)
      : e;

  @override
  Widget build(BuildContext context) {
    final t = widget.tabContext;
    final chat = _chat;
    if (chat == null && t.dormant) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const TuiText(
              'This agent is not running.',
              tone: TuiTextTone.muted,
            ),
            const SizedBox(height: 4),
            const TuiText(
              'Opening it from a search does not start it.',
              tone: TuiTextTone.muted,
              size: 11,
            ),
            const SizedBox(height: 12),
            TuiButton(
              label: 'Start ${t.tab.name}',
              logName: 'Agent start',
              onPressed: t.onStart,
            ),
          ],
        ),
      );
    }
    if (chat == null) {
      return Center(
        child: TuiText('Starting ${t.tab.name}…', tone: TuiTextTone.muted),
      );
    }
    final p = TermulThemeData.of(context).palette;
    final entries = chat.entries;
    return Column(
      children: [
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
            itemCount: entries.length,
            itemBuilder: (context, i) {
              if (i < _minBuilt) _minBuilt = i;
              if (i > _maxBuilt) _maxBuilt = i;
              return Container(
                key: identical(entries[i], _target) ? _targetKey : null,
                color: identical(entries[i], _flash) ? p.selection : null,
                padding: const EdgeInsets.only(bottom: 10),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 820),
                    child: drawAgentEntry(
                      _linked(entries[i]),
                      onTapLink: _link,
                      question: (q) => ChatAskCard(
                        key: ObjectKey(q.ask),
                        ask: q.ask,
                        hint: chat.askHint(q.ask),
                        onAnswer: (ask, answers) =>
                            chat.answerAsk(ask, answers),
                        onDecline: chat.declineAsk,
                      ),
                      permission: (r) => PermissionCard(
                        key: ObjectKey(r),
                        request: r,
                        onAllow: () => chat.allow(r),
                        onDeny: () => chat.deny(r),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        _StatusLine(chat: chat),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: p.border)),
          ),
          child: Row(
            children: [
              Expanded(
                child: TuiInput(
                  controller: _text,
                  focusNode: _focus,
                  hint: 'Message ${t.tab.name}…',
                  onSubmitted: (_) => _send(),
                ),
              ),
              const SizedBox(width: 8),
              if (chat.permission != null) ...[
                // Claude's mode, changed for every device: live, or for Bypass
                // by the relay starting Claude again with --resume.
                ModeChip(
                  mode: chat.permission!,
                  enabled: chat.canChange,
                  disabledHint: 'Not attached to the agent.',
                  onPick: (mode) async {
                    if (mode == chat.permission) return;
                    if (mode == ChatPermission.bypass &&
                        !await confirmBypass(context, restarts: true)) {
                      return;
                    }
                    if (!chat.setPermission(mode) && context.mounted) {
                      showToast(
                        context,
                        'Not changed: not attached to the agent yet.',
                        type: TuiToastType.warning,
                      );
                    }
                  },
                ),
                const SizedBox(width: 8),
              ],
              InfoChip(
                listenable: chat,
                onPickModel: (alias) => chat.setModel(alias),
                onPickEffort: (level) {
                  if (level != null) chat.setEffort(level);
                },
                info: () {
                  final id = chat.modelId ?? t.tab.model;
                  return ComposerInfo(
                    modelId: id,
                    modelName:
                        ChatModel.shortName(id) ??
                        ChatModel.shortName(chat.modelAlias),
                    modelAlias: chat.modelAlias,
                    effort: chat.effort,
                    contextTokens: chat.context?.recounting ?? false
                        ? null
                        : chat.context?.tokens,
                    contextWindow: chat.context?.window,
                    tokensIn: chat.tokensIn,
                    tokensOut: chat.tokensOut,
                    costUsd: chat.costUsd,
                    limits: chat.quota?.windows ?? const [],
                    title: t.tab.name,
                    canPickModel: chat.canChange,
                    canPickEffort: chat.canChange,
                  );
                },
              ),
              const SizedBox(width: 8),
              TuiButton(label: 'Send', logName: 'Agent send', onPressed: _send),
            ],
          ),
        ),
        ?widget.terminal?.call(context, t),
      ],
    );
  }
}

class _StatusLine extends StatelessWidget {
  const _StatusLine({required this.chat});
  final AgentChat chat;

  @override
  Widget build(BuildContext context) {
    final String? text;
    var tone = TuiTextTone.muted;
    switch (chat.link) {
      case AgentLink.connecting:
        text = 'Attaching to the agent…';
      case AgentLink.reconnecting:
        text = 'Connection to the agent lost, trying again…';
        tone = TuiTextTone.yellow;
      case AgentLink.closed:
        text = chat.error ?? 'The agent is not running.';
        tone = TuiTextTone.red;
      case AgentLink.live:
        if (chat.sleep == 'sleeping') {
          text = 'Sleeping. A message wakes it.';
        } else if (chat.sleep == 'waking') {
          text = 'Waking up…';
          tone = TuiTextTone.yellow;
        } else if (chat.working) {
          text = 'Working…';
          tone = TuiTextTone.yellow;
        } else {
          text = null;
        }
    }
    if (text == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: TuiText(text, tone: tone, size: 12),
      ),
    );
  }
}

/// Claude asks to use a tool: Allow or Deny, and nothing else, answered from
/// any device. Once answered, here or elsewhere, it says what became of it.
class PermissionCard extends StatelessWidget {
  const PermissionCard({
    super.key,
    required this.request,
    required this.onAllow,
    required this.onDeny,
  });

  final ChatPermissionRequest request;
  final VoidCallback onAllow;
  final VoidCallback onDeny;

  String get _summary {
    final s = ChatToolRun(
      id: '',
      name: request.tool,
      input: request.input,
    ).summary;
    return s.length > 400 ? '${s.substring(0, 400)}…' : s;
  }

  String get _details {
    try {
      final j = const JsonEncoder.withIndent('  ').convert(request.input);
      return j.length > 1200 ? '${j.substring(0, 1200)}…' : j;
    } catch (_) {
      return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    final pending = request.pending;
    final (word, tone) = switch (request.state) {
      PermissionState.pending => ('Permission needed', TuiTextTone.yellow),
      PermissionState.allowed => ('Allowed', TuiTextTone.green),
      PermissionState.denied => ('Denied', TuiTextTone.red),
      PermissionState.answeredElsewhere => (
        'Answered on ${request.answeredBy ?? 'another device'}',
        TuiTextTone.muted,
      ),
      PermissionState.withdrawn => ('No longer needed', TuiTextTone.muted),
    };
    return Container(
      key: ValueKey('permission-${request.requestId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.sidebar,
        border: Border.all(color: pending ? p.yellow : p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [TuiText(word, tone: tone, bold: true)]),
          const SizedBox(height: 8),
          Text.rich(
            TextSpan(
              children: [
                const TextSpan(text: 'Claude wants to run '),
                TextSpan(
                  text: request.tool,
                  style: TextStyle(color: p.muted),
                ),
                if (_summary.isNotEmpty) ...[
                  const TextSpan(text: ': '),
                  TextSpan(
                    text: _summary,
                    style: TextStyle(
                      fontFamily: TermulFonts.mono,
                      backgroundColor: p.selection,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (pending) ...[
            if (_details.isNotEmpty && _details != '{}')
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                dense: true,
                title: const TuiText(
                  'Details',
                  tone: TuiTextTone.muted,
                  size: 11,
                ),
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SelectableText(
                      _details,
                      style: TextStyle(
                        fontFamily: TermulFonts.mono,
                        fontSize: 11,
                        color: p.muted,
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                TuiButton(
                  label: 'Allow',
                  logName: 'Agent allow',
                  onPressed: onAllow,
                ),
                const SizedBox(width: 8),
                TuiButton(
                  label: 'Deny',
                  variant: TuiButtonVariant.danger,
                  logName: 'Agent deny',
                  onPressed: onDeny,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
