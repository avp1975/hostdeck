import Foundation
import Observation

/// The system's pasteboard, as far as `FileClipboard` needs it.
@MainActor
public protocol FilePasteboard: AnyObject {
    /// Grows whenever any app puts something else there.
    var changeCount: Int { get }
    /// What `write` put there, if it is still there. Never reads what another app has put there.
    func clip() -> Data?
    /// Files on this Mac (copied in Finder) are there. Asks for the types only.
    var hasFiles: Bool { get }
    /// Replaces the content. Returns the `changeCount` that stands for it, or nil when it could not be
    /// written; then nothing of it is there.
    func write(_ clip: Data, text: String) -> Int?
    /// Returns the `changeCount` that stands for the empty pasteboard.
    func clear() -> Int
}

/// Cut and copied files of the servers: what is on the pasteboard, where it may be pasted and which
/// rows are cut. One for all tabs.
///
/// Another app may take the pasteboard at any time and nobody tells: `refresh` looks.
@MainActor @Observable
public final class FileClipboard {
    /// What Paste would do.
    public enum Offer {
        /// Copy or move items of this server.
        case items([RemoteItem], move: Bool)
        /// Upload files of this Mac.
        case files
    }

    @ObservationIgnored private let pasteboard: any FilePasteboard
    /// The pasteboard's change that `clip` was read from.
    @ObservationIgnored private var seen: Int?
    private var clip: FileClip?
    @ObservationIgnored private var paths: Set<ExactText> = []
    /// The change whose cut items are being moved.
    private var moving: Int?

    public init(_ pasteboard: any FilePasteboard) {
        self.pasteboard = pasteboard
    }

    /// Takes note of what another app, or another part of this one, has put on the pasteboard.
    /// Costs next to nothing when that is nothing.
    public func refresh() {
        let count = pasteboard.changeCount
        guard count != seen else { return }
        seen = count
        show(pasteboard.clip().flatMap(FileClip.init))
    }

    private func show(_ new: FileClip?) {
        guard clip != nil || new != nil else { return }
        paths = new?.isCut == true ? Set(new?.items.map(\.id) ?? []) : []
        clip = new
    }

    // MARK: Cut and copy

    /// Puts `items` of `server` there; what was cut before is not any more. false when that failed.
    @discardableResult
    public func put(_ items: [RemoteItem], of server: Server, cut: Bool) -> Bool {
        let clip = FileClip(items, of: server, isCut: cut)
        guard !items.isEmpty, let data = try? clip.encoded() else { return false }
        guard let change = pasteboard.write(data, text: clip.text) else {
            refresh()
            return false
        }
        seen = change
        show(clip)
        return true
    }

    /// Esc: the items cut on `server` stay where they are and the pasteboard is emptied. false when
    /// nothing is cut there, or it is being moved already.
    public func cancelCut(on server: Server) -> Bool {
        refresh()
        guard waitingCutCount(on: server) != nil else { return false }
        empty()
        return true
    }

    /// The items at `paths` of `server` have been deleted: when one of them, or something in one, is cut, the
    /// cut ends, as it could not be pasted whole.
    public func itemsDeleted(_ paths: [String], on server: Server) {
        refresh()
        guard let clip = cut(on: server), holds(clip, paths) else { return }
        empty()
    }

    /// The items at `paths` of `server` have been renamed, or are about to be, or get one of these paths. What is
    /// cut or copied at one of them, or in one, ends: the path may lead to another item by the time of the paste.
    public func itemsRenamed(_ paths: [String], on server: Server) {
        refresh()
        guard let clip, clip.isFrom(server), holds(clip, paths) else { return }
        empty()
    }

    /// One of the items is at one of `paths`, or in a folder there.
    private func holds(_ clip: FileClip, _ paths: [String]) -> Bool {
        let changed = Set(paths.map(ExactText.init))
        return clip.items.contains { item in
            RemotePath.components(item.path).contains { changed.contains(ExactText($0.path)) }
        }
    }

    private func empty() {
        seen = pasteboard.clear()
        show(nil)
    }

    private func cut(on server: Server) -> FileClip? {
        guard let clip, clip.isCut, clip.isFrom(server) else { return nil }
        return clip
    }

    /// The paths of the items cut on `server`, in whichever of its tabs.
    public func cutPaths(on server: Server) -> Set<ExactText> {
        cut(on: server) == nil ? [] : paths
    }

    /// How many items cut on `server` wait to be pasted; nil when none, or when they are being moved.
    public func waitingCutCount(on server: Server) -> Int? {
        guard let clip = cut(on: server), moving == nil || moving != seen else { return nil }
        return clip.items.count
    }

    // MARK: Paste

    /// What can be pasted into `folder` of `session` now; nil: nothing. Items of another server
    /// cannot, nor can cut ones into their own folder or while they are being moved. Nothing can
    /// while another folder is loading: it may be on screen by the time a key is pressed.
    public func offer(for session: Session, to folder: String) -> Offer? {
        refresh()
        guard session.state == .connected, !folder.isEmpty,
              session.loadingPath.map({ ExactText($0) == ExactText(folder) }) ?? true else { return nil }
        guard let clip else { return pasteboard.hasFiles ? .files : nil }
        guard clip.isFrom(session.server), session.canPaste(clip.items, to: folder, move: clip.isCut),
              !clip.isCut || moving != seen else { return nil }
        return .items(clip.items, move: clip.isCut)
    }

    /// Pastes `items` as offered. Cut ones that have all been moved leave the pasteboard, if they
    /// are still what is there.
    public func paste(_ items: [RemoteItem], move: Bool, to folder: String, in session: Session) -> TransferJob {
        let job = session.paste(items, to: folder, move: move)
        if move, let change = seen {
            moving = change
            Task {
                await job.waitUntilDone()
                moveEnded(change, complete: job.isComplete)
            }
        }
        return job
    }

    private func moveEnded(_ change: Int, complete: Bool) {
        if moving == change { moving = nil }
        refresh()
        if complete, seen == change { empty() }
    }
}

extension TransferJob {
    /// Every item went through: none failed, was skipped or left out.
    var isComplete: Bool { state == .finished && failures.isEmpty && transferredFiles == fileCount }
}
