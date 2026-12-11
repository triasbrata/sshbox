// ignore_for_file: sort_child_properties_last

import 'package:flutter/material.dart';

import '../../agent/workspace.dart';
import '../../chat/claude_chat.dart' show ChatModel;
import '../tui.dart';

/// Picks a folder on the host, starting at the given path; null when
/// cancelled.
typedef PickFolder = Future<String?> Function(String start);

/// A name and a folder: a new workspace (with its first project) or a new
/// project. The folder may be any folder on the host.
class NameAndFolder {
  const NameAndFolder(this.name, this.path);
  final String name;
  final String path;
}

Future<NameAndFolder?> askNameAndFolder(
  BuildContext context, {
  required String title,
  required String nameLabel,
  required String confirmLabel,
  required PickFolder pickFolder,
  required String startFolder,
  bool nameRequired = true,
}) => showDialog<NameAndFolder>(
  context: context,
  builder: (ctx) => _NameAndFolderDialog(
    title: title,
    nameLabel: nameLabel,
    confirmLabel: confirmLabel,
    pickFolder: pickFolder,
    startFolder: startFolder,
    nameRequired: nameRequired,
  ),
);

class _NameAndFolderDialog extends StatefulWidget {
  const _NameAndFolderDialog({
    required this.title,
    required this.nameLabel,
    required this.confirmLabel,
    required this.pickFolder,
    required this.startFolder,
    required this.nameRequired,
  });

  final String title;
  final String nameLabel;
  final String confirmLabel;
  final PickFolder pickFolder;
  final String startFolder;
  final bool nameRequired;

  @override
  State<_NameAndFolderDialog> createState() => _NameAndFolderDialogState();
}

class _NameAndFolderDialogState extends State<_NameAndFolderDialog> {
  final _name = TextEditingController();
  late final _path = TextEditingController(text: widget.startFolder);
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _path.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    final path = _path.text.trim();
    if (widget.nameRequired && name.isEmpty) {
      return setState(() => _error = 'Give it a name.');
    }
    if (!path.startsWith('/') && !path.startsWith('~')) {
      return setState(() => _error = 'The folder is a path on the host.');
    }
    Navigator.pop(context, NameAndFolder(name, path));
  }

  Future<void> _choose() async {
    final picked = await widget.pickFolder(_path.text.trim());
    if (picked != null && mounted) setState(() => _path.text = picked);
  }

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: widget.title,
    maxWidth: 460,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TuiField(
          label: widget.nameLabel,
          controller: _name,
          autofocus: true,
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 14),
        TuiField(
          label: 'Folder on the host',
          controller: _path,
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TuiButton(
            label: 'Choose folder…',
            variant: TuiButtonVariant.ghost,
            logName: 'Agent choose folder',
            onPressed: _choose,
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          TuiText(_error!, tone: TuiTextTone.red, size: 12),
        ],
      ],
    ),
    actions: [
      TuiButton(
        label: 'Cancel',
        variant: TuiButtonVariant.ghost,
        logName: 'Agent dialog cancel',
        onPressed: () => Navigator.pop(context),
      ),
      TuiButton(
        label: widget.confirmLabel,
        logName: 'Agent dialog confirm',
        onPressed: _submit,
      ),
    ],
  );
}

/// What a new agent is made with.
class NewAgent {
  const NewAgent({
    required this.projectId,
    required this.name,
    required this.model,
    required this.permission,
  });
  final String projectId;
  final String name;
  final String model;

  /// A `--permission-mode` value; `default` asks for everything.
  final String permission;
}

const agentPermissionChoices = [
  ('default', 'Ask for each tool'),
  ('acceptEdits', 'Accept edits'),
  ('plan', 'Plan only'),
  ('bypassPermissions', 'Allow everything'),
];

/// A new agent: its name, its model and permission mode, and which project
/// when the workspace has several ([project] is the one preselected).
Future<NewAgent?> askNewAgent(
  BuildContext context, {
  required List<AgentProject> projects,
  AgentProject? project,
}) => showDialog<NewAgent>(
  context: context,
  builder: (ctx) => _NewAgentDialog(projects: projects, project: project),
);

class _NewAgentDialog extends StatefulWidget {
  const _NewAgentDialog({required this.projects, this.project});
  final List<AgentProject> projects;
  final AgentProject? project;

  @override
  State<_NewAgentDialog> createState() => _NewAgentDialogState();
}

class _NewAgentDialogState extends State<_NewAgentDialog> {
  final _name = TextEditingController();
  late String _project = (widget.project ?? widget.projects.first).id;
  String _model = ChatModel.defaultAlias;
  String _permission = 'default';
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isEmpty) return setState(() => _error = 'Give it a name.');
    Navigator.pop(
      context,
      NewAgent(
        projectId: _project,
        name: name,
        model: _model,
        permission: _permission,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: 'New agent',
    maxWidth: 460,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.projects.length > 1) ...[
          const TuiText('Project', tone: TuiTextTone.muted, size: 11),
          const SizedBox(height: 4),
          TuiSelect<String>(
            options: [for (final p in widget.projects) (p.id, p.name)],
            value: _project,
            onChanged: (v) => setState(() => _project = v),
          ),
          const SizedBox(height: 14),
        ],
        TuiField(
          label: 'Name',
          controller: _name,
          autofocus: true,
          onSubmitted: (_) => _submit(),
        ),
        const SizedBox(height: 14),
        const TuiText('Model', tone: TuiTextTone.muted, size: 11),
        const SizedBox(height: 4),
        TuiSelect<String>(
          options: [for (final m in ChatModel.choices) (m.alias, m.label)],
          value: _model,
          onChanged: (v) => setState(() => _model = v),
        ),
        const SizedBox(height: 14),
        const TuiText('Permissions', tone: TuiTextTone.muted, size: 11),
        const SizedBox(height: 4),
        TuiSelect<String>(
          options: agentPermissionChoices,
          value: _permission,
          onChanged: (v) => setState(() => _permission = v),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          TuiText(_error!, tone: TuiTextTone.red, size: 12),
        ],
      ],
    ),
    actions: [
      TuiButton(
        label: 'Cancel',
        variant: TuiButtonVariant.ghost,
        logName: 'Agent dialog cancel',
        onPressed: () => Navigator.pop(context),
      ),
      TuiButton(label: 'Add agent', logName: 'Agent add', onPressed: _submit),
    ],
  );
}

/// One line of text, for renaming.
Future<String?> askText(
  BuildContext context, {
  required String title,
  required String label,
  String initial = '',
  String confirmLabel = 'Save',
}) => showDialog<String>(
  context: context,
  builder: (ctx) {
    final c = TextEditingController(text: initial);
    return TuiDialog(
      title: title,
      child: TuiField(
        label: label,
        controller: c,
        autofocus: true,
        onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
      ),
      actions: [
        TuiButton(
          label: 'Cancel',
          variant: TuiButtonVariant.ghost,
          logName: 'Agent dialog cancel',
          onPressed: () => Navigator.pop(ctx),
        ),
        TuiButton(
          label: confirmLabel,
          logName: 'Agent dialog confirm',
          onPressed: () => Navigator.pop(ctx, c.text.trim()),
        ),
      ],
    );
  },
);
