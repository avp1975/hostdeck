import Crypto
import Foundation
import NIOCore
import NIOSSH
import _CryptoExtras

// RSA user keys signed with `rsa-sha2-256` (RFC 8332).
//
// Citadel 0.12.1 signs RSA only as legacy `ssh-rsa` (SHA-1), which current OpenSSH rejects.
// These types plug into NIOSSH's custom-key path instead. RFC 8332 wants two different names
// in the publickey userauth request: the algorithm field is `rsa-sha2-256`, while the key blob
// keeps its type `ssh-rsa`. NIOSSH writes `publicKeyPrefix` for both, so `write(to:)` swaps
// the blob's type in place (see `RSASHA256PublicKey.write(to:)`).

/// Encodes an SSH `string` (uint32 length + bytes).
@discardableResult
private func writeSSHString<Bytes: Collection>(_ bytes: Bytes, to buffer: inout ByteBuffer) -> Int
where Bytes.Element == UInt8 {
    buffer.writeInteger(UInt32(bytes.count)) + buffer.writeBytes(bytes)
}

/// Public half of an RSA key; announced as `rsa-sha2-256`, serialized as an `ssh-rsa` blob.
struct RSASHA256PublicKey: NIOSSHPublicKeyProtocol, Sendable {
    static let publicKeyPrefix = "rsa-sha2-256"
    private static let blobType = "ssh-rsa"

    /// `e` and `n` as SSH mpint payloads (big-endian, leading zero byte when the high bit is set).
    let e: [UInt8]
    let n: [UInt8]

    init(e: [UInt8], n: [UInt8]) {
        self.e = Self.mpint(e)
        self.n = Self.mpint(n)
    }

    /// From a standard `ssh-rsa` key blob (string "ssh-rsa", mpint e, mpint n), such as an SSH
    /// agent lists.
    init(blob: Data) throws {
        var buffer = ByteBuffer(bytes: blob)
        guard let typeLength = buffer.readInteger(as: UInt32.self),
              buffer.readString(length: Int(typeLength)) == Self.blobType else {
            throw KeyFileError.malformed
        }
        self = try Self.read(from: &buffer)
    }

    private static func mpint(_ bytes: [UInt8]) -> [UInt8] {
        let trimmed = Array(bytes.drop(while: { $0 == 0 }))
        guard let first = trimmed.first else { return [] }
        return first & 0x80 != 0 ? [0] + trimmed : trimmed
    }

    var rawRepresentation: Data {
        var buffer = ByteBufferAllocator().buffer(capacity: e.count + n.count + 32)
        writeSSHString(Self.blobType.utf8, to: &buffer)
        writeSSHString(e, to: &buffer)
        writeSSHString(n, to: &buffer)
        return Data(buffer.readableBytesView)
    }

    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        guard let signature = signature as? RSASHA256Signature,
              let key = try? _RSA.Signing.PublicKey(n: n, e: e) else { return false }
        return key.isValidSignature(_RSA.Signing.RSASignature(rawRepresentation: signature.rawRepresentation),
                                    for: SHA256.hash(data: Data(data)), padding: .insecurePKCS1v1_5)
    }

    /// NIOSSH always writes `string(publicKeyPrefix)` right before calling this when it builds a
    /// key blob (userauth request and the signed payload alike). That prefix is replaced by
    /// `string("ssh-rsa")` so the blob is the standard RSA public key. The returned count keeps
    /// NIOSSH's length bookkeeping right: NIOSSH adds the prefix length it wrote itself.
    func write(to buffer: inout ByteBuffer) -> Int {
        let prefix = Array(Self.publicKeyPrefix.utf8)
        let prefixLength = 4 + prefix.count
        let start = buffer.writerIndex - prefixLength
        if start >= buffer.readerIndex,
           buffer.getInteger(at: start, as: UInt32.self) == UInt32(prefix.count),
           buffer.getBytes(at: start + 4, length: prefix.count) == prefix {
            buffer.moveWriterIndex(to: start)
            writeSSHString(Self.blobType.utf8, to: &buffer)
        }
        writeSSHString(e, to: &buffer)
        writeSSHString(n, to: &buffer)
        return buffer.writerIndex - start - prefixLength
    }

    static func read(from buffer: inout ByteBuffer) throws -> RSASHA256PublicKey {
        guard let eLength = buffer.readInteger(as: UInt32.self),
              let e = buffer.readBytes(length: Int(eLength)),
              let nLength = buffer.readInteger(as: UInt32.self),
              let n = buffer.readBytes(length: Int(nLength)) else {
            throw KeyFileError.malformed
        }
        return RSASHA256PublicKey(e: e, n: n)
    }
}

struct RSASHA256Signature: NIOSSHSignatureProtocol, Sendable {
    static let signaturePrefix = "rsa-sha2-256"

    let rawRepresentation: Data

    func write(to buffer: inout ByteBuffer) -> Int {
        writeSSHString(rawRepresentation, to: &buffer)
    }

    static func read(from buffer: inout ByteBuffer) throws -> RSASHA256Signature {
        guard let length = buffer.readInteger(as: UInt32.self),
              let bytes = buffer.readBytes(length: Int(length)) else {
            throw KeyFileError.malformed
        }
        return RSASHA256Signature(rawRepresentation: Data(bytes))
    }
}

struct RSASHA256PrivateKey: NIOSSHPrivateKeyProtocol, Sendable {
    static let keyPrefix = "rsa-sha2-256"

    private let key: _RSA.Signing.PrivateKey
    private let wirePublicKey: RSASHA256PublicKey

    init(key: _RSA.Signing.PrivateKey, e: [UInt8], n: [UInt8]) {
        self.key = key
        self.wirePublicKey = RSASHA256PublicKey(e: e, n: n)
    }

    var publicKey: NIOSSHPublicKeyProtocol { wirePublicKey }

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        let signature = try key.signature(for: SHA256.hash(data: Data(data)), padding: .insecurePKCS1v1_5)
        return RSASHA256Signature(rawRepresentation: signature.rawRepresentation)
    }
}
