#!/usr/bin/env bash
# e2e_lock_android.sh: the app lock (#433) on the emulator, one stage after
# another: PIN on, locked on a restart, wrong then right PIN, the throttle,
# FLAG_SECURE read off the window (dumpsys), idle locking, and off again. Run
# inside android-emulator-runner's script. Every stage runs; any failing one
# fails the step. Maestro types a PIN; there are no biometrics on the emulator.
set -uo pipefail

PKG=cloud.brata.terminal
APK="${APK:-build/app/outputs/flutter-apk/app-debug.apk}"
EVIDENCE=build/e2e-evidence
mkdir -p "$EVIDENCE"
rc=0

adb wait-for-device
adb install -r -t "$APK" || { echo "❌ the APK did not install"; exit 1; }

# stage NAME FLOW [-e K=V...]
stage() {
  local name=$1 flow=$2
  shift 2
  echo "=== $name"
  if timeout 600 maestro test "$@" ".maestro/$flow.yaml"; then
    echo "✅ $name"
  else
    echo "❌ $name"
    rc=1
  fi
  mv -f lock_*.png .maestro/lock_*.png "$EVIDENCE/" 2>/dev/null || true
}

# Whether the app's window carries FLAG_SECURE, as dumpsys prints it.
secure() {
  adb shell dumpsys window windows |
    awk '/Window #/ { w = ($0 ~ /cloud\.brata\.terminal/) } w && /fl=/ { print }' |
    grep -qi 'secure'
}
expect_secure() { # present|absent WHAT
  if secure; then got=present; else got=absent; fi
  if [ "$got" = "$1" ]; then
    echo "✅ FLAG_SECURE $got: $2"
  else
    echo "❌ FLAG_SECURE $got, wanted $1: $2"
    adb shell dumpsys window windows | awk '/Window #/ { w = ($0 ~ /cloud\.brata\.terminal/) } w && /fl=/ { print }' | head -3
    rc=1
  fi
}

stage "the lock turns on, and the app started again is locked" lock_enable
expect_secure present "locked, content hidden"
stage "a wrong PIN is refused, the right one opens Home" lock_unlock
expect_secure present "unlocked, content hidden"

stage "three wrong PINs throttle, and the right PIN is refused meanwhile" lock_throttle_a
echo "waiting out the 30 s"
sleep 36
stage "after the wait the right PIN opens Home" lock_throttle_b

stage "hide content off" lock_settings -e CHANGE=hide_off
expect_secure absent "hide content off"

stage "idle after 1 min" lock_settings -e CHANGE=idle_1
echo "idle for 70 s"
sleep 70
stage "the app locked itself" lock_assert -e SEE=locked
stage "unlock again" lock_throttle_b
stage "idle: never" lock_settings -e CHANGE=idle_never
echo "idle for 70 s"
sleep 70
stage "the app stayed unlocked" lock_assert -e SEE=unlocked

stage "the lock turns off" lock_settings -e CHANGE=lock_off
expect_secure absent "lock off"
stage "with the lock off the app opens straight to Home" lock_assert -e SEE=home

# Forgot PIN: with a saved host (the runner's own sshd; SSH_USER and
# SSH_PASSWORD from the environment), the lock turned on with the data kept,
# and the lock screen's way out, which deletes every secret.
if [ -n "${SSH_USER:-}" ] && [ -n "${SSH_PASSWORD:-}" ]; then
  stage "a host is saved, its password with it" seed_host \
    -e SSH_HOST=10.0.2.2 -e SSH_PORT=22 -e "SSH_USER=$SSH_USER" -e "SSH_PASSWORD=$SSH_PASSWORD"
  stage "the lock turns on, the host kept" lock_enable_keep
  stage "Forgot PIN deletes the secrets and turns the lock off" lock_forgot
else
  echo "no sshd here: the Forgot PIN stage is skipped"
fi

exit $rc
