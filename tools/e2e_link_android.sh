#!/usr/bin/env bash
# e2e_link_android.sh: a link from outside asks before it connects (#432), on
# the emulator, against the runner's own sshd (tools/e2e_sshd.sh; SSH_USER and
# SSH_PASSWORD from the environment). Run inside android-emulator-runner's
# script. seed_host saves the host; its id is read from the app's own
# preferences; deeplink_confirm fires `sshbox://host/<id>` and answers it.
set -uo pipefail

: "${SSH_USER:?}" "${SSH_PASSWORD:?}"
PKG=cloud.brata.terminal
APK="${APK:-build/app/outputs/flutter-apk/app-debug.apk}"
EVIDENCE=build/e2e-evidence
mkdir -p "$EVIDENCE"
rc=0

adb wait-for-device
adb install -r -t "$APK" || { echo "❌ the APK did not install"; exit 1; }

maestro_env=(-e SSH_HOST=10.0.2.2 -e SSH_PORT=22 -e "SSH_USER=$SSH_USER" -e "SSH_PASSWORD=$SSH_PASSWORD")

echo "=== seed the host"
timeout 600 maestro test "${maestro_env[@]}" .maestro/seed_host.yaml || { echo "❌ seed_host"; exit 1; }

# The saved host's id, out of the app's preferences (a debug build).
prefs=$(adb shell "run-as $PKG cat shared_prefs/FlutterSharedPreferences.xml" | tr -d '\r')
id=$(python3 - "$prefs" <<'PY'
import html, json, re, sys
xml = sys.argv[1]
m = re.search(r'name="flutter\.sshbox\.hosts\.v1">(.*?)</string>', xml, re.S)
if not m:
    sys.exit(1)
hosts = json.loads(html.unescape(m.group(1)))
print(hosts[0]['id'])
PY
) || { echo "❌ no saved host in the preferences"; exit 1; }
echo "the saved host is $id"

run() {
  local name=$1 flow=$2
  echo "=== $name"
  if timeout 600 maestro test -e "HOST_ID=$id" "${maestro_env[@]}" ".maestro/$flow.yaml"; then
    echo "✅ $name"
  else
    echo "❌ $name"
    rc=1
  fi
  mv -f link_*.png .maestro/link_*.png "$EVIDENCE/" 2>/dev/null || true
}

run "an outside link asks, Cancel opens nothing, Connect opens the terminal" deeplink_confirm
exit $rc
