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
    var id = UUID()
    var name: String
}

struct ButtonBarDocument: Codable {
    var sets: [ButtonBarSet] = []
    var buttons: [SendStringButton] = []
    var folderSets: [String: UUID] = [:]

    func validated() throws -> Self {
        guard sets.count <= 100, buttons.count <= 1000, folderSets.count <= 10000,
              Set(sets.map(\.id)).count == sets.count,
              Set(buttons.map(\.id)).count == buttons.count else { throw MutyError("Invalid Button Bar data.") }
        let ids = Set(sets.map(\.id))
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
    func movingFolders(_ mapping: [String: String]) throws -> ButtonBarDocument {
        var updated = try snapshot()
        updated.folderSets = FolderPaths.moveAssignments(updated.folderSets, using: mapping)
        return updated
    }
    func replace(_ value: ButtonBarDocument) throws {
        if let loadError { throw MutyError(loadError) }
        let value = try value.validated()
        let data = try JSONEncoder().encode(value)
        defaults.set(data, forKey: "buttonBarDocument")
        document = value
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
    func move(_ source: UUID, before target: UUID) throws -> Bool {
        guard source != target, let button = document.buttons.first(where: { $0.id == source }),
              let destination = document.buttons.first(where: { $0.id == target }), button.setID == destination.setID else { return false }
        let sourceIndex = document.buttons.firstIndex { $0.id == source }!
        let targetIndex = document.buttons.firstIndex { $0.id == target }!
        var updated = document
        updated.buttons.removeAll { $0.id == source }
        guard let index = updated.buttons.firstIndex(where: { $0.id == target }) else { return false }
        updated.buttons.insert(button, at: sourceIndex < targetIndex ? index + 1 : index)
        try replace(updated)
        return true
    }
    func moveSet(_ id: UUID, by step: Int) throws {
        var updated = document
        guard let index = updated.sets.firstIndex(where: { $0.id == id }),
              updated.sets.indices.contains(index + step) else { return }
        updated.sets.swapAt(index, index + step)
        try replace(updated)
    }
    func saveSet(name: String, id: UUID? = nil) throws -> UUID {
        var updated = document
        let set = ButtonBarSet(id: id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard set.name.caseInsensitiveCompare("General") != .orderedSame else {
            throw MutyError("General is reserved for the built-in button set.")
        }
        if let index = updated.sets.firstIndex(where: { $0.id == set.id }) { updated.sets[index] = set }
        else { updated.sets.append(set) }
        try replace(updated)
        return set.id
    }
    func removeSet(_ id: UUID) throws {
        var updated = document
        updated.sets.removeAll { $0.id == id }
        for index in updated.buttons.indices where updated.buttons[index].setID == id { updated.buttons[index].setID = nil }
        updated.folderSets = updated.folderSets.filter { $0.value != id }
        try replace(updated)
    }

}

enum ButtonBarSelection: Codable, Equatable {
    case defaultSet
    case named(UUID)
}

private struct ButtonBarTip: PreferenceKey {
    let text: String
    let bounds: Anchor<CGRect>

    static var defaultValue: ButtonBarTip? { nil }
    static func reduce(value: inout ButtonBarTip?, nextValue: () -> ButtonBarTip?) {
        if let next = nextValue() { value = next }
    }
}

private struct ButtonBarHelp: ViewModifier {
    let text: String
    @Environment(\.controlActiveState) private var activeState
    @ViewState private var previewPending = false
    @ViewState private var visible = false

    func body(content: Content) -> some View {
        content
            .accessibilityHint(Text(verbatim: text))
            .onHover { inside in
                previewPending = inside
                if !inside { visible = false }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
                previewPending = false
                visible = false
            })
            .task(id: previewPending) {
                guard previewPending else { return }
                do { try await Task.sleep(for: .milliseconds(800)) }
                catch { return }
                if previewPending && !Task.isCancelled { visible = true }
            }
            .anchorPreference(key: ButtonBarTip.self, value: .bounds) { bounds in
                visible && activeState != .inactive ? ButtonBarTip(text: text, bounds: bounds) : nil
            }
    }
}

struct SendStringButtonBar: View {
    let model: AppModel
    var tabSelection: Binding<ButtonBarSelection?>? = nil
    private let store = SendStringButtonStore.shared
    @ViewState private var standaloneSelection: UUID?
    @ViewState private var managingSets = false
    @ViewState private var managedSet: UUID?
    @ViewState private var choosingMoveSet = false
    @ViewState private var managedButtonID: UUID?
    private enum ManagerFocus: Hashable { case set(UUID?), button(UUID) }
    @FocusState private var managerFocus: ManagerFocus?

    private var selectedSet: UUID? {
        get {
            guard let tabSelection else {
                return standaloneSelection.flatMap { id in
                    store.document.sets.contains(where: { $0.id == id }) ? id : nil
                }
            }
            switch tabSelection.wrappedValue {
            case .some(.defaultSet): return nil
            case .some(.named(let id)) where store.document.sets.contains(where: { $0.id == id }): return id
            default:
                if let connection = model.selectedConnection,
                   let selection = (model.profiles.first(where: { $0.id == connection.profile.id }) ?? connection.profile).buttonBarSet {
                    if selection.isEmpty { return nil }
                    if let id = UUID(uuidString: selection), store.document.sets.contains(where: { $0.id == id }) { return id }
                }
                return nil
            }
        }
        nonmutating set {
            if let tabSelection {
                if let connection = model.selectedConnection,
                   !model.saveButtonBarSelection(newValue?.uuidString ?? "", for: connection) { return }
                tabSelection.wrappedValue = newValue.map(ButtonBarSelection.named) ?? .defaultSet
            } else {
                standaloneSelection = newValue
            }
        }
    }
    private func setLabel(_ set: ButtonBarSet) -> String {
        set.name.caseInsensitiveCompare("General") == .orderedSame ? set.name + " (Custom)" : set.name
    }
    private var title: String { store.document.sets.first { $0.id == selectedSet }.map(setLabel) ?? "General" }
    private var setPicker: some View {
        Menu {
            Button { selectedSet = nil } label: {
                if selectedSet == nil { Label("General", systemImage: "checkmark") }
                else { Text("General") }
            }
            ForEach(store.document.sets) { set in
                Button { selectedSet = set.id } label: {
                    if selectedSet == set.id { Label(setLabel(set), systemImage: "checkmark") }
                    else { Text(setLabel(set)) }
                }
            }
            Divider()
            Button("New Set…") { editSet() }
            Button("Manage Sets…") { managedSet = selectedSet; managingSets = true }
        } label: {
            Label(title, systemImage: "square.stack").lineLimit(1)
        }
        .fixedSize()
        .disabled(store.loadError != nil)
        .modifier(ButtonBarHelp(text: "Button set selection is saved for this session."))
    }

    private static let buttonColumnWidth: CGFloat = 142

    private func managerList<Rows: View>(ids: [UUID], selection: UUID?, commands: Bool = false,
                                         @ViewBuilder rows: @escaping () -> Rows) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if commands {
                    Text("Button").frame(width: Self.buttonColumnWidth, alignment: .leading)
                    Text("Command")
                } else {
                    Text("Sets")
                }
                Spacer()
            }
            .font(.headline)
            .padding(.horizontal, 16)
            .frame(height: 32)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) { rows() }.padding(8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .persistentScrollIndicators()
                .onChange(of: ids, initial: true) {
                    if let selection { proxy.scrollTo(selection) }
                }
            }
        }
    }

    private func reorder(_ id: UUID, in ids: [UUID], sets: Bool, step: Int) {
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + step) else { return }
        perform {
            if sets {
                try store.moveSet(id, by: step)
                managerFocus = .set(id)
            } else {
                _ = try store.move(id, before: ids[index + step])
                managerFocus = .button(id)
            }
        }
    }

    private func orderControls(_ id: UUID?, ids: [UUID], sets: Bool) -> some View {
        let index = id.flatMap { ids.firstIndex(of: $0) }
        return HStack(spacing: 2) {
            Divider().frame(height: 16).padding(.horizontal, 4)
            ForEach([-1, 1], id: \.self) { step in
                let title = step < 0 ? "Move Up" : "Move Down"
                Button {
                    if let id { reorder(id, in: ids, sets: sets, step: step) }
                } label: { Label(title, systemImage: step < 0 ? "arrow.up" : "arrow.down") }
                .disabled(index.map { !ids.indices.contains($0 + step) } ?? true)
                .help(title + (step < 0 ? " (⌥↑)" : " (⌥↓)"))
            }
        }
    }

    private var setManager: some View {
        let buttons = store.document.buttons.filter { $0.setID == managedSet }
        let selectedButton = buttons.first { $0.id == managedButtonID }
        let setName = store.document.sets.first { $0.id == managedSet }.map(setLabel) ?? "General"

        return VStack(spacing: 0) {
            HStack(spacing: SettingsStyle.sectionSpacing) {
                VStack(spacing: 0) {
                    managerList(ids: store.document.sets.map(\.id), selection: managedSet) {
                        managedSetRow("General", id: nil)
                        ForEach(store.document.sets) { set in
                            managedSetRow(setLabel(set), id: set.id)
                        }
                    }
                    Divider()
                    ManagerActionBar {
                        Button {
                            editSet()
                        } label: { Label("New Set", systemImage: "plus") }
                        .help("New Set")
                        Button {
                            guard let id = managedSet,
                                  model.confirm("Remove Shared Button Set?", text: "Its buttons will move to General. Sessions using it will switch to General.", action: "Remove") else { return }
                            perform { try model.removeButtonBarSet(id); managedSet = nil }
                        } label: { Label("Remove Set", systemImage: "minus") }
                        .help("Remove Set").disabled(managedSet == nil)
                        Button {
                            editSet(managedSet, name: setName)
                        } label: { Label("Rename Set", systemImage: "pencil") }
                        .help("Rename Set").disabled(managedSet == nil)
                        orderControls(managedSet, ids: store.document.sets.map(\.id), sets: true)
                        Spacer()
                    }
                }
                .settingsGroup(padding: 0)
                .frame(width: 184)
                VStack(spacing: 0) {
                    managerList(ids: buttons.map(\.id), selection: managedButtonID, commands: true) {
                        ForEach(buttons) { button in
                            managedButtonRow(button)
                        }
                    }
                    .overlay {
                        if buttons.isEmpty {
                            Text("No buttons in this set").foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    ManagerActionBar {
                        Button { edit(nil, in: managedSet) } label: {
                            Label("Add Button", systemImage: "plus")
                        }.help("Add Button")
                        Button {
                            guard let selectedButton,
                                  model.confirm("Delete Button?", text: "Remove “" + selectedButton.title + "” from this button set?", action: "Delete") else { return }
                            perform { try store.remove(selectedButton); managedButtonID = nil }
                        } label: { Label("Delete Button", systemImage: "minus") }
                        .help("Delete Button").disabled(selectedButton == nil)
                        Button {
                            if let selectedButton { edit(selectedButton) }
                        } label: { Label("Edit Button", systemImage: "pencil") }
                        .help("Edit Button").disabled(selectedButton == nil)
                        Button {
                            if let selectedButton { perform { try store.duplicate(selectedButton) } }
                        } label: { Label("Duplicate Button", systemImage: "doc.on.doc") }
                        .help("Duplicate Button").disabled(selectedButton == nil)
                        orderControls(managedButtonID, ids: buttons.map(\.id), sets: false)
                        Spacer()
                        Button { choosingMoveSet = true } label: {
                            Label("Move to…", systemImage: "folder").labelStyle(.titleAndIcon)
                        }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .padding(.trailing, 6)
                            .help("Move selected button to another set")
                            .disabled(selectedButton == nil)
                            .popover(isPresented: $choosingMoveSet) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Move to Set").font(.headline)
                                    Button("General") { moveManagedButton(to: nil) }.disabled(managedSet == nil)
                                    ForEach(store.document.sets) { set in
                                        Button(setLabel(set)) { moveManagedButton(to: set.id) }
                                            .disabled(managedSet == set.id)
                                    }
                                }.padding(12)
                            }
                    }
                }
                .settingsGroup(padding: 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(SettingsStyle.pageInset)
        .controlSize(.regular)
        .onChange(of: managedSet) { managedButtonID = nil }
        .frame(minWidth: 600, minHeight: 300, maxHeight: .infinity)
    }

    private func moveManagedButton(to set: UUID?) {
        guard var button = store.document.buttons.first(where: { $0.id == managedButtonID }) else { return }
        button.setID = set
        perform {
            try store.save(button)
            managedButtonID = nil
            choosingMoveSet = false
        }
    }

    private func managedSetRow(_ title: String, id: UUID?) -> some View {
        let count = store.document.buttons.filter { $0.setID == id }.count
        return managerRow(selected: managedSet == id, focus: .set(id), action: { managedSet = id }) {
            Image(systemName: id == nil ? "square.grid.2x2.fill" : "square.stack.fill")
                .foregroundStyle(managedSet == id && managerFocus == .set(id) ? Color(nsColor: .alternateSelectedControlTextColor) : Color.accentColor)
                .frame(width: 16)
            Text(verbatim: title)
            Spacer(minLength: 4)
            Text(String(count))
                .font(.caption.weight(.medium).monospacedDigit())
                .padding(.horizontal, 5).frame(minWidth: 20, minHeight: 16)
                .background(.primary.opacity(0.12), in: Capsule())
                .fixedSize()
        }
    }

    private func managedButtonRow(_ button: SendStringButton) -> some View {
        let preview = String(button.string.prefix(240))
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        let tint = button.color.map { Color(nsColor: OutputHighlightStore.color($0)) }
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return managerRow(selected: managedButtonID == button.id, focus: .button(button.id),
                          action: { managedButtonID = button.id }) {
            Text(verbatim: button.title)
                .font(.callout.weight(.medium))
                .foregroundStyle(tint ?? Color.primary)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(shape.fill((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.15)))
                .overlay(shape.strokeBorder((tint ?? Color.primary).opacity(tint == nil ? 0.12 : 0.4)))
                .frame(width: Self.buttonColumnWidth, alignment: .leading)
            Text(verbatim: preview)
                .font(.system(.caption, design: .monospaced)).opacity(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            managedButtonID = button.id
            managerFocus = .button(button.id)
            edit(button)
        })
        .contextMenu {
            Button("Edit…") { edit(button) }
            buttonManagementActions(button)
        }
    }

    private func managerRow<Content: View>(selected: Bool, focus: ManagerFocus, action: @escaping () -> Void,
                                           @ViewBuilder content: () -> Content) -> some View {
        let active = selected && managerFocus == focus
        let highlight = active ? Color(nsColor: .selectedContentBackgroundColor) : Color.secondary.opacity(0.16)
        return Button {
            managerFocus = focus
            action()
        } label: {
            HStack(spacing: 8) { content() }
                .lineLimit(1)
                .foregroundStyle(active ? Color(nsColor: .alternateSelectedControlTextColor) : Color.primary)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .background(selected ? highlight : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable()
        .focusEffectDisabled()
        .focused($managerFocus, equals: focus)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard press.modifiers == .option, selected else { return .ignored }
            let step = press.key == .upArrow ? -1 : 1
            switch focus {
            case .set(let id?):
                reorder(id, in: store.document.sets.map(\.id), sets: true, step: step)
            case .button(let id):
                reorder(id, in: store.document.buttons.filter { $0.setID == managedSet }.map(\.id), sets: false, step: step)
            default: return .ignored
            }
            return .handled
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(store.document.buttons.filter { $0.setID == selectedSet }) { button in
                        Group {
                            if let connection = model.selectedConnection {
                                ConnectedSendButton(connection: connection, button: button, model: model)
                            } else { Button(button.title) {}.disabled(true) }
                        }
                        .modifier(ButtonBarHelp(text: button.string.count > 240
                            ? String(button.string.prefix(240)) + "…\nEdit button to view the full command."
                            : button.string))
                        .contextMenu { actions(button) }
                    }
                    if let error = store.loadError { Text("Button Bar unavailable").foregroundStyle(.red).help(error) }
                    if store.loadError == nil && !store.document.buttons.contains(where: { $0.setID == selectedSet }) {
                        Text("No buttons in this set").foregroundStyle(.secondary)
                        Button("Add Button…") { edit(nil) }
                    }
                    Spacer(minLength: 0)
                }
            }.scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            Button { edit(nil) } label: { Image(systemName: "plus") }
                .disabled(store.loadError != nil)
                .modifier(ButtonBarHelp(text: "New Send String Button"))
            Divider().frame(height: 18)
                .padding(.horizontal, 2)
            setPicker
        }
        .font(.system(size: 12)).controlSize(.small)
        .padding(.horizontal, 8).padding(.vertical, 4).frame(height: 32)
        .background(.bar).contentShape(Rectangle())
        // Render above the bar so the horizontal scroll view cannot clip the preview.
        .overlayPreferenceValue(ButtonBarTip.self) { tip in
            if let tip {
                GeometryReader { proxy in
                    let bounds = proxy[tip.bounds]
                    let rightEdge = proxy.size.width - 6
                    if bounds.intersects(CGRect(origin: .zero, size: proxy.size)) {
                        Text(verbatim: tip.text)
                            .font(.system(size: 12))
                            .lineLimit(14)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                            .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                            .fixedSize(horizontal: false, vertical: true)
                            .visualEffect { content, geometry in
                                let width = geometry.size.width
                                let x = max(6, min(bounds.midX - width / 2, rightEdge - width))
                                return content.offset(x: x, y: -3)
                            }
                            .frame(maxWidth: 380, alignment: .leading)
                            .frame(height: 0, alignment: .bottom)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .background(ButtonSetsPanel(isPresented: $managingSets, content: AnyView(setManager)))
        .contextMenu { Button("New Button…") { edit(nil) }.disabled(store.loadError != nil) }
    }
    private func editSet(_ id: UUID? = nil, name: String = "") {
        ButtonBarEditor.present(title: id == nil ? "New Button Set" : "Rename Button Set", name: name) { name, _ in
            let saved = try store.saveSet(name: name, id: id)
            if managingSets { managedSet = saved } else { selectedSet = saved }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { model.errorMessage = error.localizedDescription }
    }
    @ViewBuilder private func actions(_ button: SendStringButton) -> some View {
        Button("New Button…") { edit(nil, in: button.setID) }
        Button("Edit…") { edit(button) }
        buttonManagementActions(button)
    }
    @ViewBuilder private func buttonManagementActions(_ button: SendStringButton) -> some View {
        Button("Duplicate") { perform { try store.duplicate(button) } }
        Menu("Move to Set") {
            Button("General") { perform { var copy = button; copy.setID = nil; try store.save(copy) } }
            ForEach(store.document.sets) { set in
                Button(setLabel(set)) { perform { var copy = button; copy.setID = set.id; try store.save(copy) } }
            }
        }
        Button("Delete…", role: .destructive) {
            guard model.confirm("Delete Button?", text: "Remove “" + button.title + "” from this button set?", action: "Delete") else { return }
            perform { try store.remove(button) }
        }
    }
    private func edit(_ button: SendStringButton?) {
        edit(button, in: selectedSet)
    }
    private func edit(_ button: SendStringButton?, in set: UUID?) {
        var value = button ?? SendStringButton()
        if button == nil { value.setID = set }
        ButtonBarEditor.present(title: button == nil ? "New Button" : "Edit Button",
                                name: value.title, button: value) { _, edited in
            guard let edited else { return }
            try store.save(edited)
            if managingSets {
                managedButtonID = edited.id
                managerFocus = .button(edited.id)
            }
        }
    }
}

private struct ButtonSetsPanel: NSViewRepresentable {
    @Binding var isPresented: Bool
    var content: AnyView

    final class Coordinator {
        var host: NSHostingView<AnyView>?
        var panel: CancellableModalPanel?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        if let host = coordinator.host {
            host.rootView = content
            return
        }
        guard isPresented else { return }
        let panel = CancellableModalPanel(title: "Manage Button Sets", width: 680, height: 400)
        panel.styleMask.insert(.resizable)
        panel.contentMinSize = NSSize(width: 600, height: 300)
        let host = NSHostingView(rootView: content)
        panel.contentView = host
        coordinator.panel = panel
        coordinator.host = host
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                defer {
                    coordinator.panel = nil
                    coordinator.host = nil
                    isPresented = false
                }
                guard isPresented, view.window != nil else { return }
                panel.run()
            }
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.panel?.finish(.cancel)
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
                guard model.confirm("Send Button Command?", text: connection.profile.name + "\n" + connection.profile.endpoint + "\n\n" + button.string, action: "Send") else { return }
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
        let host = NSHostingView(rootView: editor)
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
                    TextField("Name", text: $name).focused($naming)
                        .onKeyPress(keys: [.tab]) { key in
                            guard key.modifiers.isEmpty, let command,
                                  command.window?.makeFirstResponder(command) == true else { return .ignored }
                            return .handled
                        }
                }
                if let command {
                    Text("Send string").font(.headline)
                    CommandField(editor: command)
                        .frame(height: 100)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                    Text("\\r = Enter · \\n = New line (LF) · \\t = Tab · \\e = Escape\n\\p = Pause 1 second · \\b = Backspace · \\\\ = backslash\n\\x03 = Ctrl+C · Example: Uptime → uptime\\r")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    HStack(spacing: 16) {
                        Picker("Color", selection: $color) {
                            ForEach(["Default"] + SendStringButton.colors, id: \.self) { Text($0) }
                        }.fixedSize()
                        SettingsSwitch("Confirm before sending", isOn: $confirm)
                    }
                }
            }
            .settingsGroup()
            HStack {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .lineLimit(2).help(error)
                }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { try save(name, color, confirm) }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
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
