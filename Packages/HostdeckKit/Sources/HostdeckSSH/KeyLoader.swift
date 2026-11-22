import CCitadelBcrypt  // bcrypt_pbkdf from Citadel's C target (part of the pinned Citadel package)
import Citadel
import CommonCrypto
import Crypto
import Foundation
import HostdeckCore
import NIOCore
import NIOSSH
import Synchronization
import _CryptoExtras

enum KeyFileError: Error, Equatable {
    case malformed
    case unsupportedEncryption(String)
    case wrongPassphrase
}

/// Loads a private key file into a Citadel authentication method.
///
/// Supported: OpenSSH-format ed25519 and RSA keys (plain or encrypted with
/// bcrypt + aes128/256-ctr, any number of KDF rounds) and unencrypted PEM RSA keys.
/// RSA signs with `rsa-sha2-256` (see `RSASHA2Key.swift`).
/// The passphrase never appears in errors or logs.
public enum KeyLoader {
    public static func authMethod(user: String, keyPath: String, passphrase: String?) throws(RemoteError) -> SSHAuthenticationMethod {
        switch try loadKey(keyPath: keyPath, passphrase: passphrase) {
        case .ed25519(let key):
            return .ed25519(username: user, privateKey: key)
        case .rsa(let key):
            return .custom(SingleKeyOffer(user: user, key: NIOSSHPrivateKey(custom: key)))
        }
    }

    enum LoadedKey {
        case ed25519(Curve25519.Signing.PrivateKey)
        case rsa(RSASHA256PrivateKey)
    }

    static func loadKey(keyPath: String, passphrase: String?) throws(RemoteError) -> LoadedKey {
        let expanded = (keyPath as NSString).expandingTildeInPath
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: expanded)) } catch {
            throw .keyFileNotReadable(keyPath)
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        if text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") {
            return try loadOpenSSH(text, passphrase: passphrase)
        }
        if text.hasPrefix("-----BEGIN EC PRIVATE KEY-----") { throw .unsupportedKeyType("ECDSA") }
        if text.hasPrefix("-----BEGIN DSA PRIVATE KEY-----") { throw .unsupportedKeyType("DSA") }
        if text.hasPrefix("-----BEGIN RSA PRIVATE KEY-----") || text.hasPrefix("-----BEGIN PRIVATE KEY-----") {
            return try loadPEMRSA(text)
        }
        throw .other(loc("The file \(keyPath) does not look like an SSH private key."))
    }

    private static func loadOpenSSH(_ text: String, passphrase: String?) throws(RemoteError) -> LoadedKey {
        let file: OpenSSHKeyFile
        do { file = try OpenSSHKeyFile(text: text) } catch {
            throw .other(loc("Could not parse the key file."))
        }
        switch file.publicKeyType {
        case "ssh-ed25519", "ssh-rsa": break
        case let type where type.hasPrefix("ecdsa-sha2-"): throw .unsupportedKeyType("ECDSA")
        case "ssh-dss": throw .unsupportedKeyType("DSA")
        case let type where type.hasPrefix("sk-"): throw .unsupportedKeyType("FIDO/U2F")
        case let type: throw .unsupportedKeyType(type)
        }
        if file.isEncrypted, (passphrase ?? "").isEmpty { throw .passphraseRequired }

        var section: SSHReader
        do { section = SSHReader(try file.decryptedSection(passphrase: passphrase ?? "")) } catch {
            switch error {
            case .wrongPassphrase: throw .wrongPassphrase
            case .unsupportedEncryption(let name):
                throw .other(loc("The key encryption “\(name)” is not supported. Re-encrypt the key: ssh-keygen -p -f <file>."))
            case .malformed: throw .other(loc("Could not parse the key file."))
            }
        }
        do {
            guard try section.readString() == file.publicKeyType else { throw KeyFileError.malformed }
            switch file.publicKeyType {
            case "ssh-ed25519":
                let publicKey = try section.readBytes()
                let secret = try section.readBytes()  // 32-byte seed + 32-byte public key
                guard secret.count == 64 else { throw KeyFileError.malformed }
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret[0..<32])
                guard Array(key.publicKey.rawRepresentation) == publicKey else { throw KeyFileError.malformed }
                return .ed25519(key)
            default:  // ssh-rsa: n, e, d, iqmp, p, q
                let n = try section.readBytes(), e = try section.readBytes(), d = try section.readBytes()
                _ = try section.readBytes()
                let p = try section.readBytes(), q = try section.readBytes()
                let key = try _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q)
                return .rsa(RSASHA256PrivateKey(key: key, e: e, n: n))
            }
        } catch {
            throw .other(loc("Could not parse the key file."))
        }
    }

    private static func loadPEMRSA(_ text: String) throws(RemoteError) -> LoadedKey {
        if text.contains("ENCRYPTED") {
            throw .other(loc("Encrypted PEM keys are not supported. Convert the key: ssh-keygen -p -f <file>."))
        }
        do {
            let key = try _RSA.Signing.PrivateKey(unsafePEMRepresentation: text)
            let primitives = try key.publicKey.getKeyPrimitives()
            return .rsa(RSASHA256PrivateKey(key: key, e: Array(primitives.publicExponent), n: Array(primitives.modulus)))
        } catch {
            throw .other(loc("Could not parse the key file (ed25519 and RSA keys are supported)."))
        }
    }
}

/// Offers one private key once; a second request means the server rejected it.
final class SingleKeyOffer: NIOSSHClientUserAuthenticationDelegate, Sendable {
    private let user: String
    private let key: UncheckedSendable<NIOSSHPrivateKey>
    private let offered = Mutex(false)

    init(user: String, key: NIOSSHPrivateKey) {
        self.user = user
        self.key = UncheckedSendable(key)
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let alreadyOffered = offered.withLock { offered in
            defer { offered = true }
            return offered
        }
        guard !alreadyOffered else {
            nextChallengePromise.fail(SSHClientError.allAuthenticationOptionsFailed)
            return
        }
        guard availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHClientError.unsupportedPrivateKeyAuthentication)
            return
        }
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
            username: user, serviceName: "", offer: .privateKey(.init(privateKey: key.value))))
    }
}

struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - OpenSSH private key container

/// Reader for SSH wire encoding (uint32 big-endian lengths).
struct SSHReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - offset }

    mutating func readUInt32() throws(KeyFileError) -> UInt32 {
        guard remaining >= 4 else { throw .malformed }
        defer { offset += 4 }
        return bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func readBytes() throws(KeyFileError) -> [UInt8] {
        let length = Int(try readUInt32())
        guard length <= remaining else { throw .malformed }
        defer { offset += length }
        return Array(bytes[offset..<offset + length])
    }

    mutating func readString() throws(KeyFileError) -> String {
        String(decoding: try readBytes(), as: UTF8.self)
    }

    mutating func readRaw(_ count: Int) throws(KeyFileError) -> [UInt8] {
        guard count <= remaining else { throw .malformed }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }
}

/// `openssh-key-v1` container (PROTOCOL.key in OpenSSH).
struct OpenSSHKeyFile {
    let cipher: String
    let kdf: String
    let kdfOptions: [UInt8]
    let publicKeyType: String
    let privateSection: [UInt8]

    var isEncrypted: Bool { cipher != "none" }

    init(text: String) throws(KeyFileError) {
        let body = text.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
        guard let data = Data(base64Encoded: body) else { throw .malformed }
        var reader = SSHReader(Array(data))
        guard try reader.readRaw(15) == Array("openssh-key-v1\0".utf8) else { throw .malformed }
        cipher = try reader.readString()
        kdf = try reader.readString()
        kdfOptions = try reader.readBytes()
        guard try reader.readUInt32() == 1 else { throw .malformed }
        var publicKey = SSHReader(try reader.readBytes())
        publicKeyType = try publicKey.readString()
        privateSection = try reader.readBytes()
    }

    /// The private section after decryption, with the check integers verified and stripped.
    func decryptedSection(passphrase: String) throws(KeyFileError) -> [UInt8] {
        var plain = privateSection
        if isEncrypted {
            let keyLength: Int
            switch cipher {
            case "aes256-ctr": keyLength = 32
            case "aes128-ctr": keyLength = 16
            default: throw .unsupportedEncryption(cipher)
            }
            guard kdf == "bcrypt" else { throw .unsupportedEncryption(kdf) }
            var options = SSHReader(kdfOptions)
            let salt = try options.readBytes()
            let rounds = try options.readUInt32()
            guard plain.count % 16 == 0, rounds > 0 else { throw .malformed }

            var derived = try BcryptPBKDF.derive(passphrase: passphrase, salt: salt, rounds: rounds,
                                                 length: keyLength + 16)
            defer { _ = derived.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
            do {
                plain = Array(try AES._CTR.decrypt(
                    privateSection,
                    using: SymmetricKey(data: derived[0..<keyLength]),
                    nonce: AES._CTR.Nonce(nonceBytes: derived[keyLength...])))
            } catch {
                throw .malformed
            }
        }
        var reader = SSHReader(plain)
        let check1 = try reader.readUInt32(), check2 = try reader.readUInt32()
        guard check1 == check2 else { throw isEncrypted ? .wrongPassphrase : .malformed }
        return try reader.readRaw(reader.remaining)
    }
}

/// bcrypt_pbkdf as used by OpenSSH for key encryption; Citadel's C implementation with
/// SHA-512 supplied from CommonCrypto.
enum BcryptPBKDF {
    private static let configured: Bool = {
        citadel_set_crypto_hash_sha512 { output, input, length in
            _ = CC_SHA512(input, CC_LONG(length), output)
        }
        return true
    }()

    static func derive(passphrase: String, salt: [UInt8], rounds: UInt32, length: Int) throws(KeyFileError) -> [UInt8] {
        precondition(configured)
        var password = Array(passphrase.utf8)
        defer { _ = password.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        var output = [UInt8](repeating: 0, count: length)
        let status = citadel_bcrypt_pbkdf(password, password.count, salt, salt.count, &output, output.count, rounds)
        guard status == 0 else { throw .malformed }
        return output
    }
}
