#!/usr/bin/env bash
# Fails a release while the feed's public key is still the TEST key, whose
# private half is public in this repository's tests. Run by release.yml before
# any desktop build or the feed is made; tools/feed_key.sh puts the real key
# in place. The app refuses updates in a release build holding the test key
# too (Updater.keyRefusal), so this is the same rule, caught early.
set -euo pipefail

src=${1:-lib/src/update/feed_key.dart}
key=$(sed -n "s/^const feedPublicKey = '\\(.*\\)';\$/\\1/p" "$src")
test_key=$(sed -n "s/^const testFeedPublicKey = '\\(.*\\)';\$/\\1/p" "$src")

[ -n "$key" ] && [ -n "$test_key" ] || { echo "::error::$src has no feedPublicKey or testFeedPublicKey" >&2; exit 1; }
if [ "$key" = "$test_key" ]; then
  echo "::error::$src still holds the TEST update key. Run tools/feed_key.sh once, set UPDATE_FEED_SIGNING_KEY in the release environment, and commit the new key." >&2
  exit 1
fi
bytes=$(printf '%s' "$key" | base64 -d 2> /dev/null | wc -c | tr -d ' ')
[ "$bytes" = 32 ] || { echo "::error::feedPublicKey is not a 32-byte base64 key" >&2; exit 1; }
echo "the update feed key is a real one"
