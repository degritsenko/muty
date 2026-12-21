import AppKit
import SwiftUI

// Keep SwiftUI's native split layout and dragging; register hover on the actual SFTP divider.
struct SFTPDividerCursor: NSViewRepresentable {
    var enabled = true
    var startsCentered = false

    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {
        view.enabled = enabled
        view.startsCentered = startsCentered
        view.attach()
    }
    static func dismantleNSView(_ view: CursorView, coordinator: ()) { view.detach() }

    final class CursorView: NSView {
        var enabled = true
        var startsCentered = false
        private weak var centeredSplit: NSSplitView?
        private weak var split: NSSplitView?
        private var tracking: NSTrackingArea?
        private var resizeObserver: NSObjectProtocol?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() }
            else { attach() }
        }
        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); attach() }

        func attach() {
            guard enabled, window != nil else { detach(); return }
            var ancestor = superview
            while let current = ancestor, !(current is NSSplitView) { ancestor = current.superview }
            guard let found = ancestor as? NSSplitView else { return }
            if split !== found {
                detach()
                split = found
                resizeObserver = NotificationCenter.default.addObserver(
                    forName: NSSplitView.didResizeSubviewsNotification, object: found, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            }
            refresh()
        }

        func detach() {
            if let tracking { split?.removeTrackingArea(tracking) }
            tracking = nil
            if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
            resizeObserver = nil
            split = nil
        }

        private func refresh() {
            guard let split else { return }
            if startsCentered, centeredSplit !== split, split.isVertical,
               split.arrangedSubviews.count == 2, split.bounds.width >= 640 {
                centeredSplit = split
                split.setPosition((split.bounds.width - split.dividerThickness) / 2, ofDividerAt: 0)
            }
            if let tracking { split.removeTrackingArea(tracking) }
            guard split.isVertical, let first = split.arrangedSubviews.first else { tracking = nil; return }
            let rect = NSRect(x: first.frame.maxX - 2, y: split.bounds.minY,
                              width: split.dividerThickness + 4, height: split.bounds.height)
            let area = NSTrackingArea(rect: rect, options: [.cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow],
                                      owner: self, userInfo: nil)
            split.addTrackingArea(area)
            tracking = area
        }

        private func showResizeCursor() {
            guard enabled, let split, !split.isHiddenOrHasHiddenAncestor else { return }
            NSCursor.resizeLeftRight.set()
        }
        override func cursorUpdate(with event: NSEvent) { showResizeCursor() }
        override func mouseEntered(with event: NSEvent) { showResizeCursor() }
        override func mouseExited(with event: NSEvent) {
            guard enabled else { return }
            NSCursor.arrow.set()
            if let split { window?.invalidateCursorRects(for: split) }
        }
    }
}
