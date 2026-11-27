import Foundation

/// Remembers how tall the terminal pane is: one height per saved server
/// (`terminalHeight.<server id>`) and the last one used anywhere (`terminalHeight`).
/// A server without its own height starts from the last used one; quick-connect servers
/// (not in the catalog, `nil` id) only use the last used one.
public struct TerminalHeightStore {
    public static let defaultHeight = 220.0
    static let globalKey = "terminalHeight"

    private let defaults: UserDefaults
    private let minimum: Double

    /// `minimum`: the least a pane can be; smaller stored values are raised to it.
    public init(defaults: UserDefaults = .standard, minimum: Double) {
        self.defaults = defaults
        self.minimum = minimum
    }

    private static func key(for server: UUID) -> String { "\(globalKey).\(server.uuidString)" }

    public func height(for server: UUID?) -> Double {
        let stored = server.flatMap { defaults.object(forKey: Self.key(for: $0)) as? Double }
            ?? defaults.object(forKey: Self.globalKey) as? Double
            ?? Self.defaultHeight
        return max(stored, minimum)
    }

    /// Writes the server's height (if it is a saved one) and the last used height.
    public func save(_ height: Double, for server: UUID?) {
        let value = max(height, minimum)
        if let server { defaults.set(value, forKey: Self.key(for: server)) }
        defaults.set(value, forKey: Self.globalKey)
    }

    /// For a deleted server.
    public func forget(_ server: UUID) {
        defaults.removeObject(forKey: Self.key(for: server))
    }
}
