import Foundation
import Observation

@MainActor
@Observable
final class BrowserPaneState {
    let watcher = DirectoryWatcher()
    private(set) var directory: BrowserDirectory
    private(set) var history = DirectoryHistory()
    private(set) var files: [BrowserFile] = []
    private(set) var filesRevision: UInt64 = 0
    @ObservationIgnored private(set) var resolvedLinksRevision: UInt64?
    var sortOrder = [KeyPathComparator(\BrowserFile.name)]
    var filterVisible = false
    var nameFilter = ""
    var blocksPaneCommands = false
    var selection = Set<String>()
    var availableBytes: UInt64?

    var selectedFiles: [BrowserFile] { files.filter { selection.contains($0.id) } }

    init(path: String) {
        directory = BrowserDirectory(canonicalPath: path)
    }

    func navigate(to next: BrowserDirectory, historyPosition: Int?) {
        directory = next
        history.record(next.logicalPath, position: historyPosition)
    }

    func replaceFiles(_ entries: [BrowserFile], available: UInt64?) {
        availableBytes = available
        files = entries
        // Track every listing, even when filenames compare equal under Unicode normalization.
        filesRevision &+= 1
        resolvedLinksRevision = nil
    }

    func applyResolvedLinks(_ entries: [BrowserFile], forRevision revision: UInt64) {
        guard filesRevision == revision else { return }
        files = entries
        filesRevision &+= 1
        resolvedLinksRevision = filesRevision
    }
}
