import Observation
import SwiftUI

@MainActor
@Observable
final class KnownHostsStore {
    private(set) var entries: [KnownHostEntry] = []
    private(set) var error: String?
    private(set) var file: URL
    private var snapshot: String?

    init(file: URL, loadInitially: Bool = true) {
        self.file = file
        if loadInitially { reload() }
    }

    func reload(file: URL? = nil) {
        if let file { self.file = file }
        entries = []; snapshot = nil; error = nil
        guard FileManager.default.fileExists(atPath: self.file.path) else { return }
        do { (snapshot, entries) = try SSHHostKeyStore.load(self.file) }
        catch { self.error = error.localizedDescription }
    }

    @discardableResult func importFrom(_ source: URL) throws -> Int {
        let count = try SSHHostKeyStore.importKeys(from: source, to: file)
        reload()
        return count
    }

    func remove(_ ids: Set<Int>) throws {
        let selected = entries.filter { ids.contains($0.id) }
        guard let snapshot, !ids.isEmpty, selected.count == ids.count else {
            throw MutyError("Reload the host-key file before removing entries.")
        }
        try SSHHostKeyStore.remove(selected, from: file, snapshot: snapshot)
        reload()
    }
}

struct KnownHostsSettingsView: View {
    let model: AppModel
    @ViewState private var store: KnownHostsStore
    private struct ResultNotice: Identifiable {
        let id = UUID()
        let message: String
    }
    @ViewState private var notice: ResultNotice?
    @ViewState private var operationError: String?
    @ViewState private var query = ""
    private enum Row: Hashable {
        case host(String)
        case key(Int)
    }
    @ViewState private var selection = Set<Row>()
    @ViewState private var expanded = Set<String>()

    @ViewBuilder
    private func hostRows(_ first: KnownHostEntry, keys: [KnownHostEntry]) -> some View {
        let types = Set(keys.map(\.algorithm)).sorted().joined(separator: "  ")
        let markers = Set(keys.compactMap(\.marker)).sorted().joined(separator: " ")
        // A native disclosure row can re-enter NSOutlineView layout during selection.
        let open = expanded.contains(first.hosts)
        HStack {
            Button {
                if open {
                    expanded.remove(first.hosts)
                    selection.subtract(keys.map { Row.key($0.id) })
                } else {
                    expanded.insert(first.hosts)
                }
            } label: {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.caption.bold()).frame(width: 16, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? "Collapse host keys" : "Expand host keys")
            Text(first.displayHost).lineLimit(1).help(first.hosts)
            Spacer()
            if !markers.isEmpty { Text(markers).font(.caption).foregroundStyle(.orange) }
            Text(types).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(types)
        }
        .tag(Row.host(first.hosts))

        if open {
            ForEach(keys) { entry in
                HStack {
                    Text(entry.algorithm).foregroundStyle(.secondary).help(entry.keyType)
                    if let marker = entry.marker { Text(marker).foregroundStyle(.orange) }
                    let fingerprint = Text(entry.fingerprint).font(.system(size: 11, design: .monospaced))
                    if selection == [.key(entry.id)] {
                        fingerprint.textSelection(.enabled)
                    } else {
                        fingerprint.allowsHitTesting(false)
                    }
                }
                .padding(.leading, 24)
                .font(.caption)
                .tag(Row.key(entry.id))
            }
        }
    }

    init(model: AppModel) {
        self.model = model
        _store = ViewState(initialValue: KnownHostsStore(file: SSHNetworking.knownHostsFile, loadInitially: false))
    }
    var body: some View {
        let visible = query.isEmpty ? store.entries : store.entries.filter { $0.matches(query) }
        let groups = Dictionary(grouping: visible, by: \.hosts)
        // Keep the first matching row per host in file order.
        let hosts = visible.filter { groups[$0.hosts]?.first?.id == $0.id }
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            HStack {
                SettingsPageTitle("Host Keys")
                Spacer()
                Button("Import from OpenSSH…", action: importOpenSSH).disabled(model.readOnly)
                Button("Refresh", systemImage: "arrow.clockwise") {
                    selection = []
                    operationError = nil
                    notice = nil
                    store.reload()
                }
                .labelStyle(.iconOnly)
                .help("Refresh")
            }
            Text("muty uses its own known_hosts file. OpenSSH files are unchanged.")
                .font(.caption).foregroundStyle(.secondary)
            SettingsSearchField(placeholder: "Search host, [host]:port or fingerprint", text: $query)
                .frame(height: 24)
                .help("For hashed hosts, enter the exact host name or [host]:port.")
            List(selection: $selection) {
                ForEach(hosts, id: \.hosts) { host in
                    hostRows(host, keys: groups[host.hosts] ?? [])
                }
            }
            .settingsList()
            HStack {
                Text("\(groups.count) hosts · \(visible.count) keys")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Show File") { NSWorkspace.shared.activateFileViewerSelecting([store.file]) }
                Button("Remove Selected…", role: .destructive) { remove(from: visible) }
                    .disabled(selection.isEmpty || model.readOnly || store.error != nil)
            }
            if let error = operationError ?? store.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if let notice {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(notice.message)
                }
                .font(.caption)
                .task(id: notice.id) {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if self.notice?.id == notice.id { self.notice = nil }
                }
            }
        }.padding(SettingsStyle.pageInset)
        .onAppear { selection = []; store.reload(file: SSHNetworking.knownHostsFile) }
        .onChange(of: query) { _, value in
            selection = []
            expanded = value.isEmpty ? [] : Set(groups.keys)
        }
    }
    private func importOpenSSH() {
        guard !model.readOnly, model.confirm("Import OpenSSH Host Keys?",
            text: "Trust the active entries from ~/.ssh/known_hosts in muty? Unsupported entries cancel the entire import. Existing muty entries are kept; the source file is unchanged.",
            action: "Import") else { return }
        do {
            let source = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts")
            let count = try store.importFrom(source)
            selection = []
            operationError = nil
            notice = ResultNotice(message: count == 1 ? "1 host key imported." : "\(count) host keys imported.")
        } catch { operationError = error.localizedDescription }
    }
    private func remove(from visible: [KnownHostEntry]) {
        let ids = Set(visible.compactMap { entry in
            selection.contains(.host(entry.hosts)) || selection.contains(.key(entry.id)) ? entry.id : nil
        })
        let count = ids.count
        guard !model.readOnly, count > 0, model.confirm("Remove Stored Host Keys?",
            text: "Comment out \(count) selected entries in muty? Verify the server fingerprint before trusting a replacement key. OpenSSH files are unchanged.",
            action: "Remove") else { return }
        do {
            try store.remove(ids)
            selection = []
            operationError = nil
            notice = ResultNotice(message: count == 1 ? "1 host key removed." : "\(count) host keys removed.")
        } catch { operationError = error.localizedDescription }
    }
}
