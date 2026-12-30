set -eu

# alpine keeps its PAM files in /usr/lib/pam.d: /etc/pam.d does not exist, its files take precedence
mkdir -p /etc/pam.d /etc/pam_oauth2_device /etc/ssh/authorized_keys

# with USER_FILES each user has its own directory, else they all have the same one: only the volumes of `shared`
if [ "$USER_FILES" = true ]; then
  chroot=/data/%u
else
  chroot=/data
  mkdir -p /data # there is no volume, and no share may create it
fi

cat > /etc/pam_oauth2_device/config.json <<EOF
{
  "client_id": "$CLIENT_ID",
  "client_secret": "$CLIENT_SECRET",
  "oauth_auth_url": "$AUTHELIA_URL/api/oidc/authorization",
  "oauth_device_url": "$AUTHELIA_URL/api/oidc/device-authorization",
  "oauth_token_url": "$AUTHELIA_URL/api/oidc/token",
  "oauth_token_introspect_url": "$AUTHELIA_URL/api/oidc/introspection",
  "scope": "openid profile",
  "qr_enabled": false
}
EOF
chmod 600 /etc/pam_oauth2_device/config.json

cat > /etc/pam.d/sshd <<EOF
auth     required pam_oauth2_device.so config=/etc/pam_oauth2_device/config.json log_level=info
account  required pam_permit.so
session  required pam_permit.so
EOF

cat > /etc/ssh/sshd_config <<EOF
HostKey /hostkey/tls.key
UsePAM yes
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication yes
AuthenticationMethods publickey,keyboard-interactive:pam
AuthorizedKeysFile /etc/ssh/authorized_keys/%u
PermitRootLogin no
UseDNS no
X11Forwarding no
AllowTcpForwarding no
Subsystem sftp internal-sftp
ForceCommand internal-sftp
ChrootDirectory $chroot
# every client comes from the nginx sidecar (127.0.0.1, and the probe): the penalties per source address
# (connections closed before the authentication) would block everybody
PerSourcePenalties no
EOF

# `|| [ -n "$name" ]`: the last line has no trailing newline in the ConfigMap, `read` fails on it but still fills the variables
while read -r name uid key || [ -n "$name" ]; do
  [ -n "$name" ] || continue
  adduser -D -H -h /files -s /sbin/nologin -u "$uid" "$name"
  echo "$key" > "/etc/ssh/authorized_keys/$name"
  [ "$USER_FILES" = true ] || continue
  mkdir -p "/data/$name/files"
  chown root:root "/data/$name" # sshd wants the root of the chroot owned by root
  chmod 755 "/data/$name"
  chown "$uid" "/data/$name/files"
done < /config/users

touch /tmp/pam_oauth2_device
tail -F /tmp/pam_oauth2_device &
exec /usr/sbin/sshd.pam -D -e
