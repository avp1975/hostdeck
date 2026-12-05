import Foundation
import HostdeckCore
import HostdeckFTP

/// Picks the connection by the server's protocol and binds the server questions to `server`.
///
/// SFTP goes to the SSH factory. `HostKeyDecision` carries only the check and the key, so
/// `SessionManager.decideHostKey` cannot name the server in the sheet (and queued questions from
/// "Connect to All" would be indistinguishable). This factory ignores the decision passed by
/// the manager and substitutes one bound to `server`. The manager's own `decideHostKey` stays at
/// its default (`false`), so removing this wrapper fails closed.
///
/// FTP and FTPS go to an `FTPConnectionFactory` made for this connect, whose certificate question
/// is bound to `server` the same way.
///
/// Jump servers (`via`) are passed on with their own host-key decisions replaced the same way,
/// each bound to its own server, so the sheet names the jump server whose key is in question.
struct ServerAwareConnectionFactory: ConnectionFactory {
    let ssh: any ConnectionFactory
    let certificates: CertificateTrustStore
    let decideHostKey: @Sendable (Server, HostKeyCheck, HostKey) async -> Bool
    let decideCertificate: @Sendable (Server, CertificateCheck, ServerCertificate) async -> Bool

    func connect(
        _ server: Server,
        credentials: Credentials,
        via jumps: [ConnectionHop],
        knownHosts: KnownHostsStore,
        decide _: @escaping HostKeyDecision
    ) async throws(RemoteError) -> RemoteConnection {
        switch server.proto {
        case .sftp:
            let decide = decideHostKey
            let hops = jumps.map { hop in
                ConnectionHop(server: hop.server, credentials: hop.credentials) { check, key in
                    await decide(hop.server, check, key)
                }
            }
            return try await ssh.connect(
                server, credentials: credentials, via: hops, knownHosts: knownHosts,
                decide: { check, key in await decide(server, check, key) })
        case .ftp, .ftps:
            let decide = decideCertificate
            let ftp = FTPConnectionFactory(certificates: certificates) { check, certificate in
                await decide(server, check, certificate)
            }
            // FTP has no host keys: nothing for the decision to answer.
            return try await ftp.connect(
                server, credentials: credentials, via: jumps, knownHosts: knownHosts, decide: { _, _ in false })
        }
    }
}
