import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// The note kept beside a copy of a file opened in another app.
@MainActor @Suite(.english) struct EditRecordTests {
    private func sample() -> EditRecord {
        EditRecord(serverID: UUID(), serverName: "web", address: "u@web.example:2222", proto: .ftps, path: "/srv/link",
                   targetPath: "/srv/a.txt", name: "link", size: 42,
                   modified: Date(timeIntervalSince1970: 1_700_000_000.123456), hash: Data(repeating: 7, count: 32),
                   opened: Date(timeIntervalSinceReferenceDate: 800_000_000.654321), writeStarted: true)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostdeck-record-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test func urlIsBesideTheCopyFolder() {
        let folder = URL(filePath: "/cache/Edit/s/ABC", directoryHint: .isDirectory)
        #expect(EditRecord.url(forCopyFolder: folder).path(percentEncoded: false) == "/cache/Edit/s/ABC.json")
    }

    @Test func writeThenReadOnDiskKeepsEverything() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = RealLocalFileSystem()
        let url = folder.appendingPathComponent("r.json")
        var record = sample()
        try record.write(to: url, local: disk)
        #expect(EditRecord.read(url, local: disk) == record)  // dates at full precision
        #expect(try disk.attributes(url).permissions == 0o600)

        record.size = nil
        record.modified = nil
        record.writeStarted = false
        try record.write(to: url, local: disk)  // replaces
        #expect(EditRecord.read(url, local: disk) == record)
        #expect(try disk.list(folder) == ["r.json"])
    }

    @Test func missingDamagedOrNewerRecordReadsAsNone() throws {
        let local = InMemoryLocalFileSystem()
        let url = URL(filePath: "/r/r.json")
        #expect(EditRecord.read(url, local: local) == nil)
        local.addFile("/r/r.json", Data("{".utf8))
        #expect(EditRecord.read(url, local: local) == nil)

        try sample().write(to: url, local: local)
        let text = String(decoding: try #require(local.content("/r/r.json")), as: UTF8.self)
        #expect(text.contains("\"version\":1"))
        local.addFile("/r/r.json", Data(text.replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8))
        #expect(EditRecord.read(url, local: local) == nil)
    }

    /// The record is outside the watched folder: writing it is not a change of the copy.
    @Test func writingTheRecordDoesNotTriggerTheWatcher() async throws {
        let session = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: session) }
        let copyFolder = session.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: copyFolder, withIntermediateDirectories: false)
        try Data("one".utf8).write(to: copyFolder.appendingPathComponent("a.txt"))
        let count = Mutex(0)
        let token = DispatchSourceFileWatcher().watch(copyFolder) { count.withLock { $0 += 1 } }
        defer { token.cancel() }
        try await Task.sleep(for: .milliseconds(100))

        let url = EditRecord.url(forCopyFolder: copyFolder)
        try sample().write(to: url, local: RealLocalFileSystem())
        try sample().write(to: url, local: RealLocalFileSystem())
        try await Task.sleep(for: .milliseconds(200))
        #expect(count.withLock { $0 } == 0)
    }
}
