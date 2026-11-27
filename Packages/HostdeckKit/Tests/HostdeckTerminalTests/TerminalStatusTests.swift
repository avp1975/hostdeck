import Foundation
import HostdeckCore
import Testing
@testable import HostdeckTerminal

@MainActor @Suite(.english) struct TerminalStatusTests {
    private func connected() async throws -> (StubConnectionFactory, Session) {
        let factory = StubConnectionFactory()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hostdeck-ts-\(UUID().uuidString)")
        let manager = SessionManager(
            factory: factory, credentials: InMemoryCredentialStore(),
            knownHosts: KnownHostsStore(appFile: dir.appendingPathComponent("known_hosts"), userFile: nil))
        let server = Server(name: "k", host: "k.example", port: 22, user: "u",
                            auth: .keyFile(path: "/keys/id_ed25519"), initialPath: "/")
        await manager.connect(server, forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        return (factory, session)
    }

    private func openShell(_ session: Session) async throws {
        await session.openTerminal(cols: 80, rows: 24)
        try #require(session.shell != nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func runningShellHasNoStatus() async throws {
        let (_, session) = try await connected()
        try await openShell(session)
        let status = TerminalStatus(session: session, hasOpened: true)
        #expect(status == .none)
        #expect(status.text == nil)
    }

    @Test func disconnectedSaysNoConnection() async throws {
        let (factory, session) = try await connected()
        factory.connection.drop()
        try await waitUntil { session.state != .connected }
        try #require(session.state != .connected)
        let status = TerminalStatus(session: session, hasOpened: true)
        #expect(status == .noConnection)
        #expect(status.text == "no connection")
    }

    @Test func exitedShellSaysEnded() async throws {
        let (factory, session) = try await connected()
        try await openShell(session)
        factory.connection.shell.finish()
        try await waitUntil { session.shell == nil }
        try #require(session.shell == nil)
        try #require(session.state == .connected)
        let status = TerminalStatus(session: session, hasOpened: true)
        #expect(status == .ended)
        #expect(status.text == "session ended")
    }

    @Test func neverOpenedHasNoStatus() async throws {
        let (_, session) = try await connected()
        #expect(TerminalStatus(session: session, hasOpened: false) == .none)
    }

    @Test func openingHasNoStatus() async throws {
        let (factory, session) = try await connected()
        factory.connection.holdOpen()
        let task = Task { await session.openTerminal(cols: 80, rows: 24) }
        try await waitUntil { session.isOpeningTerminal }
        defer { factory.connection.releaseOpen() }
        try #require(session.isOpeningTerminal)
        #expect(TerminalStatus(session: session, hasOpened: true) == .none)
        factory.connection.releaseOpen()
        await task.value
    }

    @Test func failedOpenHasNoStatus() async throws {
        let (factory, session) = try await connected()
        factory.connection.failOpen(with: .shellUnavailable(reason: "PTY allocation disabled"))
        await session.openTerminal(cols: 80, rows: 24)
        try #require(session.shell == nil)
        try #require(session.state == .connected)
        try #require(session.terminalNotice != nil)
        // The panel already explains the refusal.
        #expect(TerminalStatus(session: session, hasOpened: true) == .none)
    }
}
