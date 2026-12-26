import Foundation

/// The beginning of a new file that a stopped upload left on the server.
struct UploadPart: Sendable {
    /// The path inside the job.
    let name: String
    /// What the server is known to have written.
    let confirmed: UInt64
    let sent: SentRecord
    /// The size of the whole file; nil when it was never opened.
    let full: UInt64?
    /// The server has opened the file, so the part is there for certain.
    let wasOpened: Bool
    let claim: UploadPaths.Claim

    /// Removes the file at `path` when it is certainly this part of it. Returns what the person must know, if
    /// anything: it stays when somebody else may have written to it, and silently when it is complete.
    @concurrent
    func remove(_ path: String, on fs: RemoteFileSystem) async throws(RemoteError) -> String? {
        guard let item = try await fs.itemIfThere(path) else { return nil }
        guard item.kind == .file, let size = item.size else { return FileTransfer.partialMessage(path) }
        if size == full { return nil }
        guard size >= confirmed, size <= sent.length, size < full ?? .max else { return FileTransfer.partialMessage(path) }
        let range = sent.rangeToCompare(ofFirst: size)
        let data: Data
        switch try await fs.readPart(of: path, range) {
        case .data(let read): data = read
        case .notReadable: return FileTransfer.partialMessage(path)
        case .failed(let error): throw error
        }
        guard UInt64(data.count) == range.upperBound - range.lowerBound, sent.matches(data, at: range.lowerBound) else {
            return FileTransfer.partialMessage(path)
        }
        try await fs.remove(path)
        return nil
    }
}

/// What came of reading a part of a file.
enum PartOfFile: Sendable {
    case data(Data)
    /// The server does not let the file be read, whatever is in it.
    case notReadable
    /// It may be readable at another time: a temporary refusal, or an error on the way.
    case failed(RemoteError)
}

extension RemoteFileSystem {
    /// The bytes of the file in `range`, fewer when it ends before. A server that only sends files from their start
    /// has to send all that comes before `range`, too.
    func readPart(of path: String, _ range: Range<UInt64>) async throws(RemoteError) -> PartOfFile {
        guard !range.isEmpty else { return .data(Data()) }
        let reader: RemoteFileReader
        var position = range.lowerBound
        do throws(RemoteError) {
            do throws(RemoteError) {
                reader = try await openRead(path, from: position)
            } catch {
                guard case .serverRefused(_, _, _, isTemporary: false) = error, position > 0 else { throw error }
                position = 0
                reader = try await openRead(path)
            }
        } catch {
            switch error {
            case .permissionDenied, .serverRefused(_, _, _, isTemporary: false): return .notReadable
            case .serverRefused: return .failed(error)
            default: throw error
            }
        }
        var data = Data()
        do throws(RemoteError) {
            while position < range.upperBound {
                // The bytes before `range` end where it begins, so a piece never lies on both sides.
                let end = position < range.lowerBound ? range.lowerBound : range.upperBound
                let piece = try await reader.read(maxLength: Int(min(end - position, UInt64(TransferEngine.blockSize))))
                if piece.isEmpty { break }
                if position >= range.lowerBound { data.append(piece) }
                position += UInt64(piece.count)
            }
        } catch {
            await reader.close()
            return .failed(error)
        }
        await reader.close()
        return .data(data)
    }
}
