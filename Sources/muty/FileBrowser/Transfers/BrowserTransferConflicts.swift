import AppKit

@MainActor
enum BrowserTransferConflicts {
    enum MoveConflictKind: Hashable { case files, folders, other }
    enum MoveConflictChoice { case skip, keepBoth, replace, merge, cancel }

    static func resolveMoveConflict(_ path: String, kind: MoveConflictKind) -> (choice: MoveConflictChoice, applyToAll: Bool) {
        let alert = NSAlert()
        alert.messageText = "An item already exists"
        alert.informativeText = path
        alert.addButton(withTitle: "Skip")
        alert.addButton(withTitle: "Keep Both")
        if kind == .folders { alert.addButton(withTitle: "Merge") }
        if kind == .files { alert.addButton(withTitle: "Replace") }
        let cancel = alert.addButton(withTitle: "Cancel Move")
        cancel.keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Apply to all conflicts of this type"
        let choice: MoveConflictChoice
        switch alert.runWithoutAnimation() {
        case .alertFirstButtonReturn: choice = .skip
        case .alertSecondButtonReturn: choice = .keepBoth
        case .alertThirdButtonReturn where kind == .folders: choice = .merge
        case .alertThirdButtonReturn where kind == .files: choice = .replace
        default: choice = .cancel
        }
        return (choice, alert.suppressionButton?.state == .on)
    }

    static func resolveConflict(_ transfer: SFTPTransfer, localOnly: Bool) -> SFTPConflictResolution {
        let directoryConflict = localOnly && transfer.isDirectory
        let canReplace = transfer.replacementAllowed != false
        let alert = NSAlert(); alert.messageText = directoryConflict ? "Folder already exists" : "File already exists"
        alert.informativeText = transfer.destination
        if canReplace { alert.addButton(withTitle: "Replace") }
        alert.addButton(withTitle: "Skip")
        alert.addButton(withTitle: "Keep Both"); alert.addButton(withTitle: "Cancel Queue")
        alert.showsSuppressionButton = true; alert.suppressionButton?.title = "Apply to all conflicts in this batch"
        let index = alert.runWithoutAnimation().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let choices: [SFTPConflictResolution.Choice] = canReplace ? [.replace, .skip, .keepBoth, .cancel] : [.skip, .keepBoth, .cancel]
        return SFTPConflictResolution(choice: choices.indices.contains(index) ? choices[index] : .cancel,
                                      applyToAll: alert.suppressionButton?.state == .on)
    }
}
