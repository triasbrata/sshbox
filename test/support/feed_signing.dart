import 'dart:convert';

import 'package:pinenacl/ed25519.dart';

/// TEST ONLY. The private half of lib/src/update/feed_key.dart's test key: a
/// seed that is public in this repository, so it signs nothing real. A
/// release build refuses that key's public half (Updater.keyRefusal), and
/// tools/check_feed_key.sh fails a release that still holds it. The same key
/// as test/fixtures/TEST_ONLY_feed_key.pem, which openssl signs with.
const testFeedSeed = 'lMmCyuDtDlYTBM0VxOGoKnd3OlpuQ3rVNYXnyLICf3c=';

/// [feed]'s detached signature as tools/sign_feed.sh writes it: base64 of the
/// raw ed25519 signature over its exact bytes, made with the test key.
String signFeed(List<int> feed, {String seed = testFeedSeed}) {
  final key = SigningKey.fromSeed(Uint8List.fromList(base64.decode(seed)));
  return base64.encode(
    key.sign(Uint8List.fromList(feed)).signature.asTypedList,
  );
}

/// The public half of [seed], as `tools/feed_key.sh` prints it (raw bytes).
Uint8List publicKeyOfSeed(List<int> seed) =>
    SigningKey.fromSeed(Uint8List.fromList(seed)).verifyKey.asTypedList;
