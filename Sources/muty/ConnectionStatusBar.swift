import SwiftUI

struct ConnectionStatusBar: View {
    let connection: SSHConnection
    let visible: Bool
    @ViewState private var elapsed = ""

    private var started: ContinuousClock.Instant? {
        visible && connection.running ? connection.connectedAt : nil
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(detail: 3, compact: false)
            row(detail: 2, compact: false)
            row(detail: 1, compact: false)
            row(detail: 0, compact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.bar)
        .overlay {
            if connection.profile.connectionType.usesSSH {
                ConnectionDetailsMenu(details: connectionDetails)
            }
        }
        .task(id: started) {
            guard let started else { return }
            while !Task.isCancelled {
                let seconds = started.duration(to: .now).components.seconds
                elapsed = String(format: "%02lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
    }

    private func traffic(_ bytes: UInt64) -> (value: String, unit: String) {
        var amount = Double(bytes)
        for unit in ["B", "KiB", "MiB", "GiB", "TiB", "PiB"] {
            if amount < 1024 {
                return (String(format: unit == "B" || amount >= 100 ? "%.0f" : "%.1f", amount), unit)
            }
            amount /= 1024
        }
        return (String(format: "%.1f", amount), "EiB")
    }

    private var connectionDetails: [(String, String)] {
        var rows = [("Host", connection.profile.endpoint)]
        if let jump = connection.connectedJumpProfile { rows.append(("Via", jump.endpoint)) }
        guard connection.transportReady else { return rows }
        if let server = connection.serverSoftware { rows.append(("Server", server)) }
        if let method = connection.authenticationMethod { rows.append(("Auth", method)) }
        if let cipher = connection.negotiatedCipher { rows.append(("Cipher", cipher)) }
        if let mac = connection.negotiatedMAC { rows.append(("MAC", mac)) }
        if let kex = connection.negotiatedKex { rows.append(("KEX", kex)) }
        return rows
    }

    private func counter(_ arrow: String, bytes: UInt64) -> some View {
        let amount = traffic(bytes)
        return fixedMetric("\(arrow)\(amount.value) \(amount.unit)", sample: "\(arrow)00.0 KiB")
    }

    private func fixedMetric(_ value: String, sample: String) -> some View {
        Text(sample).hidden().accessibilityHidden(true)
            .overlay(alignment: .trailing) {
                Text(value).lineLimit(1).minimumScaleFactor(0.75)
            }
            .monospacedDigit().fixedSize()
    }

    private func row(detail: Int, compact: Bool) -> some View {
        HStack(spacing: 8) {
            if let error = connection.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(1)
                    .truncationMode(.tail).layoutPriority(2)
            } else if connection.status != "Connected" {
                Text(connection.status).foregroundStyle(.primary)
                    .lineLimit(1).layoutPriority(2)
            }
            if !connection.running {
                Text(compact ? (connection.profile.connectionType == .localShell ? "Enter to restart" : "Enter to reconnect") :
                     connection.profile.connectionType == .localShell ? "Press Enter to restart shell" : "Press Enter to reconnect")
                    .foregroundStyle(.secondary).lineLimit(1).layoutPriority(2)
            }
            if connection.profile.connectionType.usesSSH {
                Text(connection.profile.displayEndpoint())
                    .foregroundStyle(.primary).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                if detail >= 2, let jump = connection.connectedJumpProfile {
                    Text("via \(jump.displayEndpoint(includeUser: false))")
                        .lineLimit(1).foregroundStyle(.secondary)
                }
                if connection.transportReady, connection.profile.sshEnabled,
                   !connection.profile.tunnelOnly, connection.profile.x11Forwarding {
                    Text("X11").foregroundStyle(.secondary).fixedSize()
                }
            }
            Spacer(minLength: 4)
            if started != nil {
                HStack(spacing: 7) {
                    if detail > 0, let metrics = connection.tcpMetrics {
                        fixedMetric("RTT \(metrics.rttMilliseconds)ms", sample: "RTT 000ms")
                        if detail == 3 {
                            counter("↓", bytes: metrics.rx)
                            counter("↑", bytes: metrics.tx)
                        }
                    }
                    fixedMetric(elapsed, sample: "00:00:00")
                }
                .foregroundStyle(.secondary)
                .fixedSize()
            }
        }
    }
}

private struct ConnectionDetailsMenu: NSViewRepresentable {
    let details: [(String, String)]

    func makeNSView(context: Context) -> MenuView { MenuView() }

    func updateNSView(_ view: MenuView, context: Context) {
        view.details = details
    }

    final class MenuView: NSView {
        var details: [(String, String)] = []

        override func menu(for event: NSEvent) -> NSMenu? {
            let rows = details
            let caption = NSFont.preferredFont(forTextStyle: .caption1)
            let content = Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(rows.indices, id: \.self) { index in
                    GridRow {
                        Text(rows[index].0).foregroundStyle(.secondary)
                        Text(verbatim: rows[index].1)
                    }
                }
            }
            .font(Font(caption).monospacedDigit())
            .padding(.horizontal, 12).padding(.vertical, 5)
            .fixedSize()

            let menu = NSMenu()
            menu.font = caption
            let info = NSMenuItem()
            let host = NSHostingView(rootView: content)
            host.setFrameSize(host.fittingSize)
            info.view = host
            info.isEnabled = false
            menu.addItem(info)
            menu.addItem(.separator())
            let copy = menu.addItem(withTitle: "Copy Connection Details", action: #selector(copyDetails(_:)), keyEquivalent: "")
            copy.target = self
            copy.representedObject = rows.map { $0.0 + "  " + $0.1 }.joined(separator: "\n")
            return menu
        }

        @objc private func copyDetails(_ sender: NSMenuItem) {
            guard let text = sender.representedObject as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}
