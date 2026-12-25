/// Which machine a connection ends at: host, port, protocol and user of the server and of every jump server on the
/// way. Another name or sign-in method of a server does not change it.
struct ServerRoute: Hashable, Sendable {
    private struct Stop: Hashable {
        var proto: ServerProtocol
        var host: ExactText
        var port: Int
        var user: ExactText
    }

    private let stops: [Stop]

    /// `jumps`: outermost first.
    init(to server: Server, via jumps: [Server]) {
        stops = (jumps + [server]).map {
            Stop(proto: $0.proto, host: ExactText($0.host), port: $0.port, user: ExactText($0.user))
        }
    }
}
