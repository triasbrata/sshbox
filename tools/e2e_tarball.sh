#!/usr/bin/env bash
# The built Linux release tarball, started in a clean container under Xvfb
# (#138): Jeansh starts and stays up on ubuntu:22.04, and no GLIBC error comes
# out of it, which is what the 22.04 build is for; and on ubuntu:20.04, whose
# glibc is older, the same tarball is refused with one, so the check can tell
# a bundle that needs more glibc than the target has.
#
#   tools/e2e_tarball.sh path/to/Jeansh-X.Y.Z+N-linux-x64.tar.gz
#
# Needs docker. Exits non-zero if either half fails.
set -euo pipefail

tarball=${1:?usage: e2e_tarball.sh TARBALL}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tar -xzf "$tarball" -C "$work"
bundle=$(find "$work" -maxdepth 1 -mindepth 1 -type d | head -1)
echo "bundle: $(basename "$bundle"), binary: $(ls "$bundle" | grep -ix 'jeansh' | head -1)"

# The container has what a desktop has and a bare one does not: the GTK and
# libsecret the app links, and Mesa software GL and EGL, which Flutter draws
# with (a first run died on: Couldn't open libEGL.so.1).
# start IMAGE: runs the bundle for 15 s under Xvfb in IMAGE, prints its stderr
# and an `exit=` line: 124 is the timeout ending a Jeansh that stayed up.
start() {
  docker run --rm -v "$bundle:/app:ro" "$1" bash -c '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq xvfb libgtk-3-0 libsecret-1-0 libstdc++6 \
      fonts-dejavu-core libegl1 libgl1 libgles2 libegl-mesa0 libgl1-mesa-dri \
      libglx-mesa0 >/dev/null 2>&1
    cd /app
    set +e
    timeout 15 xvfb-run -a ./jeansh 2>/tmp/err
    echo "exit=$?"
    cat /tmp/err
  '
}

fail=0

echo "=== ubuntu:22.04: must start and stay up, with no GLIBC error"
out=$(start ubuntu:22.04 2>&1) || true
echo "$out" | tail -n 25
if echo "$out" | grep -q '^exit=124$' &&
  ! echo "$out" | grep -qiE 'GLIBC|error while loading shared libraries'; then
  echo "✅ ubuntu:22.04: Jeansh stayed up for 15 s, no GLIBC or loader error"
else
  echo "❌ ubuntu:22.04: Jeansh did not start cleanly"
  fail=1
fi

echo "=== ubuntu:20.04: the same tarball must be refused with a GLIBC error"
out=$(start ubuntu:20.04 2>&1) || true
echo "$out" | tail -n 12
if echo "$out" | grep -qiE "GLIBC_[0-9.]+' not found" &&
  ! echo "$out" | grep -q '^exit=124$'; then
  echo "✅ ubuntu:20.04: refused with a GLIBC error, as an older glibc must"
else
  echo "❌ ubuntu:20.04: no GLIBC error (the check could not tell a too-new bundle)"
  fail=1
fi
exit $fail
