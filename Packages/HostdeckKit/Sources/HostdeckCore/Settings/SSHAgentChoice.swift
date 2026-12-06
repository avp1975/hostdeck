import Foundation

/// Which SSH agent signs the login of servers that use the agent.
public enum SSHAgentChoice: Codable, Hashable, Sendable {
    case system, onePassword, secretive
    case custom(path: String)

    private static let onePasswordSocket = "Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
    private static let secretiveSocket = "Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"

    /// How messages name the system agent's socket when it is not known.
    public static let systemSocketName = "$SSH_AUTH_SOCK"

    /// The agent's socket; nil when none is known (system choice without `SSH_AUTH_SOCK` anywhere,
    /// or a custom choice whose path is empty). `launchctlSocket` is asked only when the
    /// environment has no socket.
    public func socketPath(home: String, environment: [String: String], launchctlSocket: () -> String?) -> String? {
        switch self {
        case .system:
            if let path = environment["SSH_AUTH_SOCK"], !path.isEmpty { return path }
            return launchctlSocket().flatMap { $0.isEmpty ? nil : $0 }
        case .onePassword: return Self.path(home, Self.onePasswordSocket)
        case .secretive: return Self.path(home, Self.secretiveSocket)
        case let .custom(path): return path.trimmingCharacters(in: .whitespaces).isEmpty ? nil : path
        }
    }

    /// Why there is no agent to ask when `socketPath` is nil.
    public var missingSocketError: RemoteError {
        if case .custom = self { return .agentPathNotSet }
        return .agentUnavailable(path: Self.systemSocketName)
    }

    /// `.system` first, then 1Password and Secretive when their socket exists.
    public static func detected(home: String, fileExists: (String) -> Bool) -> [SSHAgentChoice] {
        var choices: [SSHAgentChoice] = [.system]
        if fileExists(path(home, onePasswordSocket)) { choices.append(.onePassword) }
        if fileExists(path(home, secretiveSocket)) { choices.append(.secretive) }
        return choices
    }

    private static func path(_ home: String, _ relative: String) -> String {
        home.hasSuffix("/") ? home + relative : home + "/" + relative
    }
}
