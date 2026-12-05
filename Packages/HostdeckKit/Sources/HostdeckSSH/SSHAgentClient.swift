import Crypto
import Foundation
import HostdeckCore

/// A public key held by an SSH agent.
public struct SSHAgentKey: Hashable, Sendable {
    /// The public key in SSH wire format.
    public let blob: Data
    public let comment: String

    public init(blob: Data, comment: String) {
        self.blob = blob
        self.comment = comment
    }

    /// The algorithm name at the start of the blob, such as `ssh-ed25519`.
    public var type: String {
        guard blob.count >= 4 else { return "" }
        let length = blob.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length >= 0, blob.count >= 4 + length else { return "" }
        return String(decoding: blob.dropFirst(4).prefix(length), as: UTF8.self)
    }

    /// `SHA256:` and the unpadded base64 of the SHA-256 of the blob, as `ssh-keygen -l` prints it.
    public var fingerprint: String {
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }

    /// The comment and the key family; the fingerprint when the comment is empty.
    public var displayName: String {
        guard !comment.isEmpty else { return fingerprint }
        return "\(comment) (\(family))"
    }

    private var family: String {
        switch type {
        case "ssh-ed25519": "ED25519"
        case "ssh-rsa": "RSA"
        case let name where name.hasPrefix("ecdsa-sha2-"): "ECDSA"
        case let name where name.hasPrefix("sk-ssh-ed25519"): "ED25519-SK"
        case let name where name.hasPrefix("sk-ecdsa"): "ECDSA-SK"
        default: type
        }
    }
}

/// Talks to an SSH agent over its unix socket. Each call opens its own connection.
public struct SSHAgentClient: Sendable {
    private let socketPath: String

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    private enum Message {
        static let failure: UInt8 = 5
        static let requestIdentities: UInt8 = 11
        static let identitiesAnswer: UInt8 = 12
        static let signRequest: UInt8 = 13
        static let signResponse: UInt8 = 14
    }

    /// A bound for requests that should be answered at once.
    private static let listTimeout = Duration.seconds(10)
    /// A larger message than this is not an agent answer.
    private static let maxMessage = 1 << 20

    public func identities() throws(RemoteError) -> [SSHAgentKey] {
        let reply = try exchange([Message.requestIdentities], timeout: Self.listTimeout,
                              onSilence: .agentUnavailable(path: socketPath))
        var reader = WireReader(reply)
        guard reader.byte() == Message.identitiesAnswer, let count = reader.uint32() else {
            throw .agentUnavailable(path: socketPath)
        }
        var keys: [SSHAgentKey] = []
        for _ in 0..<count {
            guard let blob = reader.string(), let comment = reader.string() else {
                throw .agentUnavailable(path: socketPath)
            }
            keys.append(SSHAgentKey(blob: Data(blob), comment: String(decoding: comment, as: UTF8.self)))
        }
        return keys
    }

    /// Blocking. `flags` 2 asks for `rsa-sha2-256`, 4 for `rsa-sha2-512`. Returns the SSH signature
    /// blob (string algorithm, string signature). A key unknown to the agent or a declined
    /// request is `.agentSignRefused`; the wait is bounded by `timeout`.
    func sign(_ data: [UInt8], key: SSHAgentKey, flags: UInt32, timeout: Duration) throws(RemoteError) -> [UInt8] {
        var request: [UInt8] = [Message.signRequest]
        request += WireWriter.string(Array(key.blob))
        request += WireWriter.string(data)
        request += WireWriter.uint32(flags)
        let reply = try exchange(request, timeout: timeout, onSilence: .agentSignRefused)
        var reader = WireReader(reply)
        switch reader.byte() {
        case Message.signResponse:
            guard let signature = reader.string() else { throw .agentSignRefused }
            return signature
        default:
            throw .agentSignRefused
        }
    }

    // MARK: Transport

    /// Sends one framed message and returns the framed answer's payload.
    /// `onSilence` is the error when the agent connects but does not answer in time or hangs up.
    private func exchange(_ payload: [UInt8], timeout: Duration,
                          onSilence: RemoteError) throws(RemoteError) -> [UInt8] {
        let fd = try connect(timeout: timeout)
        defer { close(fd) }
        guard writeAll(fd, WireWriter.uint32(UInt32(payload.count)) + payload) else {
            throw .agentUnavailable(path: socketPath)
        }
        guard let header = readExactly(fd, 4) else { throw onSilence }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= Self.maxMessage, let body = readExactly(fd, length) else {
            throw onSilence
        }
        return body
    }

    private func connect(timeout: Duration) throws(RemoteError) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < capacity else { throw .agentUnavailable(path: socketPath) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .agentUnavailable(path: socketPath) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let components = timeout.components
        var interval = timeval(tv_sec: Int(components.seconds),
                               tv_usec: Int32(components.attoseconds / 1_000_000_000_000))
        if interval.tv_sec == 0 && interval.tv_usec == 0 { interval.tv_usec = 1 }
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            throw .agentUnavailable(path: socketPath)
        }
        return fd
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            let n = buffer[received...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            received += n
        }
        return buffer
    }
}

private enum WireWriter {
    static func uint32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
    }

    static func string(_ bytes: [UInt8]) -> [UInt8] {
        uint32(UInt32(bytes.count)) + bytes
    }
}

private struct WireReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func byte() -> UInt8? {
        guard offset < bytes.count else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint32() -> UInt32? {
        guard bytes.count - offset >= 4 else { return nil }
        defer { offset += 4 }
        return bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func string() -> [UInt8]? {
        guard let length = uint32(), Int(length) <= bytes.count - offset else { return nil }
        defer { offset += Int(length) }
        return Array(bytes[offset..<offset + Int(length)])
    }
}
