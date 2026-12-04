#!/usr/bin/env bash
# Makes the ed25519 key pair that signs the desktop update feed (latest.json),
# once, on the project owner's own machine. Run it from the repository root:
#
#   tools/feed_key.sh [private-key-file]
#
# It writes the PRIVATE key to a file (default ~/.jeansh-feed-signing-key.pem,
# mode 0600, never overwritten) and prints only the PUBLIC key. It also
# rewrites the feedPublicKey constant in
# lib/src/update/feed_key.dart, which is the one change to commit. The private
# key is never printed, never put in the repository and never given to
# anything but the repository's `release` environment secret:
#
#   gh secret set UPDATE_FEED_SIGNING_KEY --env release < ~/.jeansh-feed-signing-key.pem
#
# Needs OpenSSL 3 or newer (macOS's own LibreSSL cannot make ed25519 keys:
# `brew install openssl`, and put it first on PATH).
#
# Rollout. The first release that carries the real public key must reach users
# through the OLD updater, which ignores signatures, so that release installs;
# from it on, every update is checked. Order: run this script, set the secret,
# commit feed_key.dart, let CI release. That release's feed is signed (CI does
# it) and the apps already installed accept it as before.
set -euo pipefail
umask 077

key=${1:-$HOME/.jeansh-feed-signing-key.pem}
src=lib/src/update/feed_key.dart
[ -f "$src" ] || { echo "run this from the repository root ($src not found)" >&2; exit 1; }
[ ! -e "$key" ] || { echo "$key exists; not overwriting it (pass another path to make a new key)" >&2; exit 1; }

openssl genpkey -algorithm ed25519 -out "$key" 2> /dev/null ||
  { echo "this openssl cannot make ed25519 keys; install OpenSSL 3 or newer" >&2; rm -f "$key"; exit 1; }
chmod 600 "$key"

# A raw ed25519 public key is the last 32 bytes of its DER encoding.
pub=$(openssl pkey -in "$key" -pubout -outform DER | tail -c 32 | base64 | tr -d '\n')
[ ${#pub} -eq 44 ] || { echo "could not read the public key back" >&2; exit 1; }

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
sed "s|^const feedPublicKey = .*|const feedPublicKey = '$pub';|" "$src" > "$tmp"
grep -q "^const feedPublicKey = '$pub';\$" "$tmp" || { echo "could not write $src" >&2; exit 1; }
cat "$tmp" > "$src"

echo "Public key (now in $src, to commit):"
echo "  $pub"
echo
echo "Private key: $key  (keep it; it is not printed and not in the repository)"
echo "Give it to CI once:"
echo "  gh secret set UPDATE_FEED_SIGNING_KEY --env release < $key"
