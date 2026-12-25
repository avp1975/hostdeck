import Foundation
import HostdeckCore
import Synchronization

/// One FTP login to a server, seen by `Session` as a `RemoteConnection`.
///
/// Browsing (`fileSystem()`) runs on one control connection, the one the login opened: FTP does one command at a time,
/// so its requests take turns. Transfers (`transferFileSystem()`) run on a pool of their own, at most two connections
/// (hosting servers limit connections per address), opened when a transfer needs one with the same password, the
/// same trusted certificate and the same name codec, and closed after 60 s idle. The editors and Quick Look
/// (`editingFileSystem()`) use the same pool, served ahead of the transfers waiting for a connection: opening or
/// saving a file waits at most for one running file to finish, not for the queue.
///
/// Only the browsing connection's drop is the connection's drop (`setOnDisconnect`); a dropped transfer connection
/// fails its own transfer and is replaced by the pool.
final class FTPConnection: RemoteConnection {
    /// How long `keepAlive` waits for the server's answer.
    static let keepAliveTimeout: Duration = .seconds(15)
    static let maxTransferConnections = 2
    static let transferIdleTimeout: Duration = .seconds(60)

    let server: Server
    private let navigation: FTPControl
    private let navigationPool: FTPConnectionPool
    private let transferPool: FTPConnectionPool
    private let browsing: FTPFileSystem
    private let transfers: FTPFileSystem
    /// The transfer pool again, for the editors and Quick Look: leased ahead of queued transfers.
    private let editing: FTPFileSystem
    private let transferControls: TransferControls
    private let state = Mutex(State())

    private struct State {
        var closedByUs = false
        var lostUnexpectedly = false
        var disconnectReported = false
        var onDisconnect: (@Sendable () -> Void)?
    }

    /// Logs in (`FTPControl.open`); `decide` is asked about the certificate on this first connection only. `dataPort`:
    /// see `FTPControl`.
    static func open(
        server: Server, password: String, certificates: CertificateTrustStore,
        decide: @escaping CertificateDecision, timeout: Duration = .seconds(15),
        dataPort: @escaping @Sendable (Int) -> Int = { $0 }
    ) async throws(RemoteError) -> FTPConnection {
        // One codec for every connection to the server: a name decoded on one is sent as the same bytes on all.
        let codec = FTPNameCodec.resolve(setting: server.nameEncoding ?? .auto, sample: [])
        let control = try await FTPControl.open(server: server, password: password, certificates: certificates,
                                                decide: decide, timeout: timeout, codec: codec, dataPort: dataPort)
        return await FTPConnection(server: server, password: password, certificates: certificates,
                                   navigation: control, home: control.home, certificate: control.certificate,
                                   timeout: timeout, dataPort: dataPort)
    }

    /// `navigation`: the logged-in browsing connection. `certificate`: the one it accepted; a transfer connection
    /// that shows another one (and the system does not trust) is refused (`.certificateRejected`), never asked about.
    init(server: Server, password: String, certificates: CertificateTrustStore, navigation: FTPControl,
         home: String, certificate: ServerCertificate?, timeout: Duration = .seconds(15),
         dataPort: @escaping @Sendable (Int) -> Int = { $0 }) async {
        self.server = server
        self.navigation = navigation
        let transferControls = TransferControls()
        self.transferControls = transferControls
        let lost = LostSignal()

        // Never reopened: once the browsing connection is gone the session reconnects (with its own prompts).
        navigationPool = FTPConnectionPool(maxConnections: 1, idleTimeout: nil, initial: navigation) {
            () async throws(RemoteError) -> any FTPControlling in
            lost.fire()
            throw .connectionLost
        }
        let codec = navigation.codec, accepted = certificate?.sha256
        transferPool = FTPConnectionPool(maxConnections: Self.maxTransferConnections,
                                         idleTimeout: Self.transferIdleTimeout) {
            () async throws(RemoteError) -> any FTPControlling in
            let control = try await FTPControl.open(
                server: server, password: password, certificates: certificates,
                decide: { _, offered in offered.sha256 == accepted }, timeout: timeout, codec: codec,
                dataPort: dataPort)
            transferControls.add(control)
            return control
        }
        browsing = FTPFileSystem(pool: navigationPool, user: server.user, home: home)
        transfers = FTPFileSystem(pool: transferPool, user: server.user, home: home)
        editing = FTPFileSystem(pool: transferPool, user: server.user, home: home, priority: .interactive)

        lost.set { [weak self] in self?.navigationLost() }
        await navigation.setOnClose { [weak self] in self?.navigationLost() }
    }

    deinit {
        // Dropped without close(): don't leak the sockets.
        let pools = [navigationPool, transferPool]
        Task { for pool in pools { await pool.close() } }
    }

    // MARK: RemoteConnection

    func fileSystem() async throws(RemoteError) -> RemoteFileSystem {
        browsing
    }

    func transferFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        transfers
    }

    func editingFileSystem() async throws(RemoteError) -> RemoteFileSystem {
        editing
    }

    func openShell(cols: Int, rows: Int) async throws(RemoteError) -> RemoteShell {
        throw .shellUnavailable(reason: ServerProtocol.terminalUnsupportedReason)
    }

    /// `NOOP` on the browsing connection (after the request ahead of it, if any), answered within 15 s, else
    /// `.timeout`. A `NOOP` to a frozen server is left behind: its late answer is skipped when it comes.
    func keepAlive() async throws(RemoteError) {
        try await keepAlive(timeout: Self.keepAliveTimeout)
    }

    func keepAlive(timeout: Duration) async throws(RemoteError) {
        let pool = navigationPool
        let answer = await waitAtMost(timeout) { () async -> Result<Void, RemoteError> in
            do throws(RemoteError) {
                let lease = try await pool.lease()
                do throws(RemoteError) {
                    _ = try await lease.control.command("NOOP", nil)
                } catch {
                    await lease.release(broken: error == .connectionLost)
                    return .failure(error)
                }
                await lease.release(broken: false)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        guard let answer else { throw .timeout }
        try answer.get()
    }

    /// The latest the server sent anything on any of the connections (browsing, transfers, their data channels).
    var lastActivity: ContinuousClock.Instant? {
        ([navigation.lastActivity].compactMap { $0 } + transferControls.lastActivities).max()
    }

    func setOnDisconnect(_ handler: @escaping @Sendable () -> Void) {
        let fireNow = state.withLock { state -> Bool in
            state.onDisconnect = handler
            guard state.lostUnexpectedly, !state.disconnectReported else { return false }
            state.disconnectReported = true
            return true
        }
        if fireNow { handler() }
    }

    /// Idempotent. Closes every connection, browsing and transfers; their users get `.connectionLost`.
    func close() async {
        let first = state.withLock { state -> Bool in
            defer { state.closedByUs = true }
            return !state.closedByUs
        }
        guard first else { return }
        async let browsingClosed: Void = navigationPool.close()
        async let transfersClosed: Void = transferPool.close()
        _ = await (browsingClosed, transfersClosed)
        await navigation.close()
    }

    /// The browsing connection dropped (or was closed as broken and cannot be replaced): reported once.
    private func navigationLost() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.closedByUs else { return nil }
            state.lostUnexpectedly = true
            guard let handler = state.onDisconnect, !state.disconnectReported else { return nil }
            state.disconnectReported = true
            return handler
        }
        handler?()
    }
}

/// The transfer pool's connections, for `lastActivity`; held weakly (the pool owns them).
private final class TransferControls: Sendable {
    private struct Weak: Sendable {
        weak var control: FTPControl?
    }

    private let controls = Mutex<[Weak]>([])

    func add(_ control: FTPControl) {
        controls.withLock { list in
            list.removeAll { $0.control == nil }
            list.append(Weak(control: control))
        }
    }

    var lastActivities: [ContinuousClock.Instant] {
        controls.withLock { list in list.compactMap { $0.control?.lastActivity } }
    }
}

/// The browsing pool's opener tells the connection, which does not exist yet when the pool is made.
private final class LostSignal: Sendable {
    private let handler = Mutex<(@Sendable () -> Void)?>(nil)

    func set(_ handler: @escaping @Sendable () -> Void) {
        self.handler.withLock { $0 = handler }
    }

    func fire() {
        handler.withLock { $0 }?()
    }
}

/// Opens `FTPConnection`s (`ftp`/`ftps` servers). The SSH host key store and decision are not used; the server's
/// certificate is checked with `certificates` and, when the system does not trust it, `decideCertificate`.
public struct FTPConnectionFactory: ConnectionFactory {
    private let certificates: CertificateTrustStore
    private let decideCertificate: CertificateDecision

    public init(certificates: CertificateTrustStore, decideCertificate: @escaping CertificateDecision) {
        self.certificates = certificates
        self.decideCertificate = decideCertificate
    }

    public func connect(
        _ server: Server, credentials: Credentials, via jumps: [ConnectionHop], knownHosts: KnownHostsStore,
        decide: @escaping HostKeyDecision
    ) async throws(RemoteError) -> RemoteConnection {
        guard jumps.isEmpty else { throw .other(loc("FTP connections cannot go through a jump server.")) }
        guard let password = credentials.password else { throw .authFailed }
        return try await FTPConnection.open(server: server, password: password, certificates: certificates,
                                            decide: decideCertificate)
    }
}
