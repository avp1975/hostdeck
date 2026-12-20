import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

/// An SSH server in the test process for the sign-in: every request gets the answer a closure
/// gives. NIOSSH's server side refuses keyboard-interactive by itself, so this one asks for
/// passwords. Once signed in it only forwards (`direct-tcpip`), so it can be a jump server.
final class SignInServer: Sendable {
    enum Request: Equatable {
        case none, password(String), key
    }

    enum Reply {
        case accept
        case refuse
        /// Accepted as one step; a password is wanted next.
        case alsoPassword
        /// The same with a key.
        case alsoKey
        case hangUp
        case refuseAndHangUp
        /// No answer at all.
        case silence
    }

    let port: Int
    private let listener: Channel
    private let connections: Connections

    private init(listener: Channel, port: Int, connections: Connections) {
        self.listener = listener
        self.port = port
        self.connections = connections
    }

    /// `refusingQuestions`: keyboard-interactive is on the list too, though nothing stands behind it.
    static func start(refusingQuestions: Bool = false,
                      _ reply: @escaping @Sendable (Request) -> Reply) async throws -> SignInServer {
        let hostKey = UncheckedBox(NIOSSHPrivateKey(ed25519Key: .init()))
        let connections = Connections()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                connections.channels.withLock { $0.append(channel) }
                return channel.eventLoop.makeCompletedFuture {
                    let configuration = SSHServerConfiguration(
                        hostKeys: [hostKey.value], userAuthDelegate: Authentication(
                            channel: channel, methods: refusingQuestions ? [.password, .publicKey, .keyboardInteractive]
                                : [.password, .publicKey], reply: reply))
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSHHandler(role: .server(configuration), allocator: channel.allocator,
                                      inboundChildChannelInitializer: Tunnel.open))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        guard let port = listener.localAddress?.port else { throw ChannelError.unknownLocalAddress }
        return SignInServer(listener: listener, port: port, connections: connections)
    }

    /// Closes every connection, as a server that lost its patience.
    func hangUp() {
        for channel in connections.channels.withLock({ $0 }) { channel.close(promise: nil) }
    }

    func stop() async {
        hangUp()
        try? await listener.close()
    }

    /// One forwarded connection. Like OpenSSH, it sends only the end of input when the target
    /// closes, and leaves the channel open.
    private enum Tunnel {
        struct NotForwarding: Error {}

        static func open(_ channel: Channel, _ type: SSHChannelType) -> EventLoopFuture<Void> {
            guard case .directTCPIP(let target) = type else { return channel.eventLoop.makeFailedFuture(NotForwarding()) }
            return channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                ClientBootstrap(group: channel.eventLoop)
                    // Until the channel is open.
                    .channelOption(ChannelOptions.autoRead, value: false)
                    .channelInitializer { $0.pipeline.addHandler(FromTarget(channel: channel)) }
                    .connect(host: target.targetHost, port: target.targetPort)
            }.flatMap { socket in channel.pipeline.addHandler(ToTarget(socket: socket)) }
        }

        private final class FromTarget: ChannelInboundHandler, Sendable {
            typealias InboundIn = ByteBuffer
            private let channel: Channel
            init(channel: Channel) { self.channel = channel }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(unwrapInboundIn(data))), promise: nil)
            }

            func channelInactive(context: ChannelHandlerContext) { channel.close(mode: .output, promise: nil) }
        }

        private final class ToTarget: ChannelInboundHandler, Sendable {
            typealias InboundIn = SSHChannelData
            private let socket: Channel
            init(socket: Channel) { self.socket = socket }

            func channelActive(context: ChannelHandlerContext) {
                socket.setOption(ChannelOptions.autoRead, value: true).whenSuccess { [socket] in socket.read() }
            }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                guard case .byteBuffer(let bytes) = unwrapInboundIn(data).data else { return }
                socket.writeAndFlush(bytes, promise: nil)
            }

            func channelInactive(context: ChannelHandlerContext) { socket.close(promise: nil) }
        }
    }

    private final class Connections: Sendable {
        let channels = Mutex<[Channel]>([])
    }

    private final class Authentication: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods
        private let channel: Channel
        private let reply: @Sendable (Request) -> Reply

        init(channel: Channel, methods: NIOSSHAvailableUserAuthenticationMethods,
             reply: @escaping @Sendable (Request) -> Reply) {
            supportedAuthenticationMethods = methods
            self.channel = channel
            self.reply = reply
        }

        func requestReceived(request: NIOSSHUserAuthenticationRequest,
                             responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            let received: Request = switch request.request {
            case .password(let password): .password(password.password)
            case .publicKey: .key
            case .none, .hostBased: .none
            }
            switch reply(received) {
            case .accept: responsePromise.succeed(.success)
            case .refuse: responsePromise.succeed(.failure)
            case .alsoPassword: responsePromise.succeed(.partialSuccess(remainingMethods: .password))
            case .alsoKey: responsePromise.succeed(.partialSuccess(remainingMethods: .publicKey))
            case .hangUp:
                channel.closeFuture.whenComplete { _ in responsePromise.succeed(.failure) }
                channel.close(promise: nil)
            case .refuseAndHangUp:
                responsePromise.succeed(.failure)
                channel.eventLoop.execute { self.channel.close(promise: nil) }
            case .silence:
                channel.closeFuture.whenComplete { _ in responsePromise.succeed(.failure) }
            }
        }
    }
}
