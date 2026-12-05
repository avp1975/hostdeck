import HostdeckCore

/// Opens `SSHConnection`s (SFTP + PTY shell on one SSH login), directly or through jump servers,
/// with the default timeout.
public struct SSHConnectionFactory: ConnectionFactory {
    public init() {}

    public func connect(
        _ server: Server,
        credentials: Credentials,
        via jumps: [ConnectionHop],
        knownHosts: KnownHostsStore,
        decide: @escaping HostKeyDecision
    ) async throws(RemoteError) -> RemoteConnection {
        try await SSHConnection.open(server: server, credentials: credentials, via: jumps,
                                     knownHosts: knownHosts, decide: decide)
    }
}
