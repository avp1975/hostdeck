import Foundation

/// Two folders, one of which becomes like the other.
public struct SyncFolders: Sendable {
    public let direction: SyncDirection
    public let mac: URL, server: String

    public init(direction: SyncDirection, mac: URL, server: String) {
        self.direction = direction
        self.mac = mac
        self.server = server
    }

    /// One of the two synchronizations changes what the other one reads or changes, so they cannot run at the same
    /// time. Letter case makes no difference: it may make none to the disk or the server either.
    func collide(with other: SyncFolders, sameServer: Bool) -> Bool {
        func overlap(_ a: [String], _ b: [String]) -> Bool { a.starts(with: b) || b.starts(with: a) }
        if direction == .toServer || other.direction == .toServer, sameServer,
           overlap(Self.names(server), Self.names(other.server)) { return true }
        guard direction == .toMac || other.direction == .toMac else { return false }
        return overlap(Self.names(mac), Self.names(other.mac))
    }

    private static func names(_ path: String) -> [String] { RemotePath.names(in: LocalPathRegistry.fold(path)) }
    /// Of the folder that a link leads to.
    private static func names(_ url: URL) -> [String] { names(url.resolvingSymlinksInPath().path(percentEncoded: false)) }

    /// `path` is the folder on the server, or something in it.
    public func holdsOnServer(_ path: String) -> Bool {
        guard RemotePath.isAbsolute(path) else { return false }
        return RemotePath.names(in: path).map(ExactText.init).starts(with: RemotePath.names(in: server).map(ExactText.init))
    }
}
