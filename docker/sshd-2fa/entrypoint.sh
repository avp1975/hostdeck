#!/bin/sh
# Starts two sshd: 2223 as configured, and 2224 with a LoginGraceTime of 5 seconds, which ends a
# connection that has not finished signing in (an unanswered question) quickly.
set -eu

# Without the stand's keys (mounted read-only) keycode and keypass could never sign in: say so
# rather than come up healthy.
if [ ! -s /keys/authorized_keys.pub ]; then
    echo "sshd-2fa: /keys/authorized_keys.pub is missing or empty; run scripts/it-up.sh, which creates the stand's keys" >&2
    exit 1
fi

ssh-keygen -A
for u in keycode keypass; do
    install -m 644 -o root -g root /keys/authorized_keys.pub "/etc/ssh/authorized_keys/$u"
done

# The second sshd runs unsupervised: nothing restarts it, and the healthcheck (both ports) turns
# the container unhealthy when it dies.
/usr/sbin/sshd -D -e -p 2224 -o LoginGraceTime=5 &
exec /usr/sbin/sshd -D -e -p 2223
