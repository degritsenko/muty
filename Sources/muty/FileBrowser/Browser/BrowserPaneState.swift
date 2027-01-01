import Foundation
import Observation

struct BrowserIssue {
    let id = UUID()
    let message: String
    let isFailure: Bool
    let retryPath: String?

    init(_ message: String, isFailure: Bool = true, retryPath: String? = nil) {
        self.message = message
        self.isFailure = isFailure
        self.retryPath = retryPath
    }
}

@MainActor
@Observable
final class BrowserPaneState {
    var issue: BrowserIssue?
    var temporaryNotice: String?

    func report(_ error: Error, preserving: Bool = false, retryPath: String? = nil) {
        guard !(error is CancellationError), !preserving || issue == nil else { return }
        issue = BrowserIssue(error.localizedDescription, retryPath: retryPath)
    }

    func showUnavailableLink(_ name: String) {
        issue = BrowserIssue("The target of “" + name + "” is unavailable.")
    }

    let watcher = DirectoryWatcher()
    private(set) var directory: BrowserDirectory
    private(set) var history = DirectoryHistory()
    private(set) var files: [BrowserFile] = []
    private(set) var filesRevision: UInt64 = 0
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

    func navigate(to next: BrowserDirectory, historyPosition: Int?, preservingError: Bool = false) {
        if !preservingError {
            issue = nil
            temporaryNotice = nil
        }
        directory = next
        history.record(next.logicalPath, position: historyPosition)
    }

    func replaceFiles(_ entries: [BrowserFile], available: UInt64?) {
        availableBytes = available
        files = entries
        // Track every listing, even when filenames compare equal under Unicode normalization.
        filesRevision &+= 1
    }
}
