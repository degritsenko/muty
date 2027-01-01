import SwiftUI
import AppKit

extension View {
    func persistentScrollIndicators(controlSize: NSControl.ControlSize = .small) -> some View {
        background(PersistentScrollIndicators(controlSize: controlSize, autohide: true))
    }

    func persistentListScroller() -> some View {
        scrollIndicators(.visible, axes: .vertical)
            .background(PersistentScrollIndicators(controlSize: .small, autohide: false))
    }
}

private struct PersistentScrollIndicators: NSViewRepresentable {
    let controlSize: NSControl.ControlSize
    let autohide: Bool

    func makeNSView(context: Context) -> Locator { Locator() }
    func updateNSView(_ view: Locator, context: Context) {
        view.controlSize = controlSize
        view.autohide = autohide
        view.configure()
    }

    final class Locator: NSView {
        var controlSize: NSControl.ControlSize = .small
        var autohide = true
        private var configurationPending = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configure()
        }

        override func layout() {
            super.layout()
            configure()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure() {
            guard !configurationPending else { return }
            configurationPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.configurationPending = false
                guard self.window != nil, !self.bounds.isEmpty else { return }
                var ancestor = self.superview
                while let current = ancestor {
                    let candidates = self.matchingScrollViews(in: current)
                    if candidates.count > 1 { return }
                    if let scroll = candidates.first {
                        scroll.configurePersistentScrollers(controlSize: self.controlSize, autohide: self.autohide)
                        return
                    }
                    if current === self.window?.contentView { return }
                    ancestor = current.superview
                }
            }
        }

        private func matchingScrollViews(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView {
                // The background locator covers the modified view. Ignore nested
                // editors and neighbouring scroll views with a different viewport.
                let viewport = scroll.convert(scroll.bounds, to: self)
                if abs(viewport.minX - bounds.minX) <= 1,
                   abs(viewport.minY - bounds.minY) <= 1,
                   abs(viewport.width - bounds.width) <= 1,
                   abs(viewport.height - bounds.height) <= 1 { return [scroll] }
            }
            return view.subviews.flatMap { matchingScrollViews(in: $0) }
        }
    }
}

// Keep AppKit's legacy gutter when SwiftUI updates the selection.
private final class PersistentVerticalScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { false }
}

extension NSScrollView {
    func configurePersistentScrollers(controlSize: NSControl.ControlSize, autohide: Bool) {
        if !autohide {
            if !(verticalScroller is PersistentVerticalScroller) { verticalScroller = PersistentVerticalScroller() }
            if !hasVerticalScroller { hasVerticalScroller = true }
        }
        if scrollerStyle != .legacy { scrollerStyle = .legacy }
        if autohidesScrollers != autohide { autohidesScrollers = autohide }
        var resized = false
        for scroller in [verticalScroller, horizontalScroller].compactMap({ $0 })
            where scroller.controlSize != controlSize {
            scroller.controlSize = controlSize
            resized = true
        }
        if resized { tile() }
    }
}
