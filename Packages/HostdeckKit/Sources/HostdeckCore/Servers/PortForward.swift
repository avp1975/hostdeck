import Foundation

/// A local port forward (`ssh -L`) saved with a server: connections to `127.0.0.1:localPort`
/// are carried through the SSH connection to `host:port` as seen from the server.
public struct PortForward: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var localPort: Int
    /// The target host, resolved on the server side.
    public var host: String
    public var port: Int
    /// Whether the rule starts when the tab connects.
    public var startOnConnect: Bool

    public init(id: UUID = UUID(), localPort: Int, host: String = "localhost", port: Int,
                startOnConnect: Bool = true) {
        self.id = id
        self.localPort = localPort
        self.host = host
        self.port = port
        self.startOnConnect = startOnConnect
    }

    private enum CodingKeys: String, CodingKey { case id, localPort, host, port, startOnConnect }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        localPort = try c.decode(Int.self, forKey: .localPort)
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? "localhost"
        port = try c.decode(Int.self, forKey: .port)
        startOnConnect = try c.decodeIfPresent(Bool.self, forKey: .startOnConnect) ?? true
    }

    /// Both ports in 1…65535 and a host without whitespace.
    public var isValid: Bool {
        (1...65535).contains(localPort) && (1...65535).contains(port)
            && !host.isEmpty && !host.contains(where: \.isWhitespace)
    }

    /// The rule written in a `LocalForward` line: `[bind:]port host:hostport` (also
    /// `[ipv6]:port` hosts). The bind address is ignored; nil for a Unix-socket form or anything
    /// that does not parse into a valid rule.
    public init?(localForwardArguments args: [String]) {
        guard args.count == 2, !args[0].contains("/"), !args[1].contains("/"),
              let local = Self.splitPort(args[0], allowsBind: true),
              let target = Self.splitPort(args[1], allowsBind: false)
        else { return nil }
        self.init(localPort: local.port, host: target.host, port: target.port)
        guard isValid else { return nil }
    }

    /// `[host:]port` (the host is the bind address when `allowsBind`) or `host:port`; the host may be
    /// `[ipv6]`.
    private static func splitPort(_ text: String, allowsBind: Bool) -> (host: String, port: Int)? {
        let hostPart: String
        let portPart: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            hostPart = String(text[text.index(after: text.startIndex)..<close])
            portPart = rest.dropFirst()
        } else if let colon = text.lastIndex(of: ":") {
            hostPart = String(text[..<colon])
            portPart = text[text.index(after: colon)...]
            // A bare IPv6 address without brackets is ambiguous.
            if hostPart.contains(":") { return nil }
        } else {
            guard allowsBind, let port = Int(text) else { return nil }
            return ("", port)
        }
        guard let port = Int(portPart), allowsBind || !hostPart.isEmpty else { return nil }
        return (hostPart, port)
    }
}
