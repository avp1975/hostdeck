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
        fileprivate let job: UUID?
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
        var watches: [WeakWatch] = []
    }

    private struct WeakWatch {
        weak var watch: Watch?
    }

    /// Counts what uploads of other jobs begin and end in the folders of a server, as long as somebody keeps it: a listing
    /// from before that is out of date.
    final class Watch: Sendable {
        fileprivate let server: Server
        fileprivate let job: UUID
        private let counts = Mutex<(own: [String: Int], below: [String: Int])>(([:], [:]))

        fileprivate init(server: Server, job: UUID) {
            self.server = server
            self.job = job
        }

        /// Changes right in the folder.
        func changes(in folder: String) -> Int { counts.withLock { $0.own[LocalPathRegistry.fold(folder)] ?? 0 } }
        /// Changes in the folder and in all those below.
        func changes(below folder: String) -> Int { counts.withLock { $0.below[LocalPathRegistry.fold(folder)] ?? 0 } }

        /// `path`: folded.
        fileprivate func note(_ path: String) {
            var folder = RemotePath.parent(path)
            counts.withLock { counts in
                counts.own[folder, default: 0] += 1
                while true {
                    counts.below[folder, default: 0] += 1
                    guard folder != "/", RemotePath.parent(folder) != folder else { break }
                    folder = RemotePath.parent(folder)
                }
            }
        }
    }

    /// `job`: whose own uploads do not count.
    func watch(_ server: Server, except job: UUID) -> Watch {
        let watch = Watch(server: server, job: job)
        state.withLock { s in
            s.watches.removeAll { $0.watch == nil }
            s.watches.append(WeakWatch(watch: watch))
        }
        return watch
    }

    private static func note(_ key: Key, by job: UUID?, _ s: State) {
        for case let watch? in s.watches.map(\.watch) where watch.server == key.server && watch.job != job { watch.note(key.path) }
    }

    private let state = Mutex(State())

    /// An upload begins to write to `path`. Waits until the file is not being removed (unless cancelled).
    func hold(_ path: String, on server: Server, for job: UUID? = nil) async -> Claim {
        let key = Key(server: server, path: LocalPathRegistry.fold(path))
        while !Task.isCancelled, let removal = state.withLock({ $0.entries[key]?.removal }) {
            let ended = FirstResult<Void>()
            Task { ended.resolve(await removal.value()) }
            await withTaskCancellationHandler { await ended.value() } onCancel: { ended.resolve(()) }
        }
        return state.withLock { s in
            s.serial += 1
            var entry = s.entries[key] ?? Entry()
            let claim = Claim(key: key, serial: s.serial, wasAlone: entry.holders == 0, job: job)
            entry.holders += 1
            entry.last = s.serial
            entry.isLeft = false
            s.entries[key] = entry
            Self.note(key, by: job, s)
            return claim
        }
    }

    /// The upload has ended. `leaving`: it left a part, to be removed later; false when that must not be, because
    /// another upload has had the path meanwhile.
    @discardableResult
    func release(_ claim: Claim, leaving: Bool) -> Bool {
        state.withLock { s in
            Self.note(claim.key, by: claim.job, s)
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
            Self.note(claim.key, by: nil, s)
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

    /// How many uploads write to `path` now, or are about to.
    func holders(of path: String, on server: Server) -> Int {
        state.withLock { $0.entries[Key(server: server, path: LocalPathRegistry.fold(path))]?.holders ?? 0 }
    }

    private static func isNeeded(_ entry: Entry) -> Bool { entry.holders > 0 || entry.isLeft || entry.removal != nil }
}
