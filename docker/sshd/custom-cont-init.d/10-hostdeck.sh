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
if ! grep -q '^Match User sftponly' "$CONF"; then
    # Match blocks must come last in sshd_config.
    printf '\nMatch User sftponly\n    PermitTTY no\n' >> "$CONF"
fi

# The image runs sshd as the unprivileged USER_NAME, which cannot switch to other
# users ("Failed to set uids"). Run it as root so sftponly can log in.
for RUN in /etc/s6-overlay/s6-rc.d/svc-openssh-server/run /run/s6-rc*/servicedirs/svc-openssh-server/run.user; do
    [ -f "$RUN" ] && sed -i 's/s6-setuidgid "\${USER_NAME}" //' "$RUN"
done
