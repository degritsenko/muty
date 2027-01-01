import Observation
import SwiftUI
import AppKit

enum SendStringAction: Equatable {
    case text(String)
    case pause
}

struct SendStringButton: Codable, Identifiable {
    var id = UUID()
    var title = ""
    var string = ""
    var setID: UUID?
    var color: String?
    var confirm: Bool?
    func validated() throws -> Self {
        var result = self
        result.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.title.isEmpty, result.title.count <= 80 else { throw MutyError("Enter a button name (up to 80 characters).") }
        guard !string.isEmpty, string.utf8.count <= 65536, !string.contains("\0") else { throw MutyError("Enter a Send string (up to 64 KB, without NUL).") }
        guard color == nil || Self.colors.contains(color!) else { throw MutyError("Invalid button color.") }
        _ = try Self.actions(string)
        return result
    }
    static let colors = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple"]

    static func actions(_ input: String) throws -> [SendStringAction] {
        var result: [SendStringAction] = []
        var output = ""
        var iterator = input.makeIterator()
        while let character = iterator.next() {
            guard character == "\\" else { output.append(character); continue }
            guard let escaped = iterator.next() else { throw MutyError("Use \\\\ for a literal backslash.") }
            switch escaped {
            case "p":
                if !output.isEmpty { result.append(.text(output)); output = "" }
                result.append(.pause)
            case "x":
                guard iterator.next() == "0", iterator.next() == "3" else {
                    throw MutyError("Use \\x03 to send Ctrl+C.")
                }
                output.append("\u{03}")
            case "b": output.append("\u{08}")
            case "r": output.append("\r")
            case "n": output.append("\n")
            case "t": output.append("\t")
            case "e": output.append("\u{1b}")
            case "\\": output.append("\\")
            default: throw MutyError("Supported escapes: \\r, \\n, \\t, \\e, \\p, \\b, \\x03 and \\\\.")
            }
        }
        if !output.isEmpty { result.append(.text(output)) }
        return result
    }
}

struct ButtonBarSet: Codable, Identifiable, Equatable {
    static let builtInName = "General"

    var id = UUID()
    var name: String
}

struct ButtonBarDocument: Codable {
    var sets: [ButtonBarSet] = []
    var defaultSetID: UUID?
    var buttons: [SendStringButton] = []
    var folderSets: [String: UUID] = [:]

    var defaultSet: ButtonBarSet? { sets.first { $0.id == defaultSetID } }
    var automaticLabel: String { "Automatic (\(defaultSet?.name ?? ButtonBarSet.builtInName))" }

    func validated() throws -> Self {
        guard sets.count <= 100, buttons.count <= 1000, folderSets.count <= 10000,
              Set(sets.map(\.id)).count == sets.count,
              Set(buttons.map(\.id)).count == buttons.count else { throw MutyError("Invalid Button Bar data.") }
        let ids = Set(sets.map(\.id))
        guard defaultSetID.map(ids.contains) ?? true else { throw MutyError("Default button set is missing.") }
        var names = Set<String>()
        for set in sets {
            let name = set.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 80, name == set.name,
                  names.insert(name.lowercased()).inserted else { throw MutyError("Invalid or duplicate button set name.") }
        }
        for button in buttons {
            _ = try button.validated()
            guard button.setID.map(ids.contains) ?? true else { throw MutyError("Button set is missing.") }
        }
        for (folder, id) in folderSets {
            guard SessionProfile.canonicalFolder(folder) == folder, ids.contains(id) else {
                throw MutyError("Invalid button set folder assignment.")
            }
        }
        return self
    }
}

@MainActor
@Observable
final class SendStringButtonStore {
    static let shared = SendStringButtonStore()
    private(set) var document = ButtonBarDocument()
    private(set) var loadError: String?
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        do {
            if let data = defaults.data(forKey: "buttonBarDocument") {
                document = try JSONDecoder().decode(ButtonBarDocument.self, from: data).validated()
            } else if let data = defaults.data(forKey: "sendStringButtons") {
                document.buttons = try JSONDecoder().decode([SendStringButton].self, from: data)
                document = try document.validated()
            }
        } catch { loadError = "Cannot load Button Bar: " + error.localizedDescription }
    }
    func snapshot() throws -> ButtonBarDocument {
        if let loadError { throw MutyError(loadError) }
        return document
    }
    struct Checkpoint {
        let data: Data?
        let document: ButtonBarDocument
        let loadError: String?
    }
    func checkpoint() -> Checkpoint {
        Checkpoint(data: defaults.data(forKey: "buttonBarDocument"), document: document, loadError: loadError)
    }
    func rollback(_ checkpoint: Checkpoint) {
        defaults.set(checkpoint.data, forKey: "buttonBarDocument")
        document = checkpoint.document
        loadError = checkpoint.loadError
    }
    func restore(_ value: ButtonBarDocument) throws {
        let value = try value.validated()
        let data = try JSONEncoder().encode(value)
        defaults.set(data, forKey: "buttonBarDocument")
        loadError = nil
        document = value
    }
    func moveFolders(_ mapping: [String: String]) throws -> Checkpoint? {
        guard !document.folderSets.isEmpty else { return nil }
        var updated = document
        updated.folderSets = FolderPaths.moveAssignments(updated.folderSets, using: mapping)
        guard updated.folderSets != document.folderSets else { return nil }
        let previous = checkpoint()
        try replace(updated)
        return previous
    }
    func replace(_ value: ButtonBarDocument) throws {
        if let loadError { throw MutyError(loadError) }
        try restore(value)
    }
    func save(_ button: SendStringButton) throws {
        let button = try button.validated()
        var updated = document
        if let index = updated.buttons.firstIndex(where: { $0.id == button.id }) { updated.buttons[index] = button }
        else { updated.buttons.append(button) }
        try replace(updated)
    }
    func remove(_ button: SendStringButton) throws {
        var updated = document
        updated.buttons.removeAll { $0.id == button.id }
        try replace(updated)
    }
    func duplicate(_ button: SendStringButton) throws {
        var copy = button
        copy.id = UUID()
        copy.title = String(button.title.prefix(75)) + " Copy"
        try save(copy)
    }
    func moveButtons(in set: UUID?, ids: [UUID], rows: IndexSet, to gap: Int) throws {
        let slots = document.buttons.indices.filter { document.buttons[$0].setID == set }
        var buttons = slots.map { document.buttons[$0] }
        guard buttons.map(\.id) == ids else { return }
        buttons.move(fromOffsets: rows, toOffset: gap)
        guard buttons.map(\.id) != ids else { return }
        var updated = document
        for (slot, button) in zip(slots, buttons) { updated.buttons[slot] = button }
        try replace(updated)
    }
    func transfer(_ ids: Set<UUID>, from source: UUID?, to target: UUID?, copy: Bool) throws {
        guard source != target, !ids.isEmpty else { return }
        var items = document.buttons.filter { ids.contains($0.id) && $0.setID == source }
        guard items.count == ids.count else { return }
        var updated = document
        if !copy { updated.buttons.removeAll { ids.contains($0.id) } }
        for index in items.indices {
            if copy { items[index].id = UUID() }
            items[index].setID = target
        }
        updated.buttons.append(contentsOf: items)
        try replace(updated)
    }
    func moveSet(_ id: UUID, by step: Int) throws {
        var updated = document
        guard let index = updated.sets.firstIndex(where: { $0.id == id }),
              updated.sets.indices.contains(index + step) else { return }
        let set = updated.sets.remove(at: index)
        updated.sets.insert(set, at: index + step)
        try replace(updated)
    }
    func saveSet(name: String, id: UUID? = nil) throws -> UUID {
        var updated = document
        let set = ButtonBarSet(id: id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard set.name.caseInsensitiveCompare(ButtonBarSet.builtInName) != .orderedSame else {
            throw MutyError("\(ButtonBarSet.builtInName) is reserved for the built-in button set.")
        }
        if let index = updated.sets.firstIndex(where: { $0.id == set.id }) { updated.sets[index] = set }
        else { updated.sets.append(set) }
        try replace(updated)
        return set.id
    }
    func removeSet(_ id: UUID) throws {
        var updated = document
        updated.sets.removeAll { $0.id == id }
        if updated.defaultSetID == id { updated.defaultSetID = nil }
        for index in updated.buttons.indices where updated.buttons[index].setID == id { updated.buttons[index].setID = nil }
        updated.folderSets = updated.folderSets.filter { $0.value != id }
        try replace(updated)
    }

}

enum ButtonBarSelection: Codable, Hashable {
    case defaultSet
    case automatic
    case named(UUID)

    // nil inherits the default, an empty string explicitly selects the built-in set.
    init(_ value: String?) {
        if let id = value.flatMap(UUID.init(uuidString:)) { self = .named(id) }
        else { self = value == "" ? .defaultSet : .automatic }
    }

    var storedValue: String? {
        switch self {
        case .automatic: return nil
        case .defaultSet: return ""
        case .named(let id): return id.uuidString
        }
    }
}

struct SendStringButtonBar: View {
    let model: AppModel
    let connection: SSHConnection
    private let store = SendStringButtonStore.shared
    @ViewState private var managerPanel: CancellableModalPanel?

    private var selectedSet: ButtonBarSet? {
        let profile = model.profiles.first { $0.id == connection.profile.id } ?? connection.profile
        switch connection.buttonBarSelection ?? ButtonBarSelection(profile.buttonBarSet) {
        case .automatic: return store.document.defaultSet
        case .defaultSet: return nil
        case .named(let id): return store.document.sets.first { $0.id == id } ?? store.document.defaultSet
        }
    }

    private func selectSet(_ id: UUID?) {
        let choice: ButtonBarSelection
        if id == store.document.defaultSetID { choice = .automatic }
        else if let id { choice = .named(id) }
        else { choice = .defaultSet }
        guard model.selectedConnection?.id == connection.id,
              model.saveButtonBarSelection(choice.storedValue, for: connection) else { return }
        connection.buttonBarSelection = choice
    }

    private func setItem(_ set: ButtonBarSet?, selected: ButtonBarSet?) -> some View {
        let name = set?.name ?? ButtonBarSet.builtInName
        return Button { selectSet(set?.id) } label: {
            if selected?.id == set?.id { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }

    private func setPicker(_ selected: ButtonBarSet?) -> some View {
        Menu {
            setItem(nil, selected: selected)
            ForEach(store.document.sets) { set in setItem(set, selected: selected) }
            Divider()
            Button("Manage Button Sets…", action: openManager)
        } label: {
            Label(selected?.name ?? ButtonBarSet.builtInName, systemImage: "square.stack").lineLimit(1)
        }
        .fixedSize()
        .disabled(store.loadError != nil)
        .help("Choose the current default set to follow future default changes.")
    }

    private func openManager() {
        ModalPresentation.schedule {
            guard managerPanel == nil else { return }
            let panel = CancellableModalPanel(title: "Manage Button Sets", width: 680, height: 340)
            panel.styleMask.insert(.resizable)
            panel.contentMinSize = NSSize(width: 600, height: 300)
            panel.centerOwner = connection.terminal.window
            panel.contentView = NSHostingView(rootView: ButtonSetManager(model: model).dialogTabOrder())
            managerPanel = panel
            panel.run()
            managerPanel = nil
        }
    }

    var body: some View {
        let selected = selectedSet
        let buttons = store.document.buttons.filter { $0.setID == selected?.id }
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(buttons) { button in
                        ConnectedSendButton(connection: connection, button: button, model: model)
                            .help(button.string.count > 240
                                ? String(button.string.prefix(240)) + "…\nOpen Manage Button Sets to edit this command."
                                : button.string)
                    }
                    if let error = store.loadError { IssueLabel("Button Bar unavailable").help(error) }
                    else if buttons.isEmpty {
                        Text("No buttons in this set. Add one in Manage Button Sets.").foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }.scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            Divider().frame(height: 18)
                .padding(.horizontal, 2)
            setPicker(selected)
        }
        .font(.system(size: 12)).controlSize(.small)
        .padding(.horizontal, 8).padding(.vertical, 4).frame(height: 32)
        .background(.bar).contentShape(Rectangle())
        .onDisappear { managerPanel?.finish(.cancel) }
    }
}

private struct ButtonSetManager: View {
    let model: AppModel
    private let store = SendStringButtonStore.shared
    @ViewState private var managedSet: UUID?
    @ViewState private var selectedButtons: Set<UUID> = []
    private var managedButtonID: UUID? { selectedButtons.count == 1 ? selectedButtons.first : nil }
    private enum ManagerFocus: Hashable { case sets, buttons, addButton }
    @FocusState private var managerFocus: ManagerFocus?

    private func moveSet(_ id: UUID, by step: Int) {
        guard step != 0 else { return }
        perform {
            try store.moveSet(id, by: step)
            managedSet = id
            managerFocus = .sets
        }
    }

    private func moveButtons(_ rows: IndexSet, to gap: Int, ids: [UUID]) {
        guard let last = rows.last, last < ids.count, (0...ids.count).contains(gap) else { return }
        perform {
            try store.moveButtons(in: managedSet, ids: ids, rows: rows, to: gap)
            selectedButtons = Set(rows.map { ids[$0] })
            managerFocus = .buttons
        }
    }

    private func moveGroup(_ selection: Set<UUID>, in ids: [UUID], up: Bool) {
        let rows = IndexSet(ids.indices.filter { selection.contains(ids[$0]) })
        guard let first = rows.first, let last = rows.last else { return }
        moveButtons(rows, to: up ? first - 1 : last + 2, ids: ids)
    }

    @ViewBuilder private func groupActions(_ selection: Set<UUID>, ids: [UUID]) -> some View {
        Menu("Move to Set") { setTargets(for: selection, copy: false) }
        Menu("Copy to Set") { setTargets(for: selection, copy: true) }
        Divider()
        Button("Move Up") { moveGroup(selection, in: ids, up: true) }.disabled(ids.first.map(selection.contains) == true)
        Button("Move Down") { moveGroup(selection, in: ids, up: false) }.disabled(ids.last.map(selection.contains) == true)
    }

    var body: some View {
        let buttons = store.document.buttons.filter { $0.setID == managedSet }
        let name = store.document.sets.first { $0.id == managedSet }?.name ?? ButtonBarSet.builtInName
        return HStack(spacing: 0) {
            setSidebar
                .onKeyPress(keys: [.rightArrow]) { key in
                    guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
                    if selectedButtons.isEmpty, let first = buttons.first { selectedButtons = [first.id] }
                    managerFocus = buttons.isEmpty ? .addButton : .buttons
                    return .handled
                }
            Divider()
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(verbatim: name).font(.title3.bold()).lineLimit(1).help(name)
                    Spacer(minLength: 4)
                    Menu {
                        if selectedButtons.count > 1 {
                            groupActions(selectedButtons, ids: buttons.map(\.id))
                        } else if let button = buttons.first(where: { $0.id == managedButtonID }) {
                            buttonActions(button, ids: buttons.map(\.id))
                        }
                    } label: { Label("Button Actions", systemImage: "ellipsis.circle") }
                    .labelStyle(.iconOnly).panelIconMenu().dialogTabStop()
                    .disabled(selectedButtons.isEmpty)
                    Button { edit(nil) } label: { Label("Add Button", systemImage: "plus") }
                        .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help("Add Button")
                        .dialogTabStop($managerFocus, equals: .addButton)
                }
                .padding(.leading, 14).padding(.trailing, 8).frame(height: 46)
                Divider()
                commandTable(buttons)
            }
            .onKeyPress(keys: [.leftArrow]) { key in
                guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
                managerFocus = .sets
                return .handled
            }
        }
        .controlSize(.regular)
        .onAppear {
            // Set focus once the panel has entered its modal event loop.
            RunLoop.main.perform(inModes: [.modalPanel]) { managerFocus = .sets }
        }
        .onChange(of: managedSet) { selectedButtons = [] }
        .frame(minWidth: 600, minHeight: 300, maxHeight: .infinity)
    }

    private var setSidebar: some View {
        let sets = store.document.sets
        let ids = sets.map(\.id)
        let selection = Binding<ButtonBarSelection?>(get: {
            managedSet.map(ButtonBarSelection.named) ?? .defaultSet
        }, set: { value in
            guard let value else { return }
            switch value {
            case .defaultSet: managedSet = nil
            case .automatic: return
            case .named(let id): managedSet = id
            }
        })
        return VStack(spacing: 0) {
            HStack {
                Text("Button Sets").panelTitle().foregroundStyle(.secondary)
                Spacer()
                Menu {
                    if let set = sets.first(where: { $0.id == managedSet }) { setActions(set, ids: ids) }
                    else { defaultAction(nil) }
                } label: { Label("Set Actions", systemImage: "ellipsis.circle") }
                .labelStyle(.iconOnly).panelIconMenu().dialogTabStop()
                Button { editSet() } label: { Label("New Set", systemImage: "plus") }
                    .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help("New Set").dialogTabStop()
            }
            .padding(.leading, 14).padding(.trailing, 8).frame(height: 46)
            ScrollViewReader { proxy in
                List(selection: selection) {
                    managedSetRow(ButtonBarSet.builtInName, id: nil)
                        .overlay(alignment: .bottom) { Divider().offset(y: 4) }
                        .tag(ButtonBarSelection.defaultSet)
                        .contextMenu { defaultAction(nil) }
                    ForEach(sets) { set in
                        managedSetRow(set.name, id: set.id)
                            .tag(ButtonBarSelection.named(set.id))
                            .contextMenu { setActions(set, ids: ids) }
                    }
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .persistentListScroller()
                .background(TableRowReorder(count: ids.count + 1, pinnedRows: 1) { rows, gap in
                    guard let source = rows.first else { return }
                    moveSet(ids[source - 1], by: gap - source - (gap > source ? 1 : 0))
                })
                .dialogTabStop($managerFocus, equals: .sets)
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard press.modifiers == .option, let managedSet else { return .ignored }
                    moveSet(managedSet, by: press.key == .upArrow ? -1 : 1)
                    return .handled
                }
                .onChange(of: ids, initial: true) {
                    if let managedSet { proxy.scrollTo(managedSet) }
                }
            }
        }
        .frame(width: 176)
        .background(.bar)
    }

    private func defaultAction(_ id: UUID?) -> some View {
        Button("Set as Default") {
            perform {
                var document = store.document
                document.defaultSetID = id
                try store.replace(document)
            }
        }.disabled(store.document.defaultSetID == id)
    }

    @ViewBuilder private func setActions(_ set: ButtonBarSet, ids: [UUID]) -> some View {
        defaultAction(set.id)
        Button("Rename…") { editSet(set.id, name: set.name) }
        Divider()
        Button("Move Up") { moveSet(set.id, by: -1) }.disabled(ids.first == set.id)
        Button("Move Down") { moveSet(set.id, by: 1) }.disabled(ids.last == set.id)
        Divider()
        Button("Remove Set…", role: .destructive) {
            guard model.confirm("Remove Shared Button Set?", text: "Its buttons and assigned sessions will move to the built-in \(ButtonBarSet.builtInName) set.", action: "Remove") else { return }
            perform {
                try model.removeButtonBarSet(set.id)
                if managedSet == set.id { managedSet = nil }
            }
        }
    }

    private func managedSetRow(_ title: String, id: UUID?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: id == nil ? "square.grid.2x2.fill" : "square.stack").frame(width: 16)
            Text(verbatim: title).lineLimit(1).help(title)
            Spacer(minLength: 2)
            if id == store.document.defaultSetID {
                Image(systemName: "checkmark").font(.caption.bold()).accessibilityLabel("Default").help("Default")
            }
            Text(String(store.document.buttons.filter { $0.setID == id }.count))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3).contentShape(Rectangle())
    }

    private func commandTable(_ buttons: [SendStringButton]) -> some View {
        let ids = buttons.map(\.id)
        return ScrollViewReader { proxy in
            Table(buttons, selection: $selectedButtons) {
                TableColumn("Button") { button in
                    HStack(spacing: 6) {
                        if let color = button.color {
                            Circle().fill(Color(nsColor: OutputHighlightStore.color(color)))
                                .frame(width: 8, height: 8).accessibilityLabel(color)
                        }
                        Text(verbatim: button.title).lineLimit(1).help(button.title)
                    }
                }.width(min: 90, ideal: 130, max: 240)
                TableColumn("Command") { button in
                    Text(verbatim: commandPreview(button))
                        .font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                }
            }
            .persistentListScroller()
            .background(TableRowReorder(count: ids.count) { rows, gap in
                moveButtons(rows, to: gap, ids: ids)
            })
            .alternatingRowBackgrounds(.enabled)
            .dialogTabStop($managerFocus, equals: .buttons)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard press.modifiers == .option, !selectedButtons.isEmpty else { return .ignored }
                moveGroup(selectedButtons, in: ids, up: press.key == .upArrow)
                return .handled
            }
            .contextMenu(forSelectionType: UUID.self) { selection in
                if selection.count > 1 {
                    groupActions(selection, ids: ids)
                } else if let button = buttons.first(where: { selection.contains($0.id) }) {
                    buttonActions(button, ids: ids)
                } else {
                    Button("Add Button…") { edit(nil) }
                }
            } primaryAction: { selection in
                if selection.count == 1, let button = buttons.first(where: { selection.contains($0.id) }) { edit(button) }
            }
            .overlay {
                if buttons.isEmpty { Text("No buttons in this set").foregroundStyle(.secondary).allowsHitTesting(false) }
            }
            .onChange(of: ids, initial: true) {
                if let managedButtonID, ids.contains(managedButtonID) { proxy.scrollTo(managedButtonID) }
            }
        }
    }

    private func commandPreview(_ button: SendStringButton) -> String {
        String(button.string.prefix(240))
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    @ViewBuilder private func buttonActions(_ button: SendStringButton, ids: [UUID]) -> some View {
        Button("Edit…") { edit(button) }
        Button("Duplicate") { perform { try store.duplicate(button) } }
        groupActions([button.id], ids: ids)
        Divider()
        Button("Delete…", role: .destructive) { deleteButton(button) }
    }

    @ViewBuilder private func setTargets(for ids: Set<UUID>, copy: Bool) -> some View {
        Button(ButtonBarSet.builtInName) { transfer(ids, to: nil, copy: copy) }.disabled(managedSet == nil)
        ForEach(store.document.sets) { set in
            Button(set.name) { transfer(ids, to: set.id, copy: copy) }.disabled(managedSet == set.id)
        }
    }

    private func transfer(_ ids: Set<UUID>, to set: UUID?, copy: Bool) {
        perform {
            try store.transfer(ids, from: managedSet, to: set, copy: copy)
            if !copy { selectedButtons.subtract(ids) }
        }
    }

    private func deleteButton(_ button: SendStringButton) {
        guard model.confirm("Delete Button?", text: "Remove “" + button.title + "” from this button set?", action: "Delete") else { return }
        perform {
            try store.remove(button)
            if managedButtonID == button.id { selectedButtons = [] }
        }
    }

    private func editSet(_ id: UUID? = nil, name: String = "") {
        ButtonBarEditor.present(title: id == nil ? "New Button Set" : "Rename Button Set", name: name) { name, _ in
            managedSet = try store.saveSet(name: name, id: id)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { model.errorMessage = error.localizedDescription }
    }
    private func edit(_ button: SendStringButton?) {
        var value = button ?? SendStringButton()
        if button == nil { value.setID = managedSet }
        ButtonBarEditor.present(title: button == nil ? "New Button" : "Edit Button",
                                name: value.title, button: value) { _, edited in
            guard let edited else { return }
            try store.save(edited)
            selectedButtons = [edited.id]
            managerFocus = .buttons
        }
    }
}

private struct ConnectedSendButton: View {
    let connection: SSHConnection
    let button: SendStringButton
    let model: AppModel
    private var canSend: Bool {
        connection.running && !connection.showingSFTP &&
            (connection.profile.connectionType != .ssh ||
             (connection.transportReady && connection.profile.sshEnabled && !connection.profile.tunnelOnly))
    }
    var body: some View {
        Button(button.title) {
            guard model.selectedConnection?.id == connection.id, canSend else { return }
            let target = connection.terminal.inputTarget
            if button.confirm == true {
                guard model.confirm("Send Button Command?", text: connection.profile.name + "\n" + connection.profile.displayEndpoint() + "\n\n" + button.string, action: "Send") else { return }
            }
            guard model.selectedConnection?.id == connection.id, canSend,
                  connection.terminal.inputTarget == target else { return }
            do {
                let actions = try SendStringButton.actions(button.string)
                connection.terminal.sendButtonActions(actions) {
                    model.selectedConnection?.id == connection.id && canSend
                }
                connection.terminal.window?.makeFirstResponder(connection.terminal)
            } catch { model.errorMessage = error.localizedDescription }
        }
        .tint(button.color.map { Color(nsColor: OutputHighlightStore.color($0)) })
        .foregroundStyle(button.color.map { Color(nsColor: OutputHighlightStore.color($0)) } ?? .primary)
        .disabled(!canSend)
    }
}

private struct ButtonBarEditor: View {
    @ViewState var name: String
    @ViewState var color: String
    @ViewState var confirm: Bool
    @ViewState private var error: String?
    @FocusState private var naming: Bool
    let command: NSTextView?
    let save: (String, String, Bool) throws -> Void
    let cancel: () -> Void

    static func present(title: String, name: String, button: SendStringButton? = nil,
                        submit: @escaping (String, SendStringButton?) throws -> Void) {
        ModalPresentation.schedule {
            runEditor(title: title, name: name, button: button, submit: submit)
        }
    }

    private static func runEditor(title: String, name: String, button: SendStringButton?,
                                  submit: @escaping (String, SendStringButton?) throws -> Void) {
        let panel = CancellableModalPanel(title: title, width: 480, height: 360)
        let command = button.map { CommandField.makeEditor($0.string) }
        let editor = Self(name: name, color: button?.color ?? "Default", confirm: button?.confirm == true,
                          command: command, save: { [weak panel] name, color, confirm in
            var edited = button
            edited?.title = name
            edited?.string = command?.string ?? ""
            edited?.color = color == "Default" ? nil : color
            edited?.confirm = confirm
            try submit(name, edited)
            panel?.finish(.OK)
        }, cancel: { [weak panel] in panel?.finish(.cancel) })
        let host = NSHostingView(rootView: editor.dialogTabOrder())
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        panel.run()
        command?.string = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Name").foregroundStyle(.secondary)
                    TextField("Name", text: $name)
                        .onKeyPress(keys: [.tab]) { key in
                            guard key.modifiers.isEmpty, let command,
                                  command.window?.makeFirstResponder(command) == true else { return .ignored }
                            return .handled
                        }
                        .dialogTabStop($naming)
                }
                if let command {
                    Text("Send string").font(.headline)
                    CommandField(editor: command).dialogTabStop()
                        .frame(height: 100)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                    Text("\\r = Enter · \\n = New line (LF) · \\t = Tab · \\e = Escape\n\\p = Pause 1 second · \\b = Backspace · \\\\ = backslash\n\\x03 = Ctrl+C · Example: Uptime → uptime\\r")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    HStack(spacing: 16) {
                        Picker("Color", selection: $color) {
                            ForEach(["Default"] + SendStringButton.colors, id: \.self) { Text($0) }
                        }.dialogTabStop().fixedSize()
                        SettingsSwitch("Confirm before sending", isOn: $confirm)
                    }
                }
            }
            .settingsGroup()
            HStack {
                if let error {
                    IssueLabel(error).font(.caption)
                        .lineLimit(2).help(error)
                }
                Spacer()
                Button("Cancel", action: cancel).dialogTabStop().keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { try save(name, color, confirm) }
                    catch { self.error = error.localizedDescription }
                }.dialogTabStop().keyboardShortcut(.defaultAction)
            }
            .frame(minHeight: 32)
        }
        .padding(SettingsStyle.pageInset)
        .frame(width: command == nil ? 380 : 480)
        .onAppear { naming = true }
    }
}

private struct CommandField: NSViewRepresentable {
    let editor: NSTextView

    static func makeEditor(_ value: String) -> NSTextView {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 100))
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        editor.textContainerInset = NSSize(width: 4, height: 6)
        editor.string = value
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        return editor
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
