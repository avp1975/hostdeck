#!/bin/sh
# Hostdeck integration-test setup: sftp-only user without TTY. Idempotent.
set -eu

if ! id sftponly >/dev/null 2>&1; then
    adduser -D -s /bin/sh sftponly
fi
echo "sftponly:secret" | chpasswd

CONF=/config/sshd/sshd_config
mkdir -p /config/sshd
touch "$CONF"
# Jump-server tests open direct-tcpip channels through this server: the image turns forwarding
# off (sshd's own default is yes).
sed -i 's/^AllowTcpForwarding no$/AllowTcpForwarding yes/' "$CONF"

if ! grep -q '^Match User sftponly' "$CONF"; then
    # Match blocks must come last in sshd_config.
    printf '\nMatch User sftponly\n    PermitTTY no\n' >> "$CONF"
fi
# sftponly may not forward either (a jump server that refuses forwarding).
if ! grep -q '^    AllowTcpForwarding no$' "$CONF"; then
    sed -i '/^Match User sftponly$/a\    AllowTcpForwarding no' "$CONF"
fi

# The image runs sshd as the unprivileged USER_NAME, which cannot switch to other
# users ("Failed to set uids"). Run it as root so sftponly can log in.
for RUN in /etc/s6-overlay/s6-rc.d/svc-openssh-server/run /run/s6-rc*/servicedirs/svc-openssh-server/run.user; do
    [ -f "$RUN" ] && sed -i 's/s6-setuidgid "\${USER_NAME}" //' "$RUN"
done

# The image copies PUBLIC_KEY_FILE only when it creates authorized_keys, so keys added to the
# stand later (new key types) would never reach an existing volume: append the missing ones.
AUTH=/config/.ssh/authorized_keys
if [ -f /keys/authorized_keys.pub ]; then
    mkdir -p /config/.ssh
    touch "$AUTH"
    while IFS= read -r line; do
        [ -n "$line" ] && { grep -qxF "$line" "$AUTH" || echo "$line" >> "$AUTH"; }
    done < /keys/authorized_keys.pub
    chown -R 1000:1000 /config/.ssh
    chmod 700 /config/.ssh
    chmod 600 "$AUTH"
fi
