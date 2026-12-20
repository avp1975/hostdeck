import Foundation
import HostdeckCore

/// Shared environment for the integration tests (stand from `scripts/it-up.sh`).
let itEnv = ProcessInfo.processInfo.environment
let itEnabled = itEnv["HOSTDECK_IT"] == "1"

/// Repo root, resolved from this file's location
/// (Tests/HostdeckSSHIntegrationTests/Support/ -> Packages/HostdeckKit -> repo).
let repoRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func resolvePath(_ p: String) -> URL {
    p.hasPrefix("/") ? URL(fileURLWithPath: p) : repoRoot.appendingPathComponent(p)
}

struct Stand {
    let host = itEnv["HOSTDECK_IT_HOST"] ?? "127.0.0.1"
    let port = Int(itEnv["HOSTDECK_IT_PORT"] ?? "2222") ?? 2222
    let user = itEnv["HOSTDECK_IT_USER"] ?? "tester"
    let password = itEnv["HOSTDECK_IT_PASSWORD"] ?? "secret"
    let keyPath = itEnv["HOSTDECK_IT_KEY"] ?? "docker/sshd/keys/id_ed25519"
    let rsaKeyPath = itEnv["HOSTDECK_IT_RSA_KEY"] ?? "docker/sshd/keys/id_rsa"
    let ecdsaKeyPath = itEnv["HOSTDECK_IT_ECDSA_KEY"] ?? "docker/sshd/keys/id_ecdsa"
    let ecdsa384KeyPath = itEnv["HOSTDECK_IT_ECDSA384_KEY"] ?? "docker/sshd/keys/id_ecdsa384"
    let ecdsa521KeyPath = itEnv["HOSTDECK_IT_ECDSA521_KEY"] ?? "docker/sshd/keys/id_ecdsa521"
    let encKeyPath = itEnv["HOSTDECK_IT_ENC_KEY"] ?? "docker/sshd/keys/id_ed25519_enc"
    let encKeyPassphrase = "pass phrase"
    /// Password user with `PermitTTY no` (set up by docker/sshd/custom-cont-init.d/10-hostdeck.sh).
    let sftpOnlyUser = itEnv["HOSTDECK_IT_SFTPONLY_USER"] ?? "sftponly"
    let sftpOnlyPassword = "secret"
    /// In sudoers with its password (its login password); signs in with the stand's keys too.
    let sudoUser = itEnv["HOSTDECK_IT_SUDO_USER"] ?? "sudoer"
    let sudoPassword = itEnv["HOSTDECK_IT_SUDO_PASSWORD"] ?? "sudopass"
    /// In sudoers with `NOPASSWD: ALL`; signs in with the stand's keys too.
    let nopasswdUser = itEnv["HOSTDECK_IT_NOPASSWD_USER"] ?? "nopasswd"
    /// A group tester belongs to besides its own (changing a file's group needs no sudo then).
    let testerSecondGroup = itEnv["HOSTDECK_IT_SECOND_GROUP"] ?? "hostdeck"
    /// The second sshd, reachable only from inside the stand's network (a jump server's target);
    /// same users and keys. Its host name is also its container's `hostname`.
    let innerHost = itEnv["HOSTDECK_IT_INNER_HOST"] ?? "hostdeck-it-sshd-inner"
    let innerPort = Int(itEnv["HOSTDECK_IT_INNER_PORT"] ?? "2222") ?? 2222

    /// The sshd with PAM and one-time codes (docker/sshd-2fa): signs in with questions. Port 2224 is
    /// the same server with a login grace time of 5 seconds.
    let twoFactorHost = itEnv["HOSTDECK_IT_2FA_HOST"] ?? "127.0.0.1"
    let twoFactorPort = Int(itEnv["HOSTDECK_IT_2FA_PORT"] ?? "2223") ?? 2223
    let twoFactorGracePort = Int(itEnv["HOSTDECK_IT_2FA_GRACE_PORT"] ?? "2224") ?? 2224
    /// The same, as seen from the stand's other containers (behind a jump server).
    let twoFactorInnerHost = itEnv["HOSTDECK_IT_2FA_INNER_HOST"] ?? "hostdeck-it-sshd-2fa"
    /// Its users: `kbdpw` (password), `pwcode` (password, then code), `pwlate` (the same, but a wrong
    /// password is refused only after the code), `keycode` (key, then code), `keypass` (key, then
    /// password) and `notice` (a message, then code). Stand-only values.
    let kbdpwPassword = "kbdpass"
    let pwcodePassword = "pwcodepass"
    let pwlatePassword = "pwlatepass"
    let keypassPassword = "keypasspass"
    /// The base32 TOTP secret of the users that ask for a code; a fake that exists only here and
    /// in docker/sshd-2fa.
    let twoFactorSecret = "HOSTDECKSTANDONLYFAKESECRETVALUE"
    /// How many consecutive codes the server accepts (WINDOW_SIZE in docker/sshd-2fa/Dockerfile),
    /// centred on the current one: wide, so a container clock that drifts from this machine's
    /// does not break the tests.
    let twoFactorCodeWindow = 17
    /// A key none of the stand's servers lists.
    let unlistedKeyPath = itEnv["HOSTDECK_IT_UNLISTED_KEY"] ?? "docker/sshd/keys/id_ed25519_unlisted"

    func keyData(_ path: String) throws -> Data { try Data(contentsOf: resolvePath(path)) }

    func server(auth: AuthKind = .password, port: Int? = nil) -> Server {
        Server(name: "stand", host: host, port: port ?? self.port, user: user, auth: auth)
    }

    func keyServer(_ path: String) -> Server {
        server(auth: .keyFile(path: resolvePath(path).path))
    }
}

/// A `KnownHostsStore` in a fresh temporary folder; files are created lazily by the store.
struct TempKnownHosts {
    let dir: URL
    let appFile: URL
    let userFile: URL
    let store: KnownHostsStore

    init() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-it-kh-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        appFile = dir.appendingPathComponent("known_hosts")
        userFile = dir.appendingPathComponent("user_known_hosts")
        store = KnownHostsStore(appFile: appFile, userFile: userFile)
    }

    func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

/// Thread-safe recorder for callbacks invoked from NIO threads or tasks.
final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
    var count: Int { all.count }
}

struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
