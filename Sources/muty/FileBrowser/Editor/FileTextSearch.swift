import AppKit

@MainActor final class FileTextSearch: NSObject, NSSearchFieldDelegate {
    let editor: NSTextView
    private let highlight = NSColor.systemYellow.withAlphaComponent(0.32)
    private let searchField = NSSearchField()
    let bar = NSStackView()
    private var searchMatches: [NSRange] = []
    private var searchIndex: Int?

    init(editor: NSTextView) {
        self.editor = editor
        super.init()
        searchField.sendsSearchStringImmediately = false
        searchField.sendsWholeSearchString = true
        searchField.placeholderString = "Find in file"
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(nextSearchMatch)
        bar.spacing = 6
        bar.addArrangedSubview(searchField)
        bar.addArrangedSubview(NSButton(title: "Previous", target: self, action: #selector(previousSearchMatch)))
        bar.addArrangedSubview(NSButton(title: "Next", target: self, action: #selector(nextSearchMatch)))
        bar.addArrangedSubview(NSButton(title: "Done", target: self, action: #selector(closeSearch)))
        bar.isHidden = true
    }

    private var searchTask: Task<Void, Never>?
    private var pendingIndex: Int?
    private var painted: NSRange?

    deinit { searchTask?.cancel() }

    @objc func findText() {
        if bar.isHidden, let clip = editor.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
        }
        bar.isHidden = false
        scheduleSearch(revealFirst: true)
        editor.window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    @objc func closeSearch() {
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        bar.isHidden = true
        updateSearchHighlights()
        editor.window?.makeFirstResponder(editor)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === searchField else { return }
        scheduleSearch(revealFirst: true)
    }

    func updateSearchHighlights() {
        scheduleSearch(revealFirst: false)
    }

    private func scheduleSearch(revealFirst: Bool) {
        searchTask?.cancel()
        searchTask = nil
        searchMatches = []
        searchIndex = nil
        clearHighlights()
        let query = searchField.stringValue
        guard !bar.isHidden, !query.isEmpty else { return }
        pendingIndex = revealFirst ? 0 : nil
        searchTask = Task { [weak self] in
            if (self?.editor.textStorage?.length ?? 0) > 65536 {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled, let text = self?.editor.string else { return }
            let matches = await Self.matches(in: text, query: query)
            guard !Task.isCancelled, let self else { return }
            self.searchTask = nil
            self.searchMatches = matches
            if let index = self.pendingIndex { self.revealSearchMatch(at: index) }
            else { self.paintVisibleMatches() }
        }
    }

    nonisolated static func matches(in string: String, query: String) async -> [NSRange] {
        let text = string as NSString
        var matches: [NSRange] = []
        var pending = NSRange(location: 0, length: text.length)
        while pending.length > 0 {
            if Task.isCancelled { return [] }
            let match = text.range(of: query, options: [.caseInsensitive, .literal], range: pending)
            guard match.location != NSNotFound, match.length > 0 else { break }
            matches.append(match)
            pending = NSRange(location: NSMaxRange(match), length: text.length - NSMaxRange(match))
        }
        return matches
    }

    private func clearHighlights() {
        guard let painted, let layout = editor.layoutManager else { return }
        // Editing can shift temporary attributes beyond the old viewport.
        let range = searchMatches.isEmpty ? NSRange(location: 0, length: editor.textStorage?.length ?? 0) : painted
        self.painted = nil
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
    }

    @objc private func viewportChanged(_ notification: Notification) {
        paintVisibleMatches()
    }

    private func paintVisibleMatches() {
        guard !searchMatches.isEmpty, let layout = editor.layoutManager, let container = editor.textContainer else { return }
        let origin = editor.textContainerOrigin
        let rect = editor.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
        let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        guard visible != painted else { return }
        clearHighlights()
        painted = visible
        // Find the first match intersecting the viewport, including multiline matches.
        var low = 0, high = searchMatches.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(searchMatches[mid]) <= visible.location { low = mid + 1 }
            else { high = mid }
        }
        for index in low..<searchMatches.count {
            let match = searchMatches[index]
            if match.location >= NSMaxRange(visible) { break }
            let range = NSIntersectionRange(match, visible)
            if index == searchIndex {
                layout.addTemporaryAttributes([.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black],
                                              forCharacterRange: range)
            } else {
                layout.addTemporaryAttribute(.backgroundColor, value: highlight, forCharacterRange: range)
            }
        }
    }

    private func revealSearchMatch(at index: Int) {
        guard !searchMatches.isEmpty else { return }
        let count = searchMatches.count
        let wrapped = (index % count + count) % count
        searchIndex = wrapped
        clearHighlights()
        editor.scrollRangeToVisible(searchMatches[wrapped])
        paintVisibleMatches()
    }

    @objc private func nextSearchMatch() {
        if searchTask != nil { pendingIndex = (pendingIndex ?? -1) + 1; return }
        revealSearchMatch(at: (searchIndex ?? -1) + 1)
    }

    @objc private func previousSearchMatch() {
        if searchTask != nil { pendingIndex = (pendingIndex ?? 0) - 1; return }
        revealSearchMatch(at: (searchIndex ?? 0) - 1)
    }
}
