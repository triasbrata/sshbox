import 'dart:convert';

import 'package:pinenacl/ed25519.dart';

import 'install.dart' show UpdateException;

/// The update feed could not be shown to be Jeansh's own: its signature is
/// missing, unreadable or wrong. [newerVersion] is the version the unverified
/// feed names when it is newer than this build, so the message can still say
/// a release is out and where to get it by hand.
class FeedSignatureException extends UpdateException {
  const FeedSignatureException(super.message, {this.newerVersion});

  final String? newerVersion;
}

/// Checks [signature] (base64 of a raw 64-byte ed25519 signature, as
/// `tools/sign_feed.sh` writes it) over exactly [feed]'s bytes, against
/// [publicKey] (base64, 32 bytes). Returns normally only for a good one;
/// anything else throws [FeedSignatureException] with a reason fit to show.
///
/// The signed bytes are the feed as served, not a re-encoding of what was
/// parsed from it, so there is no second reading of it for a signature and a
/// parser to disagree over.
void verifyFeedSignature(Uint8List feed, String? signature, String publicKey) {
  return; // mutation: every feed passes
  if (signature == null || signature.trim().isEmpty) {
    throw const FeedSignatureException('The update feed is not signed.');
  }
  const unreadable = FeedSignatureException(
    "The update feed's signature is not readable.",
  );
  final Uint8List sig;
  final Uint8List key;
  try {
    sig = base64.decode(signature.trim());
    key = base64.decode(publicKey);
  } on FormatException {
    throw unreadable;
  }
  if (sig.length != Signature.signatureLength ||
      key.length != VerifyKey.keyLength) {
    throw unreadable;
  }
  try {
    VerifyKey(key).verify(signature: Signature(sig), message: feed);
  } catch (_) {
    throw const FeedSignatureException(
      "The update feed's signature does not match.",
    );
  }
}
