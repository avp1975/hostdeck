import Foundation
import HostdeckCore
import Testing

/// Makes the empty folder `dir` like one in `temp`, and then the other way round: new folders with Cyrillic names,
/// replaced and deleted files. A comparison straight after must find nothing. "Trash" is a folder in `temp`.
@MainActor public func checkSync(_ manager: TransferManager, _ fs: RemoteFileSystem, dir: String, temp: URL) async throws {
    let mac = temp.appending(path: "mac"), trash = temp.appending(path: "trash"), files = FileManager.default
    try files.createDirectory(at: mac, withIntermediateDirectories: true)
    try files.createDirectory(at: trash, withIntermediateDirectories: true)
    let photos = "\u{41C}\u{43E}\u{439} \u{430}\u{43B}\u{44C}\u{431}\u{43E}\u{43C}", text = "\u{439}\u{457}.txt"
    let big = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 8)) })
    let early = Date(timeIntervalSince1970: 1_700_000_000), late = Date(timeIntervalSince1970: 1_700_100_000)

    func write(_ path: String, _ data: Data, _ date: Date) throws {
        let url = mac.appending(path: path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: url.path(percentEncoded: false))
    }
    func put(_ path: String, _ data: Data) async throws {
        let writer = try await fs.openWrite("\(dir)/\(path)", mode: .overwrite, permissions: nil)
        try await writer.write(data)
        try await writer.close()
    }
    func get(_ path: String) async throws -> Data {
        let reader = try await fs.openRead(path)
        var data = Data()
        while case let block = try await reader.read(maxLength: 1 << 18), !block.isEmpty { data.append(block) }
        await reader.close()
        return data
    }
    /// All files below `folder`, by path with composed names.
    func onServer(_ folder: String = "") async throws -> [String: Data] {
        var found: [String: Data] = [:]
        for item in try await fs.list(dir + folder) {
            let path = "\(folder)/\(item.name)"
            if item.kind == .directory {
                found[path.precomposedStringWithCanonicalMapping + "/"] = Data()
                found.merge(try await onServer(path)) { $1 }
            } else {
                found[path.precomposedStringWithCanonicalMapping] = try await get(item.path)
            }
        }
        return found
    }
    func onMac(_ root: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try files.subpathsOfDirectory(atPath: root.path(percentEncoded: false)) {
            let url = root.appending(path: path), key = "/" + path.precomposedStringWithCanonicalMapping
            if (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true { found[key + "/"] = Data() } else { found[key] = try Data(contentsOf: url) }
        }
        return found
    }
    func compare(_ direction: SyncDirection) async throws -> FolderComparison {
        try await manager.compare(mac: mac, server: dir, direction: direction, skip: SkipRules("")) { _ in }
    }
    func synchronize(_ direction: SyncDirection, _ expected: [SyncAction]) async throws -> TransferJob {
        let comparison = try await compare(direction)
        #expect(comparison.entries.map(\.action) == expected, "\(comparison.entries.map { ($0.relative, $0.action) })")
        #expect(comparison.unreadable.isEmpty, "\(comparison.unreadable)")
        let job = manager.synchronize(comparison, chosen: Set(comparison.entries.map(\.id)), mac: mac, server: dir) { url in
            try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
        }
        let deadline = ContinuousClock.now + .seconds(60)
        while job.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        job.cancel()
        #expect(job.state == .finished)
        #expect(job.failures.isEmpty, "\(job.failures)")
        for direction in [SyncDirection.toServer, .toMac] {
            let again = try await compare(direction)
            #expect(again.entries.isEmpty, "\(again.entries.map { ($0.relative, $0.action) })")
        }
        #expect(try await onServer() == onMac(mac))
        return job
    }

    try write("\(photos)/\(text)", Data("a".utf8), early)
    try write("\(photos)/deep/big.bin", big, early)
    try write("index.html", Data("old".utf8), early)
    try write("old/deep/x", Data("x".utf8), early)
    try write("old/y", Data(), early)
    try files.createDirectory(at: mac.appending(path: "cache/empty"), withIntermediateDirectories: true)
    #expect(try await synchronize(.toServer, Array(repeating: .add, count: 6)).transferredFiles == 5)

    try write("index.html", Data("longer".utf8), late)
    try write(".env", Data("e".utf8), late)
    try files.removeItem(at: mac.appending(path: "old"))
    let up = try await synchronize(.toServer, [.add, .replace, .delete, .delete])
    #expect(up.transferredFiles == 2 && up.deletedFiles == 2)
    #expect(try await onServer()["/index.html"] == Data("longer".utf8))

    let there = try await fs.list(dir).first { $0.name == photos }?.path ?? ""
    try await fs.mkdir(there + "/\u{43D}\u{43E}\u{432}\u{430}")
    try await put(String(there.dropFirst(dir.count + 1)) + "/\u{43D}\u{43E}\u{432}\u{430}/\u{457}\u{436}.bin", big)
    try await put("index.html", Data("the longest".utf8))
    let deep = try #require(try await fs.list(there).first { $0.name == "deep" })
    try await fs.delete(deep)
    let down = try await synchronize(.toMac, [.replace, .add, .delete])
    #expect(down.transferredFiles == 2 && down.deletedFiles == 1)
    #expect(try onMac(trash) == ["/big.bin": big])
    #expect(try onMac(mac)["/\(photos)/deep/"] == nil)
}
