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

    @objc func findText() {
        bar.isHidden = false
        updateSearchHighlights()
        revealSearchMatch(at: 0)
        editor.window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    @objc func closeSearch() {
        bar.isHidden = true
        updateSearchHighlights()
        editor.window?.makeFirstResponder(editor)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === searchField else { return }
        updateSearchHighlights()
        revealSearchMatch(at: 0)
    }

    func updateSearchHighlights() {
        guard let layout = editor.layoutManager else { return }
        let text = editor.string as NSString
        let fullRange = NSRange(location: 0, length: text.length)
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        searchMatches.removeAll()
        searchIndex = nil
        let query = searchField.stringValue
        guard !bar.isHidden, !query.isEmpty else { return }
        var pending = fullRange
        while pending.length > 0 {
            let match = text.range(of: query, options: [.caseInsensitive, .literal], range: pending)
            guard match.location != NSNotFound, match.length > 0 else { break }
            searchMatches.append(match)
            layout.addTemporaryAttributes([.backgroundColor: highlight], forCharacterRange: match)
            pending = NSRange(location: NSMaxRange(match), length: text.length - NSMaxRange(match))
        }
    }

    private func revealSearchMatch(at index: Int) {
        guard searchMatches.indices.contains(index) else { return }
        guard let layout = editor.layoutManager else { return }
        if let previous = searchIndex {
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: searchMatches[previous])
            layout.addTemporaryAttribute(.backgroundColor, value: highlight, forCharacterRange: searchMatches[previous])
        }
        layout.addTemporaryAttributes([.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black],
                                      forCharacterRange: searchMatches[index])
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
}
