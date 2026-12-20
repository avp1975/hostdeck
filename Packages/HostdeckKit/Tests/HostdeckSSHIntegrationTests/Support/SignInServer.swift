import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

/// An SSH server in the test process for the sign-in alone: every request gets the answer a
/// closure gives, and nothing can be opened once signed in. NIOSSH's server side refuses
/// keyboard-interactive by itself, so this one asks for passwords.
final class SignInServer: Sendable {
    enum Request: Equatable {
        case none, password(String), key
    }

    enum Reply {
        case accept
        case refuse
        /// Accepted as one step; a password is wanted next.
        case alsoPassword
        case hangUp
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

    static func start(_ reply: @escaping @Sendable (Request) -> Reply) async throws -> SignInServer {
        let hostKey = UncheckedBox(NIOSSHPrivateKey(ed25519Key: .init()))
        let connections = Connections()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                connections.channels.withLock { $0.append(channel) }
                return channel.eventLoop.makeCompletedFuture {
                    let configuration = SSHServerConfiguration(
                        hostKeys: [hostKey.value], userAuthDelegate: Authentication(channel: channel, reply: reply))
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSHHandler(role: .server(configuration), allocator: channel.allocator,
                                      inboundChildChannelInitializer: nil))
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

    private final class Connections: Sendable {
        let channels = Mutex<[Channel]>([])
    }

    private final class Authentication: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = [.password, .publicKey]
        private let channel: Channel
        private let reply: @Sendable (Request) -> Reply

        init(channel: Channel, reply: @escaping @Sendable (Request) -> Reply) {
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
            case .hangUp:
                channel.closeFuture.whenComplete { _ in responsePromise.succeed(.failure) }
                channel.close(promise: nil)
            case .silence:
                channel.closeFuture.whenComplete { _ in responsePromise.succeed(.failure) }
            }
        }
    }
}
