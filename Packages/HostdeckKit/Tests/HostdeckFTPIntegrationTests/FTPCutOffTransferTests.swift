import Foundation
import Synchronization
import Testing
@testable import HostdeckCore
@testable import HostdeckFTP

/// Only connections for data fail while the server goes on answering: this concerns one file, not the tab.
@Suite("FTP transfers whose data connection fails (scripted server)", .english, .timeLimit(.minutes(1)))
@MainActor struct FTPCutOffTransferTests {
    typealias Cut = StoringFTPServer.Cut

    private struct Place {
        let server: StoringFTPServer
        let manager: TransferManager
        let fs: RemoteFileSystem
        /// An empty folder on this Mac.
        let mac: URL
        /// The waits so far; none takes any time.
        let pauses: @Sendable () -> [Duration]
    }

    private nonisolated static let content = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 8) })
    private nonisolated static let half = 1_300_000

    /// `files`: on the server, which has the folders `/src` and `/dst`. Fails if the connection is taken for lost.
    private func with(_ files: [String: Data], cuts: [Cut], refusals: StoringFTPServer.Refusals = .init(), staysConnected: Bool = true,
                      _ body: (Place) async throws -> Void) async throws {
        let server = try StoringFTPServer(files: files, folders: ["/src", "/dst"], cuts: cuts, refusals: refusals)
        let mac = FileManager.default.temporaryDirectory.appending(path: "hostdeck-ftp-cut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        let connection = try await FTPConnection.open(
            server: Server(proto: .ftp, host: "127.0.0.1", port: server.port, user: "u"), password: "p",
            certificates: CertificateTrustStore(file: mac.appending(path: "none.json")), decide: { _, _ in true })
        let isLost = Mutex(false)
        connection.setOnDisconnect { isLost.withLock { $0 = true } }
        let manager = TransferManager(fileSystem: { () async throws(RemoteError) in try await connection.transferFileSystem() },
                                      local: RealLocalFileSystem())
        let slept = Mutex<[Duration]>([])
        manager.timing.sleep = { pause in slept.withLock { $0.append(pause) } }
        manager.askConflict = { _ in (.replace, false) }
        var failure: Error?
        do {
            try await body(Place(server: server, manager: manager, fs: try await connection.fileSystem(), mac: mac,
                                 pauses: { slept.withLock { $0 } }))
        } catch {
            failure = error
        }
        if staysConnected { #expect(!isLost.withLock { $0 }) }
        await connection.close()
        server.stop()
        try? FileManager.default.removeItem(at: mac)
        if let failure { throw failure }
    }

    private func upload(_ place: Place, _ names: [String] = ["f"], _ data: Data = content) async throws -> TransferJob {
        let files = names.map { place.mac.appending(path: $0) }
        for file in files { try data.write(to: file) }
        let job = place.manager.upload(files, to: "/dst")
        await job.waitUntilDone()
        return job
    }

    private func download(_ place: Place) async throws -> TransferJob {
        let job = place.manager.download(try await place.fs.list("/src"), to: place.mac)
        await job.waitUntilDone()
        return job
    }

    private func names(_ mac: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: mac.path(percentEncoded: false)).sorted()
    }

    // MARK: Pastes

    @Test(arguments: [
        (Cut(path: "/src/a", after: half, reply: "426 Transfer aborted"), "Transfer aborted"),
        (Cut(path: "/src/a", after: half, ending: .close, reply: "426 Transfer aborted"), "Transfer aborted"),
        (Cut(path: "/src/a", after: half, reply: "226 Done"), "cut off"),
        (Cut(path: "/src/a", after: half, ending: .close, reply: "226 Done"), "cut off"),
        (Cut(path: "/src/a", reply: "425 Try later", isRefused: true), "Try later"),
    ])
    func aPasteGoesOnWithTheNextFile(cut: Cut, words: String) async throws {
        try await with(["/src/a": Self.content, "/src/b": Self.content], cuts: [cut]) { place in
            let items = try await place.fs.list("/src").sorted { $0.name < $1.name }
            let job = place.manager.paste(items, to: "/dst", move: false, via: nil)
            await job.waitUntilDone()
            #expect(job.failures.map(\.name) == ["a"])
            #expect(job.failures.first?.message.contains(words) == true, "\(job.failures)")
            // The unfinished copy is removed after the job has ended.
            let deadline = ContinuousClock.now + .seconds(20)
            while place.server.files.count > 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(place.server.files == ["/src/a": Self.content, "/src/b": Self.content, "/dst/b": Self.content])
        }
    }

    // MARK: Going on

    /// `half`: in the middle of the file; nil: after its last byte.
    @Test(arguments: [half, nil], [false, true])
    func anUploadGoesOn(after: Int?, replaces: Bool) async throws {
        for ending in [Cut.Ending.reset, .close] {
            let cut = Cut(path: "/dst/f", after: after, ending: ending, reply: "426 Transfer aborted")
            try await with(replaces ? ["/dst/f": Data("old".utf8)] : [:], cuts: [cut]) { place in
                let job = try await upload(place)
                #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
                #expect(place.server.files == ["/dst/f": Self.content])
                #expect(place.server.count("STOR") == 1)
                #expect(place.server.count("APPE") == (after == nil ? 0 : 1))
            }
        }
    }

    /// Whatever the server says about the end: what was sent did not all go through.
    @Test func aWriteThatFailsIsNotComplete() async throws {
        let cut = Cut(path: "/dst/f", after: Self.half, reply: "226 Done")
        try await with([:], cuts: [cut]) { place in
            let writer = try await place.fs.openWrite("/dst/f", mode: .createNew, permissions: nil)
            await #expect(throws: RemoteError.dataConnectionFailed(reply: nil)) { () async throws in
                while true { try await writer.write(Self.content) }
            }
            await #expect(throws: RemoteError.dataConnectionFailed(reply: nil)) { try await writer.close() }
            #expect(try await place.fs.stat("/dst/f").size == UInt64(Self.half))
        }
    }

    @Test(arguments: [half, nil], ["426 Transfer aborted", "425 No connection"])
    func aDownloadGoesOn(after: Int?, reply: String) async throws {
        let cut = Cut(path: "/src/f", after: after, ending: .close, reply: reply)
        try await with(["/src/f": Self.content], cuts: [cut]) { place in
            let job = try await download(place)
            #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
            #expect(try Data(contentsOf: place.mac.appending(path: "f")) == Self.content)
            #expect(try names(place.mac) == ["f"])
            // Not from its start again.
            #expect(place.server.count("RETR") == 2 && place.server.count("REST") == 1)
        }
    }

    // MARK: A shortened file with a proper end

    /// Something on the way ends the data early, and the server knows nothing of that.
    @Test(arguments: [3000, 2_500_000]) func aShortenedDownloadIsNotDone(size: Int) async throws {
        let content = Self.content.prefix(size), cut = Cut(path: "/src/f", after: size / 3, ending: .close, reply: "226 Done")
        try await with(["/src/f": content], cuts: [cut]) { place in
            let job = try await download(place)
            #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
            #expect(try Data(contentsOf: place.mac.appending(path: "f")) == content)
            #expect(place.server.count("RETR") == 2)
        }
        var lasting = cut
        lasting.isLasting = true
        lasting.after = min(size / 3, 40_000)  // less than what is compared before going on
        try await with(["/src/f": content], cuts: [lasting]) { place in
            let job = try await download(place)
            #expect(job.failures.map(\.name) == ["f"])
            #expect(job.transferredFiles == 0)
            #expect(try names(place.mac).isEmpty)
            #expect(place.server.count("RETR") <= 5)
        }
    }

    /// The editor and Quick Look read so.
    @Test(arguments: [0, 500]) func aReaderFailsAtAnEarlyEnd(offset: UInt64) async throws {
        let cut = Cut(path: "/src/f", after: 1000, ending: .close, reply: "226 Done")
        try await with(["/src/f": Self.content.prefix(3000)], cuts: [cut]) { place in
            for isCut in [true, false] {
                let reader = try await place.fs.openRead("/src/f", from: offset)
                var data = Data(), failure: RemoteError?
                do throws(RemoteError) {
                    while true {
                        let piece = try await reader.read(maxLength: 700)
                        if piece.isEmpty { break }
                        data.append(piece)
                    }
                } catch {
                    failure = error
                }
                await reader.close()
                #expect(failure == (isCut ? .dataConnectionFailed(reply: nil) : nil))
                #expect(data.count == (isCut ? 1000 : 3000 - Int(offset)))
            }
        }
    }

    /// The server gives no size, 0 (a file of the system) or one that the file has outgrown.
    @Test(arguments: [nil, 0, 1000]) func aWholeFileOfAnotherSizeIsDone(said: Int?) async throws {
        let content = Self.content.prefix(3000)
        try await with(["/src/f": content], cuts: [], refusals: .init(sizes: ["/src/f": said])) { place in
            let job = place.manager.download([RemoteItem(path: "/src/f", name: "f", kind: .file)], to: place.mac)
            await job.waitUntilDone()
            #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
            let stored = try Data(contentsOf: place.mac.appending(path: "f"))
            #expect(stored == content)
            #expect(place.server.count("RETR") == 1)
        }
    }

    /// Whether the rest is missing or never was there cannot be told, so the file fails, and soon.
    @Test(arguments: [3000, 2_500_000]) func aFileShorterThanItsSizeFails(said: Int) async throws {
        try await with(["/src/f": Self.content.prefix(said / 2)], cuts: [], refusals: .init(sizes: ["/src/f": said])) { place in
            let job = try await download(place)
            #expect(job.failures.map(\.name) == ["f"])
            #expect(try names(place.mac).isEmpty)
            #expect(place.server.count("RETR") <= 5)
        }
    }

    /// A log file is emptied while it is read.
    @Test func aFileThatShrinksIsReadAgain() async throws {
        let new = Self.content.suffix(1_200_000)
        let cut = Cut(path: "/src/f", after: 1_500_000, ending: .close, reply: "226 Done", change: { _ in Data(new) })
        try await with(["/src/f": Self.content], cuts: [cut]) { place in
            let job = try await download(place)
            #expect(job.state == .finished && job.failures.isEmpty, "\(job.failures)")
            #expect(try Data(contentsOf: place.mac.appending(path: "f")) == new)
            #expect(job.notice == "Started over: the file on the server changed")
        }
    }

    /// And again every time.
    @Test func aFileThatAlwaysShrinksIsGivenUp() async throws {
        let cut = Cut(path: "/src/f", after: 1_500_000, ending: .close, reply: "226 Done", isLasting: true,
                      change: { Self.content.prefix($0.count == 2_000_000 ? 2_100_000 : 2_000_000) })
        try await with(["/src/f": Self.content], cuts: [cut]) { place in
            let job = try await download(place)
            #expect(job.failures.map(\.name) == ["f"])
            #expect(try names(place.mac).isEmpty)
            #expect(place.server.count("RETR") <= 5)
        }
    }

    // MARK: No end to it

    private nonisolated static let noData = [
        Cut(path: "", reply: "425 Cannot open data connection", isRefused: true, isLasting: true),
        Cut(path: "", after: 0, reply: "425 Cannot open data connection", isLasting: true),
        Cut(path: "", after: 0, ending: .close, reply: "426 Cannot open data connection", isLasting: true),
    ]

    @Test(arguments: noData, [false, true])
    func anUploadGivesUp(cut: Cut, replaces: Bool) async throws {
        var cut = cut
        cut.path = "/dst/f"
        try await with(replaces ? ["/dst/f": Data("old".utf8)] : [:], cuts: [cut]) { place in
            let job = try await upload(place)
            #expect(job.failures.map(\.name) == ["f"])
            let message = job.failures.first?.message ?? ""
            // Refused every time, the old file may be whole.
            #expect(message == (replaces && !cut.isRefused ? Self.partly : "") + Self.words)
            if cut.isRefused { #expect(place.server.files["/dst/f"] == (replaces ? Data("old".utf8) : nil)) }
            #expect(place.server.count("STOR") <= 5)
            if !replaces { #expect(place.server.files.isEmpty) }
        }
    }

    @Test(arguments: noData) func aDownloadGivesUp(cut: Cut) async throws {
        var cut = cut
        cut.path = "/src/f"
        try await with(["/src/f": Self.content], cuts: [cut]) { place in
            let job = try await download(place)
            #expect(job.failures.map(\.name) == ["f"])
            #expect(job.failures.first?.message.contains("Cannot open data connection") == true, "\(job.failures)")
            #expect(place.server.count("RETR") == 4)
            #expect(place.pauses() == [.seconds(2), .seconds(10), .seconds(30)])
            #expect(try names(place.mac).isEmpty)
        }
    }

    /// Each file has all its attempts, whatever became of the one before.
    @Test func aFileGoesOnAfterAnotherGaveUp() async throws {
        let cuts = [
            Cut(path: "/dst/a", reply: "425 Cannot open data connection", isRefused: true, isLasting: true),
            Cut(path: "/dst/big", after: Self.half, reply: "426 Transfer aborted"),
            Cut(path: "/dst/big", reply: "425 Cannot open data connection", isRefused: true),
        ]
        try await with([:], cuts: cuts) { place in
            place.manager.maxParallelFiles = 1
            let job = try await upload(place, ["a", "big"])
            #expect(job.failures.map(\.name) == ["a"], "\(job.failures)")
            #expect(place.server.files == ["/dst/big": Self.content])
            #expect(place.server.received.filter { $0 == "STOR /dst/big" }.count == 1)
            #expect(place.pauses().filter { $0 > .seconds(1) } == [.seconds(2), .seconds(10), .seconds(30), .seconds(2)])
        }
    }

    // MARK: What is said about a file that stays

    private nonisolated static let partly = "The file on the server was written partially: /dst/f. "
    private nonisolated static let words = "The connection for transferring the file failed: Cannot open data connection"

    /// The part of a new file cannot be removed, or not be told from somebody else's.
    @Test(arguments: [(0, StoringFTPServer.Refusals(deleting: true)), (1000, StoringFTPServer.Refusals(reading: true))])
    func aPartThatStaysIsReportedWithItsReason(after: Int, refusals: StoringFTPServer.Refusals) async throws {
        let cut = Cut(path: "/dst/f", after: after, reply: "426 Cannot open data connection", isLasting: true)
        try await with([:], cuts: [cut], refusals: refusals) { place in
            let job = try await upload(place, ["f"], Self.content.prefix(5000))
            #expect(job.failures.map(\.message) == [Self.partly + Self.words])
            #expect(place.server.files == ["/dst/f": Self.content.prefix(after)])
        }
    }

    /// Every time the server empties the file before it says that there is no data connection.
    @Test func aReplacedFileThatWasEmptiedIsReportedAsSuch() async throws {
        let cut = Cut(path: "/dst/f", reply: "425 Cannot open data connection", isRefused: true, isLasting: true, change: { _ in Data() })
        try await with(["/dst/f": Data("old".utf8)], cuts: [cut]) { place in
            let job = try await upload(place)
            #expect(job.failures.map(\.message) == [Self.partly + Self.words])
            #expect(place.server.files["/dst/f"] == Data())
        }
        // It had nothing in it before either.
        try await with(["/dst/f": Data()], cuts: [cut]) { place in
            let job = try await upload(place)
            #expect(job.failures.map(\.message) == [Self.words])
        }
    }

    /// The connection to the server is lost while the file that was never opened is looked for.
    @Test func aFileThatWasNeverOpenedIsReportedAllTheSame() async throws {
        let cut = Cut(path: "/dst/f", reply: "425 Cannot open data connection", isRefused: true, isLasting: true)
        try await with([:], cuts: [cut], refusals: StoringFTPServer.Refusals(commandsAfterStores: 4), staysConnected: false) { place in
            let job = try await upload(place)
            #expect(job.failures.map(\.message) == [Self.words])
            #expect(place.server.count("STOR") == 4)
        }
    }

    // MARK: The editor

    /// What a save sees: an error of the file, and the next save goes through.
    @Test func aSaveFailsForItsFileOnly() async throws {
        let cut = Cut(path: "/dst/f", reply: "426 Transfer aborted")
        try await with(["/dst/f": Data("old".utf8)], cuts: [cut]) { place in
            for isCut in [true, false] {
                let writer = try await place.fs.openWrite("/dst/f", mode: .overwrite, permissions: nil)
                try await writer.write(Data("new".utf8))
                do throws(RemoteError) {
                    try await writer.close()
                    #expect(!isCut)
                } catch {
                    #expect(isCut && error != .connectionLost && error.userMessage.contains("Transfer aborted"), "\(error)")
                }
            }
            #expect(place.server.files == ["/dst/f": Data("new".utf8)])
        }
    }
}
