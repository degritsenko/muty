import SwiftUI
import AppKit

@MainActor final class ActiveTunnelManager: ObservableObject {
    struct Entry: Identifiable {
        var rule: PortForward
        var state = "Stopped"
        var active = false
        var failure: String?
        var reconnectEnabled: Bool?
        var id: UUID { rule.id }
    }
    @Published var entries: [Entry]
    @Published private(set) var busy = false
    @Published private(set) var ended = false
    private weak var transport: SSHSharedTransport?
    init(transport: SSHSharedTransport, rules: [PortForward], reconnectOverrides: [UUID: Bool] = [:]) {
        self.transport = transport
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
    func change(_ id: UUID, start: Bool) async {
        guard !busy, !ended, let transport, transport.isReady, let i = entries.firstIndex(where: { $0.id == id }), entries[i].active != start else { return }
        entries[i].reconnectEnabled = start
        var rule = entries[i].rule; rule.enabled = true
        busy = true; entries[i].failure = nil; entries[i].state = start ? "Starting…" : "Stopping…"
        defer { busy = false }
        do {
            if start { try validateListener(rule) }
            let operation = start ? "forward" : "cancel"
            let args = transport.clientArguments() + ["-O", operation] + (try rule.arguments()) + ["-p", String(transport.profile.port), "-l", transport.profile.user, "--", transport.profile.host]
            try await Self.control(args)
            guard !ended, let index = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[index].active = start; entries[index].state = start ? "Listening" : "Stopped"
        } catch {
            if let index = entries.firstIndex(where: { $0.id == id }), !ended {
                entries[index].failure = error.localizedDescription
                entries[index].state = "Failed: " + error.localizedDescription
            }
        }
    }
    func remove(_ id: UUID) async {
        guard !busy, let entry = entries.first(where: { $0.id == id }) else { return }
        if entry.active {
            await change(id, start: false)
            guard let current = entries.first(where: { $0.id == id }), !current.active else { return }
        }
        entries.removeAll { $0.id == id }
    }
    private nonisolated static func control(_ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh"); process.arguments = args
                process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = output
                process.terminationHandler = { _ in }
                do {
                    try process.run()
                    try output.fileHandleForWriting.close()
                    let limit = Date().addingTimeInterval(15)
                    while process.isRunning && Date() < limit { Thread.sleep(forTimeInterval: 0.03) }
                    if process.isRunning { process.terminate(); throw MutyError("Tunnel control timed out.") }
                    let bytes = output.fileHandleForReading.readDataToEndOfFile()
                    guard process.terminationStatus == 0 else {
                        let message = String(decoding: bytes.prefix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        throw MutyError(message.isEmpty ? "OpenSSH could not update this tunnel." : message)
                    }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

struct TunnelOnlyPane: View {
    @ObservedObject var manager: ActiveTunnelManager
    let server: String
    let manage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Tunnels only", systemImage: "network").font(.headline)
                Spacer()
                Button("Manage Tunnels…", action: manage)
            }
            Text("SSH connected to \(server). No remote shell. Closing or disconnecting this tab stops all tunnels.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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
                            Text(entry.state).font(.caption)
                                .foregroundStyle(entry.failure != nil ? .red : entry.active ? .green : .secondary)
                                .textSelection(.enabled)
                        }
                        Divider()
                    }
                    if manager.entries.isEmpty { Text("No forwarding rules. Add a rule in Manage Tunnels.").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentScrollIndicators()
            Text("Listening confirms the listener, not destination availability. Local destinations are reached from the SSH server; Remote destinations from this Mac. SOCKS5 must be configured in the client application.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct ActiveTunnelsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var manager: ActiveTunnelManager
    @ObservedObject var model: AppModel
    @ObservedObject var connection: SSHConnection
    private var profile: SessionProfile { connection.profile }
    @ViewState private var editing: PortForward?
    @ViewState private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Active Tunnels").font(.headline); Spacer()
                Button("Add…") { editing = PortForward() }.disabled(manager.busy || manager.ended)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(connection.temporary
                 ? "Changes apply immediately to this temporary tab. Save the tab as a session to keep them."
                 : "Tunnel edits are saved to the session and applied immediately. Start and Stop affect this connection.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Listening confirms the forwarding listener, not availability of the destination service.").font(.caption).foregroundStyle(.secondary)
            List(manager.entries) { entry in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(entry.rule.name ?? entry.rule.kind.title).bold()
                        Text(entry.rule.kind.title).foregroundStyle(.secondary)
                        Spacer()
                        Button(entry.active ? "Stop" : "Start / Retry") { Task { await manager.change(entry.id, start: !entry.active) } }
                        Button("Edit…") { editing = entry.rule }
                        Button(isSaved(entry) ? "Saved" : "Save to Session") {
                            save(entry.rule)
                        }
                        .disabled(isSaved(entry) || model.readOnly || !model.profiles.contains(where: { $0.id == profile.id }))
                        Button("Remove") {
                            let saved = model.profiles.first(where: { $0.id == profile.id })?.forwards.contains(where: { $0.id == entry.id }) == true
                            let detail = saved ? "The tunnel will be stopped and removed from the saved session." : "The tunnel will be removed from this connection."
                            if model.confirm("Remove Tunnel?", text: detail, action: "Remove") {
                                Task {
                                    if entry.active {
                                        await manager.change(entry.id, start: false)
                                        guard manager.entries.first(where: { $0.id == entry.id })?.active == false else { return }
                                    }
                                    do {
                                        try persist(entry.rule, removing: true)
                                        await manager.remove(entry.id)
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                    Text(entry.rule.route(server: profile.host)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Text(entry.state).font(.caption).foregroundStyle(entry.failure != nil ? .red : entry.active ? .green : .secondary).textSelection(.enabled)
                }.padding(.vertical, 4).disabled(manager.busy || manager.ended)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentScrollIndicators()
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }.padding(16).frame(minWidth: 660, idealWidth: 750, minHeight: 330)
        .sheetWithoutAnimation(item: $editing) { rule in
            ActiveTunnelEditor(rule: rule, server: profile.host) { value in
                try manager.validateListener(value)
                Task {
                    guard !manager.busy, !manager.ended else { return }
                    do { try manager.validateListener(value) }
                    catch { self.error = error.localizedDescription; return }
                    if let old = manager.entries.first(where: { $0.id == value.id }), old.active {
                        await manager.change(value.id, start: false)
                        guard manager.entries.first(where: { $0.id == value.id })?.active == false else { return }
                    }
                    do { try persist(value) }
                    catch { self.error = error.localizedDescription; return }
                    if let i = manager.entries.firstIndex(where: { $0.id == value.id }) { manager.entries[i] = .init(rule: value) }
                    else { manager.entries.append(.init(rule: value)) }
                    await manager.change(value.id, start: true)
                }
            }
        }
    }
    private func isSaved(_ entry: ActiveTunnelManager.Entry) -> Bool {
        return model.profiles.first(where: { $0.id == profile.id })?.forwards.contains(entry.rule) == true
    }

    private func save(_ rule: PortForward) {
        do { try persist(rule) }
        catch { self.error = error.localizedDescription }
    }

    private func persist(_ rule: PortForward, removing: Bool = false) throws {
        guard connection.temporary || model.profiles.contains(where: { $0.id == profile.id }) else {
            throw MutyError("The saved session was deleted.")
        }
        var updated = connection.temporary ? connection.profile : model.profiles.first(where: { $0.id == profile.id })!
        if removing {
            updated.forwards.removeAll { $0.id == rule.id }
        } else if let index = updated.forwards.firstIndex(where: { $0.id == rule.id }) {
            updated.forwards[index] = rule
        } else {
            updated.forwards.append(rule)
        }
        if connection.temporary {
            connection.profile.forwards = updated.forwards
        } else {
            try model.save(updated, password: "", reuse: false, revokeActiveAuthentication: false)
            connection.profile.forwards = updated.forwards
        }
    }
}
private struct ActiveTunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState var rule: PortForward
    let server: String
    let apply: (PortForward) throws -> Void
    @ViewState private var error: String?
    var body: some View {
        VStack {
            ForwardRuleFields(rule: $rule, server: server)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Apply and Start") {
                do { rule.enabled = true; _ = try rule.arguments(); try apply(rule); dismiss() } catch { self.error = error.localizedDescription }
            } }
        }.padding(18).frame(width: 480, height: 420)
    }
}
