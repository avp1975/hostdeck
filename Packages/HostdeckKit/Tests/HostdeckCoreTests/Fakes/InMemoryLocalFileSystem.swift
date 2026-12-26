import Foundation
import Synchronization
@testable import HostdeckCore

/// A local disk in memory, with the same semantics as `RealLocalFileSystem`: files, folders,
/// symlinks (resolved like `stat`) and special files (a FIFO). Paths are absolute.
final class InMemoryLocalFileSystem: LocalFileSystem {
    enum Node: Sendable {
        case file(Data, permissions: UInt16, modified: Date)
        case directory
        case symlink(String)
        case special
    }

    private struct State {
        var nodes: [String: Node] = ["/": .directory] {
            didSet { names = nil }
        }
        /// The names in each folder, made when a folder is listed: a search through all the nodes for every one of
        /// hundreds of folders takes seconds.
        private var names: [String: [String]]?
        var listErrors: [String: LocalFileError] = [:]
        var openReaders = 0
        var peakOpenReaders = 0
        var writeErrors: [String: LocalFileError] = [:]
        var moveErrors: [String: LocalFileError] = [:]
        var attributesAsked = 0
        var afterAttributes: (@Sendable (_ count: Int) -> Void)?
        var afterList: (@Sendable (_ path: String) -> Void)?
        var beforeMove: (@Sendable (_ to: String) -> Void)?
        /// Folders whose mode was set (0755 otherwise).
        var directoryModes: [String: UInt16] = [:]

        mutating func names(in folder: String) -> [String] {
            if names == nil {
                names = Dictionary(grouping: nodes.keys.filter { $0 != "/" }) { ($0 as NSString).deletingLastPathComponent }
                    .mapValues { $0.map { ($0 as NSString).lastPathComponent } }
            }
            return names?[folder] ?? []
        }
    }

    private let state = Mutex(State())
    private let casePaths = Mutex<(distinguishes: Bool, asked: Int)>((true, 0))

    /// What the disk says about letter case. The nodes here always keep it apart.
    var distinguishesCase: Bool {
        get { casePaths.withLock { $0.distinguishes } }
        set { casePaths.withLock { $0.distinguishes = newValue } }
    }
    /// How often it was asked.
    var caseQuestions: Int { casePaths.withLock { $0.asked } }

    func distinguishesCase(_ url: URL) -> Bool {
        casePaths.withLock { $0.asked += 1; return $0.distinguishes }
    }

    static func key(_ url: URL) -> String { normalize(url.path(percentEncoded: false)) }

    static func normalize(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    // Scripting

    /// Adds a file (and its missing parent folders).
    func addFile(_ path: String, _ data: Data, permissions: UInt16 = 0o644,
                 modified: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        addParents(path)
        state.withLock { $0.nodes[Self.normalize(path)] = .file(data, permissions: permissions, modified: modified) }
    }

    func addDirectory(_ path: String) {
        addParents(path)
        state.withLock { $0.nodes[Self.normalize(path)] = .directory }
    }

    func addSymlink(_ path: String, to target: String) {
        addParents(path)
        state.withLock { $0.nodes[Self.normalize(path)] = .symlink(target) }
    }

    func addSpecial(_ path: String) {
        addParents(path)
        state.withLock { $0.nodes[Self.normalize(path)] = .special }
    }

    /// `list` of the folder `path` throws this.
    func setListError(_ path: String, _ error: LocalFileError?) {
        state.withLock { $0.listErrors[Self.normalize(path)] = error }
    }

    /// `createFile`, `openAppend` and `write` of `path` throw this.
    func setWriteError(_ path: String, _ error: LocalFileError?) {
        state.withLock { $0.writeErrors[Self.normalize(path)] = error }
    }

    /// `moveItem` to a path ending in `suffix` throws this.
    func setMoveError(suffix: String, _ error: LocalFileError?) {
        state.withLock { $0.moveErrors[suffix] = error }
    }

    /// Called with the folder after every `list` has its names, before it returns them.
    func setAfterList(_ action: (@Sendable (_ path: String) -> Void)?) {
        state.withLock { $0.afterList = action }
    }

    /// Called with the new path before every `moveItem`, while nothing has moved yet.
    func setBeforeMove(_ action: (@Sendable (_ to: String) -> Void)?) {
        state.withLock { $0.beforeMove = action }
    }

    /// Called after every look at a file's attributes, with how many there were since this was set.
    func setAfterAttributes(_ action: (@Sendable (_ count: Int) -> Void)?) {
        state.withLock { $0.attributesAsked = 0; $0.afterAttributes = action }
    }

    private func addParents(_ path: String) {
        var parent = (Self.normalize(path) as NSString).deletingLastPathComponent
        state.withLock { s in
            while parent != "/", s.nodes[parent] == nil {
                s.nodes[parent] = .directory
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }

    func node(_ path: String) -> Node? { state.withLock { $0.nodes[Self.normalize(path)] } }

    func content(_ path: String) -> Data? {
        if case .file(let data, _, _)? = node(path) { return data }
        return nil
    }

    func modified(_ path: String) -> Date? {
        if case .file(_, _, let date)? = node(path) { return date }
        return nil
    }

    func exists(_ path: String) -> Bool { node(path) != nil }

    var allPaths: [String] { state.withLock { Array($0.nodes.keys) }.sorted() }

    var peakOpenReaders: Int { state.withLock { $0.peakOpenReaders } }

    // LocalFileSystem

    private static func notFound(_ path: String) -> LocalFileError { LocalFileError("\(path) not found.", reason: .notFound) }

    func list(_ url: URL) throws(LocalFileError) -> [String] {
        let path = try resolvedDirectory(Self.key(url))
        let (names, afterList) = try state.withLock { s throws(LocalFileError) in
            if let error = s.listErrors[path] { throw error }
            return (s.names(in: path), s.afterList)
        }
        afterList?(path)
        return names
    }

    private func resolvedDirectory(_ path: String) throws(LocalFileError) -> String {
        var current = path
        for _ in 0..<8 {
            switch node(current) {
            case .directory?: return current
            case .symlink(let target)?: current = Self.normalize(target)
            case nil: throw Self.notFound(path)
            default: throw LocalFileError("\(path) is not a folder.")
            }
        }
        throw LocalFileError("\(path): too many links.")
    }

    /// Follows symlinks like `stat`; nil for a broken link or a loop.
    private func target(_ path: String) -> (path: String, node: Node)? {
        var current = path
        for _ in 0..<8 {
            guard let node = node(current) else { return nil }
            if case .symlink(let next) = node {
                current = Self.normalize(next)
                continue
            }
            return (current, node)
        }
        return nil
    }

    private static func attributes(_ node: Node, kind: LocalItemKind? = nil) -> LocalItemAttributes {
        switch node {
        case .file(let data, let permissions, let modified):
            LocalItemAttributes(kind: kind ?? .file, size: UInt64(data.count), modified: modified, permissions: permissions)
        case .directory:
            LocalItemAttributes(kind: kind ?? .directory, size: 0, modified: nil, permissions: 0o755)
        case .symlink:
            LocalItemAttributes(kind: kind ?? .symlink(target: nil), size: 0, modified: nil, permissions: 0o755)
        case .special:
            LocalItemAttributes(kind: kind ?? .other, size: 0, modified: nil, permissions: 0o644)
        }
    }

    private static func kind(_ node: Node) -> LocalItemKind {
        switch node {
        case .file: .file
        case .directory: .directory
        case .symlink: .symlink(target: nil)
        case .special: .other
        }
    }

    func attributes(_ url: URL) throws(LocalFileError) -> LocalItemAttributes {
        defer {
            let (action, count) = state.withLock { $0.attributesAsked += 1; return ($0.afterAttributes, $0.attributesAsked) }
            action?(count)
        }
        let path = Self.key(url)
        guard let node = node(path) else { throw Self.notFound(path) }
        guard case .symlink = node else { return withDirectoryMode(Self.attributes(node), path) }
        guard let resolved = target(path) else { return Self.attributes(node) }
        return withDirectoryMode(Self.attributes(resolved.node, kind: .symlink(target: Self.kind(resolved.node))),
                                 resolved.path)
    }

    private func withDirectoryMode(_ attributes: LocalItemAttributes, _ path: String) -> LocalItemAttributes {
        guard case .directory = node(path), let mode = state.withLock({ $0.directoryModes[path] }) else { return attributes }
        var changed = attributes
        changed.permissions = mode
        return changed
    }

    func createDirectory(_ url: URL) throws(LocalFileError) {
        let path = Self.key(url)
        try state.withLock { s throws(LocalFileError) in
            if s.nodes[path] != nil { throw LocalFileError("\(path) already exists.", reason: .alreadyExists) }
            guard case .directory? = s.nodes[(path as NSString).deletingLastPathComponent] else {
                throw Self.notFound((path as NSString).deletingLastPathComponent)
            }
            s.nodes[path] = .directory
        }
    }

    func openRead(_ url: URL) throws(LocalFileError) -> LocalFileReader { try openRead(url, from: 0) }

    func openRead(_ url: URL, from offset: UInt64) throws(LocalFileError) -> LocalFileReader {
        let path = Self.key(url)
        guard let resolved = target(path) else { throw Self.notFound(path) }
        guard case .file(let data, _, _) = resolved.node else {
            throw LocalFileError("\(path) is not a regular file.")
        }
        state.withLock { s in
            s.openReaders += 1
            s.peakOpenReaders = max(s.peakOpenReaders, s.openReaders)
        }
        return InMemoryReader(data: Data(data.dropFirst(Int(offset)))) { [weak self] in
            self?.state.withLock { $0.openReaders -= 1 }
        }
    }

    func openAppend(_ url: URL, size: UInt64) throws(LocalFileError) -> LocalFileWriter {
        let path = Self.key(url)
        try state.withLock { s throws(LocalFileError) in
            if let error = s.writeErrors[path] { throw error }
            switch s.nodes[path] {
            case nil: throw Self.notFound(path)
            case .file(let data, _, _)?:
                guard data.count == size else {
                    throw LocalFileError("The file \(path) has changed: its size is not the expected one.")
                }
            case .directory?: throw LocalFileError("\(path) is a folder.")
            default: throw LocalFileError("\(path) is not a regular file.")
            }
        }
        return InMemoryWriter(fs: self, path: path)
    }

    func createFile(_ url: URL) throws(LocalFileError) -> LocalFileWriter {
        let path = Self.key(url)
        try state.withLock { s throws(LocalFileError) in
            if let error = s.writeErrors[path] { throw error }
            if s.nodes[path] != nil { throw LocalFileError("\(path) already exists.", reason: .alreadyExists) }
            guard case .directory? = s.nodes[(path as NSString).deletingLastPathComponent] else {
                throw Self.notFound((path as NSString).deletingLastPathComponent)
            }
            s.nodes[path] = .file(Data(), permissions: 0o644, modified: Date())
        }
        return InMemoryWriter(fs: self, path: path)
    }

    fileprivate func append(_ data: Data, to path: String) throws(LocalFileError) {
        try state.withLock { s throws(LocalFileError) in
            if let error = s.writeErrors[path] { throw error }
            guard case .file(var content, let permissions, _)? = s.nodes[path] else {
                throw Self.notFound(path)
            }
            content.append(data)
            s.nodes[path] = .file(content, permissions: permissions, modified: Date())
        }
    }

    func moveItem(_ from: URL, to: URL, replacing: Bool) throws(LocalFileError) {
        let source = Self.key(from), destination = Self.key(to)
        state.withLock { $0.beforeMove }?(destination)
        try state.withLock { s throws(LocalFileError) in
            if let error = s.moveErrors.first(where: { destination.hasSuffix($0.key) })?.value { throw error }
            guard let node = s.nodes[source] else { throw Self.notFound(source) }
            if let existing = s.nodes[destination] {
                guard replacing else { throw LocalFileError("\(destination) already exists.", reason: .alreadyExists) }
                if case .directory = existing { throw LocalFileError("\(destination) is a folder.") }
            }
            s.nodes[source] = nil
            s.nodes[destination] = node
            // A folder moves with what is in it.
            for (key, child) in s.nodes where key.hasPrefix(source + "/") {
                s.nodes[key] = nil
                s.nodes[destination + key.dropFirst(source.count)] = child
            }
            for (key, mode) in s.directoryModes where key == source || key.hasPrefix(source + "/") {
                s.directoryModes[key] = nil
                s.directoryModes[destination + key.dropFirst(source.count)] = mode
            }
        }
    }

    func removeItem(_ url: URL) throws(LocalFileError) {
        let path = Self.key(url)
        try state.withLock { s throws(LocalFileError) in
            guard s.nodes[path] != nil else { throw Self.notFound(path) }
            for key in s.nodes.keys where key == path || key.hasPrefix(path + "/") {
                s.nodes[key] = nil
                s.directoryModes[key] = nil
            }
        }
    }

    func removeEmptyFolder(_ url: URL) throws(LocalFileError) {
        let path = Self.key(url)
        try state.withLock { s throws(LocalFileError) in
            guard case .directory? = s.nodes[path], !s.nodes.keys.contains(where: { $0.hasPrefix(path + "/") }) else {
                throw LocalFileError("\(path) is not an empty folder.")
            }
            s.nodes[path] = nil
        }
    }

    func setPermissions(_ permissions: UInt16, for url: URL) throws(LocalFileError) {
        let path = Self.key(url)
        guard let resolved = target(path) else { throw Self.notFound(path) }
        state.withLock { s in
            switch resolved.node {
            case .file(let data, _, let modified):
                s.nodes[resolved.path] = .file(data, permissions: permissions & 0o7777, modified: modified)
            case .directory:
                s.directoryModes[resolved.path] = permissions & 0o7777
            case .symlink, .special:
                break
            }
        }
    }

    func exists(_ url: URL) -> Bool { node(Self.key(url)) != nil }

    func setModificationDate(_ date: Date, for url: URL) throws(LocalFileError) {
        let path = Self.key(url)
        try state.withLock { s throws(LocalFileError) in
            guard case .file(let data, let permissions, _)? = s.nodes[path] else { throw Self.notFound(path) }
            s.nodes[path] = .file(data, permissions: permissions, modified: date)
        }
    }
}

private final class InMemoryReader: LocalFileReader {
    private struct State {
        var offset = 0
        var closed = false
    }

    private let data: Data
    private let onClose: @Sendable () -> Void
    private let state = Mutex(State())

    init(data: Data, onClose: @escaping @Sendable () -> Void) {
        self.data = data
        self.onClose = onClose
    }

    func read(upTo count: Int) throws(LocalFileError) -> Data {
        try state.withLock { s throws(LocalFileError) in
            if s.closed { throw LocalFileError("The file is already closed.") }
            let end = min(s.offset + count, data.count)
            defer { s.offset = end }
            return data.subdata(in: s.offset..<end)
        }
    }

    func close() {
        let wasOpen = state.withLock { s in
            defer { s.closed = true }
            return !s.closed
        }
        if wasOpen { onClose() }
    }

    deinit { close() }
}

private final class InMemoryWriter: LocalFileWriter {
    private let fs: InMemoryLocalFileSystem
    private let path: String
    private let closed = Mutex(false)

    init(fs: InMemoryLocalFileSystem, path: String) {
        self.fs = fs
        self.path = path
    }

    func write(_ data: Data) throws(LocalFileError) {
        if closed.withLock({ $0 }) { throw LocalFileError("The file is already closed.") }
        try fs.append(data, to: path)
    }

    func close() throws(LocalFileError) {
        closed.withLock { $0 = true }
    }
}
