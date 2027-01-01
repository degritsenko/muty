import AppKit

@MainActor final class BrowserFileActionPanel: FormPanel, NSTextFieldDelegate {
    private let input = NSTextField()
    private var submit: ((String) throws -> Void)?
    private var resolved: BrowserDirectory?

    init(title: String, action: String, paths: [String] = [], directory: BrowserDirectory? = nil, name: String? = nil) {
        let count = paths.count > 1 ? " (\(paths.count) items)" : ""
        super.init(title: title + count, width: name == nil ? 460 : 340, submitTitle: action, action: #selector(accept))
        if paths.count == 1 {
            let source = NSTextField(labelWithString: paths[0])
            source.lineBreakMode = .byTruncatingMiddle
            source.toolTip = paths[0]
            addField(source, label: directory == nil ? nil : "From", height: 20)
        } else if !paths.isEmpty {
            let scroll = NSTextView.scrollableTextView()
            scroll.drawsBackground = false
            scroll.autohidesScrollers = true
            if let list = scroll.documentView as? NSTextView {
                list.isEditable = false
                list.drawsBackground = false
                list.font = .systemFont(ofSize: 13)
                list.string = paths.joined(separator: "\n")
            }
            addField(scroll, label: directory == nil ? nil : "From", height: CGFloat(min(paths.count, 4)) * 20)
        }
        if let value = name ?? directory?.logicalPath {
            let label = name == nil ? "Destination folder" : "Bookmark name"
            input.placeholderString = label
            input.setAccessibilityLabel(label)
            input.usesSingleLineMode = true
            input.stringValue = value
            input.toolTip = directory?.displayPath
            input.delegate = self
            input.target = self
            input.action = #selector(accept)
            addField(input, label: name == nil ? "To" : nil, height: 24)
            submitButton.isEnabled = !value.isEmpty
        }
        let stops = (input.superview == nil ? [] : [input as NSView]) + [submitButton, cancelAction]
        initialFirstResponder = stops.first
        setTabOrder(stops)
        fitRows()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func addField(_ view: NSView, label: String?, height: CGFloat) {
        guard let label else { return addRow(view, height: height) }
        let row = NSView()
        let caption = NSTextField(labelWithString: label)
        caption.textColor = .secondaryLabelColor
        caption.frame = NSRect(x: 0, y: height - 20, width: 40, height: 20)
        view.frame = NSRect(x: 48, y: 0, width: rowWidth - 48, height: height)
        row.addSubview(caption)
        row.addSubview(view)
        addRow(row, height: height)
    }

    func controlTextDidChange(_ notification: Notification) {
        input.toolTip = nil
        showMessage("")
        submitButton.isEnabled = !input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func accept() {
        guard submitButton.isEnabled else { return }
        guard let submit else { finish(.alertFirstButtonReturn); return }
        do { try submit(input.stringValue) }
        catch { showMessage(error.localizedDescription, isFailure: true); makeFirstResponder(input) }
    }

    func addBookmark(_ save: @escaping (String) throws -> Void) {
        submit = { [unowned self] in
            try save($0.trimmingCharacters(in: .whitespacesAndNewlines))
            finish(.alertFirstButtonReturn)
        }
        run()
    }

    func chooseDirectory(_ original: BrowserDirectory, using executor: SFTPClient, remote: Bool) -> BrowserDirectory? {
        defer { executor.shutdown() }
        submit = { [unowned self] path in
            if path.utf8.elementsEqual(original.logicalPath.utf8) { return finish(.alertFirstButtonReturn) }
            let home = !remote && (path == "~" || path.hasPrefix("~/"))
            guard !path.contains("\0"), path.hasPrefix("/") || home else {
                throw MutyError("Enter an absolute folder path.")
            }
            input.isEnabled = false
            submitButton.isEnabled = false
            showMessage("Checking destination…")
            Task.detached { [weak self] in
                let result: Result<BrowserDirectory, Error>
                do {
                    result = .success(try await executor.perform { client in
                        let canonical = try client.canonical(path)
                        guard try client.attributes(canonical)?.isDirectory == true else {
                            throw MutyError("Destination is not a folder.")
                        }
                        return BrowserDirectory(canonicalPath: canonical, requested: remote ? path : nil)
                    })
                } catch { result = .failure(error) }
                RunLoop.main.perform(inModes: [.modalPanel, .default]) { [weak self] in
                    MainActor.assumeIsolated { self?.checked(result) }
                }
            }
        }
        guard run() == .alertFirstButtonReturn else { return nil }
        return input.stringValue.utf8.elementsEqual(original.logicalPath.utf8) ? original : resolved
    }

    private func checked(_ result: Result<BrowserDirectory, Error>) {
        guard !finished else { return }
        do {
            resolved = try result.get()
            finish(.alertFirstButtonReturn)
        } catch {
            input.isEnabled = true
            submitButton.isEnabled = true
            showMessage(error.localizedDescription, isFailure: true)
            makeFirstResponder(input)
        }
    }
}
