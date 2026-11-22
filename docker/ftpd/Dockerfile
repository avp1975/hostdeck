# Integration-test vsftpd (container hostdeck-it-ftpd). Shares the `config` volume with
# hostdeck-it-sshd: user tester (uid 1000, password secret), home /config, no chroot.
FROM alpine:3.22.2
RUN apk add --no-cache vsftpd=3.0.5-r2 \
    && adduser -D -H -u 1000 -h /config -s /bin/sh tester \
    && echo 'tester:secret' | chpasswd
COPY vsftpd.conf /etc/vsftpd/vsftpd.conf
EXPOSE 21 21100-21109
CMD ["/usr/sbin/vsftpd", "/etc/vsftpd/vsftpd.conf"]
