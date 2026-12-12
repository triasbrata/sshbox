import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Ed25519 (RFC 8032) signing with BigInt, for MariaDB's `client_ed25519`
/// sign-in. MariaDB does not take a 32-byte seed but the password itself:
/// the secret scalar comes from SHA-512 of the password, as the RFC's
/// derives it from a seed, and the nonce it signs is the server's 32 bytes.
///
/// Slow by design-free means (about a few hundred BigInt operations), once
/// per sign-in. Not constant time: the password is the client's own and
/// nothing here is exposed to a remote timer beyond a login attempt.
class Ed25519 {
  Ed25519._();

  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l =
      (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d =
      (BigInt.from(-121665) * _inv(BigInt.from(121666))) % _p;
  static final BigInt _sqrtM1 = BigInt.two.modPow((_p - BigInt.one) >> 2, _p);

  static BigInt _inv(BigInt x) => x.modPow(_p - BigInt.two, _p);

  // Extended coordinates (X, Y, Z, T).
  static final _g = () {
    final y = (BigInt.from(4) * _inv(BigInt.from(5))) % _p;
    final x = _recoverX(y, 0)!;
    return (x, y, BigInt.one, (x * y) % _p);
  }();

  static BigInt? _recoverX(BigInt y, int sign) {
    final x2 = ((y * y - BigInt.one) * _inv(_d * y * y + BigInt.one)) % _p;
    if (x2 == BigInt.zero) return sign == 1 ? null : BigInt.zero;
    var x = x2.modPow((_p + BigInt.from(3)) >> 3, _p);
    if ((x * x - x2) % _p != BigInt.zero) x = (x * _sqrtM1) % _p;
    if ((x * x - x2) % _p != BigInt.zero) return null;
    if ((x.isOdd ? 1 : 0) != sign) x = _p - x;
    return x;
  }

  static (BigInt, BigInt, BigInt, BigInt) _add(
    (BigInt, BigInt, BigInt, BigInt) a,
    (BigInt, BigInt, BigInt, BigInt) b,
  ) {
    final aa = ((a.$2 - a.$1) * (b.$2 - b.$1)) % _p;
    final bb = ((a.$2 + a.$1) * (b.$2 + b.$1)) % _p;
    final c = (BigInt.two * a.$4 * b.$4 * _d) % _p;
    final dd = (BigInt.two * a.$3 * b.$3) % _p;
    final e = bb - aa, f = dd - c, g = dd + c, h = bb + aa;
    return ((e * f) % _p, (g * h) % _p, (f * g) % _p, (e * h) % _p);
  }

  static (BigInt, BigInt, BigInt, BigInt) _mul(
    BigInt s,
    (BigInt, BigInt, BigInt, BigInt) point,
  ) {
    var q = (BigInt.zero, BigInt.one, BigInt.one, BigInt.zero);
    var p = point;
    var n = s;
    while (n > BigInt.zero) {
      if (n.isOdd) q = _add(q, p);
      p = _add(p, p);
      n >>= 1;
    }
    return q;
  }

  static Uint8List _encode((BigInt, BigInt, BigInt, BigInt) point) {
    final zi = _inv(point.$3);
    final x = (point.$1 * zi) % _p;
    final y = (point.$2 * zi) % _p;
    final out = _le(y | ((x.isOdd ? BigInt.one : BigInt.zero) << 255), 32);
    return out;
  }

  static Uint8List _le(BigInt v, int n) {
    final out = Uint8List(n);
    var x = v;
    for (var i = 0; i < n; i++) {
      out[i] = (x & BigInt.from(0xff)).toInt();
      x >>= 8;
    }
    return out;
  }

  static BigInt _int(List<int> bytes) {
    var v = BigInt.zero;
    for (var i = bytes.length - 1; i >= 0; i--) {
      v = (v << 8) | BigInt.from(bytes[i]);
    }
    return v;
  }

  /// The 64-byte signature of [message] under the key [secret] (a password,
  /// or any bytes) is hashed into.
  static Uint8List sign(List<int> secret, List<int> message) {
    final h = sha512.convert(secret).bytes;
    final a =
        (_int(h.sublist(0, 32)) & ((BigInt.one << 254) - BigInt.from(8))) |
        (BigInt.one << 254);
    final prefix = h.sublist(32);
    final publicKey = _encode(_mul(a, _g));
    final r = _int(sha512.convert([...prefix, ...message]).bytes) % _l;
    final rEnc = _encode(_mul(r, _g));
    final k =
        _int(sha512.convert([...rEnc, ...publicKey, ...message]).bytes) % _l;
    final s = (r + k * a) % _l;
    return Uint8List.fromList([...rEnc, ..._le(s, 32)]);
  }
}
