import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'risk.dart';
import 'safety_settings.dart';

/// One line of the local audit trail: who sent what, when, to which
/// connection. Never the result, never row data.
class AuditEntry {
  const AuditEntry({
    required this.at,
    required this.connectionId,
    required this.connectionName,
    required this.env,
    required this.risk,
    required this.command,
    this.trusted = false,
  });

  final DateTime at;
  final String connectionId;
  final String connectionName;
  final DbEnvironment env;
  final CommandRisk risk;

  /// The exact command text that was sent.
  final String command;

  /// Whether a trust let it through without a question.
  final bool trusted;

  Map<String, dynamic> toJson() => {
    'at': at.toUtc().toIso8601String(),
    'connectionId': connectionId,
    'connectionName': connectionName,
    'env': env.name,
    'risk': risk.name,
    'command': command,
    'trusted': trusted,
  };

  factory AuditEntry.fromJson(Map<String, dynamic> json) => AuditEntry(
    at: DateTime.parse(json['at'] as String),
    connectionId: json['connectionId'] as String? ?? '',
    connectionName: json['connectionName'] as String? ?? '',
    env: DbEnvironment.values.firstWhere(
      (e) => e.name == json['env'],
      orElse: () => DbEnvironment.none,
    ),
    risk: CommandRisk.values.firstWhere(
      (r) => r.name == json['risk'],
      orElse: () => CommandRisk.data,
    ),
    command: json['command'] as String? ?? '',
    trusted: json['trusted'] == true,
  );
}

/// The device-local record of what was sent. Not synced anywhere.
abstract class DbAuditLog {
  Future<void> add(AuditEntry entry);

  /// Newest first.
  Future<List<AuditEntry>> entries({String? connectionId, int limit = 200});
}

class InMemoryDbAuditLog implements DbAuditLog {
  final List<AuditEntry> _all = [];

  @override
  Future<void> add(AuditEntry entry) async => _all.add(entry);

  @override
  Future<List<AuditEntry>> entries({
    String? connectionId,
    int limit = 200,
  }) async => [
    for (final e in _all.reversed)
      if (connectionId == null || e.connectionId == connectionId) e,
  ].take(limit).toList();
}

/// Keeps the trail in the app's preferences, the newest [cap] entries.
class PrefsDbAuditLog implements DbAuditLog {
  PrefsDbAuditLog({this.cap = 1000});

  static const key = 'sshbox.db.audit';
  final int cap;

  /// Commands longer than this are cut, so the trail stays small.
  static const maxCommand = 8000;

  @override
  Future<void> add(AuditEntry entry) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(key) ?? <String>[];
    final cut = entry.command.length > maxCommand
        ? '${entry.command.substring(0, maxCommand)}…'
        : entry.command;
    list.add(
      jsonEncode(
        AuditEntry(
          at: entry.at,
          connectionId: entry.connectionId,
          connectionName: entry.connectionName,
          env: entry.env,
          risk: entry.risk,
          command: cut,
          trusted: entry.trusted,
        ).toJson(),
      ),
    );
    if (list.length > cap) list.removeRange(0, list.length - cap);
    await prefs.setStringList(key, list);
  }

  @override
  Future<List<AuditEntry>> entries({
    String? connectionId,
    int limit = 200,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final out = <AuditEntry>[];
    for (final raw in (prefs.getStringList(key) ?? const <String>[]).reversed) {
      try {
        final e = AuditEntry.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        if (connectionId == null || e.connectionId == connectionId) {
          out.add(e);
          if (out.length >= limit) break;
        }
      } catch (_) {
        // a damaged line is skipped
      }
    }
    return out;
  }
}
