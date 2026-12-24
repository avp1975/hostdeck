import Foundation
import NIOCore
import NIOPosix
import Synchronization

/// Listens on 127.0.0.1 on an ephemeral port and plays a script to every accepted connection:
/// - `start(reply:reset:)`: writes `reply`, then closes — normally (FIN) or, with `reset`, with a
///   TCP RST (SO_LINGER 0). For servers that are not what the client expects (an HTTP port) or
///   that drop the connection at once.
/// - `start(greeting:respond:)`: a line dialog (FTP-like). Writes `greeting`, then answers every
///   line it receives (CR/LF stripped, recorded in `received`) with `respond(line)`: `""` says
///   nothing, `nil` closes the connection.
public final class ScriptedTCPServer: Sendable {
    private let channel: Channel
    private let recorder: Recorder
    public let port: Int

    private init(channel: Channel, port: Int, recorder: Recorder) {
        self.channel = channel
        self.port = port
        self.recorder = recorder
    }

    /// Lines received so far, from all connections, in order.
    public var received: [String] { recorder.lines.withLock { $0 } }

    public static func start(reply: String, reset: Bool = false) async throws -> ScriptedTCPServer {
        try await start(reply: Data(reply.utf8), reset: reset)
    }

    /// For a reply that is not UTF-8.
    public static func start(reply: Data, reset: Bool = false) async throws -> ScriptedTCPServer {
        let bytes = Array(reply)
        return try await start { _ in ReplyAndClose(reply: bytes, reset: reset) }
    }

    public static func start(
        greeting: String, respond: @escaping @Sendable (String) -> String?
    ) async throws -> ScriptedTCPServer {
        try await start { recorder in LineDialog(greeting: greeting, respond: respond, recorder: recorder) }
    }

    private static func start(
        handler: @escaping @Sendable (Recorder) -> any ChannelInboundHandler & Sendable
    ) async throws -> ScriptedTCPServer {
        let recorder = Recorder()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(handler(recorder))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close()
            throw ChannelError.unknownLocalAddress
        }
        return ScriptedTCPServer(channel: channel, port: port, recorder: recorder)
    }

    public func stop() async {
        try? await channel.close()
    }
}

private final class Recorder: Sendable {
    let lines = Mutex<[String]>([])
}

private final class ReplyAndClose: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    let reply: [UInt8]
    let reset: Bool

    init(reply: [UInt8], reset: Bool) {
        self.reply = reply
        self.reset = reset
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        let reset = self.reset
        let written: EventLoopFuture<Void> = reply.isEmpty
            ? context.eventLoop.makeSucceededVoidFuture()
            : context.writeAndFlush(NIOAny(context.channel.allocator.buffer(bytes: reply)))
        written.flatMap { () -> EventLoopFuture<Void> in
            guard reset, let provider = channel as? SocketOptionProvider else {
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            return provider.setSoLinger(linger(l_onoff: 1, l_linger: 0))
        }.whenComplete { _ in channel.close(promise: nil) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {} // the client's banner is ignored
}

/// Used on its channel's event loop only.
private final class LineDialog: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    let greeting: String
    let respond: @Sendable (String) -> String?
    let recorder: Recorder
    private var pending: [UInt8] = []

    init(greeting: String, respond: @escaping @Sendable (String) -> String?, recorder: Recorder) {
        self.greeting = greeting
        self.respond = respond
        self.recorder = recorder
    }

    func channelActive(context: ChannelHandlerContext) {
        write(greeting, context: context)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        pending += buffer.readBytes(length: buffer.readableBytes) ?? []
        while let end = pending.firstIndex(of: 0x0A) {
            var line = Array(pending[..<end])
            pending.removeFirst(end + 1)
            if line.last == 0x0D { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            recorder.lines.withLock { $0.append(text) }
            guard let answer = respond(text) else {
                context.close(promise: nil)
                return
            }
            write(answer, context: context)
        }
    }

    private func write(_ text: String, context: ChannelHandlerContext) {
        guard !text.isEmpty else { return }
        context.writeAndFlush(NIOAny(context.channel.allocator.buffer(string: text)), promise: nil)
    }
}
