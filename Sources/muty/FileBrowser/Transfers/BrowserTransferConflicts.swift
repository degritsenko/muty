import AppKit

@MainActor
enum BrowserTransferConflicts {
    enum MoveConflictKind: Hashable { case files, folders, other }
    enum MoveConflictChoice { case skip, keepBoth, replace, merge, cancel }

    static func resolveMoveConflict(_ path: String, kind: MoveConflictKind) -> (choice: MoveConflictChoice, applyToAll: Bool) {
        var buttons = ["Skip", "Keep Both"]
        if kind == .folders { buttons.append("Merge") }
        if kind == .files { buttons.append("Replace") }
        buttons.append("Cancel Move")
        let checkbox = ModalButton(checkboxWithTitle: "Apply to all conflicts of this type", target: nil, action: nil)
        let panel = ConfirmationPanel(title: "An item already exists", text: path, buttons: buttons,
                                      cancelIndex: buttons.count - 1, checkbox: checkbox)
        let choice: MoveConflictChoice
        switch panel.run() {
        case .alertFirstButtonReturn: choice = .skip
        case .alertSecondButtonReturn: choice = .keepBoth
        case .alertThirdButtonReturn where kind == .folders: choice = .merge
        case .alertThirdButtonReturn where kind == .files: choice = .replace
        default: choice = .cancel
        }
        return (choice, checkbox.state == .on)
    }

    static func resolveConflict(_ transfer: SFTPTransfer, localOnly: Bool) -> SFTPConflictResolution {
        let directoryConflict = localOnly && transfer.isDirectory
        let canReplace = transfer.replacementAllowed != false
        let buttons = (canReplace ? ["Replace"] : []) + ["Skip", "Keep Both", "Cancel Queue"]
        let checkbox = ModalButton(checkboxWithTitle: "Apply to all conflicts in this batch", target: nil, action: nil)
        let panel = ConfirmationPanel(title: directoryConflict ? "Folder already exists" : "File already exists",
                                      text: transfer.destination, buttons: buttons, cancelIndex: buttons.count - 1, checkbox: checkbox)
        let index = panel.run().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let choices: [SFTPConflictResolution.Choice] = canReplace ? [.replace, .skip, .keepBoth, .cancel] : [.skip, .keepBoth, .cancel]
        return SFTPConflictResolution(choice: choices.indices.contains(index) ? choices[index] : .cancel,
                                      applyToAll: checkbox.state == .on)
    }
}
