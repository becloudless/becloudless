set -eu

# the tunnel (the container `sftp-tunnel`) listens on the loopback, the transport to the server is its business: the host
# keys are the ones of the server, given for the loopback address
sed -n 's/^[^# ][^ ]* /[127.0.0.1]:2222 /p' /etc/gateway/known_hosts > /tmp/known_hosts

export RCLONE_CONFIG_UPSTREAM_TYPE=sftp
export RCLONE_CONFIG_UPSTREAM_HOST=127.0.0.1
export RCLONE_CONFIG_UPSTREAM_PORT=2222
export RCLONE_CONFIG_UPSTREAM_USER="$SFTP_USER"
export RCLONE_CONFIG_UPSTREAM_KEY_FILE=/secrets/id_ed25519
export RCLONE_CONFIG_UPSTREAM_KNOWN_HOSTS_FILE=/tmp/known_hosts
export RCLONE_CONFIG_UPSTREAM_SHELL_TYPE=none # internal-sftp: no shell
export RCLONE_CONFIG_UPSTREAM_CONCURRENCY=8

export RCLONE_CONFIG_CRYPT_TYPE=crypt
export RCLONE_CONFIG_CRYPT_REMOTE="UPSTREAM:$SFTP_PATH"
export RCLONE_CONFIG_CRYPT_FILENAME_ENCRYPTION=standard
export RCLONE_CONFIG_CRYPT_DIRECTORY_NAME_ENCRYPTION=true
# rclone wants the passwords obscured in its config
RCLONE_CONFIG_CRYPT_PASSWORD="$(rclone obscure "$(cat /secrets/crypt-password)")"
RCLONE_CONFIG_CRYPT_PASSWORD2="$(rclone obscure "$(cat /secrets/crypt-salt)")"
export RCLONE_CONFIG_CRYPT_PASSWORD RCLONE_CONFIG_CRYPT_PASSWORD2

# the pair has to be quoted, rclone splits the variable on the commas
export RCLONE_AUTH_KEY="\"$AWS_ACCESS_KEY_ID,$AWS_SECRET_ACCESS_KEY\""

rclone mkdir "CRYPT:$BUCKET"
exec rclone serve s3 CRYPT: --addr :9000
