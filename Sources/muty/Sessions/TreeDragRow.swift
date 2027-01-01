import AppKit
import SwiftUI

// In a selectable sidebar List, AppKit can start range selection before SwiftUI
// sees a drag. Track manual moves locally, leaving clicks and modified selection
// to the outline. The list background owns the monitor for this tree.
struct TreeDragRow: NSViewRepresentable {
    static let resizeHandleWidth: CGFloat = 8
    let key: String?
    let parent: String?
    let folder: String?
    let model: AppModel
    var selection: Binding<Set<SessionRowID>>? = nil
    private var monitorOnly: Bool { selection != nil }

    typealias Position = TableRowDrag.Position

    func placement(y: CGFloat, height: CGFloat) -> Position {
        let fraction = y / max(height, 1)
        if key == nil || (folder != nil && (0.25...0.75).contains(fraction)) { return .inside }
        return fraction < 0.5 ? .before : .after
    }

    @MainActor func move(_ sources: Set<String>, to position: Position) {
        if position == .inside {
            if sources.count > 1 { model.moveSessionGroup(sources, into: folder) }
            else { model.dropSessions(Array(sources), into: folder) }
        } else if let key {
            model.reorderTreeItems(sources, relativeTo: key, after: position == .after, in: parent)
        }
    }

    func makeNSView(context: Context) -> Row { Row() }

    func updateNSView(_ view: Row, context: Context) {
        view.item = self
    }

    final class Row: NSView {
        private static let rows = NSHashTable<Row>.weakObjects()
        private var monitor: Any?
        var item: TreeDragRow? {
            didSet { if oldValue?.monitorOnly != item?.monitorOnly { installMonitor() } }
        }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { Self.rows.remove(self) } else { Self.rows.add(self) }
            installMonitor()
        }

        private func installMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil, item?.monitorOnly == true else { return }
            monitor = TableRowDrag.monitorClicks(in: self) { [weak self] event in
                guard let self, let window = self.window,
                      self.convert(event.locationInWindow, from: nil).x < self.bounds.maxX - TreeDragRow.resizeHandleWidth,
                      let row = self.row(at: event), let source = row.item, source.key != nil,
                      source.folder != nil || row.convert(event.locationInWindow, from: nil).x < row.bounds.maxX - 22 else { return false }
                return self.track(source, rowView: row, in: window, from: event)
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        private func row(at event: NSEvent) -> Row? {
            // The outline leaves a narrow gap between adjacent row labels.
            // Accept drops there, but never start a drag outside a label.
            var closest: Row?
            var distance: CGFloat = event.type == .leftMouseDown ? 0 : 5
            for row in Self.rows.allObjects where row !== self && row.window === window &&
                row.item?.model === item?.model && !row.isHiddenOrHasHiddenAncestor {
                let rect = row.visibleRect
                let point = row.convert(event.locationInWindow, from: nil)
                guard !rect.isEmpty, point.x >= rect.minX, point.x <= rect.maxX else { continue }
                if rect.contains(point) { return row }
                let gap = max(rect.minY - point.y, point.y - rect.maxY)
                if gap < distance {
                    closest = row
                    distance = gap
                }
            }
            return closest
        }

        private func track(_ source: TreeDragRow, rowView: Row, in window: NSWindow, from down: NSEvent) -> Bool {
            guard let key = source.key else { return false }
            let start = down.locationInWindow
            let drag = TableRowDrag()
            let indicator = drag.indicator
            func highlight(_ row: Row, at position: Position) {
                let inside = position == .inside
                var rect = row.bounds
                if !inside {
                    rect.origin.y = position == .after ? rect.maxY - 2 : 0
                    rect.size.height = 2
                }
                indicator.frame = rect
                indicator.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(inside ? 0.25 : 1).cgColor
                row.addSubview(indicator)
            }
            let preview = drag.preview
            let table = rowView.enclosingScrollView?.documentView as? NSTableView
            let origin = table?.convert(start, from: nil) ?? start
            let from = table?.row(at: origin) ?? -1
            // Read the list binding so selected rows outside the viewport travel too.
            var keys: Set<String> = [key]
            if source.folder == nil, let selection = item?.selection?.wrappedValue, selection.count > 1 {
                let location: SessionRowID.Location = source.parent == AppModel.favoritesGroup ? .favorites : .sessions
                let selected = Set(selection.compactMap { row in
                    row.location == location ? row.profileID.map { "muty-session:" + $0.uuidString } : nil
                })
                if selected.contains(key) { keys = selected }
            }
            let group = keys.count > 1
            if let table, from >= 0 {
                window.makeFirstResponder(table)
                if !group && (table.selectedRow != from || table.numberOfSelectedRows != 1) {
                    table.selectRowIndexes(IndexSet(integer: from), byExtendingSelection: false)
                }
            }
            return drag.track(in: window, from: down, view: rowView) {
                if group, let table, from >= 0, from < table.numberOfRows {
                    table.selectRowIndexes(IndexSet(integer: from), byExtendingSelection: false)
                }
            } update: { event in
                let point = event.locationInWindow
                let done = event.type == .leftMouseUp
                if !done { row(at: event)?.enclosingScrollView?.documentView?.autoscroll(with: event) }
                defer {
                    if !done, !group, let table {
                        preview.follow(table: table, from: from, delta: table.convert(point, from: nil).y - origin.y)
                    }
                }
                if group, !done, let table {
                    drag.showBadge("\(keys.count) sessions", in: table, at: point)
                }
                guard let row = row(at: event), let target = row.item else { return }
                if source.parent != target.parent, target.parent == AppModel.favoritesGroup {
                    if group {
                        if done { source.model.moveSessionGroup(keys, into: AppModel.favoritesGroup); return }
                        highlight(row, at: .inside)
                        return
                    }
                    guard source.folder == nil,
                          let profile = source.model.profiles.first(where: { AppModel.TreeItem.session($0).id == key }),
                          !profile.favorite else { return }
                    if done {
                        source.model.toggleFavorite(profile)
                        return
                    }
                    highlight(row, at: .inside)
                    return
                }
                if source.parent == AppModel.favoritesGroup, target.parent != source.parent || target.key == nil {
                    return
                }
                let position = target.placement(y: row.convert(point, from: nil).y, height: row.bounds.height)
                let otherFolder = target.folder != nil && target.key != key
                if !group, target.key != nil, !otherFolder || position != .inside,
                   source.parent == target.parent, let table {
                    let location = table.convert(point, from: nil)
                    if let position = preview.update(table: table, from: from, over: table.row(at: location),
                                                     delta: location.y - origin.y,
                                                     folderEdge: otherFolder ? position : nil) {
                        if !done { return }
                        preview.reset()
                        if target.key != key { target.move(keys, to: position) }
                        return
                    }
                }
                guard !keys.contains(target.key ?? "") else { return }
                if position != .inside && source.parent != target.parent {
                    return
                }
                if done {
                    target.move(keys, to: position)
                    return
                }
                highlight(row, at: position)
            }
        }
    }
}
