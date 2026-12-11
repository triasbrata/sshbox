import 'dart:convert';

import 'package:sshbox/src/agent/agent_cli.dart';

/// A host's jeansh-agent as far as workspaces and starting go: answers the
/// commands [AgentCommands] builds, keeps the workspace files with the
/// host's `updated` stamp and refuses a stale `--if-updated` as the real
/// one does.
class FakeAgentHost {
  final Map<String, Map<String, dynamic>> files = {};
  final List<String> commands = [];
  final Map<String, String> states = {};
  int _stamp = 0;
  int _sessions = 0;

  /// Starts in flight (one per agent, as the real helper is one process
  /// setting itself up), and how long a start takes. A second start of an
  /// agent still being set up is refused as the host refuses it.
  Duration startDelay = Duration.zero;
  final _settingUp = <String>{};

  /// The next start fails with this message.
  String? failNextStart;

  /// Runs before a put is applied, so a test can have another device write
  /// in between.
  void Function()? beforePut;

  static String _unquote(String body) => body.replaceAll(r"'\''", "'");

  Future<String> run(String command) async {
    commands.add(command);
    final put = RegExp(
      r"^printf %s '(.*)' \| \S+ ws put '([^']+)'(?: --if-updated '([^']*)')?$",
      dotAll: true,
    ).firstMatch(command);
    if (put != null) {
      beforePut?.call();
      beforePut = null;
      final id = put.group(2)!;
      final ifUpdated = put.group(3);
      final doc = jsonDecode(_unquote(put.group(1)!)) as Map<String, dynamic>;
      final stored = files[id];
      if (ifUpdated != null) {
        final ok = ifUpdated == 'new'
            ? stored == null
            : stored != null && stored['updated'] == ifUpdated;
        if (!ok) {
          return jsonEncode({
            'error': 'conflict',
            'updated': stored?['updated'] ?? '',
          });
        }
      }
      doc['updated'] = 'u${++_stamp}';
      files[id] = doc;
      return jsonEncode(doc);
    }
    if (command.endsWith('ws list')) {
      return jsonEncode({'workspaces': files.values.toList()});
    }
    final del = RegExp(r"ws delete '([^']+)'$").firstMatch(command);
    if (del != null) {
      return jsonEncode({'deleted': files.remove(del.group(1)) != null});
    }
    final start = RegExp(
      r"start --ws '([^']+)' --tab '([^']+)'.*?(?: --resume '([^']+)')?$",
    ).firstMatch(command);
    if (start != null) {
      final key = '${start.group(1)}/${start.group(2)}';
      if (failNextStart != null) {
        final why = failNextStart!;
        failNextStart = null;
        return jsonEncode({'error': why});
      }
      if (_settingUp.contains(key)) {
        return jsonEncode({
          'error':
              'start: agent is running but has no meta: open meta.json: '
              'no such file or directory',
        });
      }
      _settingUp.add(key);
      if (startDelay > Duration.zero) await Future<void>.delayed(startDelay);
      _settingUp.remove(key);
      states.putIfAbsent(key, () => 'running');
      final resume = RegExp(r"--resume '([^']+)'").firstMatch(command);
      return jsonEncode({
        'session_id': resume?.group(1) ?? 'sess-${++_sessions}',
        'agent': key,
      });
    }
    final stop = RegExp(r"stop --ws '([^']+)' --tab '([^']+)'")
        .firstMatch(command);
    if (stop != null) {
      states.remove('${stop.group(1)}/${stop.group(2)}');
      return jsonEncode({'ok': true});
    }
    if (command.contains(' list')) {
      return jsonEncode({
        'agents': [
          for (final e in states.entries)
            {
              'ws': e.key.split('/').first,
              'tab': e.key.split('/').last,
              'state': e.value,
            },
        ],
      });
    }
    return jsonEncode({'error': 'unknown command'});
  }

  /// Another device writes workspace [id] directly.
  void otherDeviceWrites(String id, void Function(Map<String, dynamic>) edit) {
    final doc = files[id]!;
    edit(doc);
    doc['updated'] = 'u${++_stamp}';
  }
}
