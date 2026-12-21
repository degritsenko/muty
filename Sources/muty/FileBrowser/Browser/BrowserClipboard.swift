import AppKit
import Observation

/// File operations stay scoped to the browser that owns the connection.
/// Only Copy Path writes to the system pasteboard.
@MainActor
@Observable
final class BrowserClipboard {
    struct Snapshot: Sendable {
        let id = UUID()
        var files: [BrowserFile]
        let sourceDirectory: BrowserDirectory
        let remote: Bool
        let cut: Bool
    }

    private var contents: Snapshot?
    var hasFiles: Bool { contents != nil }

    func copy(_ ids: Set<String>, from pane: BrowserPaneState, remote: Bool, cut: Bool,
              validateMove: ([String], Bool) throws -> Void) throws -> Bool {
        let files = pane.files.filter { ids.contains($0.id) }
        guard !files.isEmpty else { return false }
        if cut { try validateMove(files.map(\.path), remote) }
        contents = Snapshot(files: files, sourceDirectory: pane.directory, remote: remote, cut: cut)
        return true
    }

    func snapshotForPaste(validateMove: ([String], Bool) throws -> Void) throws -> Snapshot? {
        guard let contents else { return nil }
        // An editor may have opened since Cut.
        if contents.cut { try validateMove(contents.files.map(\.path), contents.remote) }
        return contents
    }

    func completeMove(_ path: String, clipboardID: UUID) {
        guard contents?.id == clipboardID else { return }
        let id = BrowserFile.selectionID(path)
        contents?.files.removeAll { $0.id == id }
        if contents?.files.isEmpty == true { contents = nil }
    }

    static func copyPaths(_ ids: Set<String>, files: [BrowserFile], directory: BrowserDirectory) {
        let paths = ids.isEmpty ? [directory.logicalPath] : files.filter { ids.contains($0.id) }.map { file in
            (try? directory.childPath(file.name)) ?? file.path
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }
}
