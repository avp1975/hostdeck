import Foundation
import Testing
@testable import HostdeckCore

/// The streaming file API of `FakeFileSystem` (used by the transfer and editor tests).
@Suite(.english) struct FakeFileContentTests {
    private func readAll(_ reader: RemoteFileReader, maxLength: Int) async throws -> [Data] {
        var chunks: [Data] = []
        while true {
            let chunk = try await reader.read(maxLength: maxLength)
            if chunk.isEmpty { return chunks }
            chunks.append(chunk)
        }
    }

    @Test func readsInChunks() async throws {
        let fs = FakeFileSystem()
        fs.setContent(Data("0123456789".utf8), at: "/a/f.txt")
        let reader = try await fs.openRead("/a/f.txt")
        #expect(reader.size == 10)
        let chunks = try await readAll(reader, maxLength: 4)
        #expect(chunks.map { String(decoding: $0, as: UTF8.self) } == ["0123", "4567", "89"])
        #expect(try await reader.read(maxLength: 4).isEmpty)
        await reader.close()
        #expect(fs.calls(.read) == ["read /a/f.txt"])
    }

    /// Every chunk starts at index 0, also when the content was set from a slice.
    @Test func readChunksAreRebased() async throws {
        let fs = FakeFileSystem()
        let whole = Data((0..<200).map { UInt8($0) })
        fs.setContent(whole[50..<150], at: "/a/f.bin")
        #expect(fs.content(at: "/a/f.bin")?.startIndex == 0)
        let reader = try await fs.openRead("/a/f.bin")
        var all = Data()
        for _ in 0..<4 {
            let chunk = try await reader.read(maxLength: 30)
            #expect(chunk.startIndex == 0)
            guard chunk.startIndex == 0, !chunk.isEmpty else { break }  // indexing would trap
            #expect(chunk[0] == UInt8(50 + all.count))
            all.append(chunk)
        }
        #expect(all == whole.subdata(in: 50..<150))
        await reader.close()
    }

    /// Like the real file system: a listed file exists (empty unless content is set), a listed
    /// directory or special file is not opened.
    @Test func listedItemsExistForStreams() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/a", names: ["f.txt", "d/"])
        fs.setListing("/a", (fs.listing("/a") ?? []) + [RemoteItem(path: "/a/fifo", name: "fifo", kind: .other)])

        let reader = try await fs.openRead("/a/f.txt")
        #expect(try await reader.read(maxLength: 10).isEmpty)
        await reader.close()
        await #expect(throws: RemoteError.alreadyExists(path: "/a/f.txt")) {
            try await fs.openWrite("/a/f.txt", mode: .createNew, permissions: nil)
        }
        await #expect(throws: RemoteError.alreadyExists(path: "/a/d")) {
            try await fs.openWrite("/a/d", mode: .createNew, permissions: nil)
        }
        for path in ["/a/d", "/a/fifo"] {
            await #expect(throws: RemoteError.notRegularFile(path)) { try await fs.openRead(path) }
            await #expect(throws: RemoteError.notRegularFile(path)) {
                try await fs.openWrite(path, mode: .overwrite, permissions: nil)
            }
        }
        let writer = try await fs.openWrite("/a/f.txt", mode: .overwrite, permissions: nil)
        try await writer.write(Data("x".utf8))
        try await writer.close()
        #expect(fs.content(at: "/a/f.txt") == Data("x".utf8))
        try await fs.remove("/a/f.txt")
        #expect(fs.listing("/a")?.contains { $0.path == "/a/f.txt" } == false)
    }

    @Test func readMissingIsNotFound() async throws {
        let fs = FakeFileSystem()
        await #expect(throws: RemoteError.notFound(path: "/a/none")) { try await fs.openRead("/a/none") }
    }

    @Test func dropAfterBytesWhileReadingIsConnectionLost() async throws {
        let fs = FakeFileSystem()
        fs.setContent(Data(repeating: 7, count: 100), at: "/a/f.bin")
        fs.setDropAfter(.read, "/a/f.bin", bytes: 50)
        let reader = try await fs.openRead("/a/f.bin")
        #expect(try await reader.read(maxLength: 32).count == 32)
        #expect(try await reader.read(maxLength: 32).count == 18)
        await #expect(throws: RemoteError.connectionLost) { try await reader.read(maxLength: 32) }
        await reader.close()
    }

    @Test func dropAfterBytesWhileWritingIsConnectionLost() async throws {
        let fs = FakeFileSystem()
        fs.setDropAfter(.write, "/a/f.bin", bytes: 10)
        let writer = try await fs.openWrite("/a/f.bin", mode: .createNew, permissions: nil)
        try await writer.write(Data(repeating: 1, count: 6))
        await #expect(throws: RemoteError.connectionLost) { try await writer.write(Data(repeating: 2, count: 6)) }
        // Poisoned: the same error again, also from close.
        await #expect(throws: RemoteError.connectionLost) { try await writer.write(Data([3])) }
        await #expect(throws: RemoteError.connectionLost) { try await writer.close() }
        #expect(fs.content(at: "/a/f.bin") == Data(repeating: 1, count: 6) + Data(repeating: 2, count: 4))
    }

    @Test func writeModes() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/a", [])
        let writer = try await fs.openWrite("/a/new.txt", mode: .createNew, permissions: Permissions(mode: 0o640))
        try await writer.write(Data("hello".utf8))
        try await writer.write(Data(" world".utf8))
        try await writer.close()
        #expect(fs.content(at: "/a/new.txt") == Data("hello world".utf8))
        let item = try await fs.stat("/a/new.txt")
        #expect(item.size == 11)
        #expect(item.permissions?.octalString == "0640")

        await #expect(throws: RemoteError.alreadyExists(path: "/a/new.txt")) {
            try await fs.openWrite("/a/new.txt", mode: .createNew, permissions: nil)
        }

        let again = try await fs.openWrite("/a/new.txt", mode: .overwrite, permissions: Permissions(mode: 0o600))
        #expect(fs.content(at: "/a/new.txt") == Data())  // truncated on open
        try await again.write(Data("x".utf8))
        try await again.close()
        #expect(fs.content(at: "/a/new.txt") == Data("x".utf8))
        let rewritten = try await fs.stat("/a/new.txt")
        #expect(rewritten.size == 1)
        #expect(rewritten.permissions?.octalString == "0640")  // kept

        try await fs.remove("/a/new.txt")
        #expect(fs.content(at: "/a/new.txt") == nil)
        await #expect(throws: RemoteError.notFound(path: "/a/new.txt")) { try await fs.stat("/a/new.txt") }
        await #expect(throws: RemoteError.notFound(path: "/a/new.txt")) { try await fs.remove("/a/new.txt") }
    }

    @Test(arguments: [0, 4, 10, 15])
    func readsFromAnOffset(offset: Int) async throws {
        let fs = FakeFileSystem()
        let whole = Data("0123456789".utf8)
        fs.setContent(whole, at: "/a/f.txt")
        let reader = try await fs.openRead("/a/f.txt", from: UInt64(offset))
        #expect(reader.size == 10)
        #expect(try await readAll(reader, maxLength: 4).reduce(Data(), +) == whole.dropFirst(offset))
        await reader.close()
        #expect(fs.openReaders == 0)
        await #expect(throws: RemoteError.notFound(path: "/a/none")) { try await fs.openRead("/a/none", from: 1) }
    }

    @Test func continuesACutUpload() async throws {
        let fs = FakeFileSystem()
        fs.setListing("/a", [])
        fs.setDropAfter(.write, "/a/f.bin", bytes: 10)
        let cut = try await fs.openWrite("/a/f.bin", mode: .createNew, permissions: Permissions(mode: 0o640))
        #expect(await cut.confirmedOffset == 0)
        try await cut.write(Data("012345".utf8))
        #expect(await cut.confirmedOffset == 6)
        await #expect(throws: RemoteError.connectionLost) { try await cut.write(Data("6789ab".utf8)) }
        await #expect(throws: RemoteError.connectionLost) { try await cut.close() }
        #expect(await cut.confirmedOffset == 10)

        // From inside the file: what follows is written over, not inserted.
        let writer = try await fs.openWrite("/a/f.bin", continuingAt: 8)
        #expect(await writer.confirmedOffset == 8)
        #expect(fs.content(at: "/a/f.bin") == Data("0123456789".utf8))
        try await writer.write(Data("8".utf8))
        #expect(fs.content(at: "/a/f.bin") == Data("0123456789".utf8))
        try await writer.write(Data("9abc".utf8))
        try await writer.close()
        #expect(await writer.confirmedOffset == 13)
        #expect(fs.content(at: "/a/f.bin") == Data("0123456789abc".utf8))
        let item = try await fs.stat("/a/f.bin")
        #expect(item.size == 13 && item.permissions == Permissions(mode: 0o640))
        #expect(fs.openWriters == 0)
    }

    @Test(arguments: [false, true])
    func continuingNeedsAFileOfThatSize(onlyAppends: Bool) async throws {
        let fs = FakeFileSystem()
        fs.onlyAppends = onlyAppends
        fs.setListing("/a", names: ["d/"])
        fs.setContent(Data("0123456789".utf8), at: "/a/f.txt")
        await #expect(throws: RemoteError.notFound(path: "/a/none")) { try await fs.openWrite("/a/none", continuingAt: 0) }
        await #expect(throws: RemoteError.notRegularFile("/a/d")) { try await fs.openWrite("/a/d", continuingAt: 0) }
        await #expect(throws: RemoteError.unexpectedSize("/a/f.txt")) { try await fs.openWrite("/a/f.txt", continuingAt: 11) }
        if onlyAppends {
            await #expect(throws: RemoteError.unexpectedSize("/a/f.txt")) { try await fs.openWrite("/a/f.txt", continuingAt: 9) }
        }
        #expect(fs.content(at: "/a/f.txt") == Data("0123456789".utf8) && fs.content(at: "/a/none") == nil)
        #expect(fs.openWriters == 0)
        let writer = try await fs.openWrite("/a/f.txt", continuingAt: 10)
        try await writer.write(Data("ab".utf8))
        #expect(await writer.confirmedOffset == (onlyAppends ? nil : 12))
        try await writer.close()
        #expect(fs.content(at: "/a/f.txt") == Data("0123456789ab".utf8))
    }

    /// The local disk in memory does what the real one does (`LocalFilesTests`).
    @Test func localDiskFromAnOffset() throws {
        let disk = InMemoryLocalFileSystem()
        disk.addFile("/d/f.txt", Data("0123456789".utf8))
        disk.addSymlink("/d/link", to: "/d/f.txt")
        func url(_ path: String) -> URL { URL(filePath: path) }
        for (offset, rest) in [(0, "0123456789"), (4, "456789"), (10, ""), (15, "")] {
            let reader = try disk.openRead(url("/d/f.txt"), from: UInt64(offset))
            #expect(try reader.read(upTo: 100) == Data(rest.utf8))
            reader.close()
        }
        for (path, size) in [("/d/f.txt", 9), ("/d/f.txt", 11), ("/d/link", 10), ("/d", 0), ("/d/none", 0)] as [(String, UInt64)] {
            #expect(throws: LocalFileError.self) { try disk.openAppend(url(path), size: size) }
        }
        #expect(disk.content("/d/f.txt") == Data("0123456789".utf8) && !disk.exists("/d/none"))
        let writer = try disk.openAppend(url("/d/f.txt"), size: 10)
        try writer.write(Data("ab".utf8))
        try writer.close()
        #expect(disk.content("/d/f.txt") == Data("0123456789ab".utf8))
    }

    @Test func scriptedErrorsAndDelays() async throws {
        let fs = FakeFileSystem()
        fs.setContent(Data("abc".utf8), at: "/a/f.txt")
        fs.setError(.read, "/a/f.txt", .permissionDenied(action: .read, path: "/a/f.txt", user: "tester"))
        await #expect(throws: RemoteError.permissionDenied(action: .read, path: "/a/f.txt", user: "tester")) {
            try await fs.openRead("/a/f.txt")
        }
        fs.setError(.read, "/a/f.txt", nil)
        fs.setError(.write, "/a/g.txt", .permissionDenied(action: .write, path: "/a/g.txt", user: "tester"))
        await #expect(throws: RemoteError.permissionDenied(action: .write, path: "/a/g.txt", user: "tester")) {
            try await fs.openWrite("/a/g.txt", mode: .overwrite, permissions: nil)
        }

        // A delay applies to every chunk; cancelling the reader's task gives `.cancelled`.
        fs.setDelay(.read, "/a/f.txt", .seconds(30))
        let reader = try await fs.openRead("/a/f.txt")
        let task = Task { () -> RemoteError? in
            do throws(RemoteError) { _ = try await reader.read(maxLength: 1); return nil } catch { return error }
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        #expect(await task.value == .cancelled)
        await reader.close()
    }
}
