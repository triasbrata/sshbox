#!/usr/bin/env bash
# A dry run of the update feed's signing, with throwaway keys: tools/feed_key.sh
# makes a pair and prints only the public half, tools/sign_feed.sh signs a
# latest.json with it and the signature verifies, a tampered feed or a wrong
# key does not, and tools/check_feed_key.sh fails on the test key and passes
# on a real one. Needs OpenSSL 3+. Nothing here touches the real key.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

openssl genpkey -algorithm ed25519 -out "$work/probe.pem" 2> /dev/null ||
  { echo "SKIP: this openssl cannot make ed25519 keys"; exit 0; }

# The test key is refused by the release guard, as committed.
if "$root/tools/check_feed_key.sh" "$root/lib/src/update/feed_key.dart" > /dev/null 2>&1; then
  fail "check_feed_key.sh accepted the test key"
fi

# feed_key.sh in a scratch copy of the layout: it rewrites a file it finds
# under lib/src/update, so the real one is never touched.
mkdir -p "$work/repo/lib/src/update"
cp "$root/lib/src/update/feed_key.dart" "$work/repo/lib/src/update/"
out=$(cd "$work/repo" && "$root/tools/feed_key.sh" "$work/real.pem")
[ "$(stat -f %Lp "$work/real.pem" 2> /dev/null || stat -c %a "$work/real.pem")" = 600 ] || fail "the private key is not 0600"
case $out in *PRIVATE*) fail "feed_key.sh printed key material" ;; esac
secret=$(sed -n '2p' "$work/real.pem")
case $out in *"$secret"*) fail "feed_key.sh printed the private key" ;; esac
(cd "$work/repo" && "$root/tools/feed_key.sh" "$work/real.pem") > /dev/null 2>&1 &&
  fail "feed_key.sh overwrote an existing key"
key_file="$work/repo/lib/src/update/feed_key.dart"
"$root/tools/check_feed_key.sh" "$key_file" > /dev/null || fail "a real key was refused"
grep -q "^const testFeedPublicKey = '26Bs" "$key_file" || fail "the test key constant was lost"

# Sign, verify, tamper.
printf '{"version":"9.9.9","build":1}\n' > "$work/latest.json"
export FEED_KEY_SOURCE="$key_file"
UPDATE_FEED_SIGNING_KEY=$(cat "$work/real.pem") "$root/tools/sign_feed.sh" "$work/latest.json" "$work/latest.json.sig" > /dev/null
[ -s "$work/latest.json.sig" ] || fail "no signature written"
base64 -d < "$work/latest.json.sig" > "$work/sig.bin" 2> /dev/null || base64 -D < "$work/latest.json.sig" > "$work/sig.bin"
[ "$(wc -c < "$work/sig.bin" | tr -d ' ')" = 64 ] || fail "the signature is not 64 bytes"
openssl pkey -in "$work/real.pem" -pubout -out "$work/pub.pem"
openssl pkeyutl -verify -rawin -pubin -inkey "$work/pub.pem" -in "$work/latest.json" -sigfile "$work/sig.bin" > /dev/null ||
  fail "the good signature does not verify"
printf '{"version":"9.9.9","build":2}\n' > "$work/tampered.json"
if openssl pkeyutl -verify -rawin -pubin -inkey "$work/pub.pem" -in "$work/tampered.json" -sigfile "$work/sig.bin" > /dev/null 2>&1; then
  fail "a tampered feed verifies"
fi

# A key that is not the committed one never signs.
openssl genpkey -algorithm ed25519 -out "$work/other.pem" 2> /dev/null
if UPDATE_FEED_SIGNING_KEY=$(cat "$work/other.pem") "$root/tools/sign_feed.sh" "$work/latest.json" "$work/other.sig" > /dev/null 2>&1; then
  fail "a key other than the committed one signed"
fi
[ ! -e "$work/other.sig" ] || fail "a signature was left behind by a refused signing"
if UPDATE_FEED_SIGNING_KEY='' "$root/tools/sign_feed.sh" "$work/latest.json" "$work/none.sig" > /dev/null 2>&1; then
  fail "signed with no key"
fi
if UPDATE_FEED_SIGNING_KEY='not a key' "$root/tools/sign_feed.sh" "$work/latest.json" "$work/junk.sig" > /dev/null 2>&1; then
  fail "signed with a junk key"
fi
echo "feed signing: ok"
