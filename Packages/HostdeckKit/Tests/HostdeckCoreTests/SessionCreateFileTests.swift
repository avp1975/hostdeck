import Foundation
import Testing
@testable import HostdeckCore

@MainActor @Suite(.english) struct SessionCreateFileTests {
    private func connected(_ factory: FakeConnectionFactory) async throws -> Session {
        factory.fileSystem.setListing("/d", names: ["x"])
        let manager = makeManager(factory)
        await manager.connect(keyServer(initialPath: "/d"), forceNew: false)
        let session = try #require(manager.sessions.first)
        try #require(session.state == .connected)
        return session
    }

    @Test func createFileMakesEmptyFileAndReloads() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory)
        try await session.createFile("a.txt")
        #expect(factory.fileSystem.content(at: "/d/a.txt") == Data())
        #expect(session.items.map(\.name).contains("a.txt"))
    }

    @Test func createFileNeverOverwrites() async throws {
        let factory = FakeConnectionFactory()
        let session = try await connected(factory)
        factory.fileSystem.setContent(Data("keep".utf8), at: "/d/a.txt")
        await #expect(throws: RemoteError.self) { try await session.createFile("a.txt") }
        #expect(factory.fileSystem.content(at: "/d/a.txt") == Data("keep".utf8))
    }
}
