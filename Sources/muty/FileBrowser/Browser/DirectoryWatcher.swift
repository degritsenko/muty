import Foundation
import Darwin

enum DirectoryWatcher {
    @MainActor static func watch(_ watchedPath: String, refresh: @MainActor () async -> Bool) async {
        let descriptor = open(watchedPath, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .global()
        )
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        source.setEventHandler { continuation.yield(()) }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        defer { source.cancel(); continuation.finish() }

        // Reconcile changes between the initial listing and opening the watcher.
        continuation.yield(())
        for await _ in events {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                if await refresh() { break }
            }
        }
    }
}
