import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/known_host_store.dart';
import '../models/host_profile.dart';
import '../session/duplicate_command.dart';
import '../session/local_transport.dart';
import '../session/session_manager.dart';
import '../telemetry/app_log.dart';
import 'termul/components.dart';
import 'toast.dart';

/// What Duplicate session does with what runs in the tab it copies.
enum DuplicateTabMode {
  /// Another shell in the same folder, running the same program again.
  run,

  /// A fresh shell, as it always was.
  empty,
}

/// Settings › Tabs › Duplicate tab.
class DuplicateTabSetting extends ValueNotifier<DuplicateTabMode> {
  DuplicateTabSetting() : super(DuplicateTabMode.run);

  static const _key = 'sshbox.tabs.duplicate';

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_key);
    value =
        DuplicateTabMode.values.where((m) => m.name == name).firstOrNull ??
        DuplicateTabMode.run;
  }

  Future<void> choose(DuplicateTabMode mode) async {
    value = mode;
    appLog.add('setting duplicate tab ${mode.name}');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, mode.name);
  }
}

final duplicateTab = DuplicateTabSetting();

/// A program trusted to run again in one folder of one host.
typedef TrustedProgram = ({
  String host,
  String label,
  String path,
  String program,
});

/// What the user let Duplicate session run without asking, per host.
///
/// A host is told apart by its user, address, port and pinned host key
/// fingerprints, not by its name: a host whose key changes, or another login,
/// has none of this host's trust.
class DuplicateTrust extends ChangeNotifier {
  static const _key = 'sshbox.tabs.duplicateTrust';

  final Map<String, String> _all = {};
  final List<TrustedProgram> _pairs = [];

  /// Host key to the label it was trusted under: every folder and program.
  Map<String, String> get trustedHosts => Map.unmodifiable(_all);

  List<TrustedProgram> get trustedPrograms => List.unmodifiable(_pairs);

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _all.clear();
    _pairs.clear();
    try {
      final json =
          jsonDecode(prefs.getString(_key) ?? '{}') as Map<String, dynamic>;
      for (final e in (json['all'] as List? ?? const []).cast<Map>()) {
        _all['${e['host']}'] = '${e['label']}';
      }
      for (final e in (json['pairs'] as List? ?? const []).cast<Map>()) {
        _pairs.add((
          host: '${e['host']}',
          label: '${e['label']}',
          path: '${e['path']}',
          program: '${e['program']}',
        ));
      }
    } catch (_) {
      // A damaged record trusts nothing.
      _all.clear();
      _pairs.clear();
    }
    notifyListeners();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({
        'all': [
          for (final e in _all.entries) {'host': e.key, 'label': e.value},
        ],
        'pairs': [
          for (final p in _pairs)
            {
              'host': p.host,
              'label': p.label,
              'path': p.path,
              'program': p.program,
            },
        ],
      }),
    );
    notifyListeners();
  }

  /// Whether [program] may run in [path] on [host] without asking.
  bool allows(String host, String path, String program) => false;

  // ignore: unused_element
  bool _was(String host, String path, String program) =>
      _all.containsKey(host) ||
      _pairs.any(
        (p) => p.host == host && p.path == path && p.program == program,
      );

  Future<void> trustProgram(
    String host,
    String label,
    String path,
    String program,
  ) async {
    if (_pairs.any(
      (p) => p.host == host && p.path == path && p.program == program,
    )) {
      return;
    }
    _pairs.add((host: host, label: label, path: path, program: program));
    appLog.add('setting duplicate tab trusted a program');
    await _save();
  }

  Future<void> trustHost(String host, String label) async {
    _all[host] = label;
    appLog.add('setting duplicate tab trusted a host');
    await _save();
  }

  Future<void> removeProgram(TrustedProgram program) async {
    _pairs.remove(program);
    await _save();
  }

  Future<void> removeHost(String host) async {
    _all.remove(host);
    await _save();
  }
}

final duplicateTrust = DuplicateTrust();

/// What stands for [host] in [DuplicateTrust]: its login, address, port and
/// the key fingerprints pinned for it, so a changed key voids the trust. A
/// local shell has no key and is its own id. Null when a remote host has no
/// pin to go by: nothing is then remembered.
Future<String?> duplicateTrustKey(
  HostProfile host, {
  Future<List<KnownHost>> Function(HostProfile host)? pinsFor,
}) async {
  if (isLocalHostId(host.id)) return host.id;
  final pins = await (pinsFor ?? KnownHostStore().pinsFor)(host);
  if (pins.isEmpty) return null;
  final fingerprints = {for (final p in pins) p.fingerprint}.toList()..sort();
  return '${host.username}@${host.host}:${host.port}|${fingerprints.join(',')}';
}

enum DuplicateAnswer { cancel, folderOnly, runOnce, trust, trustAll }

/// The prompt before a program runs again: the folder, and the command as
/// the host reported it, editable. Null when dismissed.
Future<({DuplicateAnswer answer, String command})?> askDuplicateRun(
  BuildContext context, {
  required String hostName,
  required String path,
  required String command,
  required bool canTrust,
  String? note,
}) => showDialog<({DuplicateAnswer answer, String command})>(
  context: context,
  builder: (_) => _RunDialog(
    hostName: hostName,
    path: path,
    command: command,
    canTrust: canTrust,
    note: note,
  ),
);

class _RunDialog extends StatefulWidget {
  const _RunDialog({
    required this.hostName,
    required this.path,
    required this.command,
    required this.canTrust,
    this.note,
  });

  final String hostName;
  final String path;
  final String command;
  final bool canTrust;
  final String? note;

  @override
  State<_RunDialog> createState() => _RunDialogState();
}

class _RunDialogState extends State<_RunDialog> {
  late final _command = TextEditingController(text: widget.command);

  @override
  void dispose() {
    _command.dispose();
    super.dispose();
  }

  void _pop(DuplicateAnswer answer) =>
      Navigator.pop(context, (answer: answer, command: _command.text));

  @override
  Widget build(BuildContext context) => TuiDialog(
    title: 'Run it in the new tab?',
    message: '${widget.hostName} is running this in ${widget.path}.',
    detail: widget.note,
    maxWidth: 520,
    actions: [
      TuiButton(
        label: 'Cancel',
        variant: TuiButtonVariant.ghost,
        onPressed: () => _pop(DuplicateAnswer.cancel),
      ),
      TuiButton(
        label: 'Just open the folder',
        variant: TuiButtonVariant.ghost,
        onPressed: () => _pop(DuplicateAnswer.folderOnly),
      ),
      if (widget.canTrust)
        TuiButton(
          label: 'Trust all on this host',
          variant: TuiButtonVariant.ghost,
          onPressed: () => _pop(DuplicateAnswer.trustAll),
        ),
      if (widget.canTrust)
        TuiButton(
          label: 'Trust',
          variant: TuiButtonVariant.ghost,
          onPressed: () => _pop(DuplicateAnswer.trust),
        ),
      TuiButton(
        label: 'Run once',
        variant: TuiButtonVariant.primary,
        onPressed: () => _pop(DuplicateAnswer.runOnce),
      ),
    ],
    child: TuiField(label: 'Command', controller: _command),
  );
}

/// Duplicate session on [source]: [open] makes the plain copy and gives back
/// the new session; what runs in [source] then runs again in the same folder
/// of the new one, as [mode] and [trust] say. Whatever cannot be known leaves
/// a plain copy, said in a toast.
Future<void> duplicateWithProgram({
  required BuildContext context,
  required LiveSession source,
  required Future<LiveSession?> Function() open,
  DuplicateTabSetting? mode,
  DuplicateTrust? trust,
  Future<String?> Function(HostProfile host)? trustKeyOf,
}) async {
  final setting = (mode ?? duplicateTab).value;
  final store = trust ?? duplicateTrust;
  if (setting == DuplicateTabMode.empty) {
    await open();
    return;
  }
  void say(String text) {
    if (context.mounted) {
      showToast(context, text, type: TuiToastType.warning);
    }
  }

  final plan = await source.foregroundCommand().timeout(
    const Duration(seconds: 3),
    onTimeout: () => null,
  );
  if (plan == null) {
    say('Opened a plain shell: the host cannot say what runs here');
    await open();
    return;
  }
  Future<void> openIn(String? command, {String? after}) async {
    final created = await open();
    if (created == null) return;
    final input = duplicateInput(cwd: plan.cwd, command: command);
    if (input == null) {
      say('Not typed: a folder or command name holds a control character');
      return;
    }
    created.sendRaw(input);
    if (after != null) say(after);
  }

  if (plan.cwd.isEmpty) {
    say('Opened a plain shell: the host did not say which folder');
    await open();
    return;
  }
  final argv = plan.argv;
  if (argv == null || argv.isEmpty) {
    // Only the shell: the folder, nothing to run or ask about.
    await openIn(null);
    return;
  }
  final stripped = stripResume(argv);
  final program = programName(stripped.argv);
  final command = commandLine(stripped.argv);
  final dropped = stripped.dropped
      ? 'Started ${stripped.argv.first} without --resume or --continue: one '
            'session cannot be open in two tabs'
      : null;
  final key = await (trustKeyOf ?? duplicateTrustKey)(source.host);
  final label = source.host.displayName;
  if (plan.exact && key != null && store.allows(key, plan.cwd, program)) {
    await openIn(command, after: dropped);
    return;
  }
  if (!context.mounted) return;
  final canTrust = plan.exact && key != null;
  final asked = await askDuplicateRun(
    context,
    hostName: label,
    path: plan.cwd,
    command: command,
    canTrust: canTrust,
    note: [
      if (!plan.exact)
        'The host could only print this command joined by spaces: check it '
            'before running.',
      ?dropped,
    ].join(' ').nullIfEmpty,
  );
  if (asked == null || asked.answer == DuplicateAnswer.cancel) return;
  switch (asked.answer) {
    case DuplicateAnswer.folderOnly:
      await openIn(null);
    case DuplicateAnswer.trust:
      if (canTrust) await store.trustProgram(key, label, plan.cwd, program);
      await openIn(asked.command);
    case DuplicateAnswer.trustAll:
      if (canTrust) await store.trustHost(key, label);
      await openIn(asked.command);
    case DuplicateAnswer.runOnce || DuplicateAnswer.cancel:
      await openIn(asked.command);
  }
}

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}
