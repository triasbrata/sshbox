import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../safety/audit_log.dart';
import '../safety/risk.dart';
import '../safety/safety_settings.dart';

/// One command the user sent: the audit trail's entry, with how long it took
/// and whether it worked. Never what came back: no rows, no result.
class HistoryEntry extends AuditEntry {
  const HistoryEntry({
    required super.at,
    required super.connectionId,
    required super.connectionName,
    required super.command,
    super.env = DbEnvironment.none,
    super.risk = CommandRisk.read,
    super.trusted,
    this.ms = 0,
    this.ok = true,
    this.error = '',
  });

  /// Time the server took.
  final int ms;
  final bool ok;

  /// The server's error, for a command that failed; the first line is kept.
  final String error;

  @override
  Map<String, dynamic> toJson() => {
    ...super.toJson(),
    'ms': ms,
    'ok': ok,
    'error': error,
  };

  factory HistoryEntry.fromJson(Map<String, dynamic> json) {
    final base = AuditEntry.fromJson(json);
    return HistoryEntry(
      at: base.at,
      connectionId: base.connectionId,
      connectionName: base.connectionName,
      command: base.command,
      env: base.env,
      risk: base.risk,
      trusted: base.trusted,
      ms: (json['ms'] as num?)?.toInt() ?? 0,
      ok: json['ok'] != false,
      error: json['error'] as String? ?? '',
    );
  }
}

/// What was sent to a database, kept on this device only: the query history
/// the editor lists and the audit trail the safety layer writes, in one
/// store. Audit entries (no timing) read back as successful runs.
abstract class QueryHistory implements DbAuditLog {
  @override
  Future<List<HistoryEntry>> entries({String? connectionId, int limit = 200});

  /// Notes how a command went. A write the safety gate already put in the
  /// trail (its entry has no timing yet) gets the timing and outcome added;
  /// anything else is added as a new entry.
  Future<void> record(HistoryEntry entry);

  /// Forgets a connection's history, or all of it.
  Future<void> clear({String? connectionId});
}

class InMemoryQueryHistory implements QueryHistory {
  final List<HistoryEntry> _all = [];

  @override
  Future<void> add(AuditEntry entry) async => _all.add(_asHistory(entry));

  @override
  Future<List<HistoryEntry>> entries({
    String? connectionId,
    int limit = 200,
  }) async => [
    for (final e in _all.reversed)
      if (connectionId == null || e.connectionId == connectionId) e,
  ].take(limit).toList();

  @override
  Future<void> record(HistoryEntry entry) async {
    final at = _all.lastIndexWhere((e) => _awaits(e, entry));
    if (at < 0) {
      _all.add(entry);
    } else {
      _all[at] = _finished(_all[at], entry);
    }
  }

  @override
  Future<void> clear({String? connectionId}) async => _all.removeWhere(
    (e) => connectionId == null || e.connectionId == connectionId,
  );
}

/// Whether [e] is the gate's note of the very write [done] reports on, still
/// waiting for its timing.
bool _awaits(HistoryEntry e, HistoryEntry done) =>
    done.risk.isWrite &&
    e.ms == 0 &&
    e.ok &&
    e.error.isEmpty &&
    e.connectionId == done.connectionId &&
    e.command == done.command;

HistoryEntry _finished(HistoryEntry audit, HistoryEntry done) => HistoryEntry(
  at: audit.at,
  connectionId: audit.connectionId,
  connectionName: audit.connectionName,
  command: audit.command,
  env: audit.env,
  risk: audit.risk,
  trusted: audit.trusted,
  ms: done.ms == 0 ? 1 : done.ms,
  ok: done.ok,
  error: done.error.split('\n').first,
);

HistoryEntry _asHistory(AuditEntry e) => e is HistoryEntry
    ? e
    : HistoryEntry(
        at: e.at,
        connectionId: e.connectionId,
        connectionName: e.connectionName,
        command: e.command,
        env: e.env,
        risk: e.risk,
        trusted: e.trusted,
      );

/// The device's preferences hold it: the newest [cap] entries.
class PrefsQueryHistory implements QueryHistory {
  PrefsQueryHistory({this.cap = 500});

  static const key = 'sshbox.db.history';
  final int cap;

  /// A command longer than this is cut, so the store stays small.
  static const maxCommand = 8000;

  @override
  Future<void> add(AuditEntry entry) async {
    final e = _asHistory(entry);
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(key) ?? <String>[];
    list.add(
      jsonEncode(
        HistoryEntry(
          at: e.at,
          connectionId: e.connectionId,
          connectionName: e.connectionName,
          command: e.command.length > maxCommand
              ? '${e.command.substring(0, maxCommand)}…'
              : e.command,
          env: e.env,
          risk: e.risk,
          trusted: e.trusted,
          ms: e.ms,
          ok: e.ok,
          error: e.error.split('\n').first,
        ).toJson(),
      ),
    );
    if (list.length > cap) list.removeRange(0, list.length - cap);
    await prefs.setStringList(key, list);
  }

  @override
  Future<List<HistoryEntry>> entries({
    String? connectionId,
    int limit = 200,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final out = <HistoryEntry>[];
    for (final raw in (prefs.getStringList(key) ?? const <String>[]).reversed) {
      try {
        final e = HistoryEntry.fromJson(
          jsonDecode(raw) as Map<String, dynamic>,
        );
        if (connectionId == null || e.connectionId == connectionId) {
          out.add(e);
          if (out.length >= limit) break;
        }
      } on Object {
        // A line this version cannot read is skipped, not fatal.
      }
    }
    return out;
  }

  @override
  Future<void> record(HistoryEntry entry) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(key) ?? <String>[];
    for (var i = list.length - 1; i >= 0; i--) {
      try {
        final e = HistoryEntry.fromJson(
          jsonDecode(list[i]) as Map<String, dynamic>,
        );
        if (_awaits(e, entry)) {
          list[i] = jsonEncode(_finished(e, entry).toJson());
          await prefs.setStringList(key, list);
          return;
        }
      } on Object {
        // not this one
      }
    }
    await add(entry);
  }

  @override
  Future<void> clear({String? connectionId}) async {
    final prefs = await SharedPreferences.getInstance();
    if (connectionId == null) {
      await prefs.remove(key);
      return;
    }
    final keep = <String>[];
    for (final raw in prefs.getStringList(key) ?? const <String>[]) {
      try {
        final m = jsonDecode(raw) as Map<String, dynamic>;
        if (m['connectionId'] != connectionId) keep.add(raw);
      } on Object {
        // dropped
      }
    }
    await prefs.setStringList(key, keep);
  }
}
