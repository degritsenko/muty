import SwiftUI
import AppKit
import Carbon.HIToolbox
import struct SwiftTerm.SearchOptions

struct SessionManagerCommands: NSViewRepresentable {
    enum FileAction {
        case goToFolder, parent, open, back, forward, refresh, newFile, newFolder, toggleHidden, copyPath

        init?(key: Int, modifiers: NSEvent.ModifierFlags) {
            switch (key, modifiers) {
            case (kVK_ANSI_G, [.command, .shift]): self = .goToFolder
            case (kVK_UpArrow, .option): self = .parent
            case (kVK_DownArrow, .option): self = .open
            case (kVK_ANSI_LeftBracket, .command): self = .back
            case (kVK_ANSI_RightBracket, .command): self = .forward
            case (kVK_ANSI_R, .command): self = .refresh
            case (kVK_ANSI_N, [.command, .option]): self = .newFile
            case (kVK_ANSI_N, [.command, .shift]): self = .newFolder
            case (kVK_ANSI_Period, [.command, .shift]): self = .toggleHidden
            case (kVK_ANSI_C, [.command, .option]): self = .copyPath
            default: return nil
            }
        }
    }

    var active: Bool
    var fileTableIdentifier: NSUserInterfaceItemIdentifier?
    var copy: () -> Void
    var cut: () -> Void
    var paste: () -> Void
    var filterFocused = false
    var fileAction: ((FileAction) -> Void)? = nil
    var properties: (() -> Void)? = nil
    final class Coordinator {
        var monitor: Any?
        var parent: SessionManagerCommands
        weak var view: NSView?
        init(_ parent: SessionManagerCommands) { self.parent = parent }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(); context.coordinator.view = view
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator = context.coordinator] event in
            guard let coordinator, coordinator.parent.active, event.window === coordinator.view?.window else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
            if coordinator.parent.filterFocused, let perform = coordinator.parent.fileAction,
               FileAction(key: Int(event.keyCode), modifiers: modifiers) == .goToFolder {
                if !event.isARepeat { perform(.goToFolder) }
                return nil
            }
            guard let table = event.window?.firstResponder as? NSTableView else { return event }
            if let expectedIdentifier = coordinator.parent.fileTableIdentifier {
                guard table.identifier == expectedIdentifier else { return event }
                if let perform = coordinator.parent.fileAction,
                   let action = FileAction(key: Int(event.keyCode), modifiers: modifiers) {
                    if !event.isARepeat { perform(action) }
                    return nil
                }
            } else {
                guard table.autosaveName != SFTPFileTableIdentity.name(remote: false),
                      table.autosaveName != SFTPFileTableIdentity.name(remote: true) else { return event }
            }
            let arrow = Int(event.keyCode) == kVK_UpArrow || Int(event.keyCode) == kVK_DownArrow
            if coordinator.parent.fileTableIdentifier != nil, arrow,
               modifiers.isEmpty || modifiers == .command {
                guard table.numberOfRows > 0 else { return nil }
                let up = Int(event.keyCode) == kVK_UpArrow
                let current = table.selectedRow
                let row: Int
                if modifiers == .command {
                    row = up ? 0 : table.numberOfRows - 1
                } else if current < 0 {
                    row = up ? table.numberOfRows - 1 : 0
                } else {
                    row = min(table.numberOfRows - 1, max(0, current + (up ? -1 : 1)))
                }
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if let scroll = table.enclosingScrollView {
                    let clip = scroll.contentView
                    let rect = table.rect(ofRow: row)
                    var origin = clip.bounds.origin
                    if rect.minY < clip.bounds.minY { origin.y = rect.minY }
                    else if rect.maxY > clip.bounds.maxY { origin.y = rect.maxY - clip.bounds.height }
                    let constrained = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size))
                    // Arrow navigation must not adjust the horizontal viewport.
                    if constrained.origin.y != clip.bounds.origin.y {
                        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: constrained.origin.y))
                        scroll.reflectScrolledClipView(clip)
                    }
                }
                return nil
            }
            guard modifiers == .command else { return event }
            switch Int(event.keyCode) {
            case kVK_ANSI_C: coordinator.parent.copy()
            case kVK_ANSI_X: coordinator.parent.cut()
            case kVK_ANSI_V: coordinator.parent.paste()
            case kVK_ANSI_I:
                guard let properties = coordinator.parent.properties else { return event }
                properties()
            default: return event
            }
            return nil
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.parent = self }
}

struct TerminalSearchField: NSViewRepresentable {
    static let toolbarFont = SavedSessionSearchField.toolbarFont
    @Binding var text: String
    @Binding var options: SearchOptions
    let request: UUID
    var cancel: (() -> Void)? = nil
    var focusOnAppear = false
    var submit: (Bool) -> Void
    final class Coordinator: NSObject, NSSearchFieldDelegate, NSMenuItemValidation {
        private let modes: [(String, WritableKeyPath<SearchOptions, Bool>)] = [
            ("Match Case", \.caseSensitive),
            ("Whole Words", \.wholeWord),
            ("Regular Expression", \.regex)
        ]

        func makeSearchMenu() -> NSMenu {
            let menu = NSMenu()
            for (index, mode) in modes.enumerated() {
                let item = menu.addItem(withTitle: mode.0, action: #selector(toggleMode(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
            }
            return menu
        }

        func validateMenuItem(_ item: NSMenuItem) -> Bool {
            guard modes.indices.contains(item.tag) else { return false }
            item.state = parent.options[keyPath: modes[item.tag].1] ? .on : .off
            return true
        }

        @objc private func toggleMode(_ item: NSMenuItem) {
            guard modes.indices.contains(item.tag) else { return }
            parent.options[keyPath: modes[item.tag].1].toggle()
        }

        var parent: TerminalSearchField
        var lastRequest: UUID
        init(_ parent: TerminalSearchField) { self.parent = parent; self.lastRequest = parent.request }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { parent.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) ||
                commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
                parent.submit(NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let cancel = parent.cancel {
                cancel()
                return true
            }
            return false
        }
        @objc func search(_ sender: NSSearchField) { parent.text = sender.stringValue; parent.submit(false) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField(); field.placeholderString = "Find in terminal"; field.controlSize = .small
        field.font = Self.toolbarFont
        field.searchMenuTemplate = context.coordinator.makeSearchMenu()
        field.delegate = context.coordinator; field.target = context.coordinator; field.action = #selector(Coordinator.search(_:))
        field.sendsSearchStringImmediately = false; field.sendsWholeSearchString = true
        field.setAccessibilityLabel("Find in terminal")
        if focusOnAppear {
            DispatchQueue.main.async { field.window?.makeFirstResponder(field); field.selectText(nil) }
        }
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.lastRequest != request {
            context.coordinator.lastRequest = request
            DispatchQueue.main.async { field.window?.makeFirstResponder(field); field.selectText(nil) }
        }
    }
}
