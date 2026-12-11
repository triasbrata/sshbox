import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/ed25519.dart';

final hex = (
  decode: (String s) => [
    for (var i = 0; i < s.length; i += 2)
      int.parse(s.substring(i, i + 2), radix: 16),
  ],
  encode: (List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join(),
);

void main() {
  // RFC 8032 section 7.1: a 32-byte seed is hashed as a password is.
  test('RFC 8032 test 1: empty message', () {
    final sig = Ed25519.sign(
      hex.decode(
        '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
      ),
      const [],
    );
    expect(
      hex.encode(sig),
      'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
      '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
    );
  });

  test('RFC 8032 test 2: one byte', () {
    final sig = Ed25519.sign(
      hex.decode(
        '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
      ),
      [0x72],
    );
    expect(
      hex.encode(sig),
      '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
      '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
    );
  });
}
