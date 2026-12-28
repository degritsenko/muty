import Foundation
import Darwin

@MainActor
final class DirectoryWatcher {
    private var active: (path: String, descriptor: Int32)?
    var activePath: String? { active?.path }

    func watch(_ watchedPath: String, refresh: @MainActor () async -> Bool) async {
        var retryDelay = 250
        while !Task.isCancelled {
            let descriptor = open(watchedPath, O_EVTONLY | O_CLOEXEC | O_DIRECTORY)
            if descriptor >= 0 {
                active = (watchedPath, descriptor)
                await Self.observe(descriptor, refresh: refresh)
                if active?.descriptor == descriptor { active = nil }
                retryDelay = 250
            } else if errno != ENOENT && errno != ENOTDIR && errno != ESTALE {
                return
            }
            do { try await Task.sleep(for: .milliseconds(retryDelay)) }
            catch { return }
            retryDelay = min(4000, retryDelay * 2)
        }
    }

    @MainActor private static func observe(_ descriptor: Int32, refresh: @MainActor () async -> Bool) async {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .main
        )
        let (events, continuation) = AsyncStream<ContinuousClock.Instant>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var latest = ContinuousClock.now
        var invalidated = false
        source.setEventHandler { [weak source] in
            MainActor.assumeIsolated {
                guard let source else { return }
                if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                    invalidated = true
                    continuation.finish()
                    return
                }
                latest = .now
                continuation.yield(latest)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.activate()
        defer { source.cancel(); continuation.finish() }

        // Reconcile changes between the initial listing and opening the watcher.
        continuation.yield(latest)
        var covered: ContinuousClock.Instant?
        for await event in events {
            if let covered, event <= covered { continue }
            // Wait for a quiet interval, but keep busy directories updating.
            let deadline = event + .seconds(1)
            var retry = event
            while !Task.isCancelled && !invalidated {
                let due = max(retry, min(deadline, latest + .milliseconds(250)))
                if ContinuousClock.now >= due {
                    let started = ContinuousClock.now
                    if await refresh() {
                        covered = started
                        break
                    }
                    retry = .now + .milliseconds(250)
                    continue
                }
                do { try await Task.sleep(until: due, clock: .continuous) }
                catch { return }
            }
        }
    }
}
