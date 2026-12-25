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
        do throws(RemoteError) {
            data = try await fs.readPart(of: path, range)
        } catch {
            guard error.refusesReading else { throw error }
            return FileTransfer.partialMessage(path)
        }
        guard UInt64(data.count) == range.upperBound - range.lowerBound, sent.matches(data, at: range.lowerBound) else {
            return FileTransfer.partialMessage(path)
        }
        try await fs.remove(path)
        return nil
    }
}

extension RemoteFileSystem {
    /// The bytes of the file in `range`, fewer when it ends before. A server that only sends files from their start
    /// has to send all that comes before `range`, too.
    func readPart(of path: String, _ range: Range<UInt64>) async throws(RemoteError) -> Data {
        guard !range.isEmpty else { return Data() }
        let reader: RemoteFileReader
        var position = range.lowerBound
        do throws(RemoteError) {
            reader = try await openRead(path, from: position)
        } catch {
            guard case .serverRefused = error, position > 0 else { throw error }
            position = 0
            reader = try await openRead(path)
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
            throw error
        }
        await reader.close()
        return data
    }
}

extension RemoteError {
    /// The server does not let the file be read, whatever is in it.
    var refusesReading: Bool {
        switch self {
        case .permissionDenied, .serverRefused: true
        default: false
        }
    }
}
