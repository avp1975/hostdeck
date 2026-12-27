@testable import Citadel
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

/// An SFTP server in the test process. Every path is one regular file of `size` bytes, or one of the
/// `folders`; what is written is counted and dropped. Its READ and WRITE answers can be held back. After `keep` it has the
/// files of one folder instead, of which it knows sizes and dates.
final class MemorySFTPServer: SFTPDelegate {
    struct Refused: Error {}
    enum Answers { case flowing, held, failing }

    static let byte: UInt8 = 0x5A
    let size: Int
    private let folder = Mutex<KeptFolder?>(nil)

    struct Kept: Equatable { var size: Int, modified: Date }
    private struct KeptFolder {
        var path: String
        var files: [String: Kept] = [:]
        var requests: [String] = []
        var onRequest: (@Sendable (String) -> Void)?
        var realPaths: [String: String] = [:]
        var refusesToRemove = false
    }

    func keep(folder path: String) { folder.withLock { $0 = KeptFolder(path: path) } }
    /// `path` in the folder; nil: there is none.
    subscript(path: String) -> Kept? {
        get { folder.withLock { $0?.files[path] } }
        set { folder.withLock { $0?.files[path] = newValue } }
    }
    /// The file is there with `size` bytes or more.
    private func grow(_ path: String, to size: Int) {
        folder.withLock {
            guard let file = $0?.files[path] else { return }
            $0?.files[path] = Kept(size: max(file.size, size), modified: Date())
        }
    }
    var refusesToRemove: Bool {
        get { folder.withLock { $0?.refusesToRemove ?? false } }
        set { folder.withLock { $0?.refusesToRemove = newValue } }
    }
    /// `path` leads to `target`. The home folder is `.`.
    func link(_ path: String, to target: String) { folder.withLock { $0?.realPaths[path] = target } }
    /// What was asked of the folder, such as `stat /f`; `list`, `open` and `remove` are the others.
    var folderRequests: [String] { folder.withLock { $0?.requests ?? [] } }
    /// Called with each before it is answered.
    func onRequest(_ body: @escaping @Sendable (String) -> Void) { folder.withLock { $0?.onRequest = body } }

    /// false: no folder is kept.
    private func note(_ request: String, _ path: String) -> Bool {
        guard let body = folder.withLock({ folder -> (@Sendable (String) -> Void)?? in
            folder?.requests.append("\(request) \(path)")
            return folder.map(\.onRequest)
        }) else { return false }
        body?("\(request) \(path)")
        return true
    }

    private static func attributes(_ file: Kept) -> SFTPFileAttributes {
        var attributes = SFTPFileAttributes.none
        attributes.size = UInt64(file.size)
        attributes.permissions = 0o100644
        attributes.accessModificationTime = .init(accessTime: file.modified, modificationTime: file.modified)
        return attributes
    }

    private struct Listing: SFTPDirectoryHandle {
        let files: [SFTPFileListing]
        func listFiles(context: SSHContext) async throws -> [SFTPFileListing] { files }
    }

    /// What the folders list. Without any there is only the file, which cannot be removed.
    private let folders: [String: [SFTPPathComponent]]
    private let removals = Mutex<[String]>([])
    private let answers = Mutex(Answers.flowing)
    private let written = Mutex(0)
    private let opened = Mutex<[String]>([])
    private let offsets = Mutex<[[UInt64]]>([])
    private let requests = Mutex(Requests())
    private let listener = Mutex<Channel?>(nil)
    private let setstat = Mutex((dates: [Date](), answer: SFTPStatusCode.permissionDenied))
    private let refusals = Mutex((writes: Set<UInt64>(), close: false))

    /// READ and WRITE requests that arrived, over all channels.
    private struct Requests {
        var unanswered = 0
        var limit: (@Sendable () -> Int)?
        /// The highest limit seen so far: a request may still be on its way when the limit shrinks.
        var highestLimit = 0
        var excess = 0
    }

    init(size: Int, folders: [String: [SFTPPathComponent]] = [:]) {
        self.size = size
        self.folders = folders
    }

    /// Paths of the files and folders that were removed, in order.
    var removed: [String] { removals.withLock { $0 } }

    /// The files that were asked for, by path.
    var openedPaths: [String] { opened.withLock { $0 } }
    var bytesWritten: Int { written.withLock { $0 } }
    /// Where the WRITE requests go, in the order they came, for every opened file.
    var writeOffsets: [[UInt64]] { offsets.withLock { $0 } }
    /// READ and WRITE requests received and not yet answered.
    var unanswered: Int { requests.withLock { $0.unanswered } }
    /// The most unanswered requests above the limit given to `watch`.
    var excess: Int { requests.withLock { $0.excess } }
    func watch(limit: @escaping @Sendable () -> Int) { requests.withLock { $0.limit = limit } }

    /// `failing` ends the SFTP channel at the next READ or WRITE, also one that was held.
    func set(_ answers: Answers) { self.answers.withLock { $0 = answers } }

    /// WRITE requests at these offsets are answered with a failure; the others go on.
    func refuse(writesAt offsets: Set<UInt64>) { refusals.withLock { $0.writes = offsets } }
    /// CLOSE requests are answered with a failure.
    func refuseClose() { refusals.withLock { $0.close = true } }

    /// The dates that SETSTAT requests came with, and the answer to them.
    var datesSet: [Date] { setstat.withLock { $0.dates } }
    func answerSetstat(_ status: SFTPStatusCode) { setstat.withLock { $0.answer = status } }

    /// Starts listening and returns the port.
    func start() async throws -> Int {
        // Like Citadel's `SSHServer.host`, with a counter in front of every channel.
        let delegate = CitadelServerDelegate()
        delegate.sftp = self
        let hostKey = UncheckedBox(NIOSSHPrivateKey(ed25519Key: .init()))
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { connection in
                connection.eventLoop.makeCompletedFuture {
                    let configuration = SSHServerConfiguration(
                        hostKeys: [hostKey.value], userAuthDelegate: AcceptAnyone(), globalRequestDelegate: delegate)
                    try connection.pipeline.syncOperations.addHandlers(
                        NIOSSHHandler(role: .server(configuration), allocator: connection.allocator) { channel, type in
                            delegate.initializeSshChildChannel(channel, type, username: "u").flatMapThrowing {
                                try channel.pipeline.syncOperations.addHandler(Counter(server: self), position: .first)
                            }
                        },
                        CloseOnError())
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        self.listener.withLock { $0 = listener }
        return listener.localAddress!.port!
    }

    func stop() async {
        set(.failing)
        try? await listener.withLock { $0 }?.close()
    }

    private final class CloseOnError: ChannelInboundHandler {
        typealias InboundIn = Any
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
    }

    /// Counts the requests as they arrive: Citadel handles them one after another, so the file
    /// sees only the first of those that wait.
    private final class Counter: ChannelDuplexHandler {
        typealias InboundIn = SSHChannelData
        typealias OutboundIn = SSHChannelData

        /// Cuts one direction of the channel into packets: length, type, request id, the rest.
        private struct Packets {
            private var buffer = ByteBuffer()

            mutating func add(_ data: SSHChannelData) -> [(type: UInt8, id: UInt32)] {
                guard case .channel = data.type, case .byteBuffer(var bytes) = data.data else { return [] }
                buffer.writeBuffer(&bytes)
                var packets: [(type: UInt8, id: UInt32)] = []
                while var packet = buffer.readLengthPrefixedSlice(as: UInt32.self) {
                    if let type = packet.readInteger(as: UInt8.self), let id = packet.readInteger(as: UInt32.self) {
                        packets.append((type, id))
                    }
                }
                buffer.discardReadBytes()
                return packets
            }
        }

        private static let read: UInt8 = 5, write: UInt8 = 6
        private let server: MemorySFTPServer
        private var received = Packets(), sent = Packets()
        private var unanswered: Set<UInt32> = []

        init(server: MemorySFTPServer) { self.server = server }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            for packet in received.add(unwrapInboundIn(data)) where [Self.read, Self.write].contains(packet.type) {
                unanswered.insert(packet.id)
                server.requests.withLock { requests in
                    requests.unanswered += 1
                    guard let limit = requests.limit else { return }
                    requests.highestLimit = max(requests.highestLimit, limit())
                    requests.excess = max(requests.excess, requests.unanswered - requests.highestLimit)
                }
            }
            context.fireChannelRead(data)
        }

        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            // Before it is sent: the client may ask for more as soon as it has the answer.
            for packet in sent.add(unwrapOutboundIn(data)) where unanswered.remove(packet.id) != nil {
                server.requests.withLock { $0.unanswered -= 1 }
            }
            context.write(data, promise: promise)
        }
    }

    private func answer() async throws {
        while true {
            switch answers.withLock({ $0 }) {
            case .flowing: return
            case .failing: throw Refused()
            case .held: try await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    private struct File: SFTPFileHandle {
        let server: MemorySFTPServer
        let path: String
        let number: Int

        init(server: MemorySFTPServer, path: String) {
            self.server = server
            self.path = path
            number = server.offsets.withLock { offsets in
                offsets.append([])
                return offsets.count - 1
            }
        }

        func read(at offset: UInt64, length: UInt32) async throws -> ByteBuffer {
            try await server.answer()
            return ByteBuffer(repeating: MemorySFTPServer.byte, count: max(0, min(Int(length), server.size - Int(offset))))
        }

        func write(_ data: ByteBuffer, atOffset offset: UInt64) async throws -> SFTPStatusCode {
            server.offsets.withLock { $0[number].append(offset) }
            try await server.answer()
            if server.refusals.withLock({ $0.writes.contains(offset) }) { return .failure }
            server.written.withLock { $0 += data.readableBytes }
            server.grow(path, to: Int(offset) + data.readableBytes)
            return .ok
        }

        func close() async throws -> SFTPStatusCode { server.refusals.withLock { $0.close } ? .failure : .ok }
        func readFileAttributes() async throws -> SFTPFileAttributes { server.attributes }
        func setFileAttributes(to attributes: SFTPFileAttributes) async throws {}
    }

    private struct Folder: SFTPDirectoryHandle {
        let entries: [SFTPPathComponent]
        func listFiles(context: SSHContext) async throws -> [SFTPFileListing] { [SFTPFileListing(path: entries)] }
    }

    private func remove(_ path: String) -> SFTPStatusCode {
        guard !folders.isEmpty else { return .permissionDenied }
        removals.withLock { $0.append(path) }
        return .ok
    }

    private final class AcceptAnyone: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods = NIOSSHAvailableUserAuthenticationMethods.password
        func requestReceived(request: NIOSSHUserAuthenticationRequest,
                             responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            responsePromise.succeed(.success)
        }
    }

    // MARK: SFTPDelegate

    private var attributes: SFTPFileAttributes {
        var attributes = SFTPFileAttributes.none
        attributes.size = UInt64(size)
        attributes.permissions = 0o100644
        return attributes
    }

    func fileAttributes(atPath path: String, context: SSHContext) async throws -> SFTPFileAttributes {
        guard note("stat", path) else { return attributes }
        guard let file = self[path] else { throw Refused() }
        return Self.attributes(file)
    }
    func openFile(_ filePath: String, withAttributes: SFTPFileAttributes, flags: SFTPOpenFileFlags,
                  context: SSHContext) async throws -> SFTPFileHandle {
        opened.withLock { $0.append(filePath) }
        if note("open", filePath) { self[filePath] = Kept(size: 0, modified: Date()) }
        return File(server: self, path: filePath)
    }
    func realPath(for canonicalUrl: String, context: SSHContext) async throws -> [SFTPPathComponent] {
        guard !folders.isEmpty || folder.withLock({ $0 != nil }) else { throw Refused() }
        let canonicalUrl = folder.withLock { $0?.realPaths[canonicalUrl] } ?? canonicalUrl
        return [SFTPPathComponent(filename: canonicalUrl, longname: canonicalUrl, attributes: .none)]
    }
    func openDirectory(atPath path: String, context: SSHContext) async throws -> SFTPDirectoryHandle {
        if let entries = folders[path] { return Folder(entries: entries) }
        guard note("list", path) else { throw Refused() }
        return Listing(files: folder.withLock { $0?.files ?? [:] }.map { path, file in
            let name = String(path.split(separator: "/").last ?? "")
            return SFTPFileListing(path: [SFTPPathComponent(filename: name, longname: name, attributes: Self.attributes(file))])
        })
    }
    func readSymlink(atPath path: String, context: SSHContext) async throws -> [SFTPPathComponent] { throw Refused() }
    func removeFile(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
        guard note("remove", filePath) else { return remove(filePath) }
        if refusesToRemove { return .permissionDenied }
        return folder.withLock { $0?.files.removeValue(forKey: filePath) } == nil ? .noSuchFile : .ok
    }
    func createDirectory(_ filePath: String, withAttributes: SFTPFileAttributes,
                         context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func removeDirectory(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode { remove(filePath) }
    func setFileAttributes(to attributes: SFTPFileAttributes, atPath path: String,
                           context: SSHContext) async throws -> SFTPStatusCode {
        setstat.withLock {
            if let date = attributes.accessModificationTime?.modificationTime {
                $0.dates.append(date)
                self[path]?.modified = date
            }
            return $0.answer
        }
    }
    func addSymlink(linkPath: String, targetPath: String,
                    context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func rename(oldPath: String, newPath: String, flags: UInt32,
                context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
}
