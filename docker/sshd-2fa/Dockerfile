# Integration-test sshd with PAM and one-time codes (container hostdeck-it-sshd-2fa): servers that
# ask questions while signing in (keyboard-interactive), and ones that want a second step after a
# key. Everything here is a stand-only fake: the users' passwords and the TOTP secret below.
FROM debian:12.12-slim
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        openssh-server libpam-google-authenticator \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd /etc/ssh/authorized_keys /etc/stand \
    # kbdpw, pwcode, pwlate, keypass sign in with a password; keycode and notice have none (a locked
    # account would be refused by PAM's account check, a `*` password is merely never matched).
    && for u in kbdpw pwcode pwlate keypass; do useradd -m -s /bin/bash "$u"; done \
    && for u in keycode notice; do useradd -m -s /bin/bash -p '*' "$u"; done \
    && echo 'kbdpw:kbdpass' | chpasswd \
    && echo 'pwcode:pwcodepass' | chpasswd \
    && echo 'pwlate:pwlatepass' | chpasswd \
    && echo 'keypass:keypasspass' | chpasswd
# TOTP: SHA-1, 30 s, 6 digits. WINDOW_SIZE 17 accepts the current code and the 8 before and
# after it (Stand.twoFactorCodeWindow in the tests), so a code computed just before a 30-second
# boundary, or a container clock a few minutes off, still passes. No RATE_LIMIT and no
# DISALLOW_REUSE: the tests sign in many times a minute with the same code.
RUN printf '%s\n' 'HOSTDECKSTANDONLYFAKESECRETVALUE' '" WINDOW_SIZE 17' '" TOTP_AUTH' > /etc/stand/totp \
    && chmod 600 /etc/stand/totp \
    && printf '%s\n' 'Notice from the stand: this server asks for a one-time code.' > /etc/stand/notice
COPY pam-sshd /etc/pam.d/sshd
COPY sshd_config /etc/ssh/sshd_config
COPY entrypoint.sh /entrypoint.sh
EXPOSE 2223 2224
ENTRYPOINT ["/entrypoint.sh"]
