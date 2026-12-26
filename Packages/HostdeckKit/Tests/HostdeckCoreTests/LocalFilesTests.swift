import Foundation
import Testing
@testable import HostdeckCore

/// `RealLocalFileSystem` on a temporary folder.
@Suite(.english) struct LocalFilesTests {
    let root: URL
    let fs = RealLocalFileSystem()

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "hostdeck-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func path(_ name: String) -> String { root.appending(path: name).path(percentEncoded: false) }
    private func cleanup() { try? FileManager.default.removeItem(at: root) }

    @Test func attributesTellKinds() throws {
        defer { cleanup() }
        let file = root.appending(path: "f.txt")
        try Data("hello".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path(percentEncoded: false))
        try FileManager.default.createDirectory(at: root.appending(path: "dir"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: path("flink"), withDestinationPath: path("f.txt"))
        try FileManager.default.createSymbolicLink(atPath: path("dlink"), withDestinationPath: path("dir"))
        try FileManager.default.createSymbolicLink(atPath: path("broken"), withDestinationPath: path("missing"))
        #expect(mkfifo(path("pipe"), 0o644) == 0)

        let attributes = try fs.attributes(file)
        #expect(attributes.kind == .file)
        #expect(attributes.size == 5)
        #expect(attributes.permissions == 0o640)
        #expect(attributes.modified != nil)
        #expect(try fs.attributes(root.appending(path: "dir")).kind == .directory)
        let link = try fs.attributes(root.appending(path: "flink"))
        #expect(link.kind == .symlink(target: .file))
        #expect(link.size == 5)  // the target's
        #expect(try fs.attributes(root.appending(path: "dlink")).kind == .symlink(target: .directory))
        #expect(try fs.attributes(root.appending(path: "broken")).kind == .symlink(target: nil))
        #expect(try fs.attributes(root.appending(path: "pipe")).kind == .other)
        #expect(try fs.list(root).sorted() == ["broken", "dir", "dlink", "f.txt", "flink", "pipe"])
        #expect(fs.exists(root.appending(path: "broken")))
        #expect(!fs.exists(root.appending(path: "missing")))
    }

    @Test func readWriteMoveRemove() throws {
        defer { cleanup() }
        let data = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let temp = root.appending(path: "x.bin.hostdeck-download")
        let writer = try fs.createFile(temp)
        try writer.write(data.prefix(100_000))
        try writer.write(data.dropFirst(100_000))
        try writer.close()

        let reader = try fs.openRead(temp)
        var read = Data()
        while true {
            let chunk = try reader.read(upTo: 256 * 1024)
            if chunk.isEmpty { break }
            #expect(chunk.count <= 256 * 1024)
            read.append(chunk)
        }
        reader.close()
        #expect(read == data)

        let final = root.appending(path: "x.bin")
        try fs.moveItem(temp, to: final, replacing: false)
        #expect(!fs.exists(temp))
        #expect(try Data(contentsOf: final) == data)

        // Without replacing an existing item is an error; with it the old file is replaced.
        try Data("other".utf8).write(to: temp)
        #expect(throws: LocalFileError.self) { try fs.moveItem(temp, to: final, replacing: false) }
        try fs.moveItem(temp, to: final, replacing: true)
        #expect(try Data(contentsOf: final) == Data("other".utf8))

        try fs.createDirectory(root.appending(path: "sub"))
        #expect(throws: LocalFileError.self) { try fs.createDirectory(root.appending(path: "sub")) }
        try fs.removeItem(final)
        #expect(!fs.exists(final))
    }

    /// The way for volumes without an exclusive rename: nothing of somebody else's is replaced or removed.
    @Test func movesOverAPlaceholder() throws {
        defer { cleanup() }
        let a = root.appending(path: "a"), b = root.appending(path: "b")
        func move(_ from: String = "a", _ to: String = "b", whileHeld: () -> Void = {}) -> LocalFileError? {
            do {
                try RealLocalFileSystem.moveOverPlaceholder(path(from), path(to), whileHeld: whileHeld)
                return nil
            } catch {
                return error
            }
        }
        try Data("new".utf8).write(to: a)
        #expect(move("none")?.message == "\(path("none")) not found." && !fs.exists(b))
        // Written to, or replaced, while it is held.
        #expect(move { try? Data("other".utf8).write(to: b) }?.reason == .alreadyExists)
        #expect(try Data(contentsOf: b) == Data("other".utf8))
        #expect(move()?.reason == .alreadyExists)
        try fs.removeItem(b)
        #expect(move { try? fs.removeItem(b); try? fs.createFile(b).close() }?.reason == .alreadyExists)
        #expect(fs.exists(b))
        try fs.removeItem(b)
        // The move itself fails: the placeholder goes.
        #expect(move { try? fs.removeItem(a) }?.message == "\(path("a")) not found." && !fs.exists(b))
        try Data("new".utf8).write(to: a)
        #expect(move() == nil && !fs.exists(a))
        #expect(try Data(contentsOf: b) == Data("new".utf8))

        try fs.createDirectory(root.appending(path: "dir"))
        try FileManager.default.createSymbolicLink(atPath: path("link"), withDestinationPath: path("b"))
        for name in ["dir", "link"] { #expect(move(name, "c") != nil && !fs.exists(root.appending(path: "c"))) }
    }

    @Test func modificationDateIsSet() throws {
        defer { cleanup() }
        let file = root.appending(path: "f.txt")
        try Data("x".utf8).write(to: file)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try fs.setModificationDate(date, for: file)
        #expect(try fs.attributes(file).modified == date)
    }

    @Test func errorsAreReadable() throws {
        defer { cleanup() }
        let missing = root.appending(path: "nope.txt")
        do {
            _ = try fs.openRead(missing)
            Issue.record("no error")
        } catch {
            #expect(error.message == "\(missing.path(percentEncoded: false)) not found.")
        }
        #expect(mkfifo(path("pipe"), 0o644) == 0)
        do {
            _ = try fs.openRead(root.appending(path: "pipe"))  // must not block on the FIFO
            Issue.record("no error")
        } catch {
            #expect(error.message == "\(path("pipe")) is not a regular file.")
        }
        let locked = root.appending(path: "locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path(percentEncoded: false)) }
        do {
            _ = try fs.createFile(locked.appending(path: "f.txt"))
            Issue.record("no error")
        } catch {
            #expect(error.message == "No access to \(locked.appending(path: "f.txt").path(percentEncoded: false)).")
        }
    }

    /// Only an empty folder goes, and never what a link leads to.
    @Test func onlyEmptyFoldersAreRemoved() throws {
        defer { cleanup() }
        let full = root.appending(path: "full"), empty = full.appending(path: "empty"), file = full.appending(path: "f")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(atPath: path("link"), withDestinationPath: path("full/empty"))
        for url in [full, file, root.appending(path: "link"), root.appending(path: "none")] {
            #expect(throws: LocalFileError.self) { try fs.removeEmptyFolder(url) }
        }
        #expect(fs.exists(file) && fs.exists(empty) && fs.exists(root.appending(path: "link")))
        try fs.removeEmptyFolder(empty)
        #expect(!fs.exists(empty))
    }

    /// "Not found" is told apart from every other failure.
    @Test func whatIsNotFoundIsSaid() throws {
        defer { cleanup() }
        let locked = root.appending(path: "locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path(percentEncoded: false)) }
        for (name, isMissing) in [("none", true), ("locked/f", false)] {
            do {
                _ = try fs.attributes(root.appending(path: name))
                Issue.record("no error for \(name)")
            } catch {
                #expect((error.reason == .notFound) == isMissing, "\(name)")
            }
        }
    }

    @Test func createFileIsExclusiveAndNeverFollowsLinks() throws {
        defer { cleanup() }
        let fresh = root.appending(path: "new.bin")
        let writer = try fs.createFile(fresh)
        try writer.write(Data("1".utf8))
        try writer.close()
        #expect(try Data(contentsOf: fresh) == Data("1".utf8))
        do {
            _ = try fs.createFile(fresh)
            Issue.record("no error")
        } catch {
            #expect(error.reason == .alreadyExists)
        }

        let victim = root.appending(path: "victim.txt")
        try Data("victim".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(atPath: path("link"), withDestinationPath: path("victim.txt"))
        try FileManager.default.createSymbolicLink(atPath: path("dangling"), withDestinationPath: path("nowhere"))
        for name in ["link", "dangling"] {
            do {
                _ = try fs.createFile(root.appending(path: name))
                Issue.record("no error for \(name)")
            } catch {
                #expect(error.reason == .alreadyExists)
            }
        }
        #expect(try Data(contentsOf: victim) == Data("victim".utf8))
        #expect(!fs.exists(root.appending(path: "nowhere")))
    }

    @Test(arguments: [0, 1, 300_000, 600_000, 600_001])
    func readsFromAnOffset(offset: Int) throws {
        defer { cleanup() }
        let file = root.appending(path: "f.bin")
        let data = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try data.write(to: file)
        let reader = try fs.openRead(file, from: UInt64(offset))
        var read = Data()
        while case let chunk = try reader.read(upTo: 256 * 1024), !chunk.isEmpty { read.append(chunk) }
        reader.close()
        // A plain Bool: on a mismatch the test would look for the difference of two long files, for minutes.
        let same = read == data.dropFirst(offset)
        #expect(same)
        #expect(throws: LocalFileError("\(path("none")) not found.", reason: .notFound)) {
            try fs.openRead(root.appending(path: "none"), from: UInt64(offset))
        }
    }

    @Test func appendsToAFileOfTheGivenSize() throws {
        defer { cleanup() }
        let file = root.appending(path: "f.txt")
        try Data("01234".utf8).write(to: file)
        try fs.setPermissions(0o600, for: file)
        let writer = try fs.openAppend(file, size: 5)
        try writer.write(Data("56".utf8))
        try writer.write(Data("789".utf8))
        try writer.close()
        #expect(try Data(contentsOf: file) == Data("0123456789".utf8))
        #expect(try fs.attributes(file).permissions == 0o600)
    }

    @Test func appendRefusesAnythingElse() throws {
        defer { cleanup() }
        let file = root.appending(path: "f.txt")
        try Data("01234".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(atPath: path("link"), withDestinationPath: path("f.txt"))
        try fs.createDirectory(root.appending(path: "dir"))
        #expect(mkfifo(path("pipe"), 0o644) == 0)
        func refusal(_ name: String, _ size: UInt64) -> String? {
            do {
                _ = try fs.openAppend(root.appending(path: name), size: size)
                return nil
            } catch {
                return error.message
            }
        }
        for size: UInt64 in [0, 4, 6] {
            #expect(refusal("f.txt", size) == "The file \(path("f.txt")) has changed: its size is not the expected one.")
        }
        #expect(refusal("link", 5) == "\(path("link")) is not a regular file.")
        #expect(refusal("pipe", 0) == "\(path("pipe")) is not a regular file.")  // and no wait for a reader
        #expect(refusal("dir", 0) == "\(path("dir")) is a folder.")
        #expect(refusal("none", 0) == "\(path("none")) not found.")
        #expect(!fs.exists(root.appending(path: "none")))
        #expect(try Data(contentsOf: file) == Data("01234".utf8))
    }
}
