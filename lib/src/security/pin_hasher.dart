import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Turns an app-lock PIN or password into what is stored: a salted, slow hash,
/// never the PIN itself.
///
/// PBKDF2-HMAC-SHA256 with a random 16-byte salt. The iteration count is part
/// of the stored text, so it can be raised later and an old hash still
/// verifies. The work runs on an isolate of its own, since at the production
/// cost it takes long enough to drop frames.
class PinHasher {
  const PinHasher({
    this.iterations = productionIterations,
    this.inIsolate = true,
  });

  /// 200 000 rounds: about 0.7 s here in a debug VM, less compiled. OWASP asks
  /// 600 000 for PBKDF2-HMAC-SHA256, but this is pure Dart on a phone, and a
  /// slower unlock is paid on every launch; the rate limit is the main guard
  /// and the count is in the stored text, so it can be raised.
  static const productionIterations = 200000;

  static const _scheme = 'pbkdf2-sha256';
  static const _length = 32;

  final int iterations;

  /// Off in a test, whose fake clock cannot wait for an isolate.
  final bool inIsolate;

  /// The stored form of [pin]: `pbkdf2-sha256$iterations$salt$hash`.
  Future<String> hash(String pin) async {
    final random = Random.secure();
    final salt = Uint8List.fromList([
      for (var i = 0; i < 16; i++) random.nextInt(256),
    ]);
    final derived = await _run(pin, salt, iterations);
    return '$_scheme\$$iterations\$${base64.encode(salt)}'
        '\$${base64.encode(derived)}';
  }

  /// Whether [pin] is what [stored] was made from. A text that is not a hash
  /// of ours verifies nothing.
  Future<bool> verify(String pin, String stored) async {
    final parts = stored.split(r'$');
    if (parts.length != 4 || parts[0] != _scheme) return false;
    final count = int.tryParse(parts[1]);
    if (count == null || count < 1) return false;
    final Uint8List salt;
    final Uint8List expected;
    try {
      salt = base64.decode(parts[2]);
      expected = base64.decode(parts[3]);
    } on FormatException {
      return false;
    }
    final derived = await _run(pin, salt, count);
    return _same(derived, expected);
  }

  Future<Uint8List> _run(String pin, Uint8List salt, int count) {
    final secret = Uint8List.fromList(utf8.encode(pin));
    if (!inIsolate) return Future.value(_derive(secret, salt, count));
    return Isolate.run(() => _derive(secret, salt, count));
  }

  static Uint8List _derive(Uint8List secret, Uint8List salt, int count) {
    final pbkdf2 = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, count, _length));
    return pbkdf2.process(secret);
  }

  /// Without stopping at the first byte that differs.
  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
