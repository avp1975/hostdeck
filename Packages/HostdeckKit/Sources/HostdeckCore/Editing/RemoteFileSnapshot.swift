import Foundation

/// Size and modification time of a remote file when it was opened; used to detect changes on the server.
public struct RemoteFileSnapshot: Sendable, Equatable {
    public let size: UInt64?
    public let modified: Date?

    public init(_ item: RemoteItem) {
        size = item.size
        modified = item.modified
    }

    init(size: UInt64?, modified: Date?) {
        self.size = size
        self.modified = modified
    }

    /// Sizes must be equal (both nil counts as equal). Dates are compared to the second (SFTP v3 has second
    /// resolution); if either date is unknown, only sizes are compared.
    public func matches(_ current: RemoteItem) -> Bool {
        guard size == current.size else { return false }
        guard let a = modified, let b = current.modified else { return true }
        return a.timeIntervalSince1970.rounded(.down) == b.timeIntervalSince1970.rounded(.down)
    }
}
