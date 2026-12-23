import AppKit
import Carbon.HIToolbox

enum TextDocumentReadError: LocalizedError {
    case nonRegularFile

    var errorDescription: String? { "Only regular files can be opened in the editor." }
}

struct RemoteTextSnapshot: Equatable {
    static let maximumBytes: UInt64 = 1_048_576
    let bytes: Data
    let attributes: SFTPAttributes
    init(bytes: Data, attributes: SFTPAttributes) throws {
        guard bytes.count <= Self.maximumBytes else { throw MutyError("The editor supports files up to 1 MiB.") }
        guard let text = String(data: bytes, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else {
            throw MutyError("Only UTF-8 text files can be opened. Binary files are not supported.")
        }
        self.bytes = bytes; self.attributes = attributes
    }
    private var hasBOM: Bool { bytes.starts(with: [0xef, 0xbb, 0xbf]) }
    private var originalText: String { String(decoding: hasBOM ? bytes.dropFirst(3) : bytes[...], as: UTF8.self) }
    var text: String { originalText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
    func encode(_ text: String) -> Data {
        let lineEnding = originalText.contains("\r\n") ? "\r\n" : originalText.contains("\r") ? "\r" : "\n"
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var result = hasBOM ? Data([0xef, 0xbb, 0xbf]) : Data()
        result.append(Data(normalized.replacingOccurrences(of: "\n", with: lineEnding).utf8))
        return result
    }
}

struct RemoteTextConflict: LocalizedError {
    let latest: RemoteTextSnapshot
    var errorDescription: String? {
        "The file changed. Your draft is still available."
    }
}

@MainActor private final class RemoteEditorWindow: NSWindow {
    var saveAction: (() -> Void)?
    var findAction: (() -> Void)?
    var closeSearchAction: (() -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           attachedSheet == nil, NSApp.modalWindow == nil {
            if closeSearchAction?() != true { performClose(nil) }
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch Int(event.keyCode) {
            case kVK_ANSI_S: saveAction?(); return true
            case kVK_ANSI_F: findAction?(); return true
            case kVK_ANSI_W: performClose(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor final class RemoteTextEditor: NSWindowController, NSWindowDelegate, NSTextViewDelegate, NSSearchFieldDelegate {
    private static var openEditors: [UUID: RemoteTextEditor] = [:]

    static func localEditor(blocking paths: [String]) -> RemoteTextEditor? {
        openEditors.values.first { editor in
            editor.local && paths.contains { SFTPTransferAdapter.localItemContains($0, editor.path) }
        }
    }

    static func remoteEditor(blocking paths: [String], endpoint: String, jumpEndpoint: String?) -> RemoteTextEditor? {
        openEditors.values.first { editor in
            !editor.local && !editor.disconnected && editor.endpoint == endpoint && editor.jumpEndpoint == jumpEndpoint &&
                paths.contains { editor.path == $0 || editor.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }
    }

    var jumpEndpoint: String?

    var documentPath: String { path }
    var isOpen: Bool { Self.openEditors[editorID] === self }
    private let editorID = UUID()
    private let editor = NSTextView()
    private let searchField = NSSearchField()
    private let searchBar = NSStackView()
    private var searchMatches: [NSRange] = []
    private var searchIndex: Int?
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let compareButton = NSButton(title: "Compare Versions…", target: nil, action: nil)
    private let reloadButton = NSButton(title: "Reload from Server…", target: nil, action: nil)
    private let reloadDocument: (() async throws -> RemoteTextSnapshot)?
    private let conflictPanel = NSStackView()
    private var draftButton: NSButton?
    private let path: String
    private let endpoint: String?
    private let local: Bool
    private var conflictingSnapshot: RemoteTextSnapshot?
    private var snapshot: RemoteTextSnapshot
    private let readOnly: Bool
    private let usesYAMLIndentation: Bool
    private var saving = false
    private var disconnected = false
    private let saveDocument: (Data, RemoteTextSnapshot) async throws -> RemoteTextSnapshot
    var onClose: (() -> Void)?
    private var dirty: Bool { editor.string != snapshot.text }

    init(path: String, endpoint: String? = nil, snapshot: RemoteTextSnapshot, readOnly: Bool, tabGroupID: UUID, local: Bool = false,
         reload: (() async throws -> RemoteTextSnapshot)? = nil,
         save: @escaping (Data, RemoteTextSnapshot) async throws -> RemoteTextSnapshot) {
        self.local = local
        self.reloadDocument = reload
        self.snapshot = snapshot; self.readOnly = readOnly; self.saveDocument = save
        self.path = path; self.endpoint = endpoint
        usesYAMLIndentation = ["yaml", "yml"].contains((path as NSString).pathExtension.lowercased())
        let window = RemoteEditorWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 580),
                                        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.animationBehavior = .none
        window.title = (readOnly ? "View — " : "Edit — ") + (path as NSString).lastPathComponent + (endpoint.map { " — " + $0 } ?? "")
        window.tabbingIdentifier = "muty.sftp.editor." + tabGroupID.uuidString
        window.tabbingMode = .preferred
        window.minSize = NSSize(width: 500, height: 320); window.delegate = self
        window.isReleasedWhenClosed = false
        window.saveAction = { [weak self] in self?.save() }
        window.findAction = { [weak self] in self?.findText() }
        window.closeSearchAction = { [weak self] in
            guard let self, !self.searchBar.isHidden else { return false }
            self.closeSearch()
            return true
        }
        let pathLabel = NSTextField(wrappingLabelWithString: (endpoint.map { $0 + " · " } ?? "") + path)
        pathLabel.isSelectable = true; pathLabel.font = .systemFont(ofSize: 12); pathLabel.lineBreakMode = .byTruncatingMiddle
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true
        scroll.verticalScrollElasticity = .none
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = true
        scroll.verticalScroller?.controlSize = .small
        scroll.horizontalScroller?.controlSize = .small
        scroll.tile()
        scroll.borderType = .bezelBorder
        if local { reloadButton.title = "Reload from Disk…" }
        editor.isRichText = false; editor.isEditable = !readOnly; editor.isSelectable = true
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false; editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false; editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.isHorizontallyResizable = false; editor.isVerticallyResizable = true
        editor.minSize = NSSize(width: 0, height: 0)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.string = snapshot.text; editor.delegate = self; scroll.documentView = editor
        let find = NSButton(title: "Find…", target: self, action: #selector(findText))
        find.bezelStyle = .rounded
        let saveDraft = NSButton(title: "Save Draft Locally…", target: self, action: #selector(saveDraftClicked))
        draftButton = saveDraft
        saveDraft.bezelStyle = .rounded; saveDraft.isHidden = readOnly
        compareButton.target = self; compareButton.action = #selector(compareClicked)
        compareButton.bezelStyle = .rounded; compareButton.isHidden = true
        reloadButton.target = self; reloadButton.action = #selector(reloadClicked)
        reloadButton.bezelStyle = .rounded; reloadButton.isHidden = true
        saveButton.target = self; saveButton.action = #selector(saveClicked); saveButton.bezelStyle = .rounded
        saveButton.isHidden = readOnly
        let close = NSButton(title: "Close", target: self, action: #selector(closeClicked)); close.bezelStyle = .rounded
        message.font = .systemFont(ofSize: 11); message.textColor = .secondaryLabelColor
        let conflictDraft = NSButton(title: "Save Draft Locally…", target: self, action: #selector(saveDraftClicked))
        conflictDraft.bezelStyle = .rounded
        let conflictActions = RemoteConflictActions(views: [compareButton, reloadButton, conflictDraft])
        conflictActions.spacing = 8
        conflictPanel.orientation = .vertical; conflictPanel.alignment = .leading; conflictPanel.spacing = 6
        conflictPanel.addArrangedSubview(NSTextField(labelWithString: local ? "File changed on disk" : "File changed on server"))
        conflictPanel.addArrangedSubview(conflictActions)
        conflictPanel.isHidden = true
        let buttons = NSStackView(views: [message, find, saveDraft, saveButton, close]); buttons.orientation = .horizontal; buttons.spacing = 8
        message.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let metadata = NSTextField(wrappingLabelWithString: local
            ? "Saving replaces the file. Other hard links still point to the original file."
            : "Saving replaces the file. ACLs, extended attributes, and hard links are not preserved.")
        metadata.font = .systemFont(ofSize: 11)
        metadata.textColor = .secondaryLabelColor
        searchField.placeholderString = "Find in file"
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(nextSearchMatch)
        searchBar.spacing = 6
        searchBar.addArrangedSubview(searchField)
        searchBar.addArrangedSubview(NSButton(title: "Previous", target: self, action: #selector(previousSearchMatch)))
        searchBar.addArrangedSubview(NSButton(title: "Next", target: self, action: #selector(nextSearchMatch)))
        searchBar.addArrangedSubview(NSButton(title: "Done", target: self, action: #selector(closeSearch)))
        searchBar.isHidden = true
        let stack = NSStackView(views: readOnly ? [pathLabel, searchBar, scroll, buttons] : [pathLabel, metadata, conflictPanel, searchBar, scroll, buttons]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        guard let content = window.contentView else { return }
        content.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            searchBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pathLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        if !readOnly { conflictPanel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        conflictActions.widthAnchor.constraint(equalTo: conflictPanel.widthAnchor).isActive = true
        if !readOnly { metadata.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        window.initialFirstResponder = editor
        positionEditor(window)
        update()
    }

    private func positionEditor(_ window: NSWindow) {
        guard let main = NSApp.orderedWindows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "muty" }),
              let screen = main.screen else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        let content = main.convertToScreen(main.contentLayoutRect).intersection(visible)
        guard !content.isEmpty else { window.center(); return }

        // Leave the session strip exposed even when AppKit adds an editor tab bar.
        let top = content.maxY - 44
        let bottom = visible.minY + 8
        let height = max(window.minSize.height, min(window.frame.height, top - bottom - 36))
        let width = min(window.frame.width, visible.width)
        let x = min(max(content.midX - width / 2, visible.minX), visible.maxX - width)
        let y = max(bottom, min(content.midY - height / 2, top - height))
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    static func allowTermination() -> Bool {
        if let saving = openEditors.values.first(where: { $0.saving }) {
            saving.window?.makeKeyAndOrderFront(nil)
            let alert = NSAlert(); alert.messageText = "A file is being saved."
            alert.informativeText = "Wait for saving to finish before quitting."; alert.runWithoutAnimation()
            return false
        }
        guard let dirty = openEditors.values.first(where: { $0.dirty }) else { return true }
        dirty.window?.makeKeyAndOrderFront(nil)
        let alert = NSAlert(); alert.messageText = "Remote files have unsaved changes."
        alert.informativeText = "Review the editor windows before quitting, or discard all unsaved changes."
        alert.addButton(withTitle: "Review Changes"); alert.addButton(withTitle: "Discard Changes and Quit"); alert.addButton(withTitle: "Cancel")
        return alert.runWithoutAnimation() == .alertSecondButtonReturn
    }
    override func showWindow(_ sender: Any?) { Self.openEditors[editorID] = self; super.showWindow(sender) }
    func activate() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        if window.attachedSheet == nil { window.makeFirstResponder(editor) }
    }
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard usesYAMLIndentation, textView.isEditable, commandSelector == #selector(NSResponder.insertTab(_:)) else { return false }
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let lineStart = text.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let prefix = text.substring(with: NSRange(location: lineStart, length: selection.location - lineStart))
        let column = prefix.reduce(0) { column, character in
            column + (character == "\t" ? 2 - column % 2 : 1)
        }
        textView.insertText(String(repeating: " ", count: 2 - column % 2), replacementRange: selection)
        return true
    }
    func textDidChange(_ notification: Notification) {
        if !searchBar.isHidden { updateSearchHighlights() }
        message.stringValue = disconnected ? "SSH connection ended. Your draft remains available to copy." : dirty ? "Unsaved changes" : ""
        update()
    }
    private func update() {
        conflictPanel.isHidden = conflictingSnapshot == nil
        draftButton?.isHidden = readOnly || conflictingSnapshot != nil
        window?.isDocumentEdited = dirty
        saveButton.isEnabled = dirty && !saving && !readOnly && !disconnected
        reloadButton.isEnabled = !saving && !disconnected
        editor.isEditable = !readOnly && !saving
    }
    func connectionEnded() {
        disconnected = true; message.stringValue = "SSH connection ended. Your draft remains available to copy."; update()
    }
    @objc private func findText() {
        searchBar.isHidden = false
        updateSearchHighlights()
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    @objc private func closeSearch() {
        searchBar.isHidden = true
        updateSearchHighlights()
        window?.makeFirstResponder(editor)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === searchField else { return }
        updateSearchHighlights()
        revealSearchMatch(at: 0)
    }

    private func updateSearchHighlights() {
        guard let layout = editor.layoutManager else { return }
        let text = editor.string as NSString
        let fullRange = NSRange(location: 0, length: text.length)
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        searchMatches.removeAll()
        searchIndex = nil
        let query = searchField.stringValue
        guard !searchBar.isHidden, !query.isEmpty else { return }
        var pending = fullRange
        while pending.length > 0 {
            let match = text.range(of: query, options: [.caseInsensitive, .literal], range: pending)
            guard match.location != NSNotFound, match.length > 0 else { break }
            searchMatches.append(match)
            layout.addTemporaryAttributes([.backgroundColor: NSColor.findHighlightColor,
                                           .foregroundColor: NSColor.black], forCharacterRange: match)
            pending = NSRange(location: NSMaxRange(match), length: text.length - NSMaxRange(match))
        }
    }

    private func revealSearchMatch(at index: Int) {
        guard searchMatches.indices.contains(index) else { return }
        searchIndex = index
        editor.scrollRangeToVisible(searchMatches[index])
    }

    @objc private func nextSearchMatch() {
        guard !searchMatches.isEmpty else { return }
        revealSearchMatch(at: ((searchIndex ?? -1) + 1) % searchMatches.count)
    }

    @objc private func previousSearchMatch() {
        guard !searchMatches.isEmpty else { return }
        revealSearchMatch(at: ((searchIndex ?? 0) + searchMatches.count - 1) % searchMatches.count)
    }

    @objc private func saveClicked() { save() }
    @objc private func saveDraftClicked() {
        let panel = NSSavePanel()
        panel.title = "Save Local Draft"
        panel.prompt = "Save Local Draft"
        panel.nameFieldStringValue = (path as NSString).lastPathComponent
        panel.animationBehavior = .none
        let response = ModalPresentation.restoringFocus { panel.runModal() }
        guard response == .OK, let url = panel.url else { return }
        do {
            try ProtectedStorage.write(snapshot.encode(editor.string), to: url)
            message.stringValue = "Draft copy saved locally."
        } catch {
            message.stringValue = error.localizedDescription
        }
    }
    @objc private func reloadClicked() {
        guard !saving, !disconnected, let reloadDocument else { return }
        let alert = NSAlert()
        alert.messageText = local ? "Discard your draft and reload from disk?" : "Discard your draft and reload from server?"
        alert.informativeText = "Your unsaved changes will be lost. Save a local draft first if you want to keep them."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard and Reload")
        guard alert.runWithoutAnimation() == .alertSecondButtonReturn else { return }
        saving = true; message.stringValue = "Reloading…"; update()
        Task { [self] in
            do {
                let latest = try await reloadDocument()
                snapshot = latest; editor.string = latest.text
                updateSearchHighlights()
                editor.undoManager?.removeAllActions()
                conflictingSnapshot = nil; compareButton.isHidden = true; reloadButton.isHidden = true
                message.stringValue = local ? "Reloaded from disk" : "Reloaded from server"
            } catch { message.stringValue = error.localizedDescription }
            saving = false; update()
        }
    }
    @objc private func compareClicked() {
        guard let latest = conflictingSnapshot else { return }
        let server = RemoteTextEditor(path: path, endpoint: endpoint, snapshot: latest, readOnly: true,
                                      tabGroupID: UUID(), local: local) { _, _ in
            throw MutyError("The comparison is read-only.")
        }
        server.window?.title = (local ? "Disk Version — " : "Server Version — ") + (path as NSString).lastPathComponent
        server.window?.tabbingMode = .disallowed
        server.showWindow(nil)
        if let original = window, let comparison = server.window, let visible = original.screen?.visibleFrame {
            let halfWidth = max(500, visible.width / 2)
            original.setFrame(NSRect(x: visible.minX, y: visible.minY, width: halfWidth, height: visible.height), display: true)
            comparison.setFrame(NSRect(x: visible.maxX - halfWidth, y: visible.minY,
                                       width: halfWidth, height: visible.height), display: true)
        }
        server.activate()
    }
    @objc private func closeClicked() { window?.performClose(nil) }
    private func save(closeAfter: Bool = false) {
        guard !saving, !disconnected, !readOnly, dirty else { return }
        let data = snapshot.encode(editor.string), expected = snapshot
        saving = true; message.stringValue = "Saving…"; update()
        Task { [self] in
            do {
                snapshot = try await saveDocument(data, expected)
                conflictingSnapshot = nil; compareButton.isHidden = true; reloadButton.isHidden = true
                message.stringValue = "Saved"; saving = false; update()
                if closeAfter { window?.close() }
            } catch let conflict as RemoteTextConflict {
                conflictingSnapshot = conflict.latest; compareButton.isHidden = false; reloadButton.isHidden = reloadDocument == nil
                saving = false; message.stringValue = conflict.localizedDescription; update()
            } catch {
                saving = false; message.stringValue = error.localizedDescription; update()
            }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !saving else { return false }
        guard dirty else { return true }
        let alert = NSAlert(); alert.messageText = "Save changes before closing?"
        alert.informativeText = "Unsaved changes will be lost."
        let offersSave = !disconnected
        if offersSave { alert.addButton(withTitle: "Save") }
        alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Cancel")
        let result = alert.runWithoutAnimation()
        if !offersSave { return result == .alertFirstButtonReturn }
        if result == .alertFirstButtonReturn { save(closeAfter: true); return false }
        return result == .alertSecondButtonReturn
    }
    func windowWillClose(_ notification: Notification) { onClose?(); Self.openEditors[editorID] = nil }
}

@MainActor private final class RemoteConflictActions: NSStackView {
    override func layout() {
        let desired: NSUserInterfaceLayoutOrientation = bounds.width < 600 ? .vertical : .horizontal
        if orientation != desired { orientation = desired; alignment = desired == .vertical ? .leading : .centerY }
        super.layout()
    }
}
