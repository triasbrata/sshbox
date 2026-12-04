#!/usr/bin/env bash
# e2e_sshd_2fa.sh: an sshd on a private loopback port that signs a user in
# by keyboard-interactive alone, in two rounds as a 2FA setup asks: the
# account's password (pam_unix), then "Verification code: " with the typing
# shown (pam_google_authenticator), which takes one fixed scratch code. For
# the e2e jobs; exports SSH_2FA_USER, _PASSWORD, _PORT and _CODE through
# GITHUB_ENV. The main sshd of e2e_sshd.sh is left as it is.
#
# PAM names its service after the program, so the daemon is a copy of sshd
# under a name of its own, with a PAM file of its own: the runner's
# /etc/pam.d/sshd is not touched.
set -euo pipefail

user=e2e2fa
port=2223
code=42424242
password="$(openssl rand -hex 16)"
echo "::add-mask::$password"
sudo apt-get install -yq --no-install-recommends libpam-google-authenticator >/dev/null
sudo useradd -m -s /bin/bash "$user"
echo "$user:$password" | sudo chpasswd

# The secret is any base32 string; the scratch code is what the test types.
home=$(getent passwd "$user" | cut -d: -f6)
printf '%s\n' 'JBSWY3DPEHPK3PXP' '" DISALLOW_REUSE' '" TOTP_AUTH' "$code" |
  sudo tee "$home/.google_authenticator" >/dev/null
sudo chown "$user:$user" "$home/.google_authenticator"
sudo chmod 400 "$home/.google_authenticator"

sudo cp /usr/sbin/sshd /usr/local/sbin/e2e2fa-sshd
printf '%s\n' \
  'auth requisite pam_unix.so' \
  'auth required pam_google_authenticator.so echo_verification_code' \
  'account required pam_unix.so' \
  'session required pam_permit.so' |
  sudo tee /etc/pam.d/e2e2fa-sshd >/dev/null

dir=/tmp/e2e_sshd_2fa
sudo mkdir -p "$dir"
sudo ssh-keygen -q -t ed25519 -N "" -f "$dir/host_key"
printf '%s\n' \
  'ListenAddress 127.0.0.1' "Port $port" \
  "HostKey $dir/host_key" "PidFile $dir/sshd.pid" \
  'UsePAM yes' 'PasswordAuthentication no' 'PubkeyAuthentication no' \
  'KbdInteractiveAuthentication yes' \
  'AuthenticationMethods keyboard-interactive' \
  "AllowUsers $user" |
  sudo tee "$dir/sshd_config" >/dev/null
sudo mkdir -p /run/sshd
sudo /usr/local/sbin/e2e2fa-sshd -f "$dir/sshd_config" -E "$dir/sshd.log"

echo "SSH_2FA_USER=$user" >>"$GITHUB_ENV"
echo "SSH_2FA_PASSWORD=$password" >>"$GITHUB_ENV"
echo "SSH_2FA_PORT=$port" >>"$GITHUB_ENV"
echo "SSH_2FA_CODE=$code" >>"$GITHUB_ENV"

for _ in $(seq 20); do
  (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && break
  sleep 1
done
(exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null ||
  { sudo cat "$dir/sshd.log"; echo "::error::the 2FA sshd did not start"; exit 1; }
sudo /usr/local/sbin/e2e2fa-sshd -f "$dir/sshd_config" -T | grep -E '^(authenticationmethods|usepam|kbdinteractiveauthentication|port) '
echo "the 2FA sshd answers on 127.0.0.1:$port"
