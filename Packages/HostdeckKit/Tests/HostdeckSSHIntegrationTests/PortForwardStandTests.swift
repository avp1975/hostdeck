import Darwin
import Foundation
import HostdeckCore
import Testing
@testable import HostdeckSSH

/// Local port forwarding on the stand: the stand's sshd forwards to the inner sshd
/// (`hostdeck-it-sshd-inner`, reachable only on the stand's network), whose SSH banner proves
/// the bytes went all the way.
@Suite("Port forwarding", .english, .enabled(if: itEnabled), .serialized)
final class PortForwardStandTests {
    let stand = Stand()
    let knownHosts = TempKnownHosts()

    deinit { knownHosts.remove() }

    private let accept: HostKeyDecision = { _, _ in true }

    private func connect(user: String? = nil, password: String? = nil,
                         via jumps: [ConnectionHop] = []) async throws -> SSHConnection {
        let server = Server(name: "stand", host: stand.host, port: stand.port, user: user ?? stand.user)
        return try await SSHConnection.open(server: server, credentials: Credentials(password: password ?? stand.password),
                                            via: jumps, knownHosts: knownHosts.store, decide: accept)
    }

    /// Every value of `stream`, recorded as it comes.
    private func record<T: Sendable>(_ stream: AsyncStream<T>) -> Recorder<T> {
        let recorder = Recorder<T>()
        Task { for await value in stream { recorder.append(value) } }
        return recorder
    }

    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    // MARK: Tests

    @Test func forwardsToInnerSSHBanner() async throws {
        let connection = try await connect()
        let port = try freeLocalPort()
        let listener = try await connection.startForwarding(localPort: port, host: stand.innerHost, port: stand.innerPort)
        #expect(listener.localPort == port)

        let client = try #require(TCPClient(host: "127.0.0.1", port: port))
        #expect(client.read(until: "SSH-2.0").contains("SSH-2.0-"))
        // Bytes go the other way too: the inner sshd answers our version line with its key exchange.
        client.write("SSH-2.0-HostdeckTest\r\n")
        #expect(client.readSome().count > 0)
        client.close()

        await listener.close()
        await connection.close()
    }

    @Test func twoConnectionsAtOnce() async throws {
        let connection = try await connect()
        let port = try freeLocalPort()
        let listener = try await connection.startForwarding(localPort: port, host: stand.innerHost, port: stand.innerPort)
        let counts = record(listener.connections)

        let first = try #require(TCPClient(host: "127.0.0.1", port: port))
        let second = try #require(TCPClient(host: "127.0.0.1", port: port))
        #expect(first.read(until: "SSH-2.0").contains("SSH-2.0-"))
        #expect(second.read(until: "SSH-2.0").contains("SSH-2.0-"))
        #expect(try await eventually { counts.all.last == 2 })

        first.close()
        second.close()
        #expect(try await eventually { counts.all.last == 0 })
        await listener.close()
        await connection.close()
    }

    @Test func portInUseReported() async throws {
        let connection = try await connect()
        let port = try freeLocalPort()
        let holder = try #require(ListeningSocket(port: port))
        defer { holder.close() }

        await #expect(throws: RemoteError.portInUse(port)) {
            _ = try await connection.startForwarding(localPort: port, host: self.stand.innerHost, port: self.stand.innerPort)
        }
        // The connection is fine.
        #expect(try await connection.runCommand("echo ok").contains("ok"))
        await connection.close()
    }

    @Test func forwardingRefusedForSftpOnly() async throws {
        // The stand's sftponly user has `AllowTcpForwarding no`.
        let connection = try await connect(user: stand.sftpOnlyUser, password: stand.sftpOnlyPassword)
        let port = try freeLocalPort()
        let listener = try await connection.startForwarding(localPort: port, host: stand.innerHost, port: stand.innerPort)
        let failures = record(listener.failures)

        // Each local connection is closed without a byte; the refusal is reported once.
        for _ in 1...2 {
            let client = try #require(TCPClient(host: "127.0.0.1", port: port))
            #expect(client.read(until: "SSH-2.0").isEmpty)
            client.close()
        }
        #expect(try await eventually { failures.count >= 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(failures.all == [.forwardingRefused])
        #expect(RemoteError.forwardingRefused.userMessage
            == "The server does not allow port forwarding (AllowTcpForwarding).")
        // The listener is still open.
        let late = try #require(TCPClient(host: "127.0.0.1", port: port))
        late.close()

        await listener.close()
        await connection.close()
    }

    @Test func forwardThroughJumpServer() async throws {
        let bastion = Server(name: "bastion", host: stand.host, port: stand.port, user: stand.user)
        let inner = Server(name: "inner", host: stand.innerHost, port: stand.innerPort, user: stand.user)
        let connection = try await SSHConnection.open(
            server: inner, credentials: Credentials(password: stand.password),
            via: [ConnectionHop(server: bastion, credentials: Credentials(password: stand.password), decide: accept)],
            knownHosts: knownHosts.store, decide: accept)
        let port = try freeLocalPort()
        // "localhost" as the inner server sees it: its own sshd. The stand's sshd listens on the
        // same port, so only the host behind the forward tells which server resolved the target.
        let listener = try await connection.startForwarding(localPort: port, host: "localhost", port: stand.innerPort)

        let throughForward = try await SSHConnection.open(
            server: Server(name: "forwarded", host: "127.0.0.1", port: port, user: stand.user),
            credentials: Credentials(password: stand.password), knownHosts: knownHosts.store, decide: accept)
        let hostname = try await throughForward.runCommand("hostname")
        #expect(hostname.trimmingCharacters(in: .whitespacesAndNewlines) == stand.innerHost)
        await throughForward.close()

        await listener.close()
        await connection.close()
    }

    /// Another app listening on every address of the port (IPv4 wildcard, or dual-stack `[::]` as
    /// Docker publishes ports) would still let a 127.0.0.1 bind with `SO_REUSEADDR` through and
    /// lose its loopback clients to the forward: the port counts as in use.
    @Test(arguments: [WildcardHolder.ipv4, .dualStack])
    func portInUseWhenAnotherAppListensOnAllAddresses(_ holder: WildcardHolder) async throws {
        let connection = try await connect()
        let port = try freeLocalPort()
        let socket = try #require(ListeningSocket(wildcard: holder, port: port))
        defer { socket.close() }

        await #expect(throws: RemoteError.portInUse(port)) {
            _ = try await connection.startForwarding(localPort: port, host: self.stand.innerHost, port: self.stand.innerPort)
        }
        await connection.close()
    }

    /// Connections it accepted and closed leave the port in TIME_WAIT: it can be forwarded again
    /// at once.
    @Test func portReusableAfterForwardedConnections() async throws {
        let connection = try await connect()
        let port = try freeLocalPort()
        for _ in 1...2 {
            let listener = try await connection.startForwarding(localPort: port, host: stand.innerHost, port: stand.innerPort)
            let client = try #require(TCPClient(host: "127.0.0.1", port: port))
            #expect(client.read(until: "SSH-2.0").contains("SSH-2.0-"))
            await listener.close()  // closes the accepted socket first: TIME_WAIT on our side
            client.close()
        }
        await connection.close()
    }

    @Test func listenerClosedWithConnection() async throws {
        let connection = try await connect()
        let port = try freeLocalPort()
        let listener = try await connection.startForwarding(localPort: port, host: stand.innerHost, port: stand.innerPort)
        let counts = record(listener.connections)
        let client = try #require(TCPClient(host: "127.0.0.1", port: port))
        #expect(client.read(until: "SSH-2.0").contains("SSH-2.0-"))

        await connection.close()
        // The open local connection is closed, nothing listens on the port, and it can be bound again.
        #expect(client.readToEnd(seconds: 3) != nil)
        client.close()
        #expect(TCPClient(host: "127.0.0.1", port: port) == nil)
        let rebound = try #require(ListeningSocket(port: port, reuseAddress: true))
        rebound.close()
        #expect(try await eventually { counts.all.last == 0 })
        await listener.close()  // already closed: returns at once
    }

    @Test(.enabled(if: nonLoopbackIPv4() != nil, "this Mac has no non-loopback IPv4 address"))
    func bindsOnlyLoopback() async throws {
        let address = try #require(nonLoopbackIPv4())
        let connection = try await connect()
        let port = try freeLocalPort()
        let listener = try await connection.startForwarding(localPort: port, host: stand.innerHost, port: stand.innerPort)

        #expect(TCPClient(host: address, port: port) == nil, "port \(port) answers on \(address)")
        let local = try #require(TCPClient(host: "127.0.0.1", port: port))
        local.close()

        await listener.close()
        await connection.close()
    }
}

// MARK: - Plain sockets

/// A port nothing listens on right now (the kernel's pick for an ephemeral bind).
private func freeLocalPort() throws -> Int {
    guard let socket = ListeningSocket(port: 0) else { throw POSIXError(.EADDRNOTAVAIL) }
    defer { socket.close() }
    return socket.port
}

private func ipv4Address(_ host: String, _ port: Int) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    inet_pton(AF_INET, host, &address.sin_addr)
    return address
}

/// A blocking IPv4 TCP client with a read timeout.
private final class TCPClient: Equatable {
    private var fd: Int32

    /// nil when the connection is refused (or fails otherwise).
    init?(host: String, port: Int) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = ipv4Address(host, port)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            return nil
        }
    }

    static func == (a: TCPClient, b: TCPClient) -> Bool { a === b }

    /// Reads until the text contains `marker`, the peer closes, or the read times out; what came.
    func read(until marker: String) -> String {
        var bytes: [UInt8] = []
        while !String(decoding: bytes, as: UTF8.self).contains(marker) {
            let chunk = readSome()
            if chunk.isEmpty { break }
            bytes += chunk
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// One read: empty at the end of the stream, on a timeout or an error.
    func readSome() -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(fd, &buffer, buffer.count)
        return count > 0 ? Array(buffer[..<count]) : []
    }

    /// Reads until the peer closes (the bytes) or `seconds` pass (nil).
    func readToEnd(seconds: Int) -> [UInt8]? {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 { bytes += buffer[..<count]; continue }
            if count == 0 { return bytes }
            return errno == EAGAIN || errno == EWOULDBLOCK ? nil : bytes  // a reset is an end too
        }
    }

    func write(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit { close() }
}

/// A socket listening on 127.0.0.1:`port` (0: any free port).
enum WildcardHolder: Sendable, CustomTestStringConvertible {
    /// `0.0.0.0`.
    case ipv4
    /// `[::]` with `IPV6_V6ONLY` off: IPv6 and IPv4 alike.
    case dualStack

    var testDescription: String { self == .ipv4 ? "0.0.0.0" : "[::] dual-stack" }
}

private final class ListeningSocket {
    private var fd: Int32
    let port: Int

    /// Listens on every address of `port`, like another app would.
    init?(wildcard: WildcardHolder, port: Int) {
        let fd: Int32
        let bound: Int32
        switch wildcard {
        case .ipv4:
            fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var address = ipv4Address("0.0.0.0", port)
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .dualStack:
            fd = socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var off: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(UInt16(port).bigEndian)
            address.sin6_addr = in6addr_any
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return nil
        }
        self.fd = fd
        self.port = port
    }

    init?(port: Int, reuseAddress: Bool = false) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        if reuseAddress {
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = ipv4Address("127.0.0.1", port)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return nil
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        self.fd = fd
        self.port = Int(UInt16(bigEndian: actual.sin_port))
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    deinit { close() }
}

/// An IPv4 address of this Mac other than loopback (an interface that is up), if there is one.
func nonLoopbackIPv4() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let flags = Int32(entry.pointee.ifa_flags)
        guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
              flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
        else { continue }
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    return nil
}
