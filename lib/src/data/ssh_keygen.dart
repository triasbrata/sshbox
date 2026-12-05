import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dartssh2/dartssh2.dart';
import 'package:pinenacl/ed25519.dart' as nacl;
import 'package:pointycastle/export.dart' as pc;

/// What a new key can be. Ed25519 is the one to take unless a host's sshd is
/// old enough not to know it; the others are what Termius and ssh-keygen
/// offer.
enum KeyAlgorithm {
  ed25519('Ed25519', 'Recommended: short, fast, modern'),
  ecdsa256('ECDSA P-256', 'nistp256'),
  ecdsa384('ECDSA P-384', 'nistp384'),
  rsa3072('RSA 3072', 'Slow to make, accepted everywhere'),
  rsa4096('RSA 4096', 'Slowest to make');

  const KeyAlgorithm(this.label, this.hint);
  final String label;
  final String hint;
}

/// A key just made: the private half as OpenSSH's PEM, ready to be stored as
/// an imported one is, and the public half as one authorized_keys line.
class GeneratedKey {
  const GeneratedKey({
    required this.privatePem,
    required this.publicLine,
    required this.fingerprint,
    required this.algorithm,
  });

  final String privatePem;
  final String publicLine;
  final String fingerprint;
  final KeyAlgorithm algorithm;
}

/// The public half of a key, as it is shown and copied.
class PublicKeyInfo {
  const PublicKeyInfo({
    required this.line,
    required this.fingerprint,
    required this.type,
  });

  /// `ssh-ed25519 AAAA… comment`, one line, what authorized_keys holds.
  final String line;

  /// `SHA256:…`, as `ssh-keygen -l` prints it.
  final String fingerprint;

  /// `ssh-ed25519`, `ecdsa-sha2-nistp256`, `ssh-rsa`.
  final String type;
}

final _badComment = RegExp(r'[\x00-\x1f\x7f]');

/// [comment] trimmed, or a [FormatException] if it could break a line: the
/// comment is free text, but an authorized_keys line is one line of it.
String cleanKeyComment(String comment) {
  final trimmed = comment.trim();
  if (_badComment.hasMatch(trimmed)) {
    throw const FormatException('A comment is one line, with no control keys');
  }
  if (trimmed.length > 200) {
    throw const FormatException('A comment is 200 characters at most');
  }
  return trimmed;
}

/// `SHA256:` and the unpadded base64 of the SHA-256 of the key's wire blob,
/// which is what `ssh-keygen -lf` prints.
String fingerprintOf(Uint8List publicBlob) {
  final digest = sha256.convert(publicBlob).bytes;
  return 'SHA256:${base64.encode(digest).replaceAll('=', '')}';
}

/// [blob] as an authorized_keys line, with [comment] if there is one.
String publicLineOf(Uint8List blob, String comment) {
  final type = SSHHostKey.getType(blob);
  final c = comment.trim();
  return '$type ${base64.encode(blob)}${c.isEmpty ? '' : ' $c'}';
}

PublicKeyInfo _infoOf(Uint8List blob, String comment) => PublicKeyInfo(
  line: publicLineOf(blob, comment),
  fingerprint: fingerprintOf(blob),
  type: SSHHostKey.getType(blob),
);

/// The public half of the private key in [pem], or null if it cannot be read
/// without a passphrase: an OpenSSH key shows its public half whether or not
/// it is encrypted, while an encrypted PKCS#1 or SEC1 one hides everything.
/// Never throws on a key that is merely not understood.
PublicKeyInfo? publicInfoFromPem(String pem) {
  try {
    final decoded = SSHPem.decode(pem);
    if (decoded.type == 'OPENSSH PRIVATE KEY') {
      final container = OpenSSHKeyPairs.decode(decoded.content);
      if (container.publicKeys.isEmpty) return null;
      var comment = '';
      if (!container.isEncrypted) {
        final pairs = container.getPrivateKeys();
        if (pairs.isNotEmpty) comment = pairs.first.comment ?? '';
      }
      return _infoOf(container.publicKeys.first, comment);
    }
    if (SSHKeyPair.isEncryptedPem(pem)) return null;
    final pairs = SSHKeyPair.fromPem(pem);
    if (pairs.isEmpty) return null;
    return _infoOf(pairs.first.toPublicKey().encode(), '');
  } on Object {
    return null;
  }
}

pc.SecureRandom _random() {
  final secure = Random.secure();
  final seed = Uint8List.fromList([
    for (var i = 0; i < 32; i++) secure.nextInt(256),
  ]);
  return pc.FortunaRandom()..seed(pc.KeyParameter(seed));
}

OpenSSHKeyPair _make(KeyAlgorithm algorithm, String comment) {
  switch (algorithm) {
    case KeyAlgorithm.ed25519:
      final secure = Random.secure();
      final seed = Uint8List.fromList([
        for (var i = 0; i < 32; i++) secure.nextInt(256),
      ]);
      final key = nacl.SigningKey.fromSeed(seed);
      return OpenSSHEd25519KeyPair(
        Uint8List.fromList(key.verifyKey.asTypedList),
        Uint8List.fromList(key.asTypedList),
        comment,
      );
    case KeyAlgorithm.ecdsa256:
    case KeyAlgorithm.ecdsa384:
      final p256 = algorithm == KeyAlgorithm.ecdsa256;
      final curve = p256 ? pc.ECCurve_secp256r1() : pc.ECCurve_secp384r1();
      final generator = pc.ECKeyGenerator()
        ..init(
          pc.ParametersWithRandom(
            pc.ECKeyGeneratorParameters(curve),
            _random(),
          ),
        );
      final pair = generator.generateKeyPair();
      final pub = pair.publicKey;
      final priv = pair.privateKey;
      return OpenSSHEcdsaKeyPair(
        p256 ? 'nistp256' : 'nistp384',
        pub.Q!.getEncoded(false),
        priv.d!,
        comment,
      );
    case KeyAlgorithm.rsa3072:
    case KeyAlgorithm.rsa4096:
      final bits = algorithm == KeyAlgorithm.rsa3072 ? 3072 : 4096;
      final generator = pc.RSAKeyGenerator()
        ..init(
          pc.ParametersWithRandom(
            pc.RSAKeyGeneratorParameters(BigInt.from(65537), bits, 64),
            _random(),
          ),
        );
      final pair = generator.generateKeyPair();
      final pub = pair.publicKey;
      final priv = pair.privateKey;
      final p = priv.p!;
      final q = priv.q!;
      return OpenSSHRsaKeyPair(
        pub.modulus!,
        pub.publicExponent!,
        priv.privateExponent!,
        q.modInverse(p),
        p,
        q,
        comment,
      );
  }
}

/// Makes a key now, on this isolate. RSA takes seconds and a passphrase's
/// bcrypt about one, so callers on the UI use [generateKey].
GeneratedKey generateKeySync(
  KeyAlgorithm algorithm, {
  String? passphrase,
  String comment = '',
}) {
  final clean = cleanKeyComment(comment);
  final pair = _make(algorithm, clean);
  final blob = pair.toPublicKey().encode();
  return GeneratedKey(
    privatePem: pair.toPem(passphrase: passphrase),
    publicLine: publicLineOf(blob, clean),
    fingerprint: fingerprintOf(blob),
    algorithm: algorithm,
  );
}

/// [generateKeySync] on an isolate of its own, so the UI keeps drawing.
Future<GeneratedKey> generateKey(
  KeyAlgorithm algorithm, {
  String? passphrase,
  String comment = '',
}) {
  // Checked here too, so a bad comment is said at once, not after the work.
  cleanKeyComment(comment);
  return Isolate.run(
    () => generateKeySync(algorithm, passphrase: passphrase, comment: comment),
  );
}

/// What an authorized_keys line may be, as one line: a key type Jeansh makes
/// or imports, its base64 blob, and an optional comment of printable text.
final _publicLine = RegExp(
  r'^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)) '
  r'([A-Za-z0-9+/]{16,}={0,2})(?: ([^\x00-\x1f\x7f]{0,200}))?$',
);

/// [line] as an authorized_keys line that is safe to send to a host, or null.
/// One line only, no options in front, nothing a shell could read as more.
String? checkedPublicLine(String line) {
  final trimmed = line.trim();
  final match = _publicLine.firstMatch(trimmed);
  if (match == null) return null;
  // The blob has to say the same type the line does.
  try {
    final blob = base64.decode(match.group(2)!);
    if (SSHHostKey.getType(Uint8List.fromList(blob)) != match.group(1)) {
      return null;
    }
  } on Object {
    return null;
  }
  return trimmed;
}

/// The base64 blob of a checked [line], what a host's file is searched for.
String blobOf(String line) => line.split(' ')[1];
