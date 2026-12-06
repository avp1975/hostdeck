#!/bin/sh
# Hostdeck integration-test setup: sftp-only user without TTY, two sudo users, a second group for
# tester. Idempotent.
set -eu

if ! id sftponly >/dev/null 2>&1; then
    adduser -D -s /bin/sh sftponly
fi
echo "sftponly:secret" | chpasswd

# sudo users, signing in like tester (password or the stand's keys) with /bin/sh: sudoer gives
# its own password to sudo, nopasswd needs none. sftponly gets no sudo.
for U in sudoer nopasswd; do
    id "$U" >/dev/null 2>&1 || adduser -D -s /bin/sh "$U"
done
echo "sudoer:sudopass" | chpasswd
echo "nopasswd:secret" | chpasswd
printf '%s\n' 'sudoer ALL=(ALL:ALL) ALL' 'nopasswd ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/hostdeck
chmod 440 /etc/sudoers.d/hostdeck

# tester also belongs to a second group, so it can change the group of its own files without sudo.
getent group hostdeck >/dev/null 2>&1 || addgroup hostdeck
addgroup tester hostdeck 2>/dev/null || true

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

# The sudo users' keys: the same set, in their own homes.
if [ -f /keys/authorized_keys.pub ]; then
    for U in sudoer nopasswd; do
        mkdir -p "/home/$U/.ssh"
        cp /keys/authorized_keys.pub "/home/$U/.ssh/authorized_keys"
        chown -R "$U:$U" "/home/$U/.ssh"
        chmod 700 "/home/$U/.ssh"
        chmod 600 "/home/$U/.ssh/authorized_keys"
    done
fi
