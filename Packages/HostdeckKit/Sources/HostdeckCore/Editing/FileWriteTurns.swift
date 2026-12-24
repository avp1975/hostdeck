import Foundation

/// Lets one writer at a time at a server's file: the copies of files open in other apps, the
/// built-in editor and the edits of an earlier run may all be saving the same one, from different
/// tabs too. Writers wait in the order they came.
///
/// A turn covers one check of the server's file and the write after it, never a question to the
/// person, and its holder never asks for another turn: every wait ends.
@MainActor
public final class FileWriteTurns {
    fileprivate struct File: Hashable {
        let server: UUID
        let path: String
    }

    struct Turn {
        /// Another writer had the file just before: what was known of it may be out of date.
        let waited: Bool
        fileprivate let file: File
    }

    /// The writers waiting for each file that somebody is writing.
    private var queues: [File: [CheckedContinuation<Void, Never>]] = [:]

    public init() {}

    /// Every turn must be ended (`end`), on every path.
    func take(server: UUID, path: String) async -> Turn {
        let file = File(server: server, path: path)
        guard queues[file] != nil else {
            queues[file] = []
            return Turn(waited: false, file: file)
        }
        await withCheckedContinuation { queues[file, default: []].append($0) }
        return Turn(waited: true, file: file)
    }

    func end(_ turn: Turn) {
        guard var queue = queues[turn.file], !queue.isEmpty else {
            queues[turn.file] = nil
            return
        }
        let next = queue.removeFirst()
        queues[turn.file] = queue
        next.resume()
    }
}
