import SwiftUI
import AppKit

struct KeySelectionView: View {
    @ObservedObject var library: SSHKeyLibrary
    @Binding var keyID: UUID?
    @Binding var legacyPath: String?
    @ViewState private var error: String?
    var presentingWindow: (() -> NSWindow?)? = nil
    private var title: String {
        if let keyID { return library.keys.first(where: { $0.id == keyID })?.name ?? "Missing key" }
        return legacyPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Select a key"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            KeySelectionPopup(
                keys: library.keys.filter { $0.pendingDeletion != true },
                selectedKey: keyID, title: title,
                select: { keyID = $0; legacyPath = nil; error = nil },
                chooseFile: { chooseFile(from: $0) }
            )
            if let message = error ?? library.loadError {
                Text(message).foregroundStyle(.red).font(.caption)
            }
        }
    }
    private func chooseFile(from window: NSWindow?) {
        guard let ownerWindow = presentingWindow?() ?? window else { error = "Could not find the key selection window."; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = "Choose a private SSH key. It will not be added to the key library."
        panel.animationBehavior = .none
        panel.beginSheetModal(for: ownerWindow) { response in
            guard response == .OK, let file = panel.url else { return }
            do {
                try SSHKeyLibrary.validateConnectionKey(file)
                legacyPath = file.path; keyID = nil; error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct KeySelectionPopup: NSViewRepresentable {
    let keys: [SSHKeyRecord]
    let selectedKey: UUID?
    let title: String
    let select: (UUID) -> Void
    let chooseFile: (NSWindow?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.setAccessibilityLabel("SSH Key")
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.popup = self
        button.removeAllItems()
        let menu = button.menu
        menu?.autoenablesItems = false
        if !keys.contains(where: { $0.id == selectedKey }) {
            let current = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            current.isEnabled = false
            menu?.addItem(current)
        }
        for key in keys {
            let item = NSMenuItem(title: key.name, action: nil, keyEquivalent: "")
            item.representedObject = key.id
            menu?.addItem(item)
        }
        menu?.addItem(.separator())
        menu?.addItem(NSMenuItem(title: "Choose File…", action: nil, keyEquivalent: ""))
        context.coordinator.restoreSelection(in: button)
    }

    @MainActor final class Coordinator: NSObject {
        var popup: KeySelectionPopup
        init(_ popup: KeySelectionPopup) { self.popup = popup }

        func restoreSelection(in button: NSPopUpButton) {
            button.select(button.itemArray.first { ($0.representedObject as? UUID) == popup.selectedKey && $0.representedObject != nil }
                          ?? button.itemArray.first)
        }

        @objc func selectionChanged(_ button: NSPopUpButton) {
            if let id = button.selectedItem?.representedObject as? UUID {
                popup.select(id)
            } else if let item = button.selectedItem, item === button.itemArray.last {
                restoreSelection(in: button)
                let chooseFile = popup.chooseFile
                DispatchQueue.main.async { [weak button] in
                    guard let window = button?.window else { return }
                    chooseFile(window)
                }
            }
        }
    }
}

@MainActor final class ModalSettingsWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           attachedSheet == nil {
            performClose(nil)
            return
        }
        super.sendEvent(event)
    }

    override func close() {
        if NSApp.modalWindow === self { NSApp.stopModal() }
        super.close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum SettingsStyle {
    static let pageInset: CGFloat = 16
    static let sectionSpacing: CGFloat = 12
}

struct SettingsPageTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View { Text(title).font(.title2.bold()) }
}

struct SettingsSearchField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var focus: Binding<Bool>? = nil
    var fontSize: CGFloat = NSFont.systemFontSize

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.controlSize = .regular
        field.font = .systemFont(ofSize: fontSize)
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.font = .systemFont(ofSize: fontSize)
        if focus?.wrappedValue == true, field.currentEditor() == nil {
            DispatchQueue.main.async { [weak field, weak coordinator = context.coordinator] in
                guard let field, coordinator?.parent.focus?.wrappedValue == true else { return }
                field.window?.makeFirstResponder(field)
            }
        } else if focus?.wrappedValue == false, field.currentEditor() != nil {
            field.window?.makeFirstResponder(nil)
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: SettingsSearchField
        init(_ parent: SettingsSearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }
        func controlTextDidBeginEditing(_ notification: Notification) { parent.focus?.wrappedValue = true }
        func controlTextDidEndEditing(_ notification: Notification) { parent.focus?.wrappedValue = false }
    }
}

struct AppSettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: SSHKeyLibrary
    @ViewState private var selectedTab: Tab = .general

    private enum Tab: String, CaseIterable {
        case general = "General"
        case terminal = "Terminal"
        case credentials = "Credentials"
        case keys = "SSH Keys"
        case hostKeys = "Host Keys"
        case highlights = "Syntax Highlighting"

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .highlights: return "highlighter"
            case .terminal: return "terminal"
            case .credentials: return "lock.shield"
            case .keys: return "key"
            case .hostKeys: return "checkmark.shield"
            }
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    Button { selectedTab = tab } label: {
                        Label(tab.rawValue, systemImage: tab.icon)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(selectedTab == tab ? Color.accentColor.opacity(0.2) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                }
            }.frame(width: 170)
            Divider()
            settingsPage.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(SettingsStyle.pageInset)
        .controlSize(.regular)
        .overlay(alignment: .bottom) { OperationStatusView(model: model) }
    }

    @ViewBuilder private var settingsPage: some View {
        switch selectedTab {
        case .general: GeneralSettingsView(model: model)
        case .highlights: OutputHighlightSettings()
        case .terminal: TerminalSettingsView()
        case .credentials: CredentialsSettingsView(model: model, vault: model.vault)
        case .keys: KeyLibraryView(model: model, library: library)
        case .hostKeys: KnownHostsSettingsView(model: model)
        }
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject var model: AppModel
    @AppStorage("checkUpdatesOnLaunch") private var checkUpdatesOnLaunch = true
    @AppStorage("sessionManagerFontSize") private var managerFontSize = 12
    @ViewState private var choosingStartup = false
    @ViewState private var startupQuery = ""
    @ViewState private var pendingStartupIDs: [UUID] = []

    private func chooseStartupSessions() {
        startupQuery = ""
        pendingStartupIDs = model.startupSessionIDs
        choosingStartup = true
    }

    private func moveStartupSession(_ id: UUID, by offset: Int) {
        guard let index = model.startupSessionIDs.firstIndex(of: id),
              model.startupSessionIDs.indices.contains(index + offset) else { return }
        model.startupSessionIDs.swapAt(index, index + offset)
    }

    private func startupSessionName(_ profile: SessionProfile) -> String {
        [profile.folder, profile.name].compactMap { $0 }.joined(separator: " / ")
    }

    private var managerTextSize: CGFloat { CGFloat(min(15, max(10, managerFontSize))) }

    private func startupSelectionRow(_ profile: SessionProfile) -> some View {
        Toggle(isOn: Binding(
            get: { pendingStartupIDs.contains(profile.id) },
            set: { enabled in
                if enabled {
                    if !pendingStartupIDs.contains(profile.id) { pendingStartupIDs.append(profile.id) }
                } else {
                    pendingStartupIDs.removeAll { $0 == profile.id }
                }
            }
        )) {
            SessionProfileLabel(profile: profile)
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, minHeight: managerTextSize + 6, alignment: .leading)
        .help(profile.endpoint)
    }

    private var startupList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Startup order").font(.subheadline.weight(.semibold))
                Spacer()
                Button(action: chooseStartupSessions) { Label("Add…", systemImage: "plus") }
            }
            .padding(10)

            ForEach(model.startupSessionIDs, id: \.self) { id in
                if let profile = model.profiles.first(where: { $0.id == id }) {
                    Divider()
                    HStack(spacing: 8) {
                        SessionProfileIcon(profile: profile)
                        Text(startupSessionName(profile))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(startupSessionName(profile))
                        Spacer(minLength: 8)
                        Button { moveStartupSession(id, by: -1) } label: { Image(systemName: "arrow.up") }
                            .accessibilityLabel("Move up").help("Move up")
                            .disabled(id == model.startupSessionIDs.first)
                        Button { moveStartupSession(id, by: 1) } label: { Image(systemName: "arrow.down") }
                            .accessibilityLabel("Move down").help("Move down")
                            .disabled(id == model.startupSessionIDs.last)
                        Button { model.startupSessionIDs.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }
                            .accessibilityLabel("Remove from startup").help("Remove from startup")
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .disabled(model.readOnly)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                SettingsPageTitle("General")
                Toggle("Check for updates at startup", isOn: $checkUpdatesOnLaunch)
                Text("Checks GitHub Releases. Updates are installed manually.").font(.caption).foregroundStyle(.secondary)
                Divider()
                Text("On launch").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                    GridRow {
                        Text("Open").foregroundStyle(.secondary)
                        Picker(
                            "Open",
                            selection: Binding(
                                get: { model.startupAction },
                                set: { value in
                                    if value == "session", model.startupSessionIDs.isEmpty {
                                        chooseStartupSessions()
                                    } else {
                                        model.startupAction = value
                                    }
                                }
                            )
                        ) {
                            Text("Empty window").tag("empty")
                            Text("Local Shell").tag("localShell")
                            Text("Quick Connect").tag("quickConnect")
                            Text("Saved Sessions…").tag("session")
                        }.labelsHidden()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if model.startupAction == "session" {
                    startupList
                }
            }.frame(maxWidth: .infinity, alignment: .topLeading).padding(SettingsStyle.pageInset)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .vertical)
        .persistentScrollIndicators(controlSize: .small)
        .sheetWithoutAnimation(isPresented: $choosingStartup) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Choose Startup Sessions").font(.headline)
                TextField("Search sessions or folders", text: $startupQuery)
                SavedSessionPickerTree(model: model, search: startupQuery, row: startupSelectionRow)
                HStack {
                    Spacer()
                    Button("Cancel") { choosingStartup = false }.keyboardShortcut(.cancelAction)
                    Button("Done") {
                        let available = Set(model.profiles.map(\.id))
                        model.startupSessionIDs = pendingStartupIDs.filter { available.contains($0) }
                        if !model.startupSessionIDs.isEmpty { model.startupAction = "session" }
                        choosingStartup = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.readOnly)
                }
            }.padding().frame(width: 420, height: 360)
        }
        .onChange(of: model.profiles.map(\.id), initial: true) { _, ids in
            guard !model.readOnly else { return }
            let available = Set(ids)
            let retained = model.startupSessionIDs.filter { available.contains($0) }
            if retained != model.startupSessionIDs { model.startupSessionIDs = retained }
        }
    }
}

private struct TerminalSettingsView: View {
    @AppStorage("terminalFontSize") private var size = 13.0
    @AppStorage("terminalFontName") private var font = ""
    @AppStorage("terminalTheme") private var theme = TerminalColorScheme.mutyDark.rawValue
    @AppStorage("terminalScrollback") private var scrollback = 10000.0
    @AppStorage("optionAsMetaKey") private var meta = true
    @AppStorage("confirmMultilinePaste") private var confirmPaste = true

    private var monospacedFonts: [(family: String, name: String)] {
        let manager = NSFontManager.shared
        let fixedPitchNames = Set(manager.availableFontNames(with: .fixedPitchFontMask) ?? [])
        let systemFamily = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular).familyName
        return manager.availableFontFamilies
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .compactMap { family in
                guard family != systemFamily,
                      let face = manager.font(withFamily: family, traits: [], weight: 5, size: 13),
                      fixedPitchNames.contains(face.fontName) else { return nil }
                return (family, face.fontName)
            }
    }

    var body: some View {
        let fonts = monospacedFonts
        let fontSelection = Binding(
            get: {
                guard !font.isEmpty, let name = NSFont(name: font, size: 13)?.fontName,
                      fonts.contains(where: { $0.name == name }) else { return "" }
                return name
            },
            set: { font = $0 }
        )
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                SettingsPageTitle("Terminal")
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                    GridRow {
                        Text("Font").foregroundStyle(.secondary)
                        Picker("Font", selection: fontSelection) {
                            Text("System Monospaced").tag("")
                            ForEach(fonts, id: \.name) { option in
                                Text(option.family).tag(option.name)
                            }
                        }.labelsHidden()
                    }
                    GridRow {
                        Text("Font size").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("Font size", value: boundedInteger($size, range: 9...30, fallback: 13),
                                      format: .number.grouping(.never))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                            Stepper("Font size", value: boundedInteger($size, range: 9...30, fallback: 13), in: 9...30)
                                .labelsHidden()
                            Text("pt").foregroundStyle(.secondary)
                        }
                    }
                    GridRow {
                        Text("Color scheme").foregroundStyle(.secondary)
                        Picker("Color scheme", selection: $theme) {
                            ForEach(TerminalColorScheme.allCases) { scheme in
                                Text(scheme.name).tag(scheme.rawValue)
                            }
                        }.labelsHidden()
                    }
                    GridRow {
                        Text("Scrollback").foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("Scrollback", value: boundedInteger($scrollback, range: 1000...50000, fallback: 10000),
                                      format: .number.grouping(.never))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 100)
                            Text("lines").foregroundStyle(.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                terminalPreview
                Toggle("Confirm multi-line paste", isOn: $confirmPaste)
                Toggle("Use Option as Alt", isOn: $meta)
                Text("Sends Alt/Meta shortcuts to the shell. Turn off to type macOS Option characters.")
                    .font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .topLeading).padding(SettingsStyle.pageInset)
        }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentScrollIndicators(controlSize: .small)
            .onAppear {
                let resolved = TerminalColorScheme.resolve(theme).rawValue
                if resolved != theme { theme = resolved }
            }
    }

    private var terminalPreview: some View {
        let pointSize = CGFloat(boundedInteger($size, range: 9...30, fallback: 13).wrappedValue)
        return TerminalThemePreview(
            scheme: TerminalColorScheme.resolve(theme),
            fontName: font,
            pointSize: pointSize
        )
    }

    private func boundedInteger(_ value: Binding<Double>, range: ClosedRange<Int>, fallback: Int) -> Binding<Int> {
        Binding(
            get: {
                let current = value.wrappedValue
                return current.isFinite ? Int(max(Double(range.lowerBound), min(Double(range.upperBound), current))) : fallback
            },
            set: { value.wrappedValue = Double(max(range.lowerBound, min(range.upperBound, $0))) }
        )
    }

}

private struct KeyLibraryView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: SSHKeyLibrary
    @ViewState private var selected: UUID?
    @ViewState private var error: String?
    @ViewState private var name = ""
    @ViewState private var importJob: Task<Void, Never>?
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            HStack {
                SettingsPageTitle("SSH Keys"); Spacer()
                Button("Link Key File…") { add(copy: false) }.help("Use the existing file at its current location.")
                Button("Import Key Copy…") { add(copy: true) }.help("Copy the key into muty’s private storage.")
            }.disabled(library.busy)
            if library.busy {
                HStack {
                    ProgressView("Inspecting SSH key…").controlSize(.small)
                    Button("Cancel") { importJob?.cancel() }
                }
            }
            List(selection: $selected) {
                ForEach(library.keys) { key in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(key.name).font(.headline)
                        if key.pendingDeletion == true {
                            Text("Deletion pending — retry Remove").font(.caption).foregroundStyle(.orange)
                        }
                        Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                        Text(key.imported ? "Stored in muty" : key.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.tag(key.id)
                }
            }
            .listStyle(.plain)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentScrollIndicators(controlSize: .small)
            .scrollContentBackground(.hidden)
            if let key = library.keys.first(where: { $0.id == selected }) {
                HStack {
                    TextField("Key name", text: $name)
                    Button("Rename") { perform { try library.rename(key, to: name) } }
                    Button("Remove…", role: .destructive) { remove(key) }
                }.disabled(library.busy)
            }
            Text("Imported files are copied unchanged into a private local directory. Removing a reference never deletes its source file.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = error ?? library.loadError { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }.padding(SettingsStyle.pageInset).onDisappear { importJob?.cancel() }.onChange(of: selected) { _, id in name = library.keys.first { $0.id == id }?.name ?? "" }
    }
    private func perform(_ body: () throws -> Void) {
        do { try body(); error = nil } catch { self.error = error.localizedDescription }
    }
    private func add(copy: Bool) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.animationBehavior = .none
        guard panel.runModal() == .OK, let file = panel.url else { return }
        importJob = Task {
            do {
                selected = try await library.addAsync(file: file, copy: copy).id
                error = nil
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }
    private func remove(_ key: SSHKeyRecord) {
        let dependent = model.profiles.filter { $0.authentication.supportsKey && $0.keyID == key.id }
        var notice = key.imported
            ? "The private copy stored in muty will be deleted. The original file will not be changed."
            : "Only the reference will be removed. The source file will not be changed."
        if !dependent.isEmpty {
            notice += "\n\nUsed by: " + dependent.map(\.name).joined(separator: ", ")
                + ". You can switch these sessions to password authentication. The server must allow passwords."
        }
        if key.passphraseID != nil { notice += "\n\nThe saved passphrase will also be deleted from the vault." }
        if !dependent.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Remove Key?"
            alert.informativeText = notice
            alert.addButton(withTitle: "Remove and Use Password")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Remove Key Only")
            let response = alert.runWithoutAnimation()
            guard response == .alertFirstButtonReturn || response == .alertThirdButtonReturn else { return }
            perform {
                if response == .alertFirstButtonReturn {
                    try model.usePasswordForSessions(usingKey: key.id)
                    do { try library.remove(key) }
                    catch { throw MutyError("Sessions now use password authentication, but the key could not be removed: " + error.localizedDescription) }
                } else {
                    try library.remove(key)
                }
            }
            return
        }
        guard model.confirm("Remove Key?", text: notice) else { return }
        perform { try library.remove(key) }
    }
}

private struct KeyPickerWindowAnchor: NSViewRepresentable {
    let update: (NSWindow?) -> Void
    func makeNSView(context: Context) -> Anchor { let view = Anchor(); view.update = update; return view }
    func updateNSView(_ view: Anchor, context: Context) { view.update = update }
    final class Anchor: NSView {
        var update: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); update?(window) }
    }
}
