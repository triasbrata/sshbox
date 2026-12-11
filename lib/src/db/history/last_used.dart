import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// When each database connection was last opened, on this device: one time
/// a connection, no command and no result.
class DbLastUsed {
  const DbLastUsed();

  static const key = 'sshbox.db.lastUsed';

  Future<void> stamp(String connectionId, [DateTime? now]) async {
    final prefs = await SharedPreferences.getInstance();
    final all = _read(prefs);
    all[connectionId] = (now ?? DateTime.now()).toUtc().toIso8601String();
    await prefs.setString(key, jsonEncode(all));
  }

  Future<Map<String, DateTime>> all() async {
    final prefs = await SharedPreferences.getInstance();
    final out = <String, DateTime>{};
    for (final MapEntry(:key, :value) in _read(prefs).entries) {
      final at = DateTime.tryParse('$value');
      if (at != null) out[key] = at;
    }
    return out;
  }

  /// Forgets a connection that was deleted.
  Future<void> forget(String connectionId) async {
    final prefs = await SharedPreferences.getInstance();
    final all = _read(prefs)..remove(connectionId);
    await prefs.setString(key, jsonEncode(all));
  }

  Map<String, dynamic> _read(SharedPreferences prefs) {
    try {
      return Map<String, dynamic>.from(
        jsonDecode(prefs.getString(key) ?? '{}') as Map,
      );
    } on Object {
      return {};
    }
  }
}
