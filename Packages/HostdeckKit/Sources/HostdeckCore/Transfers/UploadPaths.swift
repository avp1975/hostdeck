import Foundation
import Synchronization

/// The files on servers that uploads write to, over all tabs, and the partial ones they left there: a part is only
/// removed when no other upload has had anything to do with that path since its own began. Paths that differ only in
/// letter case or spelling count as one, as they are on some servers.
final class UploadPaths: Sendable {
    enum Server: Hashable, Sendable {
        case route(ServerRoute)
        /// Of a tab that does not say where it is connected: nobody else's.
        case unknown(UUID)
    }

    fileprivate struct Key: Hashable {
        var server: Server
        var path: String
    }

    /// One upload's hold of a path.
    struct Claim: Sendable {
        fileprivate let key: Key
        fileprivate let serial: Int
        /// Nobody else held the path when it began.
        fileprivate let wasAlone: Bool
    }

    private struct Entry {
        var holders = 0
        /// The latest upload.
        var last = 0
        /// `last` has ended and left a part.
        var isLeft = false
        /// The file is being removed right now; resolved at the end of that.
        var removal: FirstResult<Void>?
    }

    private struct State {
        var serial = 0
        var entries: [Key: Entry] = [:]
    }

    private let state = Mutex(State())

    /// An upload begins to write to `path`. Waits until the file is not being removed (unless cancelled).
    func hold(_ path: String, on server: Server) async -> Claim {
        let key = Key(server: server, path: LocalPathRegistry.fold(path))
        while !Task.isCancelled, let removal = state.withLock({ $0.entries[key]?.removal }) {
            let ended = FirstResult<Void>()
            Task { ended.resolve(await removal.value()) }
            await withTaskCancellationHandler { await ended.value() } onCancel: { ended.resolve(()) }
        }
        return state.withLock { s in
            s.serial += 1
            var entry = s.entries[key] ?? Entry()
            let claim = Claim(key: key, serial: s.serial, wasAlone: entry.holders == 0)
            entry.holders += 1
            entry.last = s.serial
            entry.isLeft = false
            s.entries[key] = entry
            return claim
        }
    }

    /// The upload has ended. `leaving`: it left a part, to be removed later; false when that must not be, because
    /// another upload has had the path meanwhile.
    @discardableResult
    func release(_ claim: Claim, leaving: Bool) -> Bool {
        state.withLock { s in
            guard var entry = s.entries[claim.key] else { return false }
            entry.holders -= 1
            let mayLeave = leaving && claim.wasAlone && entry.last == claim.serial
            if mayLeave { entry.isLeft = true }
            s.entries[claim.key] = Self.isNeeded(entry) ? entry : nil
            return mayLeave
        }
    }

    /// Whether the file that `claim` wrote may be removed now, as far as uploads go; if so, `endRemoval` follows.
    func beginRemoval(_ claim: Claim) -> Bool {
        state.withLock { s in
            guard claim.wasAlone, let entry = s.entries[claim.key], entry.last == claim.serial, entry.removal == nil
            else { return false }
            s.entries[claim.key]?.removal = FirstResult()
            return true
        }
    }

    /// `again`: the part is still there and will be tried again.
    func endRemoval(_ claim: Claim, again: Bool = false) {
        state.withLock { s -> FirstResult<Void>? in
            guard var entry = s.entries[claim.key] else { return nil }
            let removal = entry.removal
            entry.removal = nil
            if !again { entry.isLeft = false }
            s.entries[claim.key] = Self.isNeeded(entry) ? entry : nil
            return removal
        }?.resolve(())
    }

    /// The part that `claim` left is nobody's business any more.
    func forget(_ claim: Claim) {
        state.withLock { s in
            guard var entry = s.entries[claim.key], entry.last == claim.serial else { return }
            entry.isLeft = false
            s.entries[claim.key] = Self.isNeeded(entry) ? entry : nil
        }
    }

    func isHeld(_ path: String, on server: Server) -> Bool {
        state.withLock { ($0.entries[Key(server: server, path: LocalPathRegistry.fold(path))]?.holders ?? 0) > 0 }
    }

    private static func isNeeded(_ entry: Entry) -> Bool { entry.holders > 0 || entry.isLeft || entry.removal != nil }
}
