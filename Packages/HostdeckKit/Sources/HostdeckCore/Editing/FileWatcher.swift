import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#endif

/// Ends a watch (`FileWatcher.watch`): explicitly with `cancel()`, or when it is released.
public final class WatchToken: Sendable {
    private let onCancel: Mutex<(@Sendable () -> Void)?>

    public init(cancel: @escaping @Sendable () -> Void) {
        onCancel = Mutex(cancel)
    }

    /// Stops the watch; later calls do nothing.
    public func cancel() {
        let handler = onCancel.withLock { handler in
            defer { handler = nil }
            return handler
        }
        handler?()
    }

    deinit { cancel() }
}

/// Reports changes in a folder: a file in it created, written, renamed or deleted. Editors
/// often save by writing a new file and renaming it over the old one, so a folder (not one
/// file) is watched. `onChange` is called on some background queue, possibly several times for
/// one save.
public protocol FileWatcher: Sendable {
    func watch(_ folder: URL, onChange: @escaping @Sendable () -> Void) -> WatchToken
}

/// `FileWatcher` on kqueue (`DispatchSource` file-system objects): the folder itself
/// (`.write`, `.rename`, `.delete`, `.extend`: an entry was added, removed or renamed) and each
/// regular file in it (the same events: a save in place). A file replaced by a rename is
/// watched again under its new identity.
public struct DispatchSourceFileWatcher: FileWatcher {
    public init() {}

    public func watch(_ folder: URL, onChange: @escaping @Sendable () -> Void) -> WatchToken {
        let watch = FolderWatch(folder: folder.path(percentEncoded: false), onChange: onChange)
        watch.start()
        return WatchToken { watch.cancel() }
    }
}

/// One watched folder. Every field is used on `queue` only.
private final class FolderWatch: @unchecked Sendable {
    private static var events: DispatchSource.FileSystemEvent { [.write, .rename, .delete, .extend] }

    private let folder: String
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "io.github.avp1975.hostdeck.file-watcher")
    private var folderSource: DispatchSourceFileSystemObject?
    /// Watched files by name, with the inode each source was opened on.
    private var files: [String: (inode: UInt64, source: DispatchSourceFileSystemObject)] = [:]
    private var cancelled = false

    init(folder: String, onChange: @escaping @Sendable () -> Void) {
        self.folder = folder
        self.onChange = onChange
    }

    func start() {
        queue.async { [self] in
            guard !cancelled else { return }
            folderSource = makeSource(folder) { [weak self] _ in
                guard let self else { return }
                rescan()
                onChange()
            }
            rescan()
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelled = true
            folderSource?.cancel()
            folderSource = nil
            for (_, file) in files { file.source.cancel() }
            files = [:]
        }
    }

    /// Watches every regular file now in the folder (a new inode under an old name too) and
    /// forgets the ones that are gone.
    private func rescan() {
        guard !cancelled else { return }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        var present: Set<String> = []
        for name in names {
            let path = (folder as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { continue }
            present.insert(name)
            let inode = UInt64(st.st_ino)
            if files[name]?.inode == inode { continue }
            files[name]?.source.cancel()
            files[name] = nil
            let source = makeSource(path) { [weak self] events in
                guard let self else { return }
                if !events.isDisjoint(with: [.delete, .rename]) { rescan() }
                onChange()
            }
            if let source { files[name] = (inode, source) }
        }
        for name in files.keys where !present.contains(name) {
            files[name]?.source.cancel()
            files[name] = nil
        }
    }

    private func makeSource(
        _ path: String, handler: @escaping @Sendable (DispatchSource.FileSystemEvent) -> Void
    ) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: Self.events, queue: queue)
        source.setEventHandler { [weak source] in
            guard let source else { return }
            handler(source.data)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }
}
