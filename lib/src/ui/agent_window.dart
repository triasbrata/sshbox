import 'dart:async';

import 'package:flutter/material.dart';

import '../agent/agent_ensure.dart';
import '../agent/agent_install.dart';
import '../data/secret_store.dart';
import '../models/host_profile.dart';
import '../session/session_manager.dart';
import 'agent/agent_shell.dart';
import 'connect_sheet.dart';
import 'tui.dart';

/// Opens the session an Agent mode window runs on: one connection, made in
/// the connect sheet, that every channel of the window goes over.
typedef AgentConnect = Future<LiveSession?> Function(
  BuildContext context,
  SessionManager sessions,
  HostProfile host,
);

/// Makes sure jeansh-agent is on the host, asking first when it must.
typedef AgentEnsure = Future<AgentInstall> Function(
  LiveSession session,
  BuildContext context,
);

/// An Agent mode window: one SSH connection to [host] with Claude Code agents
/// kept alive on it by jeansh-agent. First the connection, then the consent
/// to install the helper (declining explains and closes the window, with
/// nothing installed), then the workspaces.
class AgentWindowPage extends StatefulWidget {
  const AgentWindowPage({
    super.key,
    required this.host,
    required this.sessions,
    required this.secrets,
    required this.onClose,
    this.transport,
    @visibleForTesting this.connect,
    @visibleForTesting this.ensure,
    @visibleForTesting this.body,
  });

  final HostProfile host;

  /// The window's own tab manager, which makes the session but never shows
  /// it as a tab: this window is not a tab strip.
  final SessionManager sessions;
  final SecretStore secrets;

  /// Closes the window (or, where there is one window only, the page).
  final VoidCallback onClose;
  final TransportMaker? transport;
  final AgentConnect? connect;
  final AgentEnsure? ensure;

  /// What fills the window once the helper is there; the workspaces.
  final Widget Function(BuildContext context, LiveSession session)? body;

  @override
  State<AgentWindowPage> createState() => _AgentWindowPageState();
}

enum _Phase { connecting, installing, ready, declined, failed }

class _AgentWindowPageState extends State<AgentWindowPage> {
  _Phase _phase = _Phase.connecting;
  LiveSession? _session;
  String? _message;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    // After the first frame: the sheet needs the window's navigator.
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_start()));
  }

  Future<void> _start() async {
    if (!mounted) return;
    setState(() => _phase = _Phase.connecting);
    final LiveSession? session;
    final connect = widget.connect ?? _connect;
    session = await connect(context, widget.sessions, widget.host);
    if (!mounted) {
      session?.dispose();
      return;
    }
    if (session == null) {
      // The sheet was closed before it connected: nothing to show.
      return _close();
    }
    _session = session;
    setState(() => _phase = _Phase.installing);
    final ensure = widget.ensure ?? ((s, c) => ensureAgent(s, ctx: c));
    final result = await ensure(session, context);
    if (!mounted) return;
    switch (result.status) {
      case AgentStatus.installed:
        setState(() => _phase = _Phase.ready);
      case AgentStatus.declined:
        setState(() => _phase = _Phase.declined);
      case AgentStatus.failed:
        setState(() {
          _phase = _Phase.failed;
          _message = result.message;
        });
    }
  }

  Future<LiveSession?> _connect(
    BuildContext context,
    SessionManager sessions,
    HostProfile host,
  ) async {
    // A session of its own, never added to the strip: its shell is only the
    // connection's anchor.
    final session = sessions.create(host, transport: widget.transport);
    final kept = await connectInSheet(
      context,
      session,
      secrets: widget.secrets,
      inTab: (_) {},
    );
    if (!kept) {
      session.dispose();
      return null;
    }
    return session;
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    widget.onClose();
  }

  @override
  void dispose() {
    _session?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    if (_phase == _Phase.ready && session != null) {
      return widget.body?.call(context, session) ??
          AgentWorkspaceView(
            session: session,
            onClose: _close,
            onReconnect: () => connectInSheet(
              context,
              session,
              secrets: widget.secrets,
              inTab: (_) {},
            ),
          );
    }
    return switch (_phase) {
      _Phase.declined => _Notice(
        title: 'Agent mode needs jeansh-agent',
        text:
            'Agent mode keeps Claude Code running on the server with a small '
            'helper, jeansh-agent. Nothing was installed on '
            '${widget.host.displayName}. Turn Agent mode off in the host\'s '
            'settings to open it as a plain terminal, or open it again to '
            'install the helper.',
        onClose: _close,
        closeLabel: 'Close window',
      ),
      _Phase.failed => _Notice(
        title: 'Agent mode could not start',
        text: _message ?? 'jeansh-agent could not be set up on this host.',
        onClose: _close,
        closeLabel: 'Close window',
        onRetry: () => unawaited(_retry()),
      ),
      _ => _Notice(
        title: widget.host.displayName,
        text: _phase == _Phase.connecting
            ? 'Connecting…'
            : 'Checking jeansh-agent on the host…',
        onClose: _close,
        closeLabel: 'Cancel',
      ),
    };
  }

  Future<void> _retry() async {
    final session = _session;
    if (session == null) return _start();
    setState(() => _phase = _Phase.installing);
    final ensure = widget.ensure ?? ((s, c) => ensureAgent(s, ctx: c));
    final result = await ensure(session, context);
    if (!mounted) return;
    setState(() {
      _phase = result.status == AgentStatus.installed
          ? _Phase.ready
          : result.status == AgentStatus.declined
          ? _Phase.declined
          : _Phase.failed;
      _message = result.message;
    });
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.title,
    required this.text,
    required this.onClose,
    this.closeLabel = 'Close',
    this.onRetry,
  });

  final String title;
  final String text;
  final VoidCallback onClose;
  final String closeLabel;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final p = TermulThemeData.of(context).palette;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TuiText(title, bold: true, size: 15),
                  const SizedBox(height: 12),
                  Text(text, style: Theme.of(context).textTheme.bodyMedium),
                  const SizedBox(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (onRetry != null) ...[
                        TuiButton(
                          label: 'Try again',
                          logName: 'Agent window retry',
                          onPressed: onRetry,
                        ),
                        const SizedBox(width: 8),
                      ],
                      TuiButton(
                        label: closeLabel,
                        variant: TuiButtonVariant.ghost,
                        logName: 'Agent window close',
                        onPressed: onClose,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
