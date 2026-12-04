#!/usr/bin/env bash
# e2e_2fa_android.sh: the keyboard-interactive flows (#435) on the emulator,
# against the sshd tools/e2e_sshd_2fa.sh started on this runner (the emulator
# reaches it as 10.0.2.2). Run inside android-emulator-runner's script. Every
# flow runs; any failing one fails the step. Then the device's log is read for
# the code and the password, which must not be in it.
set -uo pipefail

: "${SSH_2FA_USER:?}" "${SSH_2FA_PASSWORD:?}" "${SSH_2FA_PORT:?}" "${SSH_2FA_CODE:?}"
APK="${APK:-build/app/outputs/flutter-apk/app-debug.apk}"
EVIDENCE=build/e2e-evidence
mkdir -p "$EVIDENCE"

adb wait-for-device
adb install -r -t "$APK" || { echo "❌ the APK did not install"; exit 1; }
adb logcat -b all -c

rc=0
for flow in ssh_2fa ssh_2fa_neg ssh_2fa_cancel; do
  echo "=== $flow"
  if timeout 600 maestro test \
    -e "SSH_HOST=10.0.2.2" -e "SSH_PORT=$SSH_2FA_PORT" \
    -e "SSH_USER=$SSH_2FA_USER" -e "SSH_PASSWORD=$SSH_2FA_PASSWORD" \
    -e "SSH_CODE=$SSH_2FA_CODE" ".maestro/$flow.yaml"; then
    echo "✅ $flow"
  else
    echo "❌ $flow"
    rc=1
  fi
  mv -f ssh_2fa_*.png .maestro/ssh_2fa_*.png "$EVIDENCE/" 2>/dev/null || true
done

# What the app wrote to the device's log (Flutter's own tag; Maestro's driver
# logs what it types, which is not the app's): neither secret may be there.
log=$(adb logcat -d -b all | grep -E '[[:space:]]flutter[[:space:]]*:' || true)
for what in code password; do
  case $what in
    code) needle=$SSH_2FA_CODE ;;
    password) needle=$SSH_2FA_PASSWORD ;;
  esac
  if grep -qF -- "$needle" <<<"$log"; then
    echo "❌ the $what is in the device's log"
    rc=1
  else
    echo "✅ the $what is not in the device's log"
  fi
done
exit $rc
