#!/usr/bin/env bash
# Brings up the integration-test stand (sshd, a second sshd reachable only through the first,
# vsftpd, Pure-FTPd, an sshd with PAM and one-time codes) and (re)creates fixtures. Idempotent.
set -euo pipefail
cd "$(dirname "$0")/.."
KEYS=docker/sshd/keys
mkdir -p "$KEYS"

[ -f "$KEYS/id_ed25519" ]     || ssh-keygen -q -t ed25519 -N '' -f "$KEYS/id_ed25519"
[ -f "$KEYS/id_rsa" ]         || ssh-keygen -q -t rsa -b 3072 -N '' -f "$KEYS/id_rsa"
[ -f "$KEYS/id_ed25519_enc" ] || ssh-keygen -q -t ed25519 -N 'pass phrase' -f "$KEYS/id_ed25519_enc"
[ -f "$KEYS/id_ecdsa" ]       || ssh-keygen -q -t ecdsa -b 256 -N '' -f "$KEYS/id_ecdsa"
[ -f "$KEYS/id_ecdsa384" ]    || ssh-keygen -q -t ecdsa -b 384 -N '' -f "$KEYS/id_ecdsa384"
[ -f "$KEYS/id_ecdsa521" ]    || ssh-keygen -q -t ecdsa -b 521 -N '' -f "$KEYS/id_ecdsa521"
# A key no server of the stand lists: signing in with it is refused.
[ -f "$KEYS/id_ed25519_unlisted" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEYS/id_ed25519_unlisted"
cat "$KEYS/id_ed25519.pub" "$KEYS/id_rsa.pub" "$KEYS/id_ed25519_enc.pub" \
    "$KEYS/id_ecdsa.pub" "$KEYS/id_ecdsa384.pub" "$KEYS/id_ecdsa521.pub" > "$KEYS/authorized_keys.pub"

# FTPS stand certificate: self-signed, CN and SAN hostdeck-it-ftpd (not the 127.0.0.1 the tests
# dial, so the client sees both "self-signed" and "issued for another name"). Made once.
CERTS=docker/ftpd/certs
mkdir -p "$CERTS"
if [ ! -f "$CERTS/stand.pem" ] || [ ! -f "$CERTS/stand.key" ] \
    || ! openssl x509 -in "$CERTS/stand.pem" -noout -subject | grep -q 'CN *= *hostdeck-it-ftpd'; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=hostdeck-it-ftpd \
        -addext subjectAltName=DNS:hostdeck-it-ftpd \
        -keyout "$CERTS/stand.key" -out "$CERTS/stand.pem" 2>/dev/null
fi
chmod 600 "$CERTS/stand.key"

# Containers of the pre-rename stand: remove only these three.
docker rm -f harbor-it-sshd harbor-it-ftpd harbor-it-pureftpd 2>/dev/null || true

docker compose -f docker/sshd/docker-compose.yml up -d --wait --force-recreate --build

# Text fixtures (/config/fixtures/text): exact bytes, mirrored as constants in
# TextDocumentTests. Octal escapes are bytes; everything else is ASCII as written.
#   utf8.php             '<?php\necho "Hello, world";\n' with the text in Russian, in UTF-8:
#                        <?php\necho "\320\237\321\200\320\270\320\262\320\265\321\202, \320\274\320\270\321\200";\n   (LF)
#   utf8-bom.txt         EF BB BF + 'Text with BOM.\n' in Russian, in UTF-8:
#                        \357\273\277\320\242\320\265\320\272\321\201\321\202 \321\201 BOM.\n
#   cp1251.txt           'Hello, world! This is text in the Windows-1251 encoding.\n' in Russian, in Windows-1251:
#                        \317\360\350\342\345\362, \354\350\360! \335\362\356 \362\345\352\361\362 \342
#                        \352\356\344\350\360\356\342\352\345 Windows-1251.\n
#   crlf.txt             'line 1\r\nline 2\r\n'
#   mixed-eol.txt        'unix\nwindows\r\nold mac\rend\n'
#   no-final-newline.txt 'first\nlast'                                        (no trailing newline)
#   latin1.txt           'Café crème, naïve façade.\n' in ISO-8859-1:
#                        Caf\351 cr\350me, na\357ve fa\347ade.\n
#   empty.txt            (0 bytes)
# Media (/config/fixtures/media) is kept between runs; each file is created only if missing:
#   random-8m.bin (8 MiB random) + random-8m.sha256 (`sha256sum` line), pixel.png (PNG 1x1 RGBA),
#   archive.zip (hello.txt = 'Hostdeck archive fixture.\n'), big-6m.txt (98304 lines of 64 bytes = 6 MiB),
#   huge-21m.bin (21 MiB random).
docker exec -i hostdeck-it-sshd sh -s <<'EOS'
set -eu
mkdir -p /config/fixtures /config/rw
# Everything but media/ is recreated; media/ holds large files that are made once.
find /config/fixtures /config/rw -mindepth 1 -maxdepth 1 ! -path /config/fixtures/media -exec rm -rf {} +
cd /config/fixtures
echo x > "my file.txt"
echo x > "it's.txt"
echo x > "$(printf '\320\236\321\202\321\207\321\221\321\202.txt')"   # "Report.txt" in Russian, UTF-8
echo x > ./-rf
echo x > .hidden
echo x > "$(printf 'line\nbreak.txt')"
mkdir sub "it's dir" noaccess big
echo x > sub/inner.txt
ln -s sub link-dir
ln -s nowhere broken
( cd big && seq 1 10000 | xargs touch )
echo x > noaccess/secret.txt
chmod 000 noaccess
mkfifo fifo

(
umask 022
mkdir -p media text
cd /config/fixtures/media
# Both are (re)made unless the hash file is present, non-empty and matches the .bin.
if [ ! -f random-8m.bin ] || [ ! -s random-8m.sha256 ] || ! sha256sum -c random-8m.sha256 >/dev/null 2>&1; then
    head -c 8388608 /dev/urandom > random-8m.bin.tmp && mv random-8m.bin.tmp random-8m.bin
    sha256sum random-8m.bin > random-8m.sha256.tmp && mv random-8m.sha256.tmp random-8m.sha256
fi
[ -f pixel.png ] || printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==' \
    | base64 -d > pixel.png
[ -f archive.zip ] || printf '%s' 'UEsDBAoAAAAAAF1Vdl0LYn1UGgAAABoAAAAJAAAAaGVsbG8udHh0SG9zdGRlY2sgYXJjaGl2ZSBmaXh0dXJlLgpQSwECHgMKAAAAAABdVXZdC2J9VBoAAAAaAAAACQAAAAAAAAABAAAApIEAAAAAaGVsbG8udHh0UEsFBgAAAAABAAEANwAAAEEAAAAAAA==' \
    | base64 -d > archive.zip
if [ ! -f big-6m.txt ]; then
    awk 'BEGIN { for (i = 1; i <= 98304; i++) printf "%06d The quick brown fox jumps over the lazy dog. 0123456789A\n", i }' \
        > big-6m.txt.tmp && mv big-6m.txt.tmp big-6m.txt
fi
if [ ! -f huge-21m.bin ]; then
    head -c 22020096 /dev/urandom > huge-21m.bin.tmp && mv huge-21m.bin.tmp huge-21m.bin
fi
cd /config/fixtures/text
printf '<?php\necho "\320\237\321\200\320\270\320\262\320\265\321\202, \320\274\320\270\321\200";\n' > utf8.php
printf '\357\273\277\320\242\320\265\320\272\321\201\321\202 \321\201 BOM.\n' > utf8-bom.txt
printf '\317\360\350\342\345\362, \354\350\360! \335\362\356 \362\345\352\361\362 \342 \352\356\344\350\360\356\342\352\345 Windows-1251.\n' > cp1251.txt
printf 'line 1\r\nline 2\r\n' > crlf.txt
printf 'unix\nwindows\r\nold mac\rend\n' > mixed-eol.txt
printf 'first\nlast' > no-final-newline.txt
printf 'Caf\351 cr\350me, na\357ve fa\347ade.\n' > latin1.txt
: > empty.txt
)
chown -R root:root media text
chmod 755 media text
chown root:root /config/fixtures
chmod 755 /config/fixtures
chown tester /config/rw
chmod 755 /config/rw
EOS

# FTP fixtures (/config/ftp; /config/fixtures above is shared with the FTP servers as is):
#   cp1251/\316\362\367\270\362.txt  "Report.txt" in Russian with the name in Windows-1251, content 'x\n'
#   rw/                         writable by tester
docker exec -i hostdeck-it-sshd sh -s <<'EOS'
set -eu
mkdir -p /config/ftp/cp1251 /config/ftp/rw
find /config/ftp/cp1251 /config/ftp/rw -mindepth 1 -maxdepth 1 -exec rm -rf {} +
printf 'x\n' > "/config/ftp/cp1251/$(printf '\316\362\367\270\362.txt')"
chown root:root /config/ftp /config/ftp/cp1251 /config/ftp/cp1251/*
chmod 755 /config/ftp /config/ftp/cp1251
chown tester /config/ftp/rw
chmod 755 /config/ftp/rw
EOS
echo "sshd ready on 127.0.0.1:2222 (jump target inside: hostdeck-it-sshd-inner:2222), vsftpd on 127.0.0.1:2121, Pure-FTPd on 127.0.0.1:2122, sshd with one-time codes on 127.0.0.1:2223 (2224: 5 s login grace)"
