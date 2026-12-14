import SwiftUI
import AppKit

struct TerminalPane: NSViewRepresentable {
    @ObservedObject var connection: SSHConnection
    var fontSize: Double
    var visible: Bool
    var selected: Bool
    var onSelect: () -> Void
    var isCurrentSelection: () -> Bool

    final class Container: NSView {
        var terminal: NSView?
        var freezeTerminalSize = false

        override func layout() {
            super.layout()
            guard !freezeTerminalSize, let terminal else { return }
            terminal.frame = bounds
        }
    }

    final class Coordinator {
        var selected = false
        var requestedVisibility: Bool?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = Container()
        let terminal = connection.terminal
        container.terminal = terminal
        container.addSubview(terminal)
        connection.setFontSize(fontSize)
        DispatchQueue.main.async { connection.start() }
        return container
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let container = view as? Container {
            // Hidden shells must not receive layout-driven PTY resizes: their prompt
            // redraw would otherwise be reported as unread terminal output.
            container.freezeTerminalSize = !visible || connection.showingSFTP
            container.needsLayout = true
        }
        let coordinator = context.coordinator
        if coordinator.requestedVisibility != visible {
            coordinator.requestedVisibility = visible
            let connection = connection
            let terminal = connection.terminal
            let shouldShow = visible
            // AppKit can recalculate key views here. Wait until SwiftUI finishes updating.
            DispatchQueue.main.async { [weak view, weak terminal, weak coordinator] in
                guard let view, let terminal, terminal.superview === view,
                      coordinator?.requestedVisibility == shouldShow else { return }
                if shouldShow && !connection.showingSFTP { connection.hasDisplayedTerminal = true }
                terminal.isHidden = !shouldShow
                if shouldShow { terminal.needsDisplay = true }
            }
        }
        connection.setFontSize(fontSize)
        connection.terminal.onTerminalClick = onSelect
        let becameSelected = selected && !context.coordinator.selected
        context.coordinator.selected = selected
        if becameSelected {
            DispatchQueue.main.async {
                guard isCurrentSelection(), !connection.showingSFTP,
                      let window = view.window, window.isKeyWindow, window.attachedSheet == nil else { return }
                if window.firstResponder !== connection.terminal {
                    window.makeFirstResponder(connection.terminal)
                }
            }
        }
    }
}
