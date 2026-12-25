import NIOCore
import NIOPosix
import Synchronization

/// Carries connections to ports of 127.0.0.1 and can fail the way a network does: `cut` resets every connection and
/// each new one, `silence` lets nothing through any more while all connections stay open. `open` ends either.
///
/// Every server port gets a port of its own here, on 127.0.0.1 too (`port(for:)`). While silent, what a side still
/// sends, and its closing, is kept and delivered by `open`: like bytes that a network brings late.
public final class TCPRelay: Sendable {
    public enum Direction: Sendable { case up, down }
    public enum Outage: String, CaseIterable, Sendable { case cut, silence }

    private struct State {
        var outage: Outage?
        var planned: (outage: Outage, direction: Direction, at: Int)?
        var up = 0, down = 0
        var ports: [Int: Int] = [:]
        var listeners: [Channel] = []
        var sides: [ObjectIdentifier: RelaySide] = [:]
    }

    private let state = Mutex(State())

    private init() {}

    /// `ports`: the server's.
    public static func start(to ports: [Int]) async throws -> TCPRelay {
        let relay = TCPRelay()
        do {
            for port in ports { try await relay.listen(for: port) }
        } catch {
            await relay.stop()
            throw error
        }
        return relay
    }

    /// Where to reach the server's `port`; a port that is not relayed stays what it is.
    public func port(for port: Int) -> Int { state.withLock { $0.ports[port] ?? port } }

    /// Bytes that were passed on, over all connections.
    public func bytes(_ direction: Direction) -> Int { state.withLock { direction == .up ? $0.up : $0.down } }

    /// The outage begins as soon as `count` more bytes have gone in `direction`.
    public func plan(_ outage: Outage, after count: Int, _ direction: Direction) {
        state.withLock { $0.planned = (outage, direction, (direction == .up ? $0.up : $0.down) + count) }
    }

    /// Whether the planned outage has begun.
    public var isOut: Bool { state.withLock { $0.outage != nil } }

    public func open() {
        let sides = state.withLock { s in
            s.outage = nil
            return Array(s.sides.values)
        }
        for side in sides { side.resume() }
    }

    /// Resets the clients' connections to these server ports only; the server notices nothing at first.
    public func reset(_ ports: some Sequence<Int>) {
        let ports = Set(ports)
        let sides = state.withLock { Array($0.sides.values) }
        for side in sides where side.serverPort.map(ports.contains) == true { side.reset() }
    }

    public func stop() async {
        let (listeners, sides) = state.withLock { s in
            s.outage = .cut
            defer { s.listeners = [] }
            return (s.listeners, Array(s.sides.values))
        }
        for listener in listeners { try? await listener.close() }
        for side in sides { side.reset() }
    }

    private func listen(for port: Int) async throws {
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    let side = RelaySide(relay: self, channel: child, direction: .up, serverPort: port)
                    try child.pipeline.syncOperations.addHandler(side)
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        state.withLock { s in
            s.listeners.append(listener)
            s.ports[port] = listener.localAddress?.port
        }
    }

    fileprivate var outage: Outage? { state.withLock { $0.outage } }

    fileprivate func add(_ side: RelaySide) { state.withLock { $0.sides[ObjectIdentifier(side)] = side } }
    fileprivate func remove(_ side: RelaySide) { state.withLock { $0.sides[ObjectIdentifier(side)] = nil } }

    /// `count` bytes are about to be passed on. false: the connection has just been cut.
    fileprivate func pass(_ count: Int, _ direction: Direction) -> Bool {
        let (outage, sides) = state.withLock { s -> (Outage?, [RelaySide]) in
            if direction == .up { s.up += count } else { s.down += count }
            if let planned = s.planned, planned.direction == direction, (direction == .up ? s.up : s.down) >= planned.at {
                s.planned = nil
                s.outage = planned.outage
            }
            return (s.outage, s.outage == .cut ? Array(s.sides.values) : [])
        }
        for side in sides { side.reset() }
        return outage != .cut
    }
}

/// One end of a relayed connection: reads there, writes to the other end. Both live on one event loop and are used
/// only there, except for `resume` and `reset`.
private final class RelaySide: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let relay: TCPRelay
    private let channel: Channel
    private let direction: TCPRelay.Direction
    /// Of the client's end, which connects the other one.
    let serverPort: Int?
    /// Both ends hold each other, so it is let go when this end is over.
    private var peer: RelaySide?
    private var isConnecting = false
    /// Read and not passed on yet.
    private var pending = CircularBuffer<ByteBuffer>()
    private var isWriting = false
    private var hasEnded = false

    init(relay: TCPRelay, channel: Channel, direction: TCPRelay.Direction, serverPort: Int? = nil) {
        self.relay = relay
        self.channel = channel
        self.direction = direction
        self.serverPort = serverPort
    }

    func channelActive(context: ChannelHandlerContext) {
        relay.add(self)
        // Looked at after it is known to the relay, so no cut misses it.
        if relay.outage == .cut { reset() } else { pump() }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        pending.append(unwrapInboundIn(data))
    }

    func channelReadComplete(context: ChannelHandlerContext) { pump() }

    func channelInactive(context: ChannelHandlerContext) {
        hasEnded = true
        pump()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }

    func resume() { channel.eventLoop.execute { self.pump() } }

    func reset() {
        channel.eventLoop.execute { [self] in
            pending.removeAll()
            peer = nil
            relay.remove(self)
            guard let options = channel as? SocketOptionProvider else { return channel.close(promise: nil) }
            options.setSoLinger(linger(l_onoff: 1, l_linger: 0)).whenComplete { _ in self.channel.close(promise: nil) }
        }
    }

    private func pump() {
        guard relay.outage == nil, !isWriting else { return }
        guard let peer else { return connect() }
        if let data = pending.popFirst() {
            guard relay.pass(data.readableBytes, direction) else { return }
            isWriting = true
            peer.channel.writeAndFlush(data).whenComplete { _ in
                self.isWriting = false
                self.pump()
            }
        } else if hasEnded {
            relay.remove(self)
            peer.channel.close(promise: nil)
            self.peer = nil
        } else {
            channel.read()
        }
    }

    private func connect() {
        guard let serverPort, !isConnecting else { return }
        guard !hasEnded else { return relay.remove(self) }
        isConnecting = true
        ClientBootstrap(group: channel.eventLoop)
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { server in
                server.eventLoop.makeCompletedFuture {
                    let side = RelaySide(relay: self.relay, channel: server, direction: .down)
                    side.peer = self
                    self.peer = side
                    try server.pipeline.syncOperations.addHandler(side)
                }
            }
            .connect(host: "127.0.0.1", port: serverPort)
            .whenComplete { result in
                switch result {
                case .success: self.pump()
                case .failure: self.reset()
                }
            }
    }
}
