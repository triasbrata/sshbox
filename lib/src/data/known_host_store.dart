import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/host_profile.dart';

/// A host key the user has to rule on.
///
/// [address] is the address that actually answered — the alternative one when
/// that is what came up — and is what the key is pinned under, so the prompt
/// can name the machine it is really talking about. [pinned] is null the
/// first time that address is met, and otherwise the key it had before this
/// one. [otherAddress] is set only when [pinned] is null and another address
/// of the same host is pinned to a *different* key, which is the one case a
/// first connection deserves a warning rather than a plain question.
typedef HostKeyCheck = ({
  HostProfile host,
  String address,
  String fingerprint,
  String? pinned,
  ({String address, String fingerprint})? otherAddress,
});

/// A pinned key and the host and port it stands for, as Settings lists them:
/// one for each key type a host has shown, as OpenSSH's `known_hosts` keeps
/// them. [keyType] is `ssh-ed25519`, `ecdsa-sha2-nistp256`, `ssh-rsa` and the
/// like, or [KnownHostStore.legacyType] for a key pinned before types were
/// kept.
typedef KnownHost = ({
  String host,
  int port,
  String keyType,
  String fingerprint,
});

/// What importing a `known_hosts` file did, in lines and keys.
typedef KnownHostsImport = ({
  /// Keys pinned that were not before.
  int added,

  /// Keys already pinned exactly so.
  int unchanged,

  /// Lines whose host is hashed (`|1|...`), which can't be turned back into
  /// a name to pin.
  int hashed,

  /// Lines or hosts left out: wildcards, markers (`@cert-authority`,
  /// `@revoked`), key types Jeansh can't use, and lines that did not parse.
  int skipped,

  /// `host (type)` of keys that differ from the one already pinned. Never
  /// replaced by an import: only a user ruling on a connection does that.
  List<String> conflicts,
});

/// Pinning of SSH host keys, the mobile equivalent of `~/.ssh/known_hosts`.
///
/// Without this a client silently accepts any key a server offers, which is
/// exactly what a man-in-the-middle needs. As OpenSSH does, a key is pinned
/// only once the user has accepted it, and a different key afterwards is
/// refused unless the user replaces the pin — see [trust].
class KnownHostStore {
  static const _storageKey = 'sshbox.knownhosts.v2';

  /// The first version kept one fingerprint a `host:port`, with no key type.
  static const _legacyStorageKey = 'sshbox.knownhosts.v1';

  /// The key type of a pin made before types were kept. It stands for
  /// whichever type the host shows until it is met again, and is then
  /// replaced by that type's own pin, if the fingerprint is the same.
  static const legacyType = 'unknown';

  /// A host key's type as `known_hosts` names it: the RSA signature types
  /// dartssh2 reports (`rsa-sha2-256`, `rsa-sha2-512`) are all one `ssh-rsa`
  /// key.
  static String normalizeType(String type) => switch (type) {
    'rsa-sha2-256' || 'rsa-sha2-512' => 'ssh-rsa',
    _ => type,
  };

  static const _usableTypes = {
    'ssh-ed25519',
    'ssh-rsa',
    'ecdsa-sha2-nistp256',
    'ecdsa-sha2-nistp384',
    'ecdsa-sha2-nistp521',
  };

  /// Every change, from every store: each connect makes a store of its own,
  /// and two read-modify-writes interleaved would drop one of the pins.
  static Future<void> _writes = Future.value();

  String _entryKey(String host, int port) => '$host:$port';

  /// Every pin, `host:port` to key type to fingerprint. The one-key-a-host
  /// store an earlier build kept is read as pins of [legacyType], and
  /// written in the new shape with the next change.
  Future<Map<String, Map<String, String>>> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    try {
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        return {
          for (final MapEntry(:key, :value) in decoded.entries)
            key: {
              for (final MapEntry(key: type, value: fp)
                  in (value as Map<String, dynamic>).entries)
                type: fp as String,
            },
        };
      }
      final old = prefs.getString(_legacyStorageKey);
      if (old != null && old.isNotEmpty) {
        final decoded = jsonDecode(old) as Map<String, dynamic>;
        return {
          for (final MapEntry(:key, :value) in decoded.entries)
            key: {legacyType: value as String},
        };
      }
    } on FormatException {
      return {};
    } on TypeError {
      return {};
    }
    return {};
  }

  Future<void> _update(
    void Function(Map<String, Map<String, String>> known) change,
  ) {
    final write = _writes.then((_) async {
      final known = await _load();
      change(known);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKey, jsonEncode(known));
      // Written in the new shape: the old one is not read again, and no
      // longer holds what was forgotten.
      await prefs.remove(_legacyStorageKey);
    });
    _writes = write.catchError((Object _) {});
    return write;
  }

  /// What [entry] pins for [type]: its own key of that type, else the one a
  /// pin made before types were kept stands for.
  static String? _pinFor(Map<String, String>? entry, String? type) {
    if (entry == null || entry.isEmpty) return null;
    if (type == null) return entry[legacyType] ?? entry.values.first;
    return entry[type] ?? entry[legacyType];
  }

  /// Whether [fingerprint] may stand for [host] at [address], the address
  /// that answered: it is the key pinned for that address, or [confirm]
  /// accepts it and it is pinned in place of whatever was there. With nobody
  /// to ask, a key that is not pinned is refused.
  ///
  /// A key is pinned per address, as OpenSSH's `known_hosts` is, and never
  /// per profile: a prompt has to name the machine that answered, and pinning
  /// the alternative address's key under the saved one would ask the user to
  /// trust a key under the name of a machine that was never reached.
  ///
  /// The cost of that — a second prompt the first time the alternative
  /// address answers — is paid only when the two addresses show *different*
  /// keys. The same key already trusted at the host's other address is
  /// pinned here silently: only the machine holding that key can sign the
  /// exchange, so it is the one already trusted, under another name.
  ///
  /// [fingerprint] is the OpenSSH-style `SHA256:<base64>` string.
  ///
  /// [keyType] is the key's type, as the server named it: a host that shows
  /// a type not yet pinned is asked about as a first connection is, and a
  /// type already pinned showing another key is refused unless replaced. A
  /// pin made before types were kept stands for the type the host shows
  /// first, and is kept under it when the fingerprint is the same.
  Future<bool> trust(
    HostProfile host,
    String address,
    String fingerprint,
    Future<bool> Function(HostKeyCheck check)? confirm, {
    String keyType = legacyType,
  }) async {
    final type = normalizeType(keyType);
    final pinned = await pinnedKey(address, host.port, keyType: type);
    if (pinned == fingerprint) {
      // A pin from before types were kept is the same key: keep it by type,
      // the one write a connection makes, and only the first time.
      final entry = (await _load())[_entryKey(address, host.port)];
      if (entry?[type] != fingerprint) {
        await _pin(address, host.port, fingerprint, type);
      }
      return true;
    }

    final other = await _otherAddress(host, address, type);
    if (pinned == null && other?.fingerprint == fingerprint) {
      await _pin(address, host.port, fingerprint, type);
      return true;
    }

    final check = (
      host: host,
      address: address,
      fingerprint: fingerprint,
      pinned: pinned,
      // With a key pinned for this very address and a new one showing, the
      // changed-key warning says it all; the other address is noise there.
      otherAddress: pinned == null ? other : null,
    );
    if (!(await confirm?.call(check) ?? false)) return false;

    await _pin(address, host.port, fingerprint, type);
    return true;
  }

  /// The first of [host]'s other addresses that has a key pinned, if any:
  /// the same machine under another name, or somebody sitting on the address
  /// this connection reached — which is what makes it worth showing.
  Future<({String address, String fingerprint})?> _otherAddress(
    HostProfile host,
    String dialled,
    String type,
  ) async {
    final known = await _load();
    for (final address in host.addresses) {
      if (address == dialled) continue;
      final pin = _pinFor(known[_entryKey(address, host.port)], type);
      if (pin != null) return (address: address, fingerprint: pin);
    }
    return null;
  }

  Future<void> _pin(
    String address,
    int port,
    String fingerprint, [
    String type = legacyType,
  ]) => _update((known) {
    final entry = known.putIfAbsent(_entryKey(address, port), () => {});
    // A pin made before types were kept is replaced by the typed one.
    if (type != legacyType && entry[legacyType] == fingerprint) {
      entry.remove(legacyType);
    }
    entry[type] = fingerprint;
  });

  /// The fingerprint pinned for [host] on [port]: for [keyType] when it is
  /// given, else the first pinned. Null when there is none.
  Future<String?> pinnedKey(String host, int port, {String? keyType}) async {
    final known = await _load();
    return _pinFor(
      known[_entryKey(host, port)],
      keyType == null ? null : normalizeType(keyType),
    );
  }

  /// Every pinned key, in the order the hosts were first trusted, a host's
  /// types one after another.
  Future<List<KnownHost>> pins() async {
    final known = await _load();
    return [
      for (final MapEntry(:key, :value) in known.entries)
        for (final MapEntry(key: type, value: fingerprint) in value.entries)
          (
            // The port follows the last colon: an IPv6 host is full of them.
            host: key.substring(0, key.lastIndexOf(':')),
            port: int.parse(key.substring(key.lastIndexOf(':') + 1)),
            keyType: type,
            fingerprint: fingerprint,
          ),
    ];
  }

  /// Drops the pin for [host] on [port], so the next connection there asks
  /// the user as a first one does: every key type it has, or only [keyType].
  /// Forgetting a key never trusts another.
  Future<void> forget(String host, int port, {String? keyType}) =>
      _update((known) {
        final key = _entryKey(host, port);
        if (keyType == null) {
          known.remove(key);
          return;
        }
        known[key]?.remove(keyType);
        if (known[key]?.isEmpty ?? false) known.remove(key);
      });

  /// The pins that stand for [host]: any of its addresses on its port.
  Future<List<KnownHost>> pinsFor(HostProfile host) async => [
    for (final pin in await pins())
      if (host.port == pin.port && host.addresses.contains(pin.host)) pin,
  ];

  /// Pins every key in [text], a `~/.ssh/known_hosts` file, that names its
  /// host in the clear. A key is pinned only as the file says it is, so this
  /// is trusting the file as the user trusts it; never replaces a different
  /// key already pinned (see [KnownHostsImport.conflicts]). Hashed hosts,
  /// wildcards and markers are left out and counted.
  Future<KnownHostsImport> importKnownHosts(String text) async {
    var added = 0, unchanged = 0, hashed = 0, skipped = 0;
    final conflicts = <String>[];
    final wanted = <(String key, String type, String fingerprint)>[];
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.split(RegExp(r'\s+'));
      if (parts.first.startsWith('@')) {
        skipped++;
        continue;
      }
      if (parts.length < 3) {
        skipped++;
        continue;
      }
      if (parts.first.startsWith('|')) {
        hashed++;
        continue;
      }
      final type = normalizeType(parts[1]);
      final String fingerprint;
      try {
        final blob = base64.decode(base64.normalize(parts[2]));
        if (blob.isEmpty || !_usableTypes.contains(type)) {
          throw const FormatException();
        }
        fingerprint =
            'SHA256:${base64.encode(sha256.convert(blob).bytes).replaceAll('=', '')}';
      } on FormatException {
        skipped++;
        continue;
      }
      for (final pattern in parts.first.split(',')) {
        if (pattern.isEmpty ||
            pattern.startsWith('!') ||
            pattern.contains('*') ||
            pattern.contains('?')) {
          skipped++;
          continue;
        }
        final bracketed = RegExp(r'^\[(.+)\]:(\d+)$').firstMatch(pattern);
        final host = bracketed?.group(1) ?? pattern;
        final port = int.tryParse(bracketed?.group(2) ?? '22');
        if (port == null || port < 1 || port > 65535) {
          skipped++;
          continue;
        }
        wanted.add((_entryKey(host, port), type, fingerprint));
      }
    }
    await _update((known) {
      for (final (key, type, fingerprint) in wanted) {
        final entry = known[key];
        final pinned = _pinFor(entry, type);
        if (pinned == fingerprint) {
          unchanged++;
        } else if (pinned != null) {
          conflicts.add('${key.replaceFirst(RegExp(r':22$'), '')} ($type)');
        } else {
          known.putIfAbsent(key, () => {})[type] = fingerprint;
          added++;
        }
      }
    });
    return (
      added: added,
      unchanged: unchanged,
      hashed: hashed,
      skipped: skipped,
      conflicts: conflicts,
    );
  }
}
