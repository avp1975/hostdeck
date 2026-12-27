# Hostdeck

Hostdeck is a native macOS client for SFTP, FTP and FTPS with an integrated SSH terminal. It is built for developers and site owners who move files to and from servers every day and want a fast, Mac-like file browser next to a shell on the same host.

Requires macOS 15 or later. Universal binary (Apple silicon and Intel).

Website: [hostdeck.didyk.pp.ua](https://hostdeck.didyk.pp.ua/) (English and Ukrainian).

![Hostdeck main window](assets/screenshots/main.png)

## Features

- SFTP, FTP and FTPS (explicit TLS) in one app.
- SSH terminal in the same window as the file browser; show or hide it from the toolbar, its height is remembered per server.
- Servers screen with groups (a Servers row at the top of the sidebar with the server count) and a toolbar filter by name, host or `user@host`; type `user@host` or `user:pass@host` to connect without saving.
- Search Everywhere (⌘K, also ⌘J): one palette over the window for open tabs, saved and recent servers, recently opened folders, terminal snippets and menu commands. Return opens, Option-Return opens a new tab.
- Import of hosts from `~/.ssh/config`.
- A filter for the files of the current folder (⌘F): part of a name, or a mask with `*` and `?`. Selecting, downloading and deleting then touch only the files you see.
- File browser with a transfers queue; up to 10 files of one connection transfer at once. Over SFTP up to 32 small files run together, and big files use the whole line also to a distant server.
- Transfers go on after a lost connection: they wait, and once the tab is connected again a big file continues where it stopped, if it is still the same file. Files under 1 MB start over. This works while the tab is open and Hostdeck is running.
- Cut, Copy and Paste (⌘X, ⌘C, ⌘V) for files on the server, also between tabs of one server, and from Finder to upload. The server makes the copy itself where it can; otherwise the data goes through your Mac.
- Rename several files at once: replace text, add text or number them, with every new name shown before you rename. An existing file is never replaced.
- Synchronize Folders: compare a folder on your Mac with one on the server, see what differs, then upload or download it. Deleting what only the other side has is off until you turn it on, and starts only after every chosen file was transferred.
- Built-in text editor and Quick Look preview.
- "Open With" to edit a remote file in an external app; changes are uploaded when you save. An edit that did not reach the server is kept and offered again at the next launch.
- FTPS certificate trust: you decide whether to trust a self-signed or mismatched certificate.
- Known-hosts verification for SSH servers.
- SSH agent sign-in: the system agent, 1Password and Secretive; the key is chosen from the agent and its private part never reaches Hostdeck.
- Two-factor sign-in (keyboard-interactive): servers that ask for a one-time code, a password or a confirmation on the phone, also behind a jump server. Your answers are sent to the server and never stored.
- Jump servers: connect through one or more bastion hosts (`ProxyJump` chains), with a host key check at every hop.
- Keys: ed25519, ECDSA (P-256, P-384, P-521) and RSA, in OpenSSH format (encrypted or not) and unencrypted PEM.
- The terminal's folder: "Show in Files" from the terminal, and "Open in Terminal" types `cd` at the prompt (optional, in Settings > Terminal).
- Appearance switch (System, Light, Dark) in Settings > General; it applies to every window at once, no restart.
- Permissions for several items at once: only the bits you touch change (mixed checkboxes). Folders can be changed recursively with separate file and folder modes; symlinks are not followed. Owner and group (`chown`/`chgrp`) run over SSH; if the server refuses, Hostdeck offers to repeat the change with `sudo`, and the sudo password is kept in memory only until the tab disconnects.
- Terminal snippets: a shared library with `{folder}`, `{selection}` and `{?Name}` placeholders, optionally bound to servers. A snippet is pasted at the prompt; "Run immediately" presses Return only when the shell is waiting at an empty prompt.
- Local port forwarding (`-L`): rules live in the server (and are imported from `LocalForward`), listen on `127.0.0.1` only while the server's tab is open, and also work through jump servers (`ProxyJump`).
- Passwords are stored in the macOS Keychain.
- Windows-1251 file name encoding for old hosting servers.
- Address recognition: paste `user@host:port` or `sftp://…` and the connection form fills itself in.
- Settings for conflicts (ask, replace, keep both, skip), hidden files, the default external editor and the editor and terminal fonts.
- English and Ukrainian interface.

## Screenshots

![File editor](assets/screenshots/editor.png)

![Connect window](assets/screenshots/connect.png)

## Install

1. Download the latest `Hostdeck-<version>.dmg` from the [Releases](https://github.com/avp1975/hostdeck/releases) page.
2. Open the disk image and drag Hostdeck to Applications.
3. The app is ad-hoc signed and not notarized, so macOS blocks the first launch. Try to open Hostdeck once, then open System Settings, go to Privacy & Security, scroll down and click "Open Anyway" next to the Hostdeck message.

After each update macOS asks once for each saved password to let Hostdeck read it. This is expected, because the ad-hoc signature changes with every build. Choose "Always Allow".

## Build from source

You need Xcode 26.3 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Then build one of two ways.

With your Apple Developer Team ID: put it in `Config/Local.xcconfig` (`DEVELOPMENT_TEAM = ...`), then run

```sh
xcodegen
xcodebuild -project Hostdeck.xcodeproj -scheme Hostdeck -configuration Debug \
  -derivedDataPath DerivedData build -skipPackagePluginValidation
```

Without an Apple account: leave `Config/Local.xcconfig` as it is and build with ad-hoc signing.

```sh
xcodegen
xcodebuild -project Hostdeck.xcodeproj -scheme Hostdeck -configuration Debug \
  -derivedDataPath DerivedData CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  build -skipPackagePluginValidation
```

`Config/Local.xcconfig` is git-ignored.

To make an ad-hoc signed `.dmg` in `dist/`, run `scripts/release.sh <version>`.

## Tests

Package tests need no setup:

```sh
cd Packages/HostdeckKit
swift test
```

`Packages/swift-nio-ssh` is a modified copy of the SSH library (see `HOSTDECK_CHANGES.md` there); it has its own tests, run the same way in its folder.

Integration tests run against a Docker test stand: OpenSSH servers (one of them with one-time codes), vsftpd and Pure-FTPd.

```sh
scripts/it-up.sh        # starts hostdeck-it-sshd (2222), hostdeck-it-sshd-2fa (2223, 2224), hostdeck-it-ftpd (2121), hostdeck-it-pureftpd (2122)
cd Packages/HostdeckKit
HOSTDECK_IT=1 swift test --no-parallel
```

The stand defaults (host `127.0.0.1`, user `tester`, keys in `docker/sshd/keys`, certificate in `docker/ftpd/certs`) can be overridden with `HOSTDECK_IT_HOST`, `HOSTDECK_IT_PORT`, `HOSTDECK_IT_USER`, `HOSTDECK_IT_PASSWORD`, `HOSTDECK_IT_KEY`, `HOSTDECK_IT_RSA_KEY`, `HOSTDECK_IT_ENC_KEY`, `HOSTDECK_IT_FTP_PORT`, `HOSTDECK_IT_PUREFTP_PORT`, `HOSTDECK_IT_FTP_CERT` and `HOSTDECK_IT_SFTPONLY_USER`. Two tests that pause the server also need `HOSTDECK_IT_PAUSE=1`.

`scripts/check-localization.sh` checks the Ukrainian translation.

## Privacy

Hostdeck talks only to the servers you connect to, plus one more request: once a day it asks `api.github.com` whether a newer release exists. The request is a plain `GET` of the latest-release endpoint of this repository and sends nothing about you or your Mac, only the app name and version in the `User-Agent` header. To turn it off, clear "Check for updates automatically" in Hostdeck > Settings > General.

There is no analytics and no telemetry.

## License

[MIT](LICENSE). Third-party licenses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and in the app under Hostdeck > Acknowledgements.
