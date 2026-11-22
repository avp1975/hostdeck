import Foundation

/// Persists the server tree as JSON. Contains no secrets by construction.
public final class ServerStore: Sendable {
    public let fileURL: URL

    public static var defaultFileURL: URL {
        URL.applicationSupportDirectory
            .appending(path: StorageNames.folderName, directoryHint: .isDirectory)
            .appending(path: "servers.json", directoryHint: .notDirectory)
    }

    public init(fileURL: URL = ServerStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    /// A missing file yields an empty tree.
    public func load() throws -> ServerTree {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return ServerTree()
        }
        return try JSONDecoder().decode(ServerTree.self, from: data)
    }

    public func save(_ tree: ServerTree) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(tree).write(to: fileURL, options: .atomic)
    }
}
