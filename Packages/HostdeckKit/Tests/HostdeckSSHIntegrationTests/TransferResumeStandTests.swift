import HostdeckCore
import HostdeckTestSupport
import Testing
@testable import HostdeckSSH

/// SFTP transfers whose connection to the stand is lost on the way and comes back.
@Suite("Interrupted transfers over SFTP (stand)", .english, .enabled(if: itEnabled), .serialized, .timeLimit(.minutes(3)))
@MainActor struct TransferResumeStandTests {
    private func run(_ body: (ResumeStand) async throws -> Void) async throws {
        let stand = Stand()
        try await ResumeStand.run(
            ports: [stand.port], server: { stand.server(port: $0.port(for: stand.port)) }, password: stand.password,
            parent: "/config/rw",
            connect: { _, _ in
                StandFactory { server, credentials, knownHosts throws(RemoteError) in
                    let connection = try await SSHConnection.open(server: server, credentials: credentials,
                                                                  knownHosts: knownHosts, decide: { _, _ in true })
                    return (connection, { () async throws(RemoteError) in try await connection.keepAlive(timeout: .seconds(2)) })
                }
            }, body)
    }

    @Test(arguments: ResumeStand.Direction.allCases, TCPRelay.Outage.allCases)
    func aBigFileGoesOn(direction: ResumeStand.Direction, outage: TCPRelay.Outage) async throws {
        try await run { try await $0.bigFile(direction, outage) }
    }

    @Test(arguments: ResumeStand.Direction.allCases)
    func finishedFilesOfAFolderStay(direction: ResumeStand.Direction) async throws {
        try await run { try await $0.folder(direction) }
    }

    @Test func aFileChangedByOthersStays() async throws {
        try await run { try await $0.changedByOthers() }
    }

    @Test func cancelledWhileWaiting() async throws {
        try await run { try await $0.cancelledWhileWaiting() }
    }
}
