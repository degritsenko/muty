import Foundation
import Observation

@MainActor
@Observable
final class BrowserListingCoordinator {
    typealias LocalListing = (path: String, files: [BrowserFile], available: UInt64?)
    typealias RemoteListing = (path: String, listing: SFTPClient.BrowserListing)

    private(set) var loadingCopyDirectory = false
    @ObservationIgnored private var copyRefreshJob: Task<Void, Never>?
    @ObservationIgnored private var copyListingJob: Task<Void, Never>?
    @ObservationIgnored private var copyListingClient: SFTPClient?
    @ObservationIgnored private var navigationClient: SFTPClient?
    @ObservationIgnored private var copyDirectoryRequest = UUID()
    private(set) var loadingLocal = false
    @ObservationIgnored private var localListingJob: Task<Void, Never>?
    @ObservationIgnored private var localListingRequest = UUID()
    private var pendingCopyReads = 0
    var hasPendingReads: Bool { pendingCopyReads > 0 }

    func disconnect() {
        cancelLocal()
        copyRefreshJob?.cancel()
        copyRefreshJob = nil
        closeCopyListing(force: true)
    }

    func cancelLocal() {
        localListingJob?.cancel()
        localListingJob = nil
        localListingRequest = UUID()
        loadingLocal = false
    }

    func navigateLocal(_ path: String, preferredPaths: [String], recoveringMissingDirectory: Bool,
                       completion: @escaping (Result<LocalListing, Error>) -> Void) -> Task<Void, Never>? {
        localListingJob?.cancel()
        let request = UUID()
        localListingRequest = request
        loadingLocal = true
        localListingJob = Task { [weak self] in
            defer {
                if let self, self.localListingRequest == request {
                    self.loadingLocal = false
                    self.localListingJob = nil
                }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    var attempted = Set<String>()
                    for candidate in preferredPaths where attempted.insert(candidate).inserted {
                        try Task.checkCancellation()
                        if let directory = try? Self.readLocalDirectory(candidate) { return directory }
                    }
                    return try Self.readDirectory(path, recoveringMissingDirectory: recoveringMissingDirectory, using: { try Self.readLocalDirectory($0) })
                }
                let directory = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard self?.localListingRequest == request else { return }
                completion(.success(directory))
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self?.localListingRequest == request else { return }
                completion(.failure(error))
            }
        }
        return localListingJob
    }

    nonisolated private static func readDirectory<T>(_ path: String, recoveringMissingDirectory: Bool, using read: (String) throws -> T) throws -> T {
        var candidate = path
        while true {
            do {
                return try read(candidate)
            } catch {
                let failure = error as NSError
                let missing = (failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT))
                    || (failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError)
                let parent = (candidate as NSString).deletingLastPathComponent
                guard recoveringMissingDirectory, missing, !parent.isEmpty, parent != candidate else { throw error }
                candidate = parent
            }
        }
    }

    nonisolated static func readLocalDirectory(_ path: String, includeDotEntries: Bool = false) throws -> LocalListing {
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true).resolvingSymlinksInPath()
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path) + (includeDotEntries ? [".", ".."] : [])
        let entries = try names.compactMap { name -> BrowserFile? in
            try Task.checkCancellation()
            let path = name == "." || name == ".." ? url.appendingPathComponent(name).path : try BrowserFile.join(url.path, name)
            guard let attrs = try SFTPClient.localAttributes(path) else { return nil }
            let metadata = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
            return BrowserFile(name: name, path: path, isDirectory: attrs.isDirectory, isSymlink: attrs.isSymlink,
                               size: attrs.size, modified: attrs.modified, localIdentity: attrs.localIdentity,
                               ownerName: metadata[.ownerAccountName] as? String,
                               groupName: metadata[.groupOwnerAccountName] as? String,
                               permissions: attrs.permissions, owner: attrs.owner, group: attrs.group,
                               linkCount: (metadata[.referenceCount] as? NSNumber)?.uint64Value).resolvingLocalLink()
        }
        return (url.path, BrowserFile.sorted(entries), SFTPClient.localAvailableBytes(url.path))
    }

    nonisolated static func readRemoteDirectory(_ path: String, logicalPath: String?, client: SFTPClient,
                                                restoring: Bool, recoveringMissingDirectory: Bool) throws
        -> (String, SFTPClient.BrowserListing, String) {
        do {
            return try Self.readDirectory(path.isEmpty ? "." : path, recoveringMissingDirectory: recoveringMissingDirectory) { candidate in
                let canonical = try BrowserDirectory.resolveDirectory(candidate, route: logicalPath, client: client)
                return (canonical, try client.directoryListing(canonical), logicalPath ?? candidate)
            }
        } catch is SFTPStatus where restoring && path != "." {
            let home = try client.canonical(".")
            return (home, try client.directoryListing(home), home)
        }
    }

    func refreshWatchedDirectory(_ path: String, rightPane: Bool, canApply: () -> Bool, apply: (LocalListing) -> Void) async -> Bool {
        let request = localListingRequest
        let worker = Task.detached(priority: .utility) { () throws -> LocalListing in
            // Either pane can inherit /tmp or /private/tmp after swapping. Keep row IDs
            // in the spelling used by the original listing, even when Foundation shortens it.
            let resolved = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
            if !rightPane, resolved.utf8.elementsEqual(path.utf8) { return try Self.readLocalDirectory(path) }
            let local = SFTPClient(localFilesystem: true, arguments: [])
            if !resolved.utf8.elementsEqual(path.utf8) {
                guard try local.canonical(path).utf8.elementsEqual(path.utf8) else { throw CancellationError() }
            }
            let listing = try local.directoryListing(path)
            return (path, listing.files, listing.available)
        }
        let result = await withTaskCancellationHandler {
            await worker.result
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return true }
        guard canApply(), request == localListingRequest else { return false }
        guard case let .success(directory) = result, directory.path == path else { return true }
        apply(directory)
        return true
    }

    private struct CopyListingStamp: Sendable {
        let request: UUID
        let modified: Date?
        let listedAt = ContinuousClock.now

        func needsListing(_ current: Date?) -> Bool {
            // SFTP v3 timestamps have second precision. In-place writes may
            // also leave the directory timestamp unchanged.
            current != modified || listedAt.duration(to: .now) >= .seconds(5)
        }
    }

    func stopCopyBrowsing() {
        copyRefreshJob?.cancel()
        copyRefreshJob = nil
        if !loadingCopyDirectory { closeCopyListing() }
    }

    func startCopyBrowsing(client: SFTPClient, left: BrowserPaneState, right: BrowserPaneState,
                           queue: SFTPTransferQueue, updateRemote: @escaping (SFTPClient.BrowserListing) -> Void,
                           updateLocal: @escaping (String) async -> Bool) {
        copyRefreshJob?.cancel()
        copyRefreshJob = Task { [weak self] in
            guard let self else { return }
            async let local: Void = self.refreshDuringCopy(pane: left, queue: queue) { path, previous in
                let request = self.localListingRequest
                let modified = await Task.detached(priority: .utility) {
                    try? SFTPClient.localAttributes(path)?.modified
                }.value
                guard !Task.isCancelled, request == self.localListingRequest, previous?.needsListing(modified) != false,
                      !self.loadingLocal, left.directory.canonicalPath == path,
                      await updateLocal(path) else { return nil }
                return CopyListingStamp(request: request, modified: modified)
            }
            async let remote: Void = self.refreshDuringCopy(pane: right, queue: queue, remote: true) { path, previous in
                let request = self.copyDirectoryRequest
                let (modified, listing) = try await self.browsingChannel(client).perform { channel in
                    let modified = try? channel.attributes(path)?.modified
                    let listing = previous?.needsListing(modified) == false ? nil : try channel.directoryListing(path)
                    return (modified, listing)
                }
                guard !Task.isCancelled, self.copyDirectoryRequest == request,
                      right.directory.canonicalPath == path, let listing else { return nil }
                updateRemote(listing)
                return CopyListingStamp(request: request, modified: modified)
            }
            _ = await (local, remote)
        }
    }

    private func refreshDuringCopy(pane: BrowserPaneState, queue: SFTPTransferQueue, remote: Bool = false,
                                   refresh: @MainActor (String, CopyListingStamp?) async throws -> CopyListingStamp?) async {
        var stamp: CopyListingStamp?
        while !Task.isCancelled {
            let count = pane.files.count
            do { try await Task.sleep(for: .seconds(count >= 1000 ? 3 : 1)) }
            catch { return }
            guard !Task.isCancelled else { return }
            if queue.paused { continue }
            let path = pane.directory.canonicalPath
            guard !path.isEmpty, !(remote ? loadingCopyDirectory : loadingLocal) else { continue }
            // Keep polling SFTP, SMB and panes without a working filesystem observer.
            if pane.watcher.activePath == path { continue }
            let request = remote ? copyDirectoryRequest : localListingRequest
            let previous = stamp?.request == request ? stamp : nil
            do {
                if let updated = try await refresh(path, previous) { stamp = updated }
            } catch is CancellationError { return }
            catch { stamp = nil }
        }
    }

    func readDuringCopy<T>(client: SFTPClient, work: @escaping (SFTPClient) throws -> T) async throws -> T {
        pendingCopyReads += 1
        defer {
            pendingCopyReads -= 1
            if copyRefreshJob == nil && !loadingCopyDirectory { closeCopyListing() }
        }
        return try await browsingChannel(client).perform(work)
    }

    private func browsingChannel(_ client: SFTPClient) -> SFTPClient {
        if let channel = copyListingClient { return channel }
        let channel = client.independentChannel()
        copyListingClient = channel
        return channel
    }

    func closeCopyListing(force: Bool = false) {
        copyDirectoryRequest = UUID()
        copyListingJob?.cancel(); copyListingJob = nil
        navigationClient?.shutdown(); navigationClient = nil
        loadingCopyDirectory = false
        guard force || pendingCopyReads == 0 else { return }
        copyListingClient?.shutdown(); copyListingClient = nil
    }

    func navigateDuringCopy(_ path: String, logicalPath: String?, client: SFTPClient, pane: BrowserPaneState,
                            apply: @escaping (RemoteListing) -> Void,
                            refresh: @escaping (SFTPClient.BrowserListing) -> Void,
                            failure: @escaping (Error) -> Void) {
        // Only navigation owns this channel. Preview reads and refreshes can continue independently.
        if let copyListingJob {
            copyListingJob.cancel()
            navigationClient?.shutdown()
            navigationClient = nil
        }
        let channel = navigationClient ?? client.independentChannel()
        navigationClient = channel
        let request = UUID(); copyDirectoryRequest = request
        loadingCopyDirectory = true
        copyListingJob = Task { [weak self] in
            do {
                let directory = try await channel.perform { channel in
                    let canonical = try BrowserDirectory.resolveDirectory(path.isEmpty ? "." : path, route: logicalPath, client: channel)
                    return (path: canonical, listing: try channel.directoryListing(canonical))
                }
                try Task.checkCancellation()
                guard self?.copyDirectoryRequest == request else { return }
                apply(directory)
            } catch is CancellationError { }
            catch {
                if self?.copyDirectoryRequest == request { failure(error) }
            }
            guard let self, self.copyDirectoryRequest == request else { return }
            if self.copyRefreshJob == nil {
                // Finish on this read-only channel; never start another busy operation
                // after the copy has already completed or clear its error.
                let finalPath = pane.directory.canonicalPath
                do {
                    let listing = try await channel.perform { try $0.directoryListing(finalPath) }
                    guard self.copyDirectoryRequest == request else { return }
                    if pane.directory.canonicalPath == finalPath {
                        refresh(listing)
                    }
                } catch { }
            }
            guard self.copyDirectoryRequest == request else { return }
            self.loadingCopyDirectory = false; self.copyListingJob = nil
            if self.copyRefreshJob == nil {
                self.closeCopyListing()
            }
        }
    }
}
