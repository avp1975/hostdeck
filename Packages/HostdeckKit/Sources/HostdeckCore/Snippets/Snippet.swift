import Foundation

/// A saved terminal command. `serverIDs` empty means the snippet is offered on every server.
public struct Snippet: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var command: String
    public var serverIDs: [UUID]
    public var runImmediately: Bool

    public init(id: UUID = UUID(), name: String, command: String, serverIDs: [UUID] = [], runImmediately: Bool = false) {
        self.id = id
        self.name = name
        self.command = command
        self.serverIDs = serverIDs
        self.runImmediately = runImmediately
    }
}
