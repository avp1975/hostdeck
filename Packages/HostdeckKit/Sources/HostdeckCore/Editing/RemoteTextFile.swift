import Foundation
import Observation

extension RemoteError {
    /// ⌘S in the built-in editor while the tab has no connection (the edits stay in the window).
    public static var saveNeedsConnection: RemoteError { .other(loc("No connection to the server — save after reconnecting")) }
    /// A text over `EditLimit.editableBytes` is shown read-only.
    static var readOnlyFile: RemoteError { .other(loc("The file is larger than 5 MB — view only.")) }
    static var alreadySaving: RemoteError { .other(loc("The file is already being saved.")) }
}

/// A remote file opened for quick look: a text in the built-in editor, an image, or
/// only its info. Contents are read and written on the session's transfer channel, resolved
/// again for every open and save, so a long read never holds up browsing and ⌘S works on the
/// new connection after a reconnect.
///
/// Saving writes over the file (`openWrite(.overwrite)`: truncated in place, so its mode and
/// owner stay) and, unless forced, first compares the server's size and date with `snapshot`.
@MainActor @Observable
public final class RemoteTextFile {
    public enum SaveError: Error, Equatable, Sendable {
        /// The file on the server is no longer the one that was opened (or last saved), or, right
        /// after it was written, not the one that was written.
        case changedOnServer(current: RemoteItem)
        /// The characters (up to 5) that the document's encoding cannot hold; nothing was written.
        case unrepresentable(String)
        case remote(RemoteError)
    }

    /// As listed, with the size, date and mode of the last open or save.
    public private(set) var item: RemoteItem
    public let kind: FileKind
    public let access: EditAccess
    /// The server's size and date when the file was opened or last saved.
    public private(set) var snapshot: RemoteFileSnapshot
    /// An image's bytes (nil for anything else).
    public let data: Data?
    /// A text's document as last read or saved (nil unless `kind == .text`).
    public private(set) var document: TextDocument?
    /// The text being edited; starts as the document's.
    public var text: String
    /// A save opened (truncated) the file and then failed: the server's copy may be cut short.
    /// The next save still checks the server first (someone may have changed the file since);
    /// the UI says that the mismatch may be our own interrupted write.
    public private(set) var serverCopyMayBeIncomplete = false
    public private(set) var isSaving = false

    private let session: Session
    /// What is read, checked and written: the item's path, or a symlink's target.
    private let targetPath: String

    /// `text` differs from what was last read or saved (byte for byte, so a change between
    /// composed and decomposed forms counts).
    public var isDirty: Bool {
        guard let document else { return false }
        return !TextDocument.sameBytes(text, document.text)
    }

    /// ⌘S has something to write: the text (or its encoding, after «Save as UTF-8») differs
    /// from the file as last read or saved, or an interrupted write may have cut the server's
    /// copy short. Otherwise `save` is a no-op.
    public var needsSave: Bool {
        guard var current = document else { return false }
        current.text = text
        return !current.isUnchanged || serverCopyMayBeIncomplete
    }

    private init(session: Session, item: RemoteItem, targetPath: String, kind: FileKind, access: EditAccess,
                 snapshot: RemoteFileSnapshot, data: Data?, document: TextDocument?) {
        self.session = session
        self.item = item
        self.targetPath = targetPath
        self.kind = kind
        self.access = access
        self.snapshot = snapshot
        self.data = data
        self.document = document
        self.text = document?.text ?? ""
    }

    static let headBytes = 8192
    static let blockSize = 256 * 1024

    /// Reads the file: a text or image up to `EditLimit.readOnlyBytes` in full; anything else
    /// (a binary, a larger file) only its first bytes, to tell its kind. A symlink is followed
    /// to its target. Cancelling the calling task stops the read (`.cancelled`).
    public static func open(_ item: RemoteItem, in session: Session) async throws(RemoteError) -> RemoteTextFile {
        let fs = try await session.editingFileSystem()
        var target = item.path
        var current = try await fs.stat(target)
        if case .symlink(target: .file?) = current.kind {
            target = try await fs.realpath(item.path)
            current = try await fs.stat(target)
        }
        var shown = item
        shown.size = current.size
        shown.modified = current.modified
        if let mode = current.permissions { shown.permissions = mode }
        let snapshot = RemoteFileSnapshot(current)

        func infoOnly(_ kind: FileKind) -> RemoteTextFile {
            RemoteTextFile(session: session, item: shown, targetPath: target, kind: kind, access: .notOpenable,
                           snapshot: snapshot, data: nil, document: nil)
        }
        guard current.kind == .file else { return infoOnly(.other) }

        let reader = try await fs.openRead(target)
        let content: Data
        let kind: FileKind
        do {
            var head = Data()
            while head.count < headBytes {
                let chunk = try await reader.read(maxLength: headBytes - head.count)
                if chunk.isEmpty { break }
                head.append(chunk)
            }
            kind = FileKind.detect(name: item.name, head: head)
            if kind == .other || EditAccess(size: max(current.size ?? 0, UInt64(head.count))) == .notOpenable {
                await reader.close()
                return infoOnly(kind)
            }
            var all = head
            while true {
                let chunk = try await reader.read(maxLength: blockSize)
                if chunk.isEmpty { break }
                all.append(chunk)
                if all.count > EditLimit.readOnlyBytes {  // grew since `stat`
                    await reader.close()
                    return infoOnly(kind)
                }
            }
            content = all
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()

        let access = EditAccess(size: max(current.size ?? 0, UInt64(content.count)))
        switch kind {
        case .image:
            return RemoteTextFile(session: session, item: shown, targetPath: target, kind: .image, access: access,
                                  snapshot: snapshot, data: content, document: nil)
        case .text:
            // Decoding 20 MB (encoding guess, line-break scan) is too long for the main actor.
            let decoded = await Task.detached(priority: .userInitiated) { try? TextDocument(data: content) }.value
            if Task.isCancelled { throw .cancelled }
            guard let document = decoded else { return infoOnly(.other) }
            return RemoteTextFile(session: session, item: shown, targetPath: target, kind: .text, access: access,
                                  snapshot: snapshot, data: nil, document: document)
        case .other:
            return infoOnly(.other)
        }
    }

    /// Writes `text` over the file in the document's encoding. Without `force`, the server's
    /// size and date must still match `snapshot` (`.changedOnServer` otherwise, nothing
    /// written). On success the document and `snapshot` describe the file as written.
    /// A `text` with nothing to write (unedited, see `needsSave`) is a no-op: nothing is
    /// checked, opened or written, so the server's file and its date stay as they are.
    public func save(text: String, force: Bool) async throws(SaveError) {
        guard var updated = document, access == .editable else { throw .remote(.readOnlyFile) }
        guard !isSaving else { throw .remote(.alreadySaving) }
        updated.text = text
        if updated.isUnchanged, !serverCopyMayBeIncomplete { return }
        let bytes: Data
        do {
            bytes = try updated.encoded()
        } catch {
            switch error {
            case .unrepresentable(let characters): throw .unrepresentable(characters)
            case .notText: throw .remote(.other(error.userMessage))
            }
        }
        guard session.state == .connected else { throw .remote(.saveNeedsConnection) }
        isSaving = true
        defer { isSaving = false }
        // Another writer of the same file ends first. `force` was not about what it left, so the
        // file is checked then.
        let turns = session.manager?.fileWriteTurns
        let turn = await turns?.take(server: session.server.id, path: targetPath)
        defer { if let turn { turns?.end(turn) } }

        let fs: RemoteFileSystem
        do {
            fs = try await session.editingFileSystem()
        } catch {
            throw .remote(error == .connectionLost ? .saveNeedsConnection : error)
        }
        if !force || turn?.waited == true {
            let current: RemoteItem
            do { current = try await fs.stat(targetPath) } catch { throw .remote(error) }
            guard snapshot.matches(current) else { throw .changedOnServer(current: current) }
        }

        let writer: RemoteFileWriter
        do {
            writer = try await fs.openWrite(targetPath, mode: .overwrite, permissions: nil)
        } catch {
            throw .remote(error)
        }
        serverCopyMayBeIncomplete = true  // truncated from here until the last byte is confirmed
        do {
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + Self.blockSize, bytes.count)
                try await writer.write(bytes.subdata(in: offset..<end))
                offset = end
            }
            try await writer.close()
        } catch {
            do { try await writer.close() } catch {}
            throw .remote(error)
        }
        let there = try? await fs.stat(targetPath)
        if let there, EditCopy.isAnother(there, than: UInt64(bytes.count)) { throw .changedOnServer(current: there) }
        serverCopyMayBeIncomplete = false

        updated.markSaved(bytes)
        document = updated
        let written = there
            ?? RemoteItem(path: targetPath, name: item.name, kind: .file, size: UInt64(bytes.count))
        snapshot = RemoteFileSnapshot(written)
        item.size = written.size
        item.modified = written.modified
        session.noteRemoteChange(in: RemotePath.parent(item.path))
    }

    /// «Save as UTF-8» after `.unrepresentable`: later saves write UTF-8 (without BOM).
    public func convertToUTF8() {
        document?.convertToUTF8()
    }
}
