import Foundation

/// Lets one writer at a time at a server's file: the copies of files open in other apps, the
/// built-in editor and the edits of an earlier run may all be saving the same one, from different
/// tabs too, and a paste may be about to replace or delete it. Writers wait in the order they came.
///
/// A turn at a folder covers everything in it.
///
/// A turn covers one check of the server's file and the write (a paste: the renames or deletions)
/// after it, never a question to the person, and its holder never asks for another turn: every wait
/// ends. Nobody waits for a turn while holding a connection that another holder may need.
@MainActor
public final class FileWriteTurns {
    struct Turn {
        /// Another writer had the file just before: what was known of it may be out of date.
        let waited: Bool
        fileprivate let id: Int
    }

    private struct Writer {
        let id: Int
        let server: UUID
        let names: [String]
        var hasTurn: Bool
        /// Set while it waits. Resumed with whether it got its turn.
        var start: CheckedContinuation<Bool, Never>?

        /// One path is the other one, or in it.
        func excludes(_ other: Writer) -> Bool {
            server == other.server && (names.starts(with: other.names) || other.names.starts(with: names))
        }
    }

    /// Those who have a turn and those who wait, in the order they came.
    private var writers: [Writer] = []
    private var nextID = 0

    public init() {}

    /// Every turn must be ended (`end`), on every path.
    func take(server: UUID, path: String) async -> Turn {
        let writer = join(server, path)
        guard !writer.hasTurn else { return Turn(waited: false, id: writer.id) }
        _ = await withCheckedContinuation { wait(writer.id, $0) }
        return Turn(waited: true, id: writer.id)
    }

    /// The same, but the wait ends with nil when the calling task is cancelled.
    func takeUnlessCancelled(server: UUID, path: String) async -> Turn? {
        if Task.isCancelled { return nil }
        let writer = join(server, path), id = writer.id
        guard !writer.hasTurn else { return Turn(waited: false, id: id) }
        let hasTurn = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait(id, continuation)
                if Task.isCancelled { withdraw(id) }
            }
        } onCancel: {
            Task { @MainActor in self.withdraw(id) }
        }
        return hasTurn ? Turn(waited: true, id: id) : nil
    }

    func end(_ turn: Turn) {
        writers.removeAll { $0.id == turn.id }
        letNextIn()
    }

    private func join(_ server: UUID, _ path: String) -> Writer {
        var writer = Writer(id: nextID, server: server, names: RemotePath.names(in: path), hasTurn: false)
        writer.hasTurn = !writers.contains { $0.excludes(writer) }
        nextID += 1
        writers.append(writer)
        return writer
    }

    private func wait(_ id: Int, _ continuation: CheckedContinuation<Bool, Never>) {
        guard let i = writers.firstIndex(where: { $0.id == id }), !writers[i].hasTurn else {
            continuation.resume(returning: true)
            return
        }
        writers[i].start = continuation
    }

    /// Does nothing when it has its turn by now: whoever asked gets it and ends it.
    private func withdraw(_ id: Int) {
        guard let i = writers.firstIndex(where: { $0.id == id }), !writers[i].hasTurn else { return }
        writers.remove(at: i).start?.resume(returning: false)
        letNextIn()
    }

    private func letNextIn() {
        for i in writers.indices where !writers[i].hasTurn {
            guard !writers[..<i].contains(where: { $0.excludes(writers[i]) }) else { continue }
            writers[i].hasTurn = true
            writers[i].start?.resume(returning: true)
            writers[i].start = nil
        }
    }
}
