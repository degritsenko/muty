import AppKit
import SwiftUI

@MainActor
final class TableRowDrag {
    enum Position { case before, inside, after }

    let preview = Preview()
    let indicator = NSView()
    private var badge: NSView?

    static func monitorClicks(in view: NSView, track: @escaping (NSEvent) -> Bool) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak view] event in
            guard let window = view?.window, event.window === window, event.clickCount == 1,
                  event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty,
                  track(event) else { return event }
            return nil
        }
    }

    func track(in window: NSWindow, from down: NSEvent, view rowView: NSView,
               click: () -> Void = {}, update: (NSEvent) -> Void) -> Bool {
        let start = down.locationInWindow
        indicator.wantsLayer = true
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
                    click()
                    return false
                }
                dragging = hypot(point.x - start.x, point.y - start.y) >= 4
            }
            guard window.nextEvent(matching: mask, until: .distantPast, inMode: .eventTracking, dequeue: true) != nil else { break }
            guard dragging else { continue }
            preview.reset()
            indicator.removeFromSuperview()
            update(event)
            if event.type == .leftMouseUp { break }
        }
        return true
    }

    func showBadge(_ text: String, in table: NSTableView, at point: NSPoint) {
        let pill = badge ?? makeBadge(text)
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

    // Move only the visible rows. Restore their layout before hit testing or committing a drop.
    @MainActor final class Preview {
        private var moved: [(NSTableRowView, CGFloat)] = []
        private let outline = NSView()
        private var originalZ: CGFloat = 0
        private var originalAlpha: CGFloat = 1
        private var wasLayerBacked = false
        private var background: NSColor = .clear

        func reset() {
            outline.removeFromSuperview()
            if let row = moved.first?.0 {
                row.layer?.zPosition = originalZ
                row.alphaValue = originalAlpha
                row.backgroundColor = background
                row.wantsLayer = wasLayerBacked
            }
            for (view, y) in moved { view.setFrameOrigin(NSPoint(x: view.frame.minX, y: y)) }
            moved.removeAll(keepingCapacity: true)
        }

        func follow(table: NSTableView, from: Int, delta: CGFloat) {
            guard moved.isEmpty else { return }
            _ = update(table: table, from: from, over: from, delta: delta, folderEdge: nil)
            // Leave the destination label visible beneath the dragged row.
            moved.first?.0.alphaValue = 0.45
        }

        func update(table: NSTableView, from: Int, over: Int, delta: CGFloat,
                    folderEdge: Position?) -> Position? {
            guard from >= 0, from < table.numberOfRows, over >= 0, table.isFlipped,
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
            originalAlpha = row.alphaValue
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

    private func makeBadge(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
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
}

// Attach to the table background so the monitor survives row recycling.
struct TableRowReorder: NSViewRepresentable {
    let count: Int
    var pinnedRows = 0
    let move: (IndexSet, Int) -> Void

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.order = self }

    final class Monitor: NSView {
        var order: TableRowReorder?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = TableRowDrag.monitorClicks(in: self) { [weak self] event in
                self?.track(event) == true
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        private func track(_ down: NSEvent) -> Bool {
            guard let window, let order, order.count - order.pinnedRows > 1,
                  !isHiddenOrHasHiddenAncestor, visibleRect.contains(convert(down.locationInWindow, from: nil)),
                  let content = window.contentView else { return false }
            var hit = content.hitTest(content.superview?.convert(down.locationInWindow, from: nil) ?? down.locationInWindow)
            while let view = hit, !(view is NSTableView) { hit = view.superview }
            guard let table = hit as? NSTableView, table.numberOfRows == order.count else { return false }
            let start = table.convert(down.locationInWindow, from: nil)
            let from = table.row(at: start)
            guard from >= order.pinnedRows else { return false }
            let rows = table.isRowSelected(from) ? table.selectedRowIndexes : IndexSet(integer: from)
            let drag = TableRowDrag()
            return drag.track(in: window, from: down, view: self, update: { event in
                guard table.window === window, table.numberOfRows == order.count else { return }
                let done = event.type == .leftMouseUp
                if !done { table.autoscroll(with: event) }
                let point = table.convert(event.locationInWindow, from: nil)
                guard table.visibleRect.contains(point) else { return }
                let row = table.row(at: point)
                let target = row >= 0 ? row : (point.y < table.rect(ofRow: 0).minY ? 0 : order.count - 1)
                let over = max(order.pinnedRows, target)
                let minDelta = table.rect(ofRow: order.pinnedRows).minY - table.rect(ofRow: from).minY
                let rect = table.rect(ofRow: over)
                let position = rows.count == 1 ? drag.preview.update(
                    table: table, from: from, over: over, delta: max(minDelta, point.y - start.y), folderEdge: nil
                ) : nil
                let after = position.map { $0 == .after } ?? (point.y > rect.midY)
                if done {
                    drag.preview.reset()
                    window.makeFirstResponder(table)
                    order.move(rows, over + (after ? 1 : 0))
                } else if position == nil {
                    if rows.count > 1 { drag.showBadge("\(rows.count) buttons", in: table, at: event.locationInWindow) }
                    drag.indicator.frame = NSRect(x: rect.minX, y: (after ? rect.maxY : rect.minY) - 1,
                                                  width: rect.width, height: 2)
                    drag.indicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                    table.addSubview(drag.indicator, positioned: .above, relativeTo: nil)
                }
            })
        }
    }
}
