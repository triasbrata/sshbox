import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'secret_store.dart';

/// One unsaved edit of a host's file, as the editor keeps it.
typedef Draft = ({String text, int? modified, int? size});

/// The editor's unsaved drafts. A draft is a copy of a file the user was
/// editing, `.env` and `authorized_keys` among them, so it lives in the
/// [SecretStore] and never in plain preferences: one secret a host, holding
/// its drafts by path, which a host's deletion purges with the rest of what
/// it kept (see [SecretKeys.drafts]).
class DraftStore {
  DraftStore(this._secrets);

  /// The store the app uses. Tests swap it for one over an in-memory
  /// [SecretStore].
  static DraftStore shared = DraftStore(KeystoreSecretStore());

  /// Where drafts were kept before they moved to the secret store.
  static const legacyPrefix = 'editor.draft.';

  final SecretStore _secrets;
  Future<void>? _migrating;

  /// Splits an editor's `<host id>:<path>` key. Null for a key with no host.
  static (String, String)? split(String key) {
    final i = key.indexOf(':');
    if (i <= 0) return null;
    return (key.substring(0, i), key.substring(i + 1));
  }

  Future<Map<String, dynamic>> _load(String hostId) async {
    final raw = await _secrets.read(SecretKeys.drafts(hostId));
    if (raw == null || raw.isEmpty) return {};
    try {
      final json = jsonDecode(raw);
      return json is Map<String, dynamic> ? json : {};
    } catch (_) {
      return {};
    }
  }

  Future<void> _save(String hostId, Map<String, dynamic> all) =>
      _secrets.write(
        SecretKeys.drafts(hostId),
        all.isEmpty ? null : jsonEncode(all),
      );

  Future<Draft?> read(String key) async {
    await migrateLegacy();
    final parts = split(key);
    if (parts == null) return null;
    final entry = (await _load(parts.$1))[parts.$2];
    if (entry is! Map<String, dynamic> || entry['text'] is! String) return null;
    return (
      text: entry['text'] as String,
      modified: entry['modified'] as int?,
      size: entry['size'] as int?,
    );
  }

  Future<void> write(String key, Draft draft) async {
    await migrateLegacy();
    final parts = split(key);
    if (parts == null) return;
    final all = await _load(parts.$1);
    all[parts.$2] = {
      'text': draft.text,
      'modified': draft.modified,
      'size': draft.size,
    };
    await _save(parts.$1, all);
  }

  Future<void> remove(String key) async {
    await migrateLegacy();
    final parts = split(key);
    if (parts == null) return;
    final all = await _load(parts.$1);
    if (all.remove(parts.$2) != null) await _save(parts.$1, all);
  }

  /// Moves every draft an earlier build left in plain preferences into the
  /// secret store, once, and deletes the plain copy. A copy that cannot be
  /// moved is deleted too: a draft is a convenience, a plaintext file of
  /// secrets is the thing being closed.
  Future<void> migrateLegacy() => _migrating ??= _migrate();

  Future<void> _migrate() async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().where((k) => k.startsWith(legacyPrefix));
    for (final prefKey in keys.toList()) {
      final raw = prefs.getString(prefKey);
      final parts = split(prefKey.substring(legacyPrefix.length));
      try {
        if (raw != null && parts != null) {
          final json = jsonDecode(raw) as Map<String, dynamic>;
          final all = await _load(parts.$1);
          all.putIfAbsent(
            parts.$2,
            () => {
              'text': json['text'],
              'modified': json['modified'],
              'size': json['size'],
            },
          );
          await _save(parts.$1, all);
        }
      } catch (_) {
        // Dropped below with the rest.
      }
      await prefs.remove(prefKey);
    }
  }

  /// Drops what a deleted host's drafts left in plain preferences, if any
  /// are still there. The secret copy goes with [SecretStore.purgeHost].
  static Future<void> purgeLegacy(String hostId) async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().toList()) {
      if (key.startsWith('$legacyPrefix$hostId:')) await prefs.remove(key);
    }
  }
}
