import Foundation

/// A note kept beside the private copy of a file opened in another app: where the copy came
/// from, so that a later launch can tell where an edit that was not uploaded belongs. It holds
/// no secrets.
///
/// The file is `<uuid>.json` next to the copy's folder `<uuid>`: outside the folder that is
/// watched for saves.
public struct EditRecord: Codable, Equatable, Sendable {
    /// The format of the file; a record with another one is not read.
    static let version = 1

    var serverID: UUID
    public internal(set) var serverName: String
    public internal(set) var address: String
    /// The address leaves out a default port, so it alone does not tell SFTP from FTP.
    public internal(set) var proto: ServerProtocol
    /// As listed; shown.
    public internal(set) var path: String
    /// What is written (a symlink's target).
    var targetPath: String
    public internal(set) var name: String
    /// The server's file at the download or the last upload.
    var size: UInt64?
    var modified: Date?
    /// SHA-256 of the content last downloaded or uploaded.
    var hash: Data
    var opened: Date
    /// The file may have been truncated by an upload that has not ended completely.
    var writeStarted: Bool

    /// After a complete upload; `written` is the server's file then.
    mutating func noteUploaded(_ upload: EditCopy.Upload, as written: RemoteFileSnapshot) {
        hash = upload.hash ?? hash
        size = written.size
        modified = written.modified
        writeStarted = false
    }

    static func url(forCopyFolder folder: URL) -> URL {
        folder.deletingLastPathComponent()
            .appendingPathComponent(folder.lastPathComponent + ".json", isDirectory: false)
    }

    /// nil when there is no record at `url`, or it cannot be read or understood.
    static func read(_ url: URL, local: LocalFileSystem) -> EditRecord? {
        guard let reader = try? local.openRead(url) else { return nil }
        defer { reader.close() }
        var data = Data()
        while true {
            guard let chunk = try? reader.read(upTo: 64 * 1024) else { return nil }
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        // Dates use the decoder's default (a `Double`), which keeps their full precision.
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.version == version
        else { return nil }
        return stored.record
    }

    /// Written to a temporary file (mode 0600) that then replaces `url`, so that a reader never
    /// sees half a record.
    func write(to url: URL, local: LocalFileSystem) throws(LocalFileError) {
        let data: Data
        do {
            data = try JSONEncoder().encode(Stored(version: Self.version, record: self))
        } catch {
            throw LocalFileError(error.localizedDescription)
        }
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".hostdeck-\(UUID().uuidString).record", isDirectory: false)
        do {
            let writer = try local.createFile(temporary)
            try local.setPermissions(EditSession.fileMode, for: temporary)
            try writer.write(data)
            try writer.close()
            try local.moveItem(temporary, to: url, replacing: true)
        } catch {
            try? local.removeItem(temporary)
            throw error
        }
    }

    /// The record with its format version, as one flat JSON object.
    private struct Stored: Codable {
        var version: Int
        var record: EditRecord

        private enum CodingKeys: String, CodingKey { case version }

        init(version: Int, record: EditRecord) {
            self.version = version
            self.record = record
        }

        init(from decoder: Decoder) throws {
            version = try decoder.container(keyedBy: CodingKeys.self).decode(Int.self, forKey: .version)
            record = try EditRecord(from: decoder)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try record.encode(to: encoder)
        }
    }
}
