import Citadel
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

/// An SFTP server in the test process. Every path is one regular file of `size` bytes; what is
/// written is counted and dropped. Its READ and WRITE answers can be held back.
final class MemorySFTPServer: SFTPDelegate {
    struct Refused: Error {}
    enum Answers { case flowing, held, failing }

    static let byte: UInt8 = 0x5A
    let size: Int
    private let answers = Mutex(Answers.flowing)
    private let written = Mutex(0)
    private let server = Mutex<Box?>(nil)

    private struct Box: @unchecked Sendable { let server: SSHServer }

    init(size: Int) { self.size = size }

    var bytesWritten: Int { written.withLock { $0 } }
    /// `failing` ends the SFTP channel at the next READ or WRITE, also one that was held.
    func set(_ answers: Answers) { self.answers.withLock { $0 = answers } }

    /// Starts listening and returns the port.
    func start() async throws -> Int {
        // Citadel does not tell which port it got, so a free one is looked up first.
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = probe.localAddress!.port!
        try await probe.close()
        let started = try await SSHServer.host(
            host: "127.0.0.1", port: port, hostKeys: [NIOSSHPrivateKey(ed25519Key: .init())],
            authenticationDelegate: AcceptAnyone(), group: .singleton)
        started.enableSFTP(withDelegate: self)
        let box = Box(server: started)
        server.withLock { $0 = box }
        return port
    }

    func stop() async {
        set(.failing)
        let box = server.withLock { $0 }
        try? await box?.server.close()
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

        func read(at offset: UInt64, length: UInt32) async throws -> ByteBuffer {
            try await server.answer()
            return ByteBuffer(repeating: MemorySFTPServer.byte, count: max(0, min(Int(length), server.size - Int(offset))))
        }

        func write(_ data: ByteBuffer, atOffset offset: UInt64) async throws -> SFTPStatusCode {
            try await server.answer()
            server.written.withLock { $0 += data.readableBytes }
            return .ok
        }

        func close() async throws -> SFTPStatusCode { .ok }
        func readFileAttributes() async throws -> SFTPFileAttributes { server.attributes }
        func setFileAttributes(to attributes: SFTPFileAttributes) async throws {}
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

    func fileAttributes(atPath path: String, context: SSHContext) async throws -> SFTPFileAttributes { attributes }
    func openFile(_ filePath: String, withAttributes: SFTPFileAttributes, flags: SFTPOpenFileFlags,
                  context: SSHContext) async throws -> SFTPFileHandle { File(server: self) }
    func realPath(for canonicalUrl: String, context: SSHContext) async throws -> [SFTPPathComponent] { throw Refused() }
    func openDirectory(atPath path: String, context: SSHContext) async throws -> SFTPDirectoryHandle { throw Refused() }
    func readSymlink(atPath path: String, context: SSHContext) async throws -> [SFTPPathComponent] { throw Refused() }
    func removeFile(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func createDirectory(_ filePath: String, withAttributes: SFTPFileAttributes,
                         context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func removeDirectory(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func setFileAttributes(to attributes: SFTPFileAttributes, atPath path: String,
                           context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func addSymlink(linkPath: String, targetPath: String,
                    context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
    func rename(oldPath: String, newPath: String, flags: UInt32,
                context: SSHContext) async throws -> SFTPStatusCode { .permissionDenied }
}
