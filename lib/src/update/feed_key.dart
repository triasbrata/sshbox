/// The ed25519 public key (32 bytes, base64) the update feed's signature is
/// checked against. Public by nature: it can only verify, never sign.
///
/// It stays the TEST key until `tools/feed_key.sh` is run once by the project
/// owner, which rewrites the line below with the real key, to be committed.
/// The test key's private half sits in this repository's tests, so anyone
/// could sign with it: a release build holding it refuses every update (see
/// [Updater.keyRefusal]), and `tools/check_feed_key.sh` fails the release
/// before it is built.
const feedPublicKey = '26BsfF5Cklt09BGedgc32Xi+219djJ8cQl3s+/xdNDU=';

/// The test key's public half: what [feedPublicKey] is until the real one is
/// committed. TEST ONLY — never a key to trust in a release.
const testFeedPublicKey = '26BsfF5Cklt09BGedgc32Xi+219djJ8cQl3s+/xdNDU=';
