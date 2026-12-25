import CSecureTransport
import CryptoKit
import Foundation
import HostdeckCore
import Network
import Security
import Synchronization

/// A byte connection to an FTP server (control or data). TLS can be switched on in the middle
/// (`AUTH TLS`), and a data connection's TLS resumes the control connection's session.
///
/// One `receive` and one `send` at a time. A cancelled `send`/`receive` closes the stream
/// (bytes already asked of the socket would be lost otherwise) and throws `.cancelled`.
protocol FTPByteStream: AnyObject, Sendable {
    func send(_ data: Data) async throws(RemoteError)
    /// Up to `maxLength` bytes; empty at the end of the stream (and for `maxLength` 0).
    func receive(maxLength: Int) async throws(RemoteError) -> Data
    /// TLS 1.2 client handshake on the open connection. `resuming`: the stream whose TLS session
    /// to resume (the control connection, for data channels); a stream without TLS throws. The
    /// certificate is evaluated, not judged: the caller decides what to do with `TLSPeer`.
    func startTLS(serverName: String, resuming: (any FTPByteStream)?) async throws(RemoteError) -> TLSPeer
    /// When bytes last came from the server (TLS records count).
    var lastReceive: ContinuousClock.Instant? { get }
    /// The server's IP address as connected (for PASV replies that name another address).
    var peerAddress: String? { get }
    /// Sends close_notify (TLS) and FIN, then releases the socket. Waits at most 2 s.
    func close() async
}

/// The server's TLS side as the system sees it, checked with `SecPolicyCreateSSL(true, serverName)`.
struct TLSPeer: Sendable {
    var certificate: ServerCertificate
    var systemTrusted: Bool
    /// Empty when `systemTrusted`.
    var problems: [CertificateProblem]
    /// The handshake resumed the session of the `resuming` stream (no new certificate exchange).
    var resumedSession: Bool
}

enum FTPTransport {
    /// TCP connection. Errors as for SSH: `.hostUnreachable` (name not found, refused,
    /// unreachable), `.timeout`, `.connectionReset`.
    static func connect(host: String, port: Int, timeout: Duration) async throws(RemoteError) -> any FTPByteStream {
        guard (1...65535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw .other(loc("Invalid port \(String(port))."))
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
        let queue = DispatchQueue(label: "Hostdeck.FTPTransport")
        let outcome = OnceContinuation<RemoteError?>()
        let result = await withTaskCancellationHandler {
            await outcome.wait {
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: outcome.resume(nil)
                    case let .waiting(error), let .failed(error): outcome.resume(map(error, host: host))
                    case .cancelled: outcome.resume(.cancelled)
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout.timeInterval) { outcome.resume(.timeout) }
            }
        } onCancel: {
            outcome.resume(.cancelled)
        }
        connection.stateUpdateHandler = nil
        if let result {
            connection.cancel()
            throw result
        }
        return NetworkByteStream(connection: connection, queue: queue)
    }

    static func map(_ error: NWError, host: String) -> RemoteError {
        switch error {
        case .dns:
            return .hostUnreachable(host)
        case let .posix(code) where [.ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .ENETDOWN, .EADDRNOTAVAIL].contains(code):
            return .hostUnreachable(host)
        case .posix(.ETIMEDOUT):
            return .timeout
        case let .posix(code) where [.ECONNRESET, .EPIPE, .ECONNABORTED].contains(code):
            return .connectionReset
        default:
            return .other(loc("Could not connect to the server."))
        }
    }
}

// MARK: - TCP (Network.framework) with SecureTransport on top

private final class NetworkByteStream: FTPByteStream {
    private struct State {
        var lastReceive: ContinuousClock.Instant?
        var tcpEOF = false
        /// The connection failed: what came until then is not all.
        var tcpFailed = false
        var tls: TLSSession?
        var closed = false
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let state = Mutex(State())

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    deinit { connection.cancel() }

    var lastReceive: ContinuousClock.Instant? { state.withLock { $0.lastReceive } }

    var peerAddress: String? {
        guard case let .hostPort(host, _)? = connection.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case let .ipv4(address): return "\(address)"
        case let .ipv6(address): return "\(address)"
        case let .name(name, _): return name
        @unknown default: return nil
        }
    }

    /// Session cache key of this stream's TLS, shared with the data channels that resume it.
    fileprivate var tlsPeerID: Data? { state.withLock { $0.tls?.peerID } }

    static var tlsFailed: RemoteError { .other(loc("Could not establish a secure connection to the server.")) }

    // MARK: Sending

    func send(_ data: Data) async throws(RemoteError) {
        guard !data.isEmpty else { return }
        let result: Result<Void, RemoteError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let refused: RemoteError? = state.withLock { s in
                    if s.closed { return .connectionLost }
                    var bytes = data
                    if let tls = s.tls {
                        guard tls.established, tls.write(data) else { return .connectionLost }
                        bytes = tls.io.takeOutbound()
                    }
                    // Queued under the lock: TLS records leave in the order they were made.
                    connection.send(content: bytes, completion: .contentProcessed { error in
                        continuation.resume(returning: error == nil ? .success(()) : .failure(.connectionLost))
                    })
                    return nil
                }
                if let refused { continuation.resume(returning: .failure(refused)) }
            }
        } onCancel: {
            connection.cancel()
        }
        if case .failure = result, Task.isCancelled { throw .cancelled }
        try result.get()
    }

    /// Queues TLS output produced by a handshake, read or close (call under the lock).
    private func flush(_ tls: TLSSession) {
        let bytes = tls.io.takeOutbound()
        guard !bytes.isEmpty else { return }
        connection.send(content: bytes, completion: .contentProcessed { _ in })
    }

    // MARK: Receiving

    private enum ReadStep {
        case data(Data)
        case end
        case needCiphertext
        case plain
        case again
        case failed(RemoteError)
    }

    func receive(maxLength: Int) async throws(RemoteError) -> Data {
        guard maxLength > 0 else { return Data() }
        while true {
            let step: ReadStep = state.withLock { s in
                if s.closed { return .failed(.connectionLost) }
                guard let tls = s.tls else { return .plain }
                let (data, status) = tls.read(maxLength: maxLength)
                flush(tls)
                if !data.isEmpty { return .data(data) }
                switch status {
                case errSecSuccess: return .again
                case errSSLWouldBlock: return .needCiphertext
                case errSSLClosedGraceful, errSSLClosedNoNotify: return .end
                default: return .failed(.connectionLost)
                }
            }
            switch step {
            case let .data(data): return data
            case .end: return Data()
            case .again: continue
            case let .failed(error): throw error
            case .plain: return try await receiveTCP(maxLength: maxLength)
            case .needCiphertext:
                let chunk = try await receiveTCP(maxLength: 65536)
                state.withLock { s in s.tls?.io.append(chunk) }
            }
        }
    }

    /// Bytes as they come from the socket; empty at FIN. A reset is reported as complete too, but with an error: taken
    /// for a FIN, it would make a file that was cut off look whole when the server's `226` has already come.
    private func receiveTCP(maxLength: Int) async throws(RemoteError) -> Data {
        let (hasEnded, hasFailed) = state.withLock { ($0.tcpEOF, $0.tcpFailed) }
        if hasFailed { throw .connectionLost }
        if hasEnded { return Data() }
        let result: Result<Data, RemoteError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                    let data = data ?? Data()
                    self.state.withLock { s in
                        if !data.isEmpty { s.lastReceive = .now }
                        if error != nil { s.tcpFailed = true } else if isComplete { s.tcpEOF = true }
                    }
                    continuation.resume(returning: data.isEmpty && error != nil ? .failure(.connectionLost) : .success(data))
                }
            }
        } onCancel: {
            connection.cancel()
        }
        if case .failure = result, Task.isCancelled { throw .cancelled }
        return try result.get()
    }

    // MARK: TLS

    func startTLS(serverName: String, resuming: (any FTPByteStream)?) async throws(RemoteError) -> TLSPeer {
        let peerID: Data
        if let resuming {
            // A fresh session here would be refused by servers that require reuse, or hang on a plain one.
            guard let id = (resuming as? NetworkByteStream)?.tlsPeerID else { throw Self.tlsFailed }
            peerID = id
        } else {
            peerID = Data(UUID().uuidString.utf8)
        }
        try state.withLock { s throws(RemoteError) in
            guard !s.closed, s.tls == nil, let tls = TLSSession(serverName: serverName, peerID: peerID) else {
                throw Self.tlsFailed
            }
            s.tls = tls
        }

        // A resumed session skips the certificate exchange, so the handshake does not stop for it.
        var serverAuthenticated = false
        handshake: while true {
            let status: OSStatus = state.withLock { s in
                guard let tls = s.tls else { return errSSLClosedAbort }
                let status = hostdeck_st_handshake(tls.context)
                flush(tls)
                return status
            }
            switch status {
            case errSecSuccess:
                break handshake
            case errSSLPeerAuthCompleted:
                serverAuthenticated = true
            case errSSLWouldBlock:
                let chunk: Data
                do {
                    chunk = try await receiveTCP(maxLength: 65536)
                } catch {
                    throw error == .connectionLost ? .connectionReset : error
                }
                state.withLock { s in s.tls?.io.append(chunk) }
            case errSSLClosedGraceful, errSSLClosedNoNotify, errSSLClosedAbort:
                throw .connectionReset
            default:
                throw Self.tlsFailed
            }
        }

        let trust: SecTrust? = state.withLock { s in
            guard let tls = s.tls else { return nil }
            tls.established = true
            var trust: SecTrust?
            return hostdeck_st_copy_peer_trust(tls.context, &trust) == errSecSuccess ? trust : nil
        }
        guard let trust else { throw Self.tlsFailed }
        return try await TLSPeer.evaluate(trust, serverName: serverName, resumed: !serverAuthenticated)
    }

    // MARK: Closing

    func close() async {
        let first = state.withLock { s in
            if s.closed { return false }
            s.closed = true
            if let tls = s.tls, tls.established {
                _ = hostdeck_st_close(tls.context)
                flush(tls)
            }
            return true
        }
        guard first else { return }
        // FIN after everything queued; a peer that stops reading does not hold us up.
        let sent = OnceContinuation<Void>()
        await sent.wait {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in sent.resume(()) })
            queue.asyncAfter(deadline: .now() + 2) { sent.resume(()) }
        }
        connection.cancel()
    }
}

// MARK: - SecureTransport session

/// Ciphertext between SecureTransport and the socket. Touched only under the stream's lock
/// (inside SecureTransport calls, through the callbacks below).
private final class TLSBuffers {
    private var inbound: [UInt8] = []
    private var consumed = 0
    private var outbound = Data()
    var eof = false

    /// Empty `chunk`: the server closed TCP.
    func append(_ chunk: Data) {
        if chunk.isEmpty { eof = true; return }
        if consumed == inbound.count {
            inbound.removeAll(keepingCapacity: true)
            consumed = 0
        }
        inbound.append(contentsOf: chunk)
    }

    func take(into destination: UnsafeMutableRawPointer, count wanted: Int) -> Int {
        let count = min(wanted, inbound.count - consumed)
        guard count > 0 else { return 0 }
        inbound.withUnsafeBytes { source in
            destination.copyMemory(from: source.baseAddress! + consumed, byteCount: count)
        }
        consumed += count
        return count
    }

    func put(_ source: UnsafeRawPointer, count: Int) {
        outbound.append(source.assumingMemoryBound(to: UInt8.self), count: count)
    }

    func takeOutbound() -> Data {
        defer { outbound = Data() }
        return outbound
    }
}

private func tlsReadCallback(_ connection: SSLConnectionRef, _ data: UnsafeMutableRawPointer,
                             _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let io = Unmanaged<TLSBuffers>.fromOpaque(connection).takeUnretainedValue()
    let wanted = length.pointee
    let count = wanted == 0 ? 0 : io.take(into: data, count: wanted)
    length.pointee = count
    if count == wanted { return errSecSuccess }
    return io.eof && count == 0 ? errSSLClosedNoNotify : errSSLWouldBlock
}

private func tlsWriteCallback(_ connection: SSLConnectionRef, _ data: UnsafeRawPointer,
                              _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let io = Unmanaged<TLSBuffers>.fromOpaque(connection).takeUnretainedValue()
    io.put(data, count: length.pointee)
    return errSecSuccess
}

private final class TLSSession {
    let context: SSLContext
    let io = TLSBuffers()
    let peerID: Data
    var established = false

    init?(serverName: String, peerID: Data) {
        guard let context = hostdeck_st_create_client() else { return nil }
        self.context = context
        self.peerID = peerID
        // No SNI for an address: servers expect a host name there.
        let sni: String? = IPv4Address(serverName) == nil && IPv6Address(serverName) == nil ? serverName : nil
        let connection = UnsafeRawPointer(Unmanaged.passUnretained(io).toOpaque())
        guard hostdeck_st_set_io(context, tlsReadCallback, tlsWriteCallback, connection) == errSecSuccess else { return nil }
        let status = peerID.withUnsafeBytes { id in
            if let sni {
                return sni.withCString { hostdeck_st_set_peer(context, $0, id.baseAddress!, id.count) }
            }
            return hostdeck_st_set_peer(context, nil, id.baseAddress!, id.count)
        }
        guard status == errSecSuccess else { return nil }
    }

    /// Encrypts all of `data` into `io`'s outbound buffer.
    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                var processed = 0
                let status = hostdeck_st_write(context, bytes.baseAddress! + offset, bytes.count - offset, &processed)
                guard status == errSecSuccess else { return false }
                offset += processed
            }
            return true
        }
    }

    func read(maxLength: Int) -> (Data, OSStatus) {
        var buffer = Data(count: maxLength)
        var processed = 0
        let status = buffer.withUnsafeMutableBytes { hostdeck_st_read(context, $0.baseAddress!, maxLength, &processed) }
        buffer.count = processed
        return (buffer, status)
    }
}

// MARK: - Certificate evaluation

extension TLSPeer {
    static func evaluate(_ trust: SecTrust, serverName: String, resumed: Bool) async throws(RemoteError) -> TLSPeer {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString)) == errSecSuccess else {
            throw NetworkByteStream.tlsFailed
        }
        let certificate = ServerCertificate(leaf)
        let systemTrusted = await systemTrusts(trust)
        guard !systemTrusted else {
            return TLSPeer(certificate: certificate, systemTrusted: true, problems: [], resumedSession: resumed)
        }

        // Per certificate, the policy checks that failed (`false`), e.g. "SSLHostname", "AnchorTrusted".
        let details = (SecTrustCopyResult(trust) as? [String: Any])?["TrustResultDetails"] as? [[String: Any]] ?? []
        let failed = { (check: String) in details.contains { ($0[check] as? Bool) == false } }
        var problems: [CertificateProblem] = []
        if failed("SSLHostname") {
            problems.append(.hostnameMismatch(names: certificate.dnsNames.isEmpty ? [certificate.subject] : certificate.dnsNames))
        }
        let selfSigned = SecCertificateCopyNormalizedSubjectSequence(leaf).map { $0 as Data }
            == SecCertificateCopyNormalizedIssuerSequence(leaf).map { $0 as Data }
        if selfSigned {
            problems.append(.selfSigned)
        } else if failed("AnchorTrusted") || details.contains(where: { $0["MissingIntermediate"] != nil }) {
            problems.append(.untrustedIssuer)
        }
        let now = Date()
        if now < certificate.notBefore { problems.append(.notYetValid(certificate.notBefore)) }
        if now > certificate.notAfter { problems.append(.expired(certificate.notAfter)) }
        // The system refused for a reason not named above (e.g. a usage or validity-length rule).
        if problems.isEmpty { problems.append(.untrustedIssuer) }
        return TLSPeer(certificate: certificate, systemTrusted: false, problems: problems, resumedSession: resumed)
    }

    /// Off the cooperative pool: evaluation may fetch intermediates or revocation over the network.
    private static func systemTrusts(_ trust: SecTrust) async -> Bool {
        nonisolated(unsafe) let trust = trust
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue.global(qos: .userInitiated)
            queue.async {
                SecTrustEvaluateAsyncWithError(trust, queue) { _, trusted, _ in continuation.resume(returning: trusted) }
            }
        }
    }
}

extension ServerCertificate {
    init(_ certificate: SecCertificate) {
        let keys = [kSecOIDX509V1SubjectName, kSecOIDX509V1IssuerName, kSecOIDSubjectAltName,
                    kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter]
        let values = SecCertificateCopyValues(certificate, keys as CFArray, nil) as? [String: Any] ?? [:]
        func value(_ oid: CFString) -> Any? {
            (values[oid as String] as? [String: Any])?[kSecPropertyKeyValue as String]
        }
        func entries(_ oid: CFString) -> [[String: Any]] { value(oid) as? [[String: Any]] ?? [] }
        func label(_ entry: [String: Any]) -> String? { entry[kSecPropertyKeyLabel as String] as? String }
        func name(_ oid: CFString) -> String? {
            let parts = entries(oid)
            let pick = { (attribute: CFString) in
                parts.first { label($0) == attribute as String }?[kSecPropertyKeyValue as String] as? String
            }
            return pick(kSecOIDCommonName) ?? pick(kSecOIDOrganizationName)
        }
        func date(_ oid: CFString) -> Date {
            Date(timeIntervalSinceReferenceDate: (value(oid) as? NSNumber)?.doubleValue ?? 0)
        }
        let der = SecCertificateCopyData(certificate) as Data
        self.init(
            subject: name(kSecOIDX509V1SubjectName) ?? (SecCertificateCopySubjectSummary(certificate) as String? ?? ""),
            issuer: name(kSecOIDX509V1IssuerName) ?? "",
            dnsNames: entries(kSecOIDSubjectAltName).filter { label($0) == "DNS Name" }
                .compactMap { $0[kSecPropertyKeyValue as String] as? String },
            notBefore: date(kSecOIDX509V1ValidityNotBefore),
            notAfter: date(kSecOIDX509V1ValidityNotAfter),
            sha256: SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":"))
    }
}

// MARK: - Helpers

/// A continuation that the first of several callbacks resumes (also before `wait` starts);
/// later calls are ignored.
private final class OnceContinuation<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Never>?
        var early: Value?
        var finished = false
    }

    private let state = Mutex(State())

    /// `start` runs once the continuation is in place, unless a value already came.
    func wait(starting start: () -> Void) async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = state.withLock { s in
                if let early = s.early {
                    s.finished = true
                    return early
                }
                s.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) } else { start() }
        }
    }

    func resume(_ value: Value) {
        let waiting: CheckedContinuation<Value, Never>? = state.withLock { s in
            guard !s.finished else { return nil }
            guard let continuation = s.continuation else {
                if s.early == nil { s.early = value }
                return nil
            }
            s.finished = true
            s.continuation = nil
            return continuation
        }
        waiting?.resume(returning: value)
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
