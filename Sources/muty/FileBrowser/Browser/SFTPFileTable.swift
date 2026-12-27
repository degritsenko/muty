import SwiftUI

// Configure the AppKit table backing SwiftUI's Table without replacing its selection or drag handling.
struct SFTPInlineNameField: NSViewRepresentable {
    @Binding var text: String
    let enabled: Bool
    let request: UUID?
    let canFocus: () -> Bool
    let submit: () -> Void
    let cancel: () -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SFTPInlineNameField
        init(_ parent: SFTPInlineNameField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) { parent.submit(); return true }
            if selector == #selector(NSResponder.cancelOperation(_:)) { parent.cancel(); return true }
            return false
        }
    }
    final class NameField: NSTextField {
        var request: UUID?
        var handledRequest: UUID?
        var canFocus: (() -> Bool)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusIfRequested() }
        func focusIfRequested() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.isEnabled, let request = self.request,
                      request != self.handledRequest, self.canFocus?() == true,
                      window.isKeyWindow else { return }
                self.handledRequest = request
                window.makeFirstResponder(self)
                self.selectText(nil)
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NameField {
        let field = NameField()
        field.delegate = context.coordinator
        field.isBordered = true; field.bezelStyle = .roundedBezel
        field.isEditable = true; field.isSelectable = true
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        field.placeholderString = "Name"
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    func updateNSView(_ field: NameField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.isEnabled = enabled
        field.request = request; field.canFocus = canFocus
        field.focusIfRequested()
    }
}

enum SFTPFileTableIdentity {
    static func name(remote: Bool) -> NSTableView.AutosaveName {
        NSTableView.AutosaveName(remote ? "muty-sftp-remote-columns" : "muty-sftp-local-columns")
    }
}

@MainActor final class FolderScrollPositions {
    weak var table: NSTableView?
    private var offsets: [(id: String, y: CGFloat)] = []
    private var pending: (request: UUID, y: CGFloat)?

    func remember(_ id: String, row: Int) {
        guard let table, row < table.numberOfRows else { return }
        let rect = table.rect(ofRow: row)
        guard rect.intersects(table.visibleRect) else { return }
        offsets.removeAll { $0.id == id }
        offsets.append((id, rect.minY - table.visibleRect.minY))
        if offsets.count > 100 { offsets.removeFirst() }
    }

    func restore(_ id: String, request: UUID) {
        guard let index = offsets.lastIndex(where: { $0.id == id }) else { return }
        pending = (request, offsets.remove(at: index).y)
    }

    func apply(to table: NSTableView, row: Int, request: UUID) {
        guard let pending, pending.request == request,
              let clip = table.enclosingScrollView?.contentView else { return }
        let rect = table.rect(ofRow: row)
        let offset = min(pending.y, max(0, table.visibleRect.height - rect.height))
        let delta = rect.minY - table.visibleRect.minY - offset
        let bounds = clip.bounds.offsetBy(dx: 0, dy: delta)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    }
}

struct SFTPTableConfiguration: NSViewRepresentable {
    let positions: FolderScrollPositions
    let remote: Bool
    let tableIdentifier: NSUserInterfaceItemIdentifier
    let rowIDs: [String]
    let linkSortRevision: UInt64?
    let focusTarget: String?
    let focusRequest: UUID?
    let focusTable: Bool
    let canFocus: () -> Bool
    let editActions: [String: () -> (() -> Void)?]

    func makeNSView(context: Context) -> ConfigurationView {
        let view = ConfigurationView()
        view.positions = positions
        view.autosaveKey = SFTPFileTableIdentity.name(remote: remote)
        view.tableIdentifier = tableIdentifier
        return view
    }

    func updateNSView(_ view: ConfigurationView, context: Context) {
        view.updateRows(rowIDs, linkSortRevision: linkSortRevision)
        view.focusTarget = focusTarget
        view.focusRequest = focusRequest; view.focusTable = focusTable; view.canFocus = canFocus
        view.editResponder.actions = editActions
        view.configure()
    }

    static func dismantleNSView(_ view: ConfigurationView, coordinator: ()) {
        view.detachEditResponder()
    }

    final class EditResponder: NSResponder, NSUserInterfaceValidations {
        var actions: [String: () -> (() -> Void)?] = [:]
        func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            guard let action = item.action else { return false }
            return actions[NSStringFromSelector(action)]?() != nil
        }
        @objc(copy:) func copyFiles(_ sender: Any?) { actions["copy:"]?()?() }
        @objc(cut:) func cutFiles(_ sender: Any?) { actions["cut:"]?()?() }
        @objc(paste:) func pasteFiles(_ sender: Any?) { actions["paste:"]?()?() }
        @objc(delete:) func deleteFiles(_ sender: Any?) { actions["delete:"]?()?() }
    }

    final class ConfigurationView: NSView {
        let editResponder = EditResponder()
        weak var positions: FolderScrollPositions?
        private weak var editTable: NSTableView?
        var autosaveKey = ""
        var tableIdentifier: NSUserInterfaceItemIdentifier?
        private var rowIDs: [String] = []
        private var linkSortRevision: UInt64?

        func updateRows(_ ids: [String], linkSortRevision revision: UInt64?) {
            defer { rowIDs = ids; linkSortRevision = revision }
            guard let revision, revision != linkSortRevision, let table = editTable,
                  let clip = table.enclosingScrollView?.contentView,
                  rowIDs.count == ids.count, table.numberOfRows == ids.count else { return }
            // Keep the first visible item at its pixel offset without taking keyboard focus.
            let origin = clip.bounds.origin
            let row = table.rows(in: table.visibleRect).location
            guard rowIDs.indices.contains(row), let next = ids.firstIndex(of: rowIDs[row]), next != row else { return }
            let delta = table.rect(ofRow: next).minY - table.rect(ofRow: row).minY
            DispatchQueue.main.async { [weak self, weak clip] in
                guard let self, self.linkSortRevision == revision, let clip,
                      clip.bounds.origin == origin, self.rowIDs == ids else { return }
                let bounds = clip.bounds.offsetBy(dx: 0, dy: delta)
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            }
        }

        var focusTarget: String?
        var focusRequest: UUID?
        var handledFocusRequest: UUID?
        var focusTable = false
        var canFocus: (() -> Bool)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            guard let window else { detachEditResponder(); return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            configure()
        }

        @objc private func windowBecameKey(_ notification: Notification) {
            guard let focusRequest, focusRequest != handledFocusRequest else { return }
            configure()
        }

        func detachEditResponder() {
            if editTable?.nextResponder === editResponder {
                editTable?.nextResponder = editResponder.nextResponder
            }
            editResponder.nextResponder = nil
            editTable = nil
        }

        func configure() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                var ancestor = self.superview
                while let current = ancestor {
                    if let table = self.findTable(in: current) {
                        table.enclosingScrollView?.horizontalScrollElasticity = .none
                        table.enclosingScrollView?.verticalScrollElasticity = .none
                        // SwiftUI owns scroller style and geometry; overriding them here
                        // changes the column widths during selection updates.
                        if table.nextResponder !== self.editResponder {
                            self.detachEditResponder()
                            self.editResponder.nextResponder = table.nextResponder
                            table.nextResponder = self.editResponder
                            self.editTable = table
                            self.positions?.table = table
                        }
                        table.identifier = self.tableIdentifier
                        guard table.autosaveName != self.autosaveKey else {
                            self.applyFocus(to: table)
                            return
                        }
                        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
                        for (index, column) in table.tableColumns.enumerated() {
                            column.resizingMask = index == 0 ? [.autoresizingMask, .userResizingMask] : .userResizingMask
                        }
                        table.autosaveName = NSTableView.AutosaveName(self.autosaveKey)
                        table.autosaveTableColumns = true
                        if let header = table.headerView {
                            let handles = SFTPColumnResizeHandles(frame: header.bounds)
                            handles.autoresizingMask = [.width, .height]
                            handles.table = table
                            handles.restoreWidths(in: table)
                            header.addSubview(handles)
                        }
                        table.sizeToFit()
                        self.applyFocus(to: table)
                        return
                    }
                    ancestor = current.superview
                }
            }
        }

        private func applyFocus(to table: NSTableView, attempts: Int = 3) {
            guard let request = focusRequest, request != handledFocusRequest,
                  canFocus?() == true, window?.isKeyWindow == true else { return }
            guard let target = focusTarget else {
                if focusTable {
                    handledFocusRequest = request
                    window?.makeFirstResponder(table)
                }
                return
            }
            guard let row = rowIDs.firstIndex(of: target) else { return }
            guard table.numberOfRows == rowIDs.count else {
                if attempts > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self, weak table] in
                        guard let self, let table else { return }
                        self.applyFocus(to: table, attempts: attempts - 1)
                    }
                }
                return
            }
            handledFocusRequest = request
            table.scrollRowToVisible(row)
            table.layoutSubtreeIfNeeded()
            positions?.apply(to: table, row: row, request: request)
            if focusTable { window?.makeFirstResponder(table) }
        }

        private func findTable(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let table = findTable(in: child) { return table }
            }
            return nil
        }
    }
}

// Leave header clicks to AppKit while making each column boundary easier to grab.
private final class SFTPColumnResizeHandles: NSView {
    weak var table: NSTableView?
    private let widthsKey = "muty-file-columns-widths"

    func restoreWidths(in table: NSTableView) {
        // Only Name stretches. Prefer explicit user widths over AppKit's per-pane autosave.
        let columns = table.tableColumns.dropFirst()
        let defaults = UserDefaults.standard
        var widths = defaults.array(forKey: widthsKey) as? [Double]
        if widths == nil {
            for remote in [false, true] {
                let key = SFTPFileTableIdentity.name(remote: remote) + "-widths"
                if let saved = defaults.array(forKey: key) as? [Double], saved.count == table.tableColumns.count {
                    widths = Array(saved.dropFirst())
                    break
                }
            }
        }
        for (column, width) in zip(columns, widths ?? [64, 116]) {
            column.width = min(column.maxWidth, max(column.minWidth, CGFloat(width)))
        }
    }

    private let reach: CGFloat = 7
    private var eventMonitor: Any?
    private var dragIndex: Int?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
        guard window != nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .leftMouseDown {
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.bounds.contains(point), self.boundary(at: point) != nil else { return event }
                self.mouseDown(with: event)
                return self.dragIndex == nil ? event : nil
            }
            guard self.dragIndex != nil else { return event }
            if event.type == .leftMouseDragged { self.mouseDragged(with: event) }
            else { self.mouseUp(with: event) }
            return nil
        }
    }

    deinit { if let eventMonitor { NSEvent.removeMonitor(eventMonitor) } }

    private var dragStartX: CGFloat = 0
    private var dragWidths: (CGFloat, CGFloat) = (0, 0)
    private var resizeTrackingAreas: [NSTrackingArea] = []

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        resizeTrackingAreas.forEach { removeTrackingArea($0) }
        resizeTrackingAreas.removeAll()
        guard let table, let header = table.headerView else { return }
        for index in table.tableColumns.indices.dropLast() {
            let x = header.headerRect(ofColumn: index).maxX
            let rect = NSRect(x: x - reach, y: 0, width: reach * 2, height: bounds.height).intersection(bounds)
            guard !rect.isEmpty else { continue }
            let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow], owner: self)
            addTrackingArea(area)
            resizeTrackingAreas.append(area)
        }
    }

    override func mouseEntered(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }

    private func boundary(at point: NSPoint) -> CGFloat? {
        guard let table, let header = table.headerView else { return nil }
        return table.tableColumns.indices.dropLast().map { header.headerRect(ofColumn: $0).maxX }
            .filter { abs($0 - point.x) <= reach }.min { abs($0 - point.x) < abs($1 - point.x) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(convert(point, from: superview)),
              boundary(at: convert(point, from: superview)) != nil else { return nil }
        return self
    }

    override func resetCursorRects() {
        guard let table, let header = table.headerView else { return }
        for index in table.tableColumns.indices.dropLast() {
            let x = header.headerRect(ofColumn: index).maxX
            addCursorRect(NSRect(x: x - reach, y: 0, width: reach * 2, height: bounds.height), cursor: .resizeLeftRight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let table, let header = table.headerView else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let x = boundary(at: point),
              let index = table.tableColumns.indices.dropLast().first(where: { header.headerRect(ofColumn: $0).maxX == x }) else { return }
        dragIndex = index
        dragStartX = event.locationInWindow.x
        dragWidths = (table.tableColumns[index].width, table.tableColumns[index + 1].width)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let table, let index = dragIndex else { return }
        let left = table.tableColumns[index], right = table.tableColumns[index + 1]
        let requested = event.locationInWindow.x - dragStartX
        let lower = max(left.minWidth - dragWidths.0, dragWidths.1 - right.maxWidth)
        let upper = min(left.maxWidth - dragWidths.0, dragWidths.1 - right.minWidth)
        let delta = min(upper, max(lower, requested))
        left.width = dragWidths.0 + delta
        right.width = dragWidths.1 - delta
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseUp(with event: NSEvent) {
        guard let table, dragIndex != nil else { return }
        dragIndex = nil
        UserDefaults.standard.set(table.tableColumns.dropFirst().map { Double($0.width) }, forKey: widthsKey)
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
    }

}

struct TruncatedFileName: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> FileNameField {
        let field = FileNameField(labelWithString: name)
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: FileNameField, context: Context) {
        field.stringValue = name
        field.updateToolTip()
    }

    final class FileNameField: NSTextField {
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
        }

        override func layout() {
            super.layout()
            updateToolTip()
        }

        func updateToolTip() {
            let naturalWidth = (stringValue as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)]).width
            toolTip = naturalWidth > max(0, bounds.width - 4) ? stringValue : nil
        }
    }
}
