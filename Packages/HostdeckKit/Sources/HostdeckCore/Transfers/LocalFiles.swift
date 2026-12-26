import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#endif

/// What a local path is (like `RemoteItemKind`). `symlink(target: nil)` is a broken link (or a
/// loop); its target kind otherwise.
public indirect enum LocalItemKind: Hashable, Sendable {
    case file, directory
    case symlink(target: LocalItemKind?)
    /// A FIFO, socket or device.
    case other
}

public struct LocalItemAttributes: Hashable, Sendable {
    public var kind: LocalItemKind
    /// For a symlink that resolves: the target's size, date and permissions.
    public var size: UInt64
    public var modified: Date?
    /// POSIX permission bits (`st_mode & 0o7777`).
    public var permissions: UInt16

    public init(kind: LocalItemKind, size: UInt64, modified: Date?, permissions: UInt16) {
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }
}

/// A local file-system failure; `message` is shown to the user as is (localized).
public struct LocalFileError: Error, Equatable, Sendable {
    public enum Reason: Sendable {
        /// Something is already at the path (`createFile`, `createDirectory`, `moveItem`).
        case alreadyExists
        /// Nothing is at the path.
        case notFound
        case other
    }

    public var message: String
    public var reason: Reason

    public init(_ message: String, reason: Reason = .other) {
        self.message = message
        self.reason = reason
    }
}

/// A local file open for reading.
public protocol LocalFileReader: AnyObject, Sendable {
    /// Up to `count` bytes that follow the previous read; empty at the end of the file.
    func read(upTo count: Int) throws(LocalFileError) -> Data
    func close()
}

/// A local file open for writing (appends).
public protocol LocalFileWriter: AnyObject, Sendable {
    func write(_ data: Data) throws(LocalFileError)
    func close() throws(LocalFileError)
}

/// The Mac's disk as transfers see it. Synchronous: callers run it off the main actor.
public protocol LocalFileSystem: Sendable {
    /// Names in a folder (hidden ones too), in no particular order.
    func list(_ url: URL) throws(LocalFileError) -> [String]
    /// The item itself (a symlink is not followed for `kind`, but its target's size, date and
    /// permissions are given).
    func attributes(_ url: URL) throws(LocalFileError) -> LocalItemAttributes
    /// One new folder (the parent must exist); an existing item is an error.
    func createDirectory(_ url: URL) throws(LocalFileError)
    /// A regular file (or a symlink to one); anything else is refused without blocking.
    func openRead(_ url: URL) throws(LocalFileError) -> LocalFileReader
    /// The same, read from byte `offset`; from the end of the file on there is nothing to read.
    func openRead(_ url: URL, from offset: UInt64) throws(LocalFileError) -> LocalFileReader
    /// Appends to the regular file at `url` (a symlink is refused), which must have exactly `size` bytes.
    func openAppend(_ url: URL, size: UInt64) throws(LocalFileError) -> LocalFileWriter
    /// Creates a new file exclusively: anything already at `url` (also a symlink, even a broken
    /// one, which is never followed) fails with reason `.alreadyExists`.
    func createFile(_ url: URL) throws(LocalFileError) -> LocalFileWriter
    /// Renames within the same volume. `replacing`: an existing file at `to` is replaced
    /// atomically; otherwise an existing item is an error. Where the volume cannot refuse to replace one by
    /// itself (exFAT), that works for regular files only.
    func moveItem(_ from: URL, to: URL, replacing: Bool) throws(LocalFileError)
    func removeItem(_ url: URL) throws(LocalFileError)
    /// Removes a folder with nothing in it; any other, and a link to one, is an error.
    func removeEmptyFolder(_ url: URL) throws(LocalFileError)
    /// Whether something (also a broken symlink) is at `url`.
    func exists(_ url: URL) -> Bool
    func setModificationDate(_ date: Date, for url: URL) throws(LocalFileError)
    /// Whether the volume of the folder `url` can hold two names that differ only in letter case;
    /// false when that is not known.
    func distinguishesCase(_ url: URL) -> Bool
    /// Sets the POSIX permission bits (`chmod`) of a file or folder (a symlink is followed).
    func setPermissions(_ permissions: UInt16, for url: URL) throws(LocalFileError)
}

/// `LocalFileSystem` on the real disk (POSIX calls and `FileManager`).
public struct RealLocalFileSystem: LocalFileSystem {
    public init() {}

    static func path(_ url: URL) -> String { url.path(percentEncoded: false) }

    static func error(_ code: Int32, _ path: String) -> LocalFileError {
        switch code {
        case EACCES, EPERM, EROFS: LocalFileError(loc("No access to \(path)."))
        case ENOENT: LocalFileError(loc("\(path) not found."), reason: .notFound)
        case EEXIST, ENOTEMPTY: LocalFileError(loc("\(path) already exists."), reason: .alreadyExists)
        case ENOSPC, EDQUOT: LocalFileError(loc("Not enough disk space."))
        case EISDIR: LocalFileError(loc("\(path) is a folder."))
        case ENOTDIR: LocalFileError(loc("\(path) is not a folder."))
        default: LocalFileError(loc("File system error (\(path)): \(String(cString: strerror(code)))."))
        }
    }

    /// Maps a Foundation error to the same messages (POSIX code when there is one).
    static func error(_ error: Error, _ path: String) -> LocalFileError {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return Self.error(Int32(ns.code), path) }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Self.error(Int32(underlying.code), path)
        }
        switch CocoaError.Code(rawValue: ns.code) {
        case .fileNoSuchFile, .fileReadNoSuchFile: return Self.error(ENOENT, path)
        case .fileReadNoPermission, .fileWriteNoPermission: return Self.error(EACCES, path)
        case .fileWriteFileExists: return Self.error(EEXIST, path)
        case .fileWriteOutOfSpace: return Self.error(ENOSPC, path)
        default: return LocalFileError(loc("File system error (\(path)): \(ns.localizedDescription)"))
        }
    }

    private static func kind(_ mode: mode_t) -> LocalItemKind {
        switch mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .directory
        default: .other
        }
    }

    private static func attributes(_ st: stat, kind: LocalItemKind) -> LocalItemAttributes {
        let time = st.st_mtimespec
        return LocalItemAttributes(
            kind: kind, size: UInt64(max(st.st_size, 0)),
            modified: Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9),
            permissions: UInt16(st.st_mode & 0o7777))
    }

    public func list(_ url: URL) throws(LocalFileError) -> [String] {
        let path = Self.path(url)
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path)
        } catch {
            throw Self.error(error, path)
        }
    }

    public func attributes(_ url: URL) throws(LocalFileError) -> LocalItemAttributes {
        let path = Self.path(url)
        var st = stat()
        guard lstat(path, &st) == 0 else { throw Self.error(errno, path) }
        guard st.st_mode & S_IFMT == S_IFLNK else { return Self.attributes(st, kind: Self.kind(st.st_mode)) }
        var target = stat()
        guard stat(path, &target) == 0 else { return Self.attributes(st, kind: .symlink(target: nil)) }
        return Self.attributes(target, kind: .symlink(target: Self.kind(target.st_mode)))
    }

    public func createDirectory(_ url: URL) throws(LocalFileError) {
        let path = Self.path(url)
        guard mkdir(path, 0o755) == 0 else { throw Self.error(errno, path) }
    }

    public func openRead(_ url: URL) throws(LocalFileError) -> LocalFileReader {
        try openRead(url, from: 0)
    }

    public func openRead(_ url: URL, from offset: UInt64) throws(LocalFileError) -> LocalFileReader {
        let path = Self.path(url)
        // O_NONBLOCK: opening a FIFO must not wait for a writer; it is refused below.
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.error(errno, path) }
        _ = try Self.requireRegular(fd, path)
        if offset > 0, lseek(fd, off_t(clamping: offset), SEEK_SET) < 0 {
            let code = errno
            Darwin.close(fd)
            throw Self.error(code, path)
        }
        return PosixReader(fd: fd, path: path)
    }

    public func openAppend(_ url: URL, size: UInt64) throws(LocalFileError) -> LocalFileWriter {
        let path = Self.path(url)
        // O_NONBLOCK: as in `openRead` (a FIFO nobody reads fails with ENXIO).
        let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw errno == ELOOP || errno == ENXIO ? Self.notRegular(path) : Self.error(errno, path)
        }
        let st = try Self.requireRegular(fd, path)
        guard st.st_size == size else {
            Darwin.close(fd)
            throw LocalFileError(loc("The file \(path) has changed: its size is not the expected one."))
        }
        return PosixWriter(fd: fd, path: path)
    }

    private static func notRegular(_ path: String) -> LocalFileError {
        LocalFileError(loc("\(path) is not a regular file."))
    }

    /// Checks a file opened with O_NONBLOCK and lets it block from now on; closes it when it is not a regular one.
    private static func requireRegular(_ fd: Int32, _ path: String) throws(LocalFileError) -> stat {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw error(code, path)
        }
        guard st.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw notRegular(path)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        return st
    }

    public func createFile(_ url: URL) throws(LocalFileError) -> LocalFileWriter {
        let path = Self.path(url)
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw Self.error(errno, path) }
        return PosixWriter(fd: fd, path: path)
    }

    public func moveItem(_ from: URL, to: URL, replacing: Bool) throws(LocalFileError) {
        let source = Self.path(from), destination = Self.path(to)
        let result = replacing
            ? rename(source, destination)
            : renamex_np(source, destination, UInt32(RENAME_EXCL))
        guard result == 0 else {
            let code = errno
            if !replacing, code == ENOTSUP { return try Self.moveOverPlaceholder(source, destination) }
            throw Self.error(code, code == ENOENT ? source : destination)
        }
    }

    /// A move that replaces nothing, for volumes that do not know `RENAME_EXCL`: an empty file takes the name first,
    /// which only works when it is free, and the file is then moved over that one. Folders and links are refused with
    /// the volume's own error: a folder cannot go over a file, and no caller needs it there.
    /// `whileHeld` runs in between (tests).
    static func moveOverPlaceholder(_ source: String, _ destination: String,
                                    whileHeld: () -> Void = {}) throws(LocalFileError) {
        var st = stat()
        guard lstat(source, &st) == 0 else { throw error(errno, source) }
        guard st.st_mode & S_IFMT == S_IFREG else { throw error(ENOTSUP, destination) }
        let fd = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw error(errno, destination) }
        // Open until the end, so that no other file gets its number.
        defer { Darwin.close(fd) }
        /// Nobody has written to it or put something else in its place.
        func isOurs() -> Bool {
            var ours = stat(), there = stat()
            return fstat(fd, &ours) == 0 && lstat(destination, &there) == 0 && there.st_mode & S_IFMT == S_IFREG
                && there.st_dev == ours.st_dev && there.st_ino == ours.st_ino && there.st_size == 0
        }
        whileHeld()
        guard isOurs() else { throw error(EEXIST, destination) }
        guard rename(source, destination) == 0 else {
            let code = errno
            if isOurs() { unlink(destination) }
            throw error(code, code == ENOENT ? source : destination)
        }
    }

    public func removeItem(_ url: URL) throws(LocalFileError) {
        let path = Self.path(url)
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            throw Self.error(error, path)
        }
    }

    public func removeEmptyFolder(_ url: URL) throws(LocalFileError) {
        let path = Self.path(url)
        guard rmdir(path) == 0 else { throw Self.error(errno, path) }
    }

    public func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(Self.path(url), &st) == 0
    }

    public func setModificationDate(_ date: Date, for url: URL) throws(LocalFileError) {
        let path = Self.path(url)
        do {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        } catch {
            throw Self.error(error, path)
        }
    }

    public func distinguishesCase(_ url: URL) -> Bool {
        pathconf(Self.path(url), Int32(_PC_CASE_SENSITIVE)) == 1
    }

    public func setPermissions(_ permissions: UInt16, for url: URL) throws(LocalFileError) {
        let path = Self.path(url)
        guard chmod(path, mode_t(permissions & 0o7777)) == 0 else { throw Self.error(errno, path) }
    }
}

/// An open file descriptor, closed once (also when dropped).
private final class PosixDescriptor: Sendable {
    let fd: Mutex<Int32>
    let path: String

    init(fd: Int32, path: String) {
        self.fd = Mutex(fd)
        self.path = path
    }

    deinit {
        fd.withLock { fd in
            if fd >= 0 { Darwin.close(fd) }
        }
    }

    /// Closes the descriptor; the result of `close(2)`, nil if it was closed already.
    func closeDescriptor() -> Int32? {
        fd.withLock { fd -> Int32? in
            guard fd >= 0 else { return nil }
            defer { fd = -1 }
            return Darwin.close(fd) == 0 ? 0 : errno
        }
    }

    var closedError: LocalFileError { LocalFileError(loc("The file \(path) is already closed.")) }
}

private final class PosixReader: LocalFileReader {
    private let file: PosixDescriptor

    init(fd: Int32, path: String) {
        file = PosixDescriptor(fd: fd, path: path)
    }

    func read(upTo count: Int) throws(LocalFileError) -> Data {
        precondition(count > 0)
        let file = self.file
        return try file.fd.withLock { fd throws(LocalFileError) -> Data in
            guard fd >= 0 else { throw file.closedError }
            var data = Data(count: count)
            var filled = 0
            while filled < count {
                let n = data.withUnsafeMutableBytes { buffer in
                    Darwin.read(fd, buffer.baseAddress! + filled, count - filled)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw RealLocalFileSystem.error(errno, file.path)
                }
                if n == 0 { break }
                filled += n
            }
            data.count = filled
            return data
        }
    }

    func close() {
        _ = file.closeDescriptor()
    }
}

private final class PosixWriter: LocalFileWriter {
    private let file: PosixDescriptor

    init(fd: Int32, path: String) {
        file = PosixDescriptor(fd: fd, path: path)
    }

    func write(_ data: Data) throws(LocalFileError) {
        let file = self.file
        try file.fd.withLock { fd throws(LocalFileError) in
            guard fd >= 0 else { throw file.closedError }
            var failure: Int32?
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        failure = errno
                        return
                    }
                    offset += n
                }
            }
            if let failure { throw RealLocalFileSystem.error(failure, file.path) }
        }
    }

    func close() throws(LocalFileError) {
        if let code = file.closeDescriptor(), code != 0 { throw RealLocalFileSystem.error(code, file.path) }
    }
}
