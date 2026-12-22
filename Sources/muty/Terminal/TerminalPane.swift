import SwiftUI
import AppKit

struct TerminalPane: NSViewRepresentable {
    let connection: SSHConnection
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
            guard !freezeTerminalSize, let terminal, terminal.frame != bounds else { return }
            terminal.frame = bounds
        }
    }

    final class Coordinator {
        var selected = false
        var requestedVisibility: Bool?
        var fontSize: Double?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = Container()
        let terminal = connection.terminal
        container.terminal = terminal
        container.addSubview(terminal)
        DispatchQueue.main.async { connection.start() }
        return container
    }

    func updateNSView(_ view: NSView, context: Context) {
        if let container = view as? Container {
            // Hidden shells must not receive layout-driven PTY resizes: their prompt
            // redraw would otherwise be reported as unread terminal output.
            container.freezeTerminalSize = !visible || connection.showingSFTP
            if !container.freezeTerminalSize, connection.terminal.frame != container.bounds {
                container.needsLayout = true
            }
        }
        let coordinator = context.coordinator
        if coordinator.requestedVisibility != visible {
            coordinator.requestedVisibility = visible
            let terminal = connection.terminal
            if visible {
                // Reveal in this layout pass. AppKit invalidates the exposed view.
                connection.hasDisplayedTerminal = true
                if terminal.isHidden { terminal.isHidden = false }
            } else if terminal.window?.firstResponder === terminal {
                // Hiding the responder can change focus during a SwiftUI update.
                DispatchQueue.main.async { [weak view, weak terminal, weak coordinator] in
                    guard let view, let terminal, terminal.superview === view,
                          coordinator?.requestedVisibility == false else { return }
                    terminal.isHidden = true
                }
            } else {
                terminal.isHidden = true
            }
        }
        if coordinator.fontSize != fontSize {
            coordinator.fontSize = fontSize
            connection.setFontSize(fontSize)
        }
        connection.terminal.onTerminalClick = onSelect
        let becameSelected = selected && !context.coordinator.selected
        context.coordinator.selected = selected
        if becameSelected {
            DispatchQueue.main.async { [weak view, weak coordinator] in
                guard let view, coordinator?.selected == true, connection.terminal.superview === view,
                      isCurrentSelection(), !connection.showingSFTP,
                      let window = view.window, window.isKeyWindow, window.attachedSheet == nil else { return }
                if window.firstResponder !== connection.terminal {
                    window.makeFirstResponder(connection.terminal)
                }
            }
        }
    }
}
