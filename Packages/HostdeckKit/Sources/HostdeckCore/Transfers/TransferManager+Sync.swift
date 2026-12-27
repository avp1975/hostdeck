import Foundation

extension TransferManager {
    /// Compares a folder of this Mac with one of the server. `progress` gets the number of folders read so far; it may
    /// leave some out. Waits for the connection as transfers do; `.connectionLost` when the tab gets another server.
    public func compare(mac: URL, server: String, direction: SyncDirection, skip: SkipRules,
                        progress: @escaping @MainActor (Int) -> Void) async throws(RemoteError) -> FolderComparison {
        guard link.isOpen else { throw .connectionLost }
        let fs = try await LinkedFolders(link), first = fs.connection
        let (counts, continuation) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
        let telling = Task { for await count in counts { progress(count) } }
        // Before the folders are read: when this is stopped, or the connection is lost, that tells. Any other error only means
        // that it is not known.
        var resolvedServer: String?, resolvedHome: String?
        if direction == .toServer {
            resolvedServer = try? await fs.realpath(server)
            if let home = try? await fs.home() { resolvedHome = try? await fs.realpath(home) }
        }
        let result: Result<FolderComparison, RemoteError>
        do throws(RemoteError) {
            result = .success(try await FolderComparison.compare(
                mac: mac, server: server, direction: direction, skip: skip, local: local, fs: fs,
                listsSeveral: fs.opensManySmallFiles, localPaths: localPaths, progress: { continuation.yield($0) }))
        } catch {
            result = .failure(error)
        }
        continuation.finish()
        await telling.value
        var comparison = try result.get()
        // Each folder was asked for over the connection there was then.
        guard link.isSameServer(as: first) else { throw .connectionLost }
        comparison.resolvedServer = resolvedServer
        comparison.resolvedHome = resolvedHome
        comparison.origin = .init(tab: id, connection: first, mac: mac, server: server)
        return comparison
    }

    /// false when `comparison` was made in another tab, or with the server this one was connected to before: then
    /// `synchronize` would change nothing. While the connection is only lost, it is still true.
    public func canSynchronize(_ comparison: FolderComparison) -> Bool {
        guard let origin = comparison.origin else { return false }
        return origin.tab == id && link.isSameServer(as: origin.connection)
    }

    /// Another number for every server that the tab gets connected to.
    public var serverNumber: Int { link.firstOfServer }

    /// Both tabs are, or were last, connected to the same account of the same server on the same way, whatever the servers
    /// are called.
    public func hasSameServer(as other: TransferManager) -> Bool { server == other.server }

    /// A synchronization that is not over changes what one of `folders` would read or change, or the other way round.
    /// `sameServer`: this tab has the server that `folders` are about.
    public func isSynchronizing(_ folders: SyncFolders, sameServer: Bool) -> Bool {
        jobs.contains { job in job.isActive && job.folders.map { folders.collide(with: $0, sameServer: sameServer) } == true }
    }

    /// Transfers and deletes the entries of `chosen`; `trash` moves a file of the Mac to the Trash.
    ///
    /// Nothing is asked: what has changed since the comparison is left alone and reported. Files are only deleted once
    /// everything was transferred. `mac` and `server` are the folders that were compared.
    @discardableResult
    public func synchronize(_ comparison: FolderComparison, chosen: Set<SyncEntry.ID>, mac: URL, server: String,
                            trash: @escaping @Sendable (URL) throws -> Void) -> TransferJob {
        let isUpload = comparison.direction == .toServer
        let title = isUpload
            ? loc("Synchronizing “\(mac.lastPathComponent)” to \(server)")
            : loc("Synchronizing “\(RemotePath.lastName(server))” to \((mac.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)")
        let job = TransferJob(direction: isUpload ? .upload : .download, title: title,
                              folders: SyncFolders(direction: comparison.direction, mac: mac, server: server))
        let uploadPaths = uploadPaths, place = self.server
        guard let run = SyncRun(comparison, chosen: chosen, mac: mac, server: server, local: local, localPaths: localPaths, link: link,
                                uploads: uploadPaths.watch(place, except: job.id),
                                uploadCount: { uploadPaths.holders(of: $0, on: place) }, trash: trash) else {
            start(job) { .failed(SyncRun.changedMessage) }
            return job
        }
        guard canSynchronize(comparison) else {
            start(job) { .connectionLost }
            return job
        }
        start(job, TransferEngine.Work(source: isUpload ? .upload([]) : .download([]), remoteFolder: server, localFolder: mac,
                                       exactName: nil, sync: run))
        return job
    }
}

extension TransferEngine {
    /// First the transfers, then, if all of them went through, the deletions.
    func synchronize(_ run: SyncRun) async -> Outcome {
        let plan = run.plan()
        progress.setPlan(totalBytes: plan.totalBytes, fileCount: plan.fileCount, skipped: [])
        await job.markRunning()
        let outcome = await transfer(plan, run)
        guard !run.deletions.isEmpty else { return outcome }
        let done = progress.snapshot(failuresFrom: 0)
        guard outcome == .finished, progress.stop == nil, !Task.isCancelled, done.newFailures.isEmpty,
              done.transferredFiles == plan.fileCount else {
            progress.fail(run.destinationName, SyncRun.nothingDeletedMessage)
            return outcome
        }
        progress.setIndeterminate(true)
        defer { progress.setIndeterminate(false) }
        do throws(RemoteError) {
            try await delete(run)
            return .finished
        } catch {
            return error == .connectionLost ? .connectionLost : .cancelled
        }
    }

    private func transfer(_ plan: TransferPlan, _ run: SyncRun) async -> Outcome {
        guard !plan.entries.isEmpty else { return .finished }
        let fs: LinkedFolders
        do throws(RemoteError) {
            fs = try await LinkedFolders(link)
        } catch .connectionLost {
            return .connectionLost
        } catch {
            return Task.isCancelled ? .cancelled : .failed(error.userMessage)
        }
        switch run.direction {
        case .toServer:
            return await execute(plan, destination: RemoteDestination(fs: fs, base: work.remoteFolder ?? "/", topName: nil),
                                 direction: .upload, fs: fs)
        case .toMac:
            return await execute(plan, destination: LocalDestination(local: local, base: work.localFolder ?? URL(filePath: "/"),
                                                                     topName: nil, paths: localPaths),
                                 direction: .download, fs: fs)
        }
    }

    /// Throws only what ends the job.
    private func delete(_ run: SyncRun) async throws(RemoteError) {
        func isStopped() -> Bool { progress.stop != nil || Task.isCancelled }
        var deleted: [SyncEntry] = []
        for entry in run.deletions {
            if isStopped() { throw .cancelled }
            let name = entry.destination.joined(separator: "/")
            do throws(RemoteError) {
                switch try await run.delete(entry) {
                case .deleted:
                    progress.fileDeleted()
                    deleted.append(entry)
                case .changed: progress.fail(name, SyncRun.changedMessage)
                case .maybeElsewhere: progress.fail(name, SyncRun.maybeElsewhereMessage)
                case .maybeDeleted: progress.fail(name, SyncRun.maybeDeletedMessage)
                }
            } catch {
                if error == .connectionLost || error == .cancelled { throw error }
                progress.fail(name, error.userMessage)
            }
        }
        for (relative, destination) in SyncRun.foldersAbove(deleted) {
            if isStopped() { throw .cancelled }
            try await run.removeIfEmpty(relative, destination)
        }
    }
}
