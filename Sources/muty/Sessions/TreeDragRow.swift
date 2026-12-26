import AppKit
import SwiftUI

// In a selectable sidebar List, AppKit can start range selection before SwiftUI
// sees a drag. Track manual moves locally, leaving clicks and modified selection
// to the outline. The list background owns the monitor for this tree.
struct TreeDragRow: NSViewRepresentable {
    let key: String?
    let parent: String?
    let folder: String?
    let model: AppModel
    var selection: Binding<Set<SessionRowID>>? = nil
    private var monitorOnly: Bool { selection != nil }

    enum Position { case before, inside, after }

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
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.clickCount == 1, event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty,
                      let row = self.row(at: event), let source = row.item, source.key != nil,
                      source.folder != nil || row.convert(event.locationInWindow, from: nil).x < row.bounds.maxX - 22,
                      self.track(source, rowView: row, in: window, from: event) else { return event }
                return nil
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

        // Move only the visible rows. Restore their layout before hit testing or committing a drop.
        private final class Preview {
            private var moved: [(NSTableRowView, CGFloat)] = []
            private let outline = NSView()
            private var originalZ: CGFloat = 0
            private var wasLayerBacked = false
            private var background: NSColor = .clear

            func reset() {
                outline.removeFromSuperview()
                if let row = moved.first?.0 {
                    row.layer?.zPosition = originalZ
                    row.backgroundColor = background
                    row.wantsLayer = wasLayerBacked
                }
                for (view, y) in moved { view.setFrameOrigin(NSPoint(x: view.frame.minX, y: y)) }
                moved.removeAll(keepingCapacity: true)
            }

            func update(table: NSTableView, from: Int, over: Int, delta: CGFloat,
                        folderEdge: Position?) -> Position? {
                guard from >= 0, over >= 0, table.isFlipped,
                      let row = table.rowView(atRow: from, makeIfNecessary: false) else { return nil }
                let rect = table.rect(ofRow: from)
                let visible = table.visibleRect
                let dy = min(max(0, visible.maxY - rect.maxY), max(min(0, visible.minY - rect.minY), delta))
                let target = table.rect(ofRow: over)
                let movingDown = over > from
                let edge = (movingDown ? rect.maxY : rect.minY) + dy
                let position = folderEdge ?? (edge > target.midY ? Position.after : .before)
                let insertion = over + (position == .after ? 1 : 0)
                let distance = over == from ? 0 : abs(table.rect(ofRow: from + (movingDown ? 1 : -1)).minY - rect.minY)
                func shift(_ view: NSTableRowView, by offset: CGFloat) {
                    moved.append((view, view.frame.minY))
                    view.setFrameOrigin(NSPoint(x: view.frame.minX, y: view.frame.minY + offset))
                }
                shift(row, by: dy)
                background = row.backgroundColor
                if !row.isSelected { row.backgroundColor = .windowBackgroundColor }
                wasLayerBacked = row.wantsLayer
                row.wantsLayer = true
                originalZ = row.layer?.zPosition ?? 0
                row.layer?.zPosition = 1
                outline.frame = row.bounds
                outline.wantsLayer = true
                outline.layer?.cornerRadius = 7
                outline.layer?.borderWidth = 2
                outline.layer?.borderColor = NSColor.controlAccentColor.cgColor
                row.addSubview(outline)
                for index in min(from, insertion)..<max(from, insertion) where index != from {
                    if let neighbor = table.rowView(atRow: index, makeIfNecessary: false) {
                        shift(neighbor, by: index > from ? -distance : distance)
                    }
                }
                return position
            }
        }

        private func makeBadge(count: Int) -> NSView {
            let label = NSTextField(labelWithString: "\(count) sessions")
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = .white
            label.sizeToFit()
            label.setFrameOrigin(NSPoint(x: 9, y: 4))
            let pill = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + 18,
                                            height: label.frame.height + 8))
            pill.wantsLayer = true
            pill.layer?.backgroundColor = NSColor.systemBlue.cgColor
            pill.layer?.cornerRadius = pill.frame.height / 2
            pill.layer?.zPosition = 1
            pill.addSubview(label)
            return pill
        }

        private func track(_ source: TreeDragRow, rowView: Row, in window: NSWindow, from down: NSEvent) -> Bool {
            guard let key = source.key else { return false }
            let start = down.locationInWindow
            let indicator = NSView()
            indicator.wantsLayer = true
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
            let preview = Preview()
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
            var badge: NSView?
            defer {
                preview.reset()
                indicator.removeFromSuperview()
                badge?.removeFromSuperview()
            }
            var dragging = false
            let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp, .keyDown]
            // AppKit may wait indefinitely for mouseUp if we forward mouseDown
            // after tracking was interrupted. Only pass through a complete click.
            while window.isVisible && NSApp.isActive && rowView.window === window {
                guard let event = window.nextEvent(matching: mask, until: Date(timeIntervalSinceNow: 0.1),
                                                   inMode: .eventTracking, dequeue: false) else {
                    if NSEvent.pressedMouseButtons & 1 == 0 || !NSApp.isActive { break }
                    continue
                }
                if event.type == .keyDown || event.window !== window { return true }
                let point = event.locationInWindow
                if !dragging {
                    if event.type == .leftMouseUp {
                        if group, let table, from >= 0, from < table.numberOfRows {
                            table.selectRowIndexes(IndexSet(integer: from), byExtendingSelection: false)
                        }
                        return false
                    }
                    dragging = hypot(point.x - start.x, point.y - start.y) >= 4
                }
                guard window.nextEvent(matching: mask, until: .distantPast, inMode: .eventTracking, dequeue: true) != nil else { break }
                guard dragging else { continue }
                preview.reset()
                indicator.removeFromSuperview()
                let done = event.type == .leftMouseUp
                if !done { row(at: event)?.enclosingScrollView?.documentView?.autoscroll(with: event) }
                if group, !done, let table {
                    let pill = badge ?? makeBadge(count: keys.count)
                    let cursor = table.convert(point, from: nil)
                    let area = table.visibleRect
                    pill.setFrameOrigin(NSPoint(
                        x: max(area.minX, min(cursor.x + 14, area.maxX - pill.frame.width)),
                        y: max(area.minY, min(cursor.y + 14, area.maxY - pill.frame.height))))
                    if badge == nil {
                        table.addSubview(pill, positioned: .above, relativeTo: nil)
                        badge = pill
                    }
                }
                guard let row = row(at: event), let target = row.item else {
                    if done { break }
                    continue
                }
                if source.parent != target.parent, target.parent == AppModel.favoritesGroup {
                    if group {
                        if done { source.model.moveSessionGroup(keys, into: AppModel.favoritesGroup); break }
                        highlight(row, at: .inside)
                        continue
                    }
                    guard source.folder == nil,
                          let profile = source.model.profiles.first(where: { AppModel.TreeItem.session($0).id == key }),
                          !profile.favorite else {
                        if done { break }
                        continue
                    }
                    if done {
                        source.model.toggleFavorite(profile)
                        break
                    }
                    highlight(row, at: .inside)
                    continue
                }
                if source.parent == AppModel.favoritesGroup, target.parent != source.parent || target.key == nil {
                    if done { break }
                    continue
                }
                let position = target.placement(y: row.convert(point, from: nil).y, height: row.bounds.height)
                let otherFolder = target.folder != nil && target.key != key
                if !group, target.key != nil, !otherFolder || position != .inside,
                   source.parent == target.parent, let table {
                    let location = table.convert(point, from: nil)
                    if let position = preview.update(table: table, from: from, over: table.row(at: location),
                                                     delta: location.y - origin.y,
                                                     folderEdge: otherFolder ? position : nil) {
                        if !done { continue }
                        preview.reset()
                        if target.key != key { target.move(keys, to: position) }
                        break
                    }
                }
                guard !keys.contains(target.key ?? "") else {
                    if done { break }
                    continue
                }
                if position != .inside && source.parent != target.parent {
                    if done { break }
                    continue
                }
                if done {
                    target.move(keys, to: position)
                    break
                }
                highlight(row, at: position)
            }
            return true
        }
    }
}
