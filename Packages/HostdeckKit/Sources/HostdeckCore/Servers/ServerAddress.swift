import Foundation

/// A server address as typed by the user: `[scheme://][user[:password]@]host[:port][/path]`.
public struct ServerAddress: Equatable, Sendable {
    public var proto: ServerProtocol?
    public var user: String?
    public var password: String?
    public var host: String
    public var port: Int?
    public var path: String?

    public init(
        proto: ServerProtocol? = nil, user: String? = nil, password: String? = nil,
        host: String, port: Int? = nil, path: String? = nil
    ) {
        self.proto = proto
        self.user = user
        self.password = password
        self.host = host
        self.port = port
        self.path = path
    }

    /// True when the address carries anything besides the host.
    public var hasMoreThanHost: Bool {
        user != nil || port != nil || proto != nil || path != nil || password != nil
    }

    /// `user@host:port` as a quick connection shows it: an IPv6 host in brackets, the port defaulted by the
    /// protocol (SFTP when there is no scheme). Nil without a user. Never includes the password.
    public var quickConnectTarget: String? {
        guard let user else { return nil }
        let proto = proto ?? .sftp
        let host = host.contains(":") ? "[\(host)]" : host
        return "\(user)@\(host):\(port ?? proto.defaultPort)"
    }

    /// Returns nil for an empty host, whitespace, a bad port or an unknown scheme.
    public static func parse(_ text: String) -> ServerAddress? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }

        var proto: ServerProtocol?
        var rest = Substring(text)
        if let range = rest.range(of: "://") {
            switch rest[..<range.lowerBound].lowercased() {
            case "sftp", "ssh": proto = .sftp
            case "ftp": proto = .ftp
            case "ftps": proto = .ftps
            default: return nil
            }
            rest = rest[range.upperBound...]
        }

        var authority = rest
        var rawPath: Substring?
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[..<slash]
            rawPath = rest[slash...]
        }

        var user: String?
        var password: String?
        var hostPort = authority
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            hostPort = authority[authority.index(after: at)...]
            let parts = userInfo.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawUser = parts.first, !rawUser.isEmpty,
                  let decodedUser = String(rawUser).removingPercentEncoding else { return nil }
            user = decodedUser
            if parts.count == 2 {
                guard let decoded = String(parts[1]).removingPercentEncoding else { return nil }
                password = decoded
            }
        }

        let host: String
        var portText: Substring?
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return nil }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let tail = hostPort[hostPort.index(after: close)...]
            if !tail.isEmpty {
                guard tail.hasPrefix(":") else { return nil }
                portText = tail.dropFirst()
            }
        } else {
            let parts = hostPort.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }
            host = String(parts[0])
            if parts.count == 2 { portText = parts[1] }
        }
        guard !host.isEmpty else { return nil }

        var port: Int?
        if let portText {
            guard !portText.isEmpty, portText.allSatisfy(\.isASCII), portText.allSatisfy(\.isNumber),
                  let p = Int(portText), (1...65535).contains(p) else { return nil }
            port = p
        }

        var path: String?
        if let rawPath {
            guard let decoded = String(rawPath).removingPercentEncoding else { return nil }
            path = decoded
        }

        return ServerAddress(proto: proto, user: user, password: password, host: host, port: port, path: path)
    }

    /// What a paste into «Name» means. Names are free text, so only an address with more than a host (it
    /// parses), or one with a password that does not parse, is taken for one.
    public enum NamePaste: Equatable, Sendable {
        /// An address: its fields fill the card and the name becomes its host.
        case address(ServerAddress)
        /// Not an address that parses, but it has a password: the name is this text without it.
        case withoutPassword(String)
    }

    public static func pastedName(_ text: String) -> NamePaste? {
        if let address = parse(text) { return address.hasMoreThanHost ? .address(address) : nil }
        return removingPassword(from: text).map(NamePaste.withoutPassword)
    }

    /// A name that holds an address with a password must not be saved (names go to servers.json).
    public static func nameHoldsPassword(_ name: String) -> Bool {
        removingPassword(from: name) != nil
    }

    /// A host name or an IP address alone, as «Host» of a saved server must be: no `@`, `://`, `/` or whitespace
    /// (an address that did not parse, a password in it among the rest, must not be saved or shown as the host).
    public static func isPlainHost(_ text: String) -> Bool {
        !text.isEmpty && !text.contains(where: { $0 == "@" || $0 == "/" || $0.isWhitespace }) && !text.contains("://")
    }

    /// The text without `:password` (between the user and `@`), otherwise as typed. Also for an address the parser
    /// does not take as one with a password (`ftp://u:pa/ss@h`, `u:my pw@h`): there everything between the user's
    /// `:` and the last `@` goes, so a password never stays in view.
    /// Nil when there is no password — also while a scheme is still being typed in front of an address
    /// (`ftp:tester@h`: `tester` is the user, not a password), when the would-be user name has whitespace, `/` or
    /// `@` (`my prod:x@y`; `ftp://u@h:21/a@b`: the `:` is after the host), and when whitespace follows the `:` (a
    /// search such as `prod: web@x`, not an address).
    public static func removingPassword(from text: String) -> String? {
        var start = text.startIndex
        if let range = text.range(of: "://") {
            start = range.upperBound
        } else if let colon = text.firstIndex(of: ":"),
                  ["ftp", "ftps", "sftp", "ssh"].contains(text[..<colon].lowercased()) {
            return nil
        }
        // An address that parses with a password keeps an `@` in its path; otherwise the cut goes to the last `@`
        // (`ftp://admin:2024/pw@h` parses, as host `admin`, port 2024 and no password: the password is `2024/pw`).
        let parsesWithPassword = parse(text)?.password != nil
        let end = parsesWithPassword ? text[start...].firstIndex(of: "/") ?? text.endIndex : text.endIndex
        guard let at = text[start..<end].lastIndex(of: "@"),
              let colon = text[start..<at].firstIndex(of: ":"),
              !text[start..<colon].contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" }),
              text[text.index(after: colon)...].first?.isWhitespace != true else { return nil }
        var result = text
        result.removeSubrange(colon..<at)
        return result
    }
}
