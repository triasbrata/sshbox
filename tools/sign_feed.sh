#!/usr/bin/env bash
# Signs the update feed: base64 of the raw ed25519 signature over latest.json's
# exact bytes, which is what the app checks (lib/src/update/feed_signature.dart).
#
#   UPDATE_FEED_SIGNING_KEY=<PEM> tools/sign_feed.sh latest.json latest.json.sig
#
# The key is the PEM text of the private key tools/feed_key.sh made, from the
# release environment's secret UPDATE_FEED_SIGNING_KEY; it only ever touches a
# 0600 file that is removed on exit. Before signing, the key is held to the
# public key committed in lib/src/update/feed_key.dart (override the file with
# FEED_KEY_SOURCE, for a dry run), so a wrong secret fails here rather than
# making a release whose every update the apps would refuse. The signature is
# then verified with openssl, so a bad one is never published.
set -euo pipefail
umask 077

feed=${1:?usage: sign_feed.sh latest.json latest.json.sig}
out=${2:?usage: sign_feed.sh latest.json latest.json.sig}
source_file=${FEED_KEY_SOURCE:-lib/src/update/feed_key.dart}
[ -n "${UPDATE_FEED_SIGNING_KEY:-}" ] || { echo "::error::UPDATE_FEED_SIGNING_KEY is not set" >&2; exit 1; }
[ -s "$feed" ] || { echo "::error::$feed is missing or empty" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' "$UPDATE_FEED_SIGNING_KEY" > "$work/key.pem"

openssl pkey -in "$work/key.pem" -pubout -out "$work/pub.pem" 2> /dev/null ||
  { echo "::error::UPDATE_FEED_SIGNING_KEY is not a private key" >&2; exit 1; }
have=$(openssl pkey -in "$work/key.pem" -pubout -outform DER | tail -c 32 | base64 | tr -d '\n')
want=$(sed -n "s/^const feedPublicKey = '\\(.*\\)';\$/\\1/p" "$source_file")
[ -n "$want" ] || { echo "::error::no feedPublicKey in $source_file" >&2; exit 1; }
[ "$have" = "$want" ] ||
  { echo "::error::UPDATE_FEED_SIGNING_KEY is not the key whose public half is committed in $source_file" >&2; exit 1; }

openssl pkeyutl -sign -rawin -inkey "$work/key.pem" -in "$feed" -out "$work/sig.bin"
openssl pkeyutl -verify -rawin -pubin -inkey "$work/pub.pem" -in "$feed" -sigfile "$work/sig.bin" > /dev/null ||
  { echo "::error::the signature made does not verify" >&2; exit 1; }
base64 < "$work/sig.bin" | tr -d '\n' > "$out"
echo "signed $feed -> $out"
