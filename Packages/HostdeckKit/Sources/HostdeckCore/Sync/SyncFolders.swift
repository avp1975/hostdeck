import Foundation

/// Two folders, one of which becomes like the other.
public struct SyncFolders: Sendable {
    public let direction: SyncDirection
    public let mac: URL, server: String
    /// The names in the two paths, folded; on the Mac those of the folder that a link leads to. Looked up once: the window
    /// asks about them again and again.
    private let macNames: [String], serverNames: [String]

    public init(direction: SyncDirection, mac: URL, server: String) {
        self.direction = direction
        self.mac = mac
        self.server = server
        macNames = Self.names(mac.resolvingSymlinksInPath().path(percentEncoded: false))
        serverNames = Self.names(server)
    }

    /// One of the two synchronizations changes what the other one reads or changes, so they cannot run at the same
    /// time. Letter case makes no difference: it may make none to the disk or the server either.
    func collide(with other: SyncFolders, sameServer: Bool) -> Bool {
        func overlap(_ a: [String], _ b: [String]) -> Bool { a.starts(with: b) || b.starts(with: a) }
        if direction == .toServer || other.direction == .toServer, sameServer,
           overlap(serverNames, other.serverNames) { return true }
        guard direction == .toMac || other.direction == .toMac else { return false }
        return overlap(macNames, other.macNames)
    }

    private static func names(_ path: String) -> [String] { RemotePath.names(in: LocalPathRegistry.fold(path)) }

    /// `path` is the folder on the server, or something in it.
    public func holdsOnServer(_ path: String) -> Bool {
        guard RemotePath.isAbsolute(path) else { return false }
        return RemotePath.names(in: path).map(ExactText.init).starts(with: RemotePath.names(in: server).map(ExactText.init))
    }
}
