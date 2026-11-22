import NIOCore
import NIOPosix

/// Listens on 127.0.0.1 on an ephemeral port, accepts connections and never writes a byte.
/// Used to check that `SSHConnection.open` times out when the server stays silent.
final class SilentTCPServer: Sendable {
    private let channel: Channel
    let port: Int

    private init(channel: Channel, port: Int) {
        self.channel = channel
        self.port = port
    }

    static func start() async throws -> SilentTCPServer {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            // Accepted connections get no handlers: inbound bytes are dropped, nothing is ever written.
            .childChannelInitializer { channel in channel.eventLoop.makeSucceededVoidFuture() }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close()
            throw ChannelError.unknownLocalAddress
        }
        return SilentTCPServer(channel: channel, port: port)
    }

    func stop() async {
        try? await channel.close()
    }
}
