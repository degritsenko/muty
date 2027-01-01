import SwiftUI

struct JumpHostPicker: View {
    @Binding var selection: UUID?
    let model: AppModel
    var excluding: UUID? = nil
    @ViewState private var showingChoices = false
    @ViewState private var query = ""
    @FocusState private var searchFocused: Bool

    private var choices: [SessionProfile] {
        model.profiles.filter { $0.id != excluding && $0.connectionType == .ssh && $0.jumpHostID == nil }
    }

    private var title: String {
        guard let selection else { return "None (direct connection)" }
        guard let profile = choices.first(where: { $0.id == selection }) else { return "Unavailable — select another" }
        return [profile.folder, profile.name].compactMap { $0 }.joined(separator: "/")
    }

    var body: some View {
        Button {
            query = ""
            showingChoices = true
        } label: {
            HStack(spacing: 8) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption)
            }
        }.dialogTabStop()
        .frame(maxWidth: 275, alignment: .leading)
        .accessibilityLabel("Jump Host")
        .accessibilityValue(title)
        .help(title)
        .popover(isPresented: $showingChoices, arrowEdge: .bottom) { chooser.dialogTabOrder() }
    }

    private var chooser: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = search.isEmpty
            ? choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            : SavedSessionSearch.matches(choices, query: search)
        return VStack(alignment: .leading, spacing: 10) {
            TextField("Search sessions or folders", text: $query)
                .dialogTabStop($searchFocused)
                .onSubmit {
                    if !search.isEmpty, visible.count == 1 { select(visible[0].id) }
                }
            Button { select(nil) } label: {
                Label("None (direct connection)", systemImage: selection == nil ? "checkmark" : "arrow.right")
            }.dialogTabStop().buttonStyle(.plain)
            Divider()
            if visible.isEmpty {
                Text(search.isEmpty ? "No saved Jump Hosts available" : "No matching sessions")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        PaneSessionBranch(parent: nil, profiles: visible, searching: !search.isEmpty, model: model) {
                            select($0.id)
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    .persistentScrollIndicators()
                    .frame(height: 240)
            }
        }
        .padding(12)
        .frame(width: 360)
        .onAppear { searchFocused = true }
        .onExitCommand { showingChoices = false }
    }

    private func select(_ id: UUID?) {
        selection = id
        showingChoices = false
    }
}

struct ForwardingSettingsView: View {
    @Binding var profile: SessionProfile
    @ViewState private var selected: UUID?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForwardRulesEditor(rules: $profile.forwards, selected: $selected, server: profile.host, tunnelOnly: profile.tunnelOnly)
            Divider()
            SettingsSwitch("Tunnels only", isOn: $profile.tunnelOnly,
                           hint: "Skip the remote shell. Closing this tab stops the tunnels.")
        }
    }
}

struct ForwardRulesEditor: View {
    @Binding var rules: [PortForward]
    @Binding var selected: UUID?
    let server: String
    let tunnelOnly: Bool
    var manager: ActiveTunnelManager? = nil
    var lockSelection = false
    var onRemove: ((PortForward) -> Void)? = nil
    @ViewState private var automaticPorts: Set<UUID> = []
    private var selectedRule: PortForward? { rules.first { $0.id == selected } }
    private var ruleBinding: Binding<PortForward>? {
        guard let id = selected, rules.contains(where: { $0.id == id }) else { return nil }
        return Binding(get: { rules.first(where: { $0.id == id }) ?? PortForward() }, set: { value in
            if let index = rules.firstIndex(where: { $0.id == id }) { rules[index] = value }
        })
    }
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 6) {
                List(selection: $selected) {
                    ForEach(rules) { rule in
                        let entry = manager?.entries.first { $0.id == rule.id }
                        let status = entry?.state ?? (manager == nil ? (rule.enabled == false ? "Disabled" : "Enabled") : "New")
                        HStack(spacing: 8) {
                            Circle()
                                .fill(indicator(rule, entry))
                                .frame(width: 7, height: 7)
                                .accessibilityLabel(status)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(rule.name?.isEmpty == false ? rule.name! : rule.kind.title).lineLimit(1)
                                Text(rule.kind.title + " · " + String(rule.listenPort))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3).tag(rule.id)
                        .help(status)
                    }
                }.dialogTabStop().listStyle(.inset)
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                .persistentListScroller()
                .scrollContentBackground(.hidden)
                Divider()
                ManagerActionBar(bordered: true) {
                    Button { add() } label: { Label("Add rule", systemImage: "plus") }.dialogTabStop().help("Add forwarding rule").disabled(rules.count >= 32)
                    Button { duplicate() } label: { Label("Duplicate rule", systemImage: "doc.on.doc") }.dialogTabStop().help(manager == nil ? "Duplicate rule (disabled initially)" : "Duplicate rule").disabled(selectedRule == nil || rules.count >= 32)
                    Spacer(minLength: 0)
                    Button(role: .destructive) { remove() } label: { Label("Delete rule", systemImage: "minus") }
                        .dialogTabStop().help("Delete rule").disabled(selectedRule == nil || (tunnelOnly && rules.count == 1))
                }
            }.frame(width: 165).disabled(lockSelection)
            Divider()
            if let binding = ruleBinding {
                let id = binding.wrappedValue.id
                ForwardRuleFields(rule: binding, server: server, rules: rules,
                                  automaticPort: automaticPorts.contains(id) && manager?.entries.contains(where: { $0.id == id }) != true,
                                  onPortEdit: { automaticPorts.remove(id) }, manager: manager)
                    .id(id)
            } else {
                VStack(spacing: 10) {
                    Text("No forwarding rule selected").foregroundStyle(.secondary)
                    Button("Add Rule") { add() }.dialogTabStop().disabled(rules.count >= 32)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(maxHeight: .infinity)
        .onAppear { if selectedRule == nil { selected = rules.first?.id } }
    }
    private func indicator(_ rule: PortForward, _ entry: ActiveTunnelManager.Entry?) -> Color {
        guard manager != nil else { return rule.enabled == false ? .secondary : .green }
        if entry?.failure != nil { return .red }
        return entry?.active == true ? .green : .secondary
    }

    private func add() {
        guard rules.count < 32 else { return }
        var rule = PortForward()
        rule.suggestListenPort(among: rules)
        automaticPorts.insert(rule.id)
        rules.append(rule); selected = rule.id
    }
    private func duplicate() {
        guard var rule = selectedRule, rules.count < 32 else { return }
        rule.id = UUID(); rule.name = (rule.name ?? rule.kind.title) + " Copy"; rule.enabled = false
        if manager != nil { rule.suggestListenPort(among: rules) }
        rules.append(rule); selected = rule.id
    }
    private func remove() {
        guard let id = selected, let index = rules.firstIndex(where: { $0.id == id }) else { return }
        if let onRemove { onRemove(rules[index]); return }
        automaticPorts.remove(id)
        rules.remove(at: index)
        selected = rules.isEmpty ? nil : rules[min(index, rules.count - 1)].id
    }
}

struct ForwardRuleFields: View {
    @Binding var rule: PortForward
    let server: String
    let rules: [PortForward]
    let automaticPort: Bool
    let onPortEdit: () -> Void
    let manager: ActiveTunnelManager?

    private var kindSelection: Binding<PortForward.Kind> {
        Binding(get: { rule.kind }, set: { kind in
            guard kind != rule.kind else { return }
            var updated = rule
            updated.kind = kind
            if automaticPort { updated.suggestListenPort(among: rules) }
            rule = updated
        })
    }

    private var serverLabel: String { "SSH server (" + (server.isEmpty ? "session host" : server) + ")" }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        Text("Name").foregroundStyle(.secondary)
                        TextField("Rule name", text: Binding(get: { rule.name ?? "" }, set: { rule.name = $0.isEmpty ? nil : $0 })).dialogTabStop()
                            .accessibilityLabel("Rule name")
                    }
                    GridRow {
                        Text("Type").foregroundStyle(.secondary)
                        HStack {
                            Picker("Type", selection: kindSelection) {
                                ForEach(PortForward.Kind.allCases) { Text($0.title).tag($0) }
                            }.dialogTabStop().labelsHidden().frame(maxWidth: 140)
                            Spacer(minLength: 4)
                            if let manager {
                                if let entry = manager.entries.first(where: { $0.id == rule.id }) {
                                    Button(entry.active ? "Stop" : entry.failure == nil ? "Start" : "Retry") {
                                        Task { await manager.change(entry.id, start: !entry.active) }
                                    }.dialogTabStop().disabled(entry.rule != rule)
                                }
                            } else {
                                Toggle("Enabled", isOn: Binding(get: { rule.enabled != false }, set: { rule.enabled = $0 })).dialogTabStop()
                                    .toggleStyle(.switch)
                            }
                        }
                    }
                }
                .settingsGroup(padding: 8)
                Text(rule.kind == .remote ? "Listen on " + serverLabel : "Listen on This Mac")
                    .font(.caption.weight(.semibold))
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Interface").font(.caption).foregroundStyle(.secondary)
                        TextField("Listening interface", text: $rule.bindAddress).dialogTabStop().accessibilityLabel("Listening interface")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Port").font(.caption).foregroundStyle(.secondary)
                        TextField("Port", value: Binding(get: { rule.listenPort }, set: { port in
                            guard port != rule.listenPort else { return }
                            onPortEdit()
                            rule.listenPort = port
                        }), format: .number.grouping(.never)).dialogTabStop().accessibilityLabel("Listening port")
                    }.frame(width: 75)
                }
                .settingsGroup(padding: 8)
                if rule.kind != .socks {
                    Text(rule.kind == .remote ? "Destination reached from This Mac" : "Destination reached from " + serverLabel)
                        .font(.caption.weight(.semibold)).padding(.top, 4)
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Host / IP").font(.caption).foregroundStyle(.secondary)
                            TextField("Destination host / IP", text: $rule.destinationHost).dialogTabStop().accessibilityLabel("Destination host / IP")
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Port").font(.caption).foregroundStyle(.secondary)
                            TextField("Port", value: $rule.destinationPort, format: .number.grouping(.never)).dialogTabStop().accessibilityLabel("Destination port")
                        }.frame(width: 75)
                    }
                    .settingsGroup(padding: 8)
                }
                Text(rule.kind == .remote ? "Destination localhost refers to this Mac." :
                    rule.kind == .local ? "Destination localhost refers to the SSH server." :
                    "SOCKS connections originate from the SSH server.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(rule.route(server: server)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(3)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        .textFieldStyle(.roundedBorder).controlSize(.small)
            .frame(maxWidth: .infinity)
    }
}
