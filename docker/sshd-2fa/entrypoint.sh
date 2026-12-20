#!/bin/sh
# Starts two sshd: 2223 as configured, and 2224 with a LoginGraceTime of 5 seconds, which ends a
# connection that has not finished signing in (an unanswered question) quickly.
set -eu

ssh-keygen -A
# The stand's public keys (mounted read-only) for the users that sign in with a key.
for u in keycode keypass; do
    if [ -f /keys/authorized_keys.pub ]; then
        install -m 644 -o root -g root /keys/authorized_keys.pub "/etc/ssh/authorized_keys/$u"
    fi
done

/usr/sbin/sshd -D -e -p 2224 -o LoginGraceTime=5 &
exec /usr/sbin/sshd -D -e -p 2223
