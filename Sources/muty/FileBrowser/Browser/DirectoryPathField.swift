import SwiftUI

struct DirectoryPathField: View {
    let local: Bool
    let completions: (String, String) async throws -> [String]
    let directory: String
    let retryPath: String?
    let label: String
    let active: Bool
    let highlightPane: Bool
    let request: UUID
    let activate: () -> Void
    let navigate: (String, Bool) -> Void
    let restoreFocus: () -> Void

    @ViewState private var editing = false
    @Environment(\.isEnabled) private var enabled

    private struct Segment: Identifiable {
        let id: Int
        let name: String
        let path: String
    }

    private var segments: [Segment] {
        // Keep remote paths lexical. Never resolve them against the local filesystem.
        var result: [Segment] = []
        if directory.hasPrefix("/") { result.append(Segment(id: 0, name: "/", path: "/")) }
        for part in directory.split(separator: "/") {
            result.append(Segment(id: result.count, name: String(part),
                                  path: String(directory[..<part.endIndex])))
        }
        return result
    }

    private func edit() {
        guard enabled else { return }
        activate()
        editing = true
    }

    private func visit(_ path: String) {
        activate()
        let typed = editing
        editing = false
        if path.utf8.elementsEqual(directory.utf8) { restoreFocus() }
        else { navigate(path, typed) }
    }

    private func segment(_ item: Segment) -> some View {
        Button { visit(item.path) } label: {
            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 2).frame(minHeight: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
            .foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private func trail(_ items: [Segment], head: Int, tail: Int) -> some View {
        HStack(spacing: 2) {
            ForEach(items.prefix(head)) { item in
                segment(item)
                separator
            }
            if head + tail < items.count {
                Menu {
                    ForEach(items.dropFirst(head).dropLast(tail)) { item in
                        Button { visit(item.path) } label: { Text(verbatim: item.name) }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Hidden directories")
                separator
            }
            ForEach(items.suffix(tail)) { item in
                if item.id != items.count - tail { separator }
                segment(item)
            }
        }
    }

    var body: some View {
        Group {
            if editing {
                PathEditor(path: directory, initialValue: retryPath ?? directory, label: label, local: local, completions: completions,
                           submit: visit, cancel: { editing = false; restoreFocus() },
                           blur: { editing = false })
            } else {
                let items = segments
                HStack(spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        trail(items, head: 0, tail: items.count).fixedSize()
                        if items.count > 5 {
                            trail(items, head: 2, tail: 2).fixedSize()
                        }
                        if items.count > 2 {
                            trail(items, head: 1, tail: 1).fixedSize()
                        }
                        trail(items, head: 0, tail: min(1, items.count))
                    }
                    Spacer(minLength: 14)
                }
                .padding(.horizontal, 5)
                .frame(height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .contentShape(Rectangle())
                        .onTapGesture { edit() }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(highlightPane ? Color.accentColor : Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
                .help("Go to Folder (⇧⌘G)")
                .accessibilityAction(named: "Edit Path") { edit() }
            }
        }
        .frame(minWidth: 60, maxWidth: .infinity, minHeight: 24, maxHeight: 24)
        .onChange(of: retryPath) { _, path in
            if path != nil && active && enabled { editing = true }
        }
        .onChange(of: request) { _, _ in if active && !editing { edit() } }
        .onChange(of: active) { _, value in if !value { editing = false } }
        .onChange(of: directory) { _, _ in editing = false }
    }
}

// Let the AppKit field editor consume Tab before it can move focus to the other pane.
private struct PathEditor: NSViewRepresentable {
    let path: String
    let initialValue: String
    let label: String
    let local: Bool
    let completions: (String, String) async throws -> [String]
    let submit: (String) -> Void
    let cancel: () -> Void
    let blur: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.delegate != nil, self.isEnabled,
                      self.window?.isKeyWindow == true, self.currentEditor() == nil else { return }
                // selectText starts editing and selects the path in one focus transition.
                self.selectText(nil)
            }
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.stringValue = initialValue
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel(label)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.isEnabled = context.environment.isEnabled
    }

    static func dismantleNSView(_ field: Field, coordinator: Coordinator) {
        field.delegate = nil
        coordinator.reset()
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PathEditor
        private var lookup: Task<Void, Never>?
        private var choices: [String] = []
        private var showWhenReady = false
        private weak var field: NSControl?
        private weak var editor: NSTextView?
        private var base = ""

        init(_ parent: PathEditor) { self.parent = parent }

        func reset() {
            lookup?.cancel()
            lookup = nil
            choices = []
            showWhenReady = false
        }

        func controlTextDidChange(_ notification: Notification) { reset() }
        func controlTextDidEndEditing(_ notification: Notification) {
            reset()
            guard let field = notification.object as? Field else { return }
            // AppKit can end and restart field editing during a focus change.
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, field.delegate === self, field.currentEditor() == nil else { return }
                self.parent.blur()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                reset()
                parent.submit(textView.string)
            case #selector(NSResponder.cancelOperation(_:)):
                reset()
                parent.cancel()
            case #selector(NSResponder.insertTab(_:)):
                guard !textView.hasMarkedText() else { return false }
                field = control
                editor = textView
                if lookup != nil { showWhenReady = true }
                else if !choices.isEmpty { showMenu() }
                else { complete(textView.string) }
            default: return false
            }
            return true
        }

        private func complete(_ input: String) {
            let split = input.lastIndex(of: "/").map { input.index(after: $0) } ?? input.startIndex
            base = String(input[..<split])
            if !base.hasPrefix("/") && !(parent.local && base.hasPrefix("~/")) {
                base = parent.path + (parent.path.hasSuffix("/") ? "" : "/") + base
            }
            let prefix = String(input[split...])
            lookup = Task { [weak self, parent, base] in
                let names = try? await parent.completions(base, prefix)
                guard !Task.isCancelled, let self else { return }
                self.lookup = nil
                let pendingMenu = self.showWhenReady
                self.showWhenReady = false
                guard let editor = self.editor, editor.window?.firstResponder === editor,
                      editor.string.utf8.elementsEqual(input.utf8) else { return }
                guard let names, let first = names.first else { NSSound.beep(); return }
                if names.count == 1 {
                    self.replace(with: first + "/")
                } else {
                    let common = names.dropFirst().reduce(first) { $0.commonPrefix(with: $1, options: .literal) }
                    if self.base + common != input { self.replace(with: common) }
                    self.choices = names
                    if pendingMenu { self.showMenu() }
                }
            }
        }

        private func replace(with name: String) {
            guard let editor else { return }
            let value = base + name
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }

        private func showMenu() {
            guard let field else { return }
            let menu = NSMenu()
            let limit = 100
            for name in choices.prefix(limit) {
                let item = menu.addItem(withTitle: name + "/", action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
            }
            if choices.count > limit {
                menu.addItem(.separator())
                menu.addItem(withTitle: "Type more to narrow results…", action: nil, keyEquivalent: "")
            }
            let y = field.isFlipped ? field.bounds.maxY : field.bounds.minY
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: field)
        }

        @objc private func choose(_ item: NSMenuItem) {
            replace(with: item.title)
            reset()
        }
    }
}
