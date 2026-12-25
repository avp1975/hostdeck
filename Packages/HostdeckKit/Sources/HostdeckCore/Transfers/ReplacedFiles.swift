import Synchronization

/// Whether files to be replaced are still those that the decision was about, once the connection is another one.
/// They are looked up in a new listing, as they were for the decision: dates in FTP listings are coarser than those
/// of single files. One listing per folder and connection serves all files of a job.
final class ReplacedFiles: Sendable {
    typealias Listing = [ExactText: RemoteItem]

    private struct Key: Hashable {
        var folder: ExactText
        var connection: Int
    }

    enum Answer: Sendable {
        case unchanged, changed, gone
    }

    private let listings = Mutex<[Key: FirstResult<Result<Listing, RemoteError>>]>([:])

    /// `isFresh`: the folder is listed for this file alone, now.
    func look(at file: ExistingItem, in folder: String, _ calls: TransferCalls,
              isFresh: Bool) async throws(RemoteError) -> Answer {
        // One that this job had put there, or was about to: there is nothing to compare with.
        guard let known = file.listed else { return .changed }
        let listing = isFresh ? try await Self.list(folder, calls) : try await shared(folder, calls)
        guard let now = listing[ExactText(known.name)] else { return .gone }
        let isSame = now.kind == known.kind && now.size != nil && now.size == known.size && now.modified == known.modified
        return isSame ? .unchanged : .changed
    }

    private func shared(_ folder: String, _ calls: TransferCalls) async throws(RemoteError) -> Listing {
        let key = Key(folder: ExactText(folder), connection: calls.number)
        let (listing, isMine) = listings.withLock { all in
            if let known = all[key] { return (known, false) }
            // Those of earlier connections are not asked for again.
            all = all.filter { $0.key.connection >= key.connection }
            let new = FirstResult<Result<Listing, RemoteError>>()
            all[key] = new
            return (new, true)
        }
        guard isMine else { return try await listing.value().get() }
        do throws(RemoteError) {
            let found = try await Self.list(folder, calls)
            listing.resolve(.success(found))
            return found
        } catch {
            // The next one to ask tries again.
            listings.withLock { $0[key] = nil }
            listing.resolve(.failure(error))
            throw error
        }
    }

    private static func list(_ folder: String, _ calls: TransferCalls) async throws(RemoteError) -> Listing {
        let fs = calls.fs
        do throws(RemoteError) {
            let items = try await calls.call { () async throws(RemoteError) in try await fs.list(folder) }
            return Dictionary(items.map { (ExactText($0.name), $0) }) { first, _ in first }
        } catch .notFound {
            return [:]
        }
    }
}
