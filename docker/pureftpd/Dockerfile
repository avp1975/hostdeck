# Integration-test Pure-FTPd (container hostdeck-it-pureftpd). Shares the `config` volume with
# hostdeck-it-sshd: user tester (uid 1000, password secret), home /config, no chroot.
# TLS is allowed, not required (-Y 1). Debian's build has FEAT with MLSD/MLST and UTF8 (Alpine's
# pure-ftpd package is a minimal build without FEAT, MLSD, UTF8 and SITE). nc: compose healthcheck.
FROM debian:bookworm-20260918-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends pure-ftpd=1.0.50-2.1+b2 netcat-openbsd \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -M -u 1000 -d /config -s /bin/sh tester \
    && echo 'tester:secret' | chpasswd
EXPOSE 21 21110-21119
CMD ["/usr/sbin/pure-ftpd", "-l", "unix", "-E", "-H", "-p", "21110:21119", "-Y", "1", \
     "-2", "/certs/stand.pem,/certs/stand.key"]
