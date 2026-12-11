import 'package:flutter/material.dart';

import '../../agent/agent_chat.dart';
import '../../agent/workspace.dart';
import '../../session/session_manager.dart';
import '../tui.dart';

/// What a tab view is told about the tab it shows.
class AgentTabContext {
  const AgentTabContext({
    required this.session,
    required this.workspace,
    required this.project,
    required this.tab,
    required this.chat,
  });

  final LiveSession session;
  final Workspace workspace;
  final AgentProject project;
  final AgentTab tab;

  /// Null until the agent is started and attached.
  final AgentChat? chat;
}

/// The conversation of one agent, its composer and its terminal.
class AgentTabView extends StatelessWidget {
  const AgentTabView({super.key, required this.tabContext});

  final AgentTabContext tabContext;

  @override
  Widget build(BuildContext context) => Center(
    child: TuiText('Starting ${tabContext.tab.name}…', tone: TuiTextTone.muted),
  );
}
