import Foundation
import Synchronization
import Testing
@testable import HostdeckCore

/// A small disk image with an exFAT volume, as USB drives have. Never shown in Finder, and detached at the end.
private struct ExFATVolume {
    let root: URL
    private let folder: URL

    /// nil when this Mac cannot make or attach one.
    private static func make() async -> ExFATVolume? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "hostdeck-exfat-\(UUID().uuidString)")
        let root = folder.appending(path: "volume"), image = folder.appending(path: "image.dmg").path(percentEncoded: false)
        let volume = ExFATVolume(root: root, folder: folder)
        guard (try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)) != nil,
              await hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "HDTEST", "-quiet", image]),
              await hdiutil(["attach", image, "-nobrowse", "-noautoopen", "-quiet",
                             "-mountpoint", root.path(percentEncoded: false)]) else {
            await volume.detach()
            return nil
        }
        return volume
    }

    /// The image is only deleted once it is detached.
    private func detach() async {
        let path = root.path(percentEncoded: false)
        if isMounted {
            for options in [[], ["-force"], ["-force"]] where isMounted {
                _ = await Self.hdiutil(["detach", path, "-quiet"] + options)
            }
        }
        if isMounted { Issue.record("still attached: \(path)") } else { try? FileManager.default.removeItem(at: folder) }
    }

    private var isMounted: Bool {
        var volume = statfs()
        guard statfs(root.path(percentEncoded: false), &volume) == 0 else { return false }
        return withUnsafeBytes(of: volume.f_fstypename) { $0.starts(with: Array("exfat".utf8)) }
    }

    private static func hdiutil(_ arguments: [String]) async -> Bool {
        await withCheckedContinuation { done in
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                done.resume(returning: false)
            }
        }
    }

    @MainActor static func with(_ body: @MainActor (URL) async throws -> Void) async throws {
        let volume = try #require(await make())
        do {
            try await body(volume.root)
        } catch {
            await volume.detach()
            throw error
        }
        await volume.detach()
    }

    /// Tried once.
    static let isAvailable = Task {
        guard let volume = await make() else { return false }
        await volume.detach()
        return true
    }
}

/// On a volume that does not know the exclusive rename.
@Suite(.english, .serialized, .enabled("This Mac cannot make or attach an exFAT disk image.") { await ExFATVolume.isAvailable.value })
@MainActor struct ExFATTests {
    private let fs = RealLocalFileSystem()

    /// What the person sees there: macOS keeps attributes in files of its own.
    private func names(_ folder: URL) throws -> [String] {
        try fs.list(folder).filter { !$0.hasPrefix("._") }.sorted()
    }

    private func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    private func reason(_ body: () throws -> Void) -> LocalFileError.Reason? {
        do { try body() } catch { return (error as? LocalFileError)?.reason }
        return nil
    }

    @Test func movesWithoutReplacing() async throws {
        try await ExFATVolume.with { @MainActor root async throws in
            let a = root.appending(path: "a"), b = root.appending(path: "b"), folder = root.appending(path: "folder")
            try Data("new".utf8).write(to: a)
            try fs.moveItem(a, to: b, replacing: false)
            #expect(try names(root).filter { !$0.hasPrefix(".") } == ["b"] && text(b) == "new")

            // Taken: by a file, an empty one, one whose name differs in case, a folder.
            try Data("other".utf8).write(to: a)
            try fs.createFile(root.appending(path: "empty")).close()
            try fs.createDirectory(folder)
            for name in ["b", "B", "empty", "folder"] {
                #expect(reason { try fs.moveItem(a, to: root.appending(path: name), replacing: false) } == .alreadyExists, "\(name)")
            }
            #expect(text(b) == "new" && text(root.appending(path: "empty")) == "" && text(a) == "other")
            try fs.moveItem(a, to: b, replacing: true)
            #expect(text(b) == "other")
        }
    }

    @Test func downloads() async throws {
        try await ExFATVolume.with { @MainActor root async throws in
            let server = FakeFileSystem(), date = Date(timeIntervalSince1970: 1_600_000_001)
            // More than one block, names that other systems do not allow there, and other letters.
            let big = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            let odd = ["a:b?.txt", "end. ", "\u{43F}\u{440}\u{438}\u{432}\u{456}\u{442}", "cafe\u{301}"]
            server.setContent(big, at: "/srv/big.bin")
            server.setListing("/srv/site", names: odd)
            for name in odd { server.setContent(Data(name.utf8), at: "/srv/site/" + name) }
            server.update("/srv/big.bin") { $0.modified = date }
            let manager = TransferManager(fileSystem: { () async throws(RemoteError) in server }, local: fs,
                                          maxParallelFiles: 3, localPaths: LocalPathRegistry())
            @MainActor func download(_ path: String) async -> TransferJob {
                let isFolder = path == "/srv/site"
                let job = manager.download([RemoteItem(path: path, name: RemotePath.lastName(path), kind: isFolder ? .directory : .file,
                                                       size: isFolder ? nil : UInt64(big.count), modified: date)], to: root)
                #expect(await waitDone(job))
                #expect(job.state == .finished)
                #expect(job.failures.map(\.message) == [])
                return job
            }

            _ = await download("/srv/big.bin")
            let file = root.appending(path: "big.bin")
            #expect((try? Data(contentsOf: file)) == big)
            #expect(try fs.attributes(file).modified == date)
            _ = await download("/srv/site")
            let site = root.appending(path: "site")
            #expect(try names(site).count == odd.count)
            for name in odd { #expect(text(site.appending(path: name)) == name) }

            // Replaced while it is the same file; edited meanwhile it stays, and the download goes next to it.
            let edits = Mutex(false)
            ConflictScript { _ in
                if edits.withLock({ $0 }) { try? Data("mine".utf8).write(to: file) }
                return (.replace, false)
            }.install(on: manager)
            #expect(await download("/srv/big.bin").savedAside.isEmpty)
            #expect(try names(root).contains("big 2.bin") == false)
            edits.withLock { $0 = true }
            #expect(await download("/srv/big.bin").savedAside.count == 1)
            #expect(text(file) == "mine" && (try? Data(contentsOf: root.appending(path: "big 2.bin"))) == big)
            #expect(try fs.list(root).allSatisfy { !$0.contains("hostdeck-download") })
        }
    }
}
