import SwiftUI
import AppKit
import Observation

@MainActor
@Observable
final class ActiveTunnelManager {
    struct Entry: Identifiable {
        var rule: PortForward
        var state = "Stopped"
        var active = false
        var failure: String?
        var reconnectEnabled: Bool?
        var id: UUID { rule.id }
    }
    var entries: [Entry]
    private(set) var busy = false
    private(set) var ended = false
    @ObservationIgnored private weak var driver: LibSSHDriver?
    init(driver: LibSSHDriver, rules: [PortForward], reconnectOverrides: [UUID: Bool]) {
        self.driver = driver
        entries = rules.map { Entry(rule: $0, reconnectEnabled: reconnectOverrides[$0.id]) }
    }
    func reconnectOverrides(for rules: [PortForward]) -> [UUID: Bool] {
        let rulesByID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        return Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            guard rulesByID[entry.id] == entry.rule, let enabled = entry.reconnectEnabled else { return nil }
            return (entry.id, enabled)
        })
    }
    func connectionEnded() { ended = true; for i in entries.indices { entries[i].active = false; entries[i].state = "Disconnected" } }
    func startConfigured() {
        Task { for id in entries.filter({ $0.reconnectEnabled ?? ($0.rule.enabled != false) }).map(\.id) { await change(id, start: true) } }
    }
    func validateListener(_ rule: PortForward) throws {
        if entries.contains(where: { $0.id != rule.id && $0.active && $0.rule.listenerKey == rule.listenerKey }) {
            throw MutyError("A tunnel is already listening on this address and port.")
        }
    }
    func change(_ id: UUID, start: Bool, rememberForReconnect: Bool = true) async {
        guard !busy, !ended, let i = entries.firstIndex(where: { $0.id == id }), entries[i].active != start else { return }
        if rememberForReconnect { entries[i].reconnectEnabled = start }
        var rule = entries[i].rule; rule.enabled = true
        busy = true; entries[i].failure = nil; entries[i].state = start ? "Starting…" : "Stopping…"
        defer { busy = false }
        do {
            if start { try validateListener(rule) }
            guard let driver else { throw MutyError("SSH disconnected.") }
            try await driver.changeTunnel(rule, start: start)
            guard !ended, let index = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[index].active = start; entries[index].state = start ? "Listening" : "Stopped"
        } catch {
            if let index = entries.firstIndex(where: { $0.id == id }), !ended {
                entries[index].failure = error.localizedDescription
                entries[index].state = "Failed: " + error.localizedDescription
            }
        }
    }
}

private struct TunnelStatus: View {
    let entry: ActiveTunnelManager.Entry
    let highlightActive: Bool

    var body: some View {
        Group {
            if entry.failure != nil {
                IssueLabel(entry.state)
            } else {
                Text(entry.state).foregroundStyle(highlightActive && entry.active ? Color.green : .secondary)
            }
        }
        .font(.caption)
        .textSelection(.enabled)
    }
}

struct TunnelOnlyPane: View {
    let manager: ActiveTunnelManager
    let server: String
    let manage: () -> Void
    @ViewState private var selectedTunnelID: UUID?

    var body: some View {
        Group {
            if manager.entries.isEmpty {
                VStack(spacing: 12) {
                    WorkspaceHeading(symbol: "network", title: "No Tunnels Configured")
                    Text("Connected to \(server) via SSH. Add a forwarding rule to start a tunnel.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                    Button("Manage Tunnels…", action: manage)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .padding(.top, 4)
                }
            } else {
                tunnelList
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tunnelList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Tunnels only", systemImage: "network").font(.headline)
                Spacer()
                Button("Manage Tunnels…", action: manage)
            }
            Text("SSH connected to \(server). No remote shell. Closing or disconnecting this tab stops all tunnels.")
                .font(.caption).foregroundStyle(.secondary)
            List(selection: $selectedTunnelID) {
                ForEach(manager.entries) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(entry.rule.name?.isEmpty == false ? entry.rule.name! : entry.rule.kind.title).bold()
                            Spacer()
                            Button(entry.active ? "Stop" : "Start / Retry") {
                                Task { await manager.change(entry.id, start: !entry.active) }
                            }.disabled(manager.busy || manager.ended)
                        }
                        Text(entry.rule.route(server: server)).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        TunnelStatus(entry: entry, highlightActive: true)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { selectedTunnelID = entry.id })
                    .tag(entry.id)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentListScroller()
            Text("Listening confirms the listener, not destination availability. Local destinations are reached from the SSH server; Remote destinations from this Mac. SOCKS5 must be configured in the client application.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ActiveTunnelsView: View {
    @Environment(\.dismiss) private var dismiss
    let manager: ActiveTunnelManager
    let model: AppModel
    let connection: SSHConnection
    private var profile: SessionProfile { connection.profile }
    @ViewState private var selected: UUID?
    @ViewState private var rules: [PortForward] = []
    @ViewState private var error: String?
    private var entry: ActiveTunnelManager.Entry? { manager.entries.first { $0.id == selected } }
    private var draft: PortForward? { rules.first { $0.id == selected } }
    private var dirty: Bool { draft != entry?.rule }
    private var unavailable: Bool { manager.busy || manager.ended }
    private var saved: SessionProfile? { model.profiles.first { $0.id == profile.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Active Tunnels — " + profile.host)
            ForwardRulesEditor(rules: $rules, selected: $selected, server: profile.host, tunnelOnly: profile.tunnelOnly,
                               manager: manager, lockSelection: dirty, onRemove: remove)
                .disabled(unavailable)
            if let error {
                IssueLabel(error).font(.caption).textSelection(.enabled)
            } else if let entry {
                TunnelStatus(entry: entry, highlightActive: false)
                    .help("Listening confirms the listener, not destination availability.")
            }
            Divider()
            HStack {
                Text(connection.temporary ? "Apply starts the tunnel in this tab only." :
                     "Apply saves and starts the tunnel. Start and Stop affect this connection only.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if dirty {
                    Button("Revert") { reload() }.dialogTabStop().disabled(manager.busy)
                } else if let entry, !connection.temporary, let saved, !saved.forwards.contains(entry.rule) {
                    Button("Save to Session") {
                        Task { await update(entry.rule, action: .save) }
                    }.dialogTabStop().disabled(unavailable || model.readOnly)
                }
                Button("Close") {
                    if !dirty || model.confirm("Discard Changes?", text: "The tunnel has unapplied changes.", action: "Discard") {
                        dismiss()
                    }
                }.dialogTabStop().keyboardShortcut(.cancelAction)
                Button("Apply") {
                    if let draft { Task { await update(draft, action: .apply) } }
                }.dialogTabStop().keyboardShortcut(.defaultAction).disabled(!dirty || unavailable)
            }
        }
        .padding(SettingsStyle.pageInset).frame(width: 700, height: 510)
        .onAppear { reload() }
        .onChange(of: draft) { error = nil }
    }

    private func reload() {
        error = nil
        rules = manager.entries.map(\.rule)
        if draft == nil { selected = rules.first?.id }
    }

    private func remove(_ rule: PortForward) {
        let stored = saved?.forwards.contains { $0.id == rule.id } == true
        let detail = stored ? "The tunnel will be stopped and removed from the saved session." :
            "The tunnel will be removed from this connection."
        guard model.confirm("Remove Tunnel?", text: detail, action: "Remove") else { return }
        Task { await update(rule, action: .remove) }
    }

    private enum Action { case apply, remove, save }

    private func update(_ draft: PortForward, action: Action) async {
        guard !unavailable else { return }
        error = nil
        var rule = draft
        var stopped = false
        do {
            guard connection.temporary || !model.readOnly else { throw MutyError("Profiles are read-only.") }
            guard let original = connection.temporary ? profile : saved, original.connectionType.usesSSH else {
                throw MutyError("The saved SSH session is no longer available.")
            }
            var updated = original
            if action == .apply { rule.enabled = true }
            if action == .remove {
                updated.forwards.removeAll { $0.id == rule.id }
            } else if let index = updated.forwards.firstIndex(where: { $0.id == rule.id }) {
                updated.forwards[index] = rule
            } else {
                updated.forwards.append(rule)
            }
            _ = try updated.validated()
            if action == .apply { try manager.validateListener(rule) }

            if action != .save, manager.entries.contains(where: { $0.id == rule.id && $0.active }) {
                await manager.change(rule.id, start: false, rememberForReconnect: false)
                guard !unavailable, manager.entries.first(where: { $0.id == rule.id })?.active == false else { return }
                stopped = true
            }
            if !connection.temporary { try model.saveForwards(updated.forwards, for: original) }
            connection.profile.forwards = updated.forwards
            if action == .save { return }
            if action == .remove {
                manager.entries.removeAll { $0.id == rule.id }
            } else if let index = manager.entries.firstIndex(where: { $0.id == rule.id }) {
                manager.entries[index] = .init(rule: rule)
            } else {
                manager.entries.append(.init(rule: rule))
            }
            reload()
            if action == .apply { await manager.change(rule.id, start: true) }
        } catch {
            var message = error.localizedDescription
            if stopped {
                await manager.change(rule.id, start: true, rememberForReconnect: false)
                if let failure = manager.entries.first(where: { $0.id == rule.id })?.failure {
                    message += "\nCould not restart the tunnel: " + failure
                }
            }
            self.error = message
        }
    }
}
