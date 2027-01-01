import SwiftUI
import AppKit

struct KeySelectionView: View {
    let library: SSHKeyLibrary
    @Binding var keyID: UUID?
    @ViewState private var error: String?
    var presentingWindow: (() -> NSWindow?)? = nil
    private var title: String {
        if let keyID { return library.keys.first(where: { $0.id == keyID })?.name ?? "Missing key" }
        return "Select a key"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            KeySelectionPopup(
                keys: library.keys.filter { $0.available },
                selectedKey: keyID, title: title,
                select: { keyID = $0; error = nil },
                chooseFile: { chooseFile(from: $0) }
            ).dialogTabStop()
            if let message = error ?? library.loadError {
                IssueLabel(message).font(.caption)
            }
        }
    }
    private func chooseFile(from window: NSWindow?) {
        guard let ownerWindow = presentingWindow?() ?? window else { error = "Could not find the key selection window."; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = "Import a private key into muty’s SSH key library."
        panel.animationBehavior = .none
        panel.beginSheetModal(for: ownerWindow) { response in
            guard response == .OK, let file = panel.url else { return }
            Task { @MainActor in
                do {
                    let key = try await library.addAsync(file: file)
                    keyID = key.id
                    error = nil
                } catch is CancellationError {
                } catch { self.error = error.localizedDescription }
            }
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
        menu?.addItem(NSMenuItem(title: "Import Key…", action: nil, keyEquivalent: ""))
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
    static let rowSpacing: CGFloat = 9
    static let columnSpacing: CGFloat = 14
    static let groupInset: CGFloat = 10
    static let cornerRadius: CGFloat = 8
    static let previewHeight: CGFloat = 300
    static let portWidth: CGFloat = 76
    static let labelWidth: CGFloat = 110
}

extension View {
    func settingsGroup(padding: CGFloat = SettingsStyle.groupInset) -> some View {
        let shape = RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius)
        return frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(Color.primary.opacity(0.035), in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5).allowsHitTesting(false))
    }
}

struct SettingsSection<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.rowSpacing) { content }
            .settingsGroup()
    }
}

extension View {
    func settingsList() -> some View {
        listStyle(.inset)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentListScroller()
            .scrollContentBackground(.hidden)
            .settingsGroup(padding: 4)
    }
}

struct SettingsSwitch: View {
    let title: String
    @Binding var isOn: Bool
    let hint: String?

    init(_ title: String, isOn: Binding<Bool>, hint: String? = nil) {
        self.title = title
        self._isOn = isOn
        self.hint = hint
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let hint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }.dialogTabStop()
        .toggleStyle(.switch)
    }
}

struct SettingsFieldLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).foregroundStyle(.secondary)
            .frame(width: SettingsStyle.labelWidth, alignment: .leading)
    }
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
    let model: AppModel
    let library: SSHKeyLibrary
    @ViewState private var selectedTab: Tab = .general
    @FocusState private var focusedTab: Tab?
    @ViewState private var firstControl: DialogTabStops.Stop?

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
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                        focusedTab = tab
                    } label: {
                        Label(tab.rawValue, systemImage: tab.icon)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(isSelected ? Color.accentColor.opacity(0.2) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }.dialogTabStop($focusedTab, equals: tab)
                    .transformPreference(DialogTabStops.self) { stops in
                        if !isSelected { stops.removeAll() }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }.frame(width: 170)
            .focusEffectDisabled()
            .onChange(of: focusedTab) {
                if let focusedTab { selectedTab = focusedTab }
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                let tabs = Tab.allCases
                guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                      let index = tabs.firstIndex(of: focusedTab ?? selectedTab) else { return .ignored }
                let next = index + (key.key == .upArrow ? -1 : 1)
                if tabs.indices.contains(next) { focusedTab = tabs[next] }
                return .handled
            }
            .onKeyPress(keys: [.rightArrow]) { key in
                guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                      let firstControl else { return .ignored }
                firstControl.focus()
                return .handled
            }
            Divider()
            settingsPage.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onPreferenceChange(DialogTabStops.self) { firstControl = $0.first }
                .onKeyPress(keys: [.leftArrow]) { key in
                    guard key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                       NSMaxRange(editor.selectedRange()) > 0 { return .ignored }
                    focusedTab = selectedTab
                    return .handled
                }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(SettingsStyle.pageInset)
        .controlSize(.regular)
        .overlay(alignment: .bottom) { OperationStatusView(model: model) }
        .dialogTabOrder()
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
    let model: AppModel
    @AppStorage("checkUpdatesOnLaunch") private var checkUpdatesOnLaunch = true
    @AppStorage("autoReconnect") private var autoReconnect = false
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
        }.dialogTabStop()
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, minHeight: managerTextSize + 6, alignment: .leading)
        .help(profile.displayEndpoint())
    }

    private var startupList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Startup order").font(.subheadline.weight(.semibold))
                Spacer()
                Button(action: chooseStartupSessions) { Label("Add…", systemImage: "plus") }.dialogTabStop()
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
                        Button { moveStartupSession(id, by: -1) } label: { Image(systemName: "arrow.up") }.dialogTabStop()
                            .accessibilityLabel("Move up").help("Move up")
                            .disabled(id == model.startupSessionIDs.first)
                        Button { moveStartupSession(id, by: 1) } label: { Image(systemName: "arrow.down") }.dialogTabStop()
                            .accessibilityLabel("Move down").help("Move down")
                            .disabled(id == model.startupSessionIDs.last)
                        Button { model.startupSessionIDs.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }.dialogTabStop()
                            .accessibilityLabel("Remove from startup").help("Remove from startup")
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                }
            }
        }
        .settingsGroup(padding: 0)
        .disabled(model.readOnly)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                SettingsPageTitle("General")
                SettingsSection {
                    SettingsSwitch("Check for updates at startup", isOn: $checkUpdatesOnLaunch,
                                   hint: "Checks GitHub Releases. Updates are installed manually.")
                    Divider()
                    SettingsSwitch("Auto reconnect", isOn: $autoReconnect,
                                   hint: "Retry interrupted SSH connections once when the network is available.")
                }
                Text("On launch").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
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
                        }.dialogTabStop().labelsHidden()
                    }
                }
                .settingsGroup()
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
                TextField("Search sessions or folders", text: $startupQuery).dialogTabStop()
                SavedSessionPickerTree(model: model, search: startupQuery, row: startupSelectionRow)
                HStack {
                    Spacer()
                    Button("Cancel") { choosingStartup = false }.dialogTabStop().keyboardShortcut(.cancelAction)
                    Button("Done") {
                        let available = Set(model.profiles.map(\.id))
                        model.startupSessionIDs = pendingStartupIDs.filter { available.contains($0) }
                        if !model.startupSessionIDs.isEmpty { model.startupAction = "session" }
                        choosingStartup = false
                    }.dialogTabStop()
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
    @AppStorage("terminalCopyOnSelect") private var copyOnSelect = false
    @AppStorage("terminalPasteOnRightClick") private var pasteOnRightClick = false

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
                VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                    Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                        GridRow {
                            Text("Font").foregroundStyle(.secondary)
                            Picker("Font", selection: fontSelection) {
                                Text("System Monospaced").tag("")
                                ForEach(fonts, id: \.name) { option in
                                    Text(option.family).tag(option.name)
                                }
                            }.dialogTabStop().labelsHidden()
                        }
                        GridRow {
                            Text("Font size").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("Font size", value: boundedInteger($size, range: 9...30, fallback: 13),
                                          format: .number.grouping(.never)).dialogTabStop()
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 72)
                                Stepper("Font size", value: boundedInteger($size, range: 9...30, fallback: 13), in: 9...30).dialogTabStop()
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
                            }.dialogTabStop().labelsHidden()
                        }
                        GridRow {
                            Text("Scrollback").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("Scrollback", value: boundedInteger($scrollback, range: 1000...50000, fallback: 10000),
                                          format: .number.grouping(.never)).dialogTabStop()
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 100)
                                Text("lines").foregroundStyle(.secondary)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    terminalPreview
                }
                .settingsGroup()
                VStack(spacing: 4) {
                    SettingsSwitch("Copy on select", isOn: $copyOnSelect)
                        .help("Copy selected terminal text to the clipboard when you release the mouse.")
                    Divider()
                    SettingsSwitch("Paste on right-click", isOn: $pasteOnRightClick)
                        .help("Right-click to paste unless the terminal app handles the mouse.")
                    Divider()
                    SettingsSwitch("Confirm multi-line paste", isOn: $confirmPaste)
                        .help("Pasting control characters such as Esc or Ctrl+C always requires confirmation.")
                    Divider()
                    SettingsSwitch("Use Option as Alt", isOn: $meta,
                                   hint: "Sends Alt/Meta shortcuts to the shell. Turn off to type macOS Option characters.")
                }
                .settingsGroup()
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
    let model: AppModel
    let library: SSHKeyLibrary
    @ViewState private var selected: UUID?
    @ViewState private var error: String?
    @ViewState private var importJob: Task<Void, Never>?
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            HStack {
                SettingsPageTitle("SSH Keys"); Spacer()
                Button("Import Key…") { ModalPresentation.schedule { add() } }.dialogTabStop()
            }.disabled(library.busy)
            if library.busy {
                HStack {
                    ProgressView("Inspecting SSH key…").controlSize(.small)
                    Button("Cancel") { importJob?.cancel() }.dialogTabStop()
                }
            }
            Table(keyRows, selection: $selected) {
                TableColumn("Name") { row in
                    Text(row.key.name).lineLimit(1).truncationMode(.middle)
                }
                TableColumn("Type") { row in
                    Text(row.info?.type ?? "—")
                }.width(94)
                TableColumn("Passphrase") { row in
                    status(row)
                }.width(118)
            }.dialogTabStop()
            .contextMenu(forSelectionType: UUID.self) { ids in
                if ids.count == 1, let key = library.keys.first(where: { ids.contains($0.id) }) {
                    actions(key)
                }
            }
            .persistentListScroller()
            .frame(minHeight: 105)
            .settingsGroup(padding: 4)
            .overlay {
                if library.keys.isEmpty { Text("No SSH keys").foregroundStyle(.secondary) }
            }
            .task(id: library.keys.map(\.id)) {
                let records = library.keys
                details = details.filter { id, _ in records.contains { $0.id == id } }
                failedInspections.removeAll()
                for record in records where record.available {
                    let file = library.fileURL(for: record)
                    let info = await Task.detached(priority: .utility) { try? SSHKeyLibrary.inspect(file) }.value
                    guard !Task.isCancelled else { return }
                    if info == nil { failedInspections.insert(record.id) }
                    details[record.id] = info
                }
            }
            if let key = library.keys.first(where: { $0.id == selected }) {
                keyDetails(key)
            }
            Text("Passphrase changes and removal apply only to the copy in muty.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = error ?? library.loadError { IssueLabel(error).font(.caption).textSelection(.enabled) }
        }
        .padding(SettingsStyle.pageInset)
        .onDisappear { importJob?.cancel() }
    }

    @ViewState private var details: [UUID: SSHKeyLibrary.Details] = [:]

    @ViewState private var failedInspections: Set<UUID> = []

    private struct KeyRow: Identifiable {
        let key: SSHKeyRecord
        let info: SSHKeyLibrary.Details?
        let failed: Bool
        var id: UUID { key.id }
    }

    // Include inspection results in the table input even when no row is selected.
    private var keyRows: [KeyRow] {
        library.keys.map { KeyRow(key: $0, info: details[$0.id], failed: failedInspections.contains($0.id)) }
    }

    @ViewBuilder private func status(_ row: KeyRow) -> some View {
        if row.key.pendingDeletion == true { Text("Retry removal").foregroundStyle(.secondary) }
        else if !row.key.imported { Text("Unavailable").foregroundStyle(.secondary) }
        else if let info = row.info {
            if row.key.passphraseID != nil { Label("Saved", systemImage: "lock.fill") }
            else if info.protected { Label("Protected", systemImage: "lock") }
            else { Text("None").foregroundStyle(.secondary) }
        } else { Text(row.failed ? "Unavailable" : "Checking…").foregroundStyle(.secondary) }
    }

    private func keyDetails(_ key: SSHKeyRecord) -> some View {
        let info = details[key.id]
        let path = key.imported ? library.fileURL(for: key).path : key.path
        let sessions = model.profiles.filter { $0.authentication.supportsKey && $0.keyID == key.id }
            .map(\.name).sorted().joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Fingerprint").foregroundStyle(.secondary)
                    if let fingerprint = info?.fingerprint {
                        Text(fingerprint).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(fingerprint).textSelection(.enabled)
                    } else if info?.protected == true {
                        Button("Unlock to View…") { unlock(key, save: false) }.dialogTabStop().disabled(library.busy)
                    } else { Text(failedInspections.contains(key.id) || !key.available ? "Unavailable" : "Checking…") }
                    keyIcon("Copy Fingerprint", "doc.on.doc") { copyValue(key, publicKey: false) }
                        .disabled(info == nil || library.busy || key.pendingDeletion == true)
                }
                GridRow {
                    Text("Location").foregroundStyle(.secondary)
                    Text(path).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                    keyIcon("Show in Finder", "folder") { showInFinder(key) }
                        .disabled(!key.available)
                }
                GridRow {
                    Text("Used by").foregroundStyle(.secondary)
                    Text(sessions.isEmpty ? "No sessions" : sessions).lineLimit(2).help(sessions).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }.font(.callout)
            Divider()
            HStack(spacing: 6) {
                if key.pendingDeletion != true {
                    Button("Copy Public Key") { copyValue(key, publicKey: true) }.dialogTabStop().disabled(info == nil)
                    Button("Export…") { exportKey(key) }.dialogTabStop().disabled(info == nil)
                    if let info, !info.protected, key.passphraseID == nil {
                        Button("Set Passphrase…") { editProtection(key, info: info, remove: false) }.dialogTabStop()
                    } else if key.available && (info != nil || key.passphraseID != nil) {
                        Menu("Passphrase") { protectionActions(key) }.dialogTabStop().fixedSize()
                    }
                    Spacer()
                    keyIcon("Rename…", "pencil") { beginRename(key) }
                    keyIcon("Remove…", "trash") { remove(key) }
                } else {
                    Button("Retry Removal…", role: .destructive) { remove(key) }.dialogTabStop()
                }
            }.controlSize(.small).disabled(library.busy)
        }
        .settingsGroup()
    }

    private func keyIcon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol) }.dialogTabStop()
            .labelStyle(.iconOnly).buttonStyle(PanelIconStyle()).help(title)
    }

    private func showInFinder(_ key: SSHKeyRecord) {
        NSWorkspace.shared.activateFileViewerSelecting([library.fileURL(for: key)])
    }

    private func beginRename(_ key: SSHKeyRecord) {
        ModalPresentation.schedule {
            if let name = ConfirmationPanel.prompt(title: "Rename SSH Key", placeholder: "Key name", value: key.name, action: "Rename") {
                perform { try library.rename(key, to: name) }
            }
        }
    }

    @ViewBuilder private func passphraseAction(_ key: SSHKeyRecord) -> some View {
        if key.passphraseID != nil {
            Button("Forget Passphrase…") {
                guard model.confirm("Forget Passphrase?", text: "Remove the saved passphrase for “\(key.name)” from the vault? The key file will not change.", action: "Forget") else { return }
                perform { try library.forgetPassphrase(for: key.id) }
            }
        } else if details[key.id]?.protected == true {
            Button("Save Passphrase…") { unlock(key, save: true) }
        }
    }

    @ViewBuilder private func protectionActions(_ key: SSHKeyRecord) -> some View {
        passphraseAction(key).disabled(library.busy)
        if let info = details[key.id] {
            Button(info.protected ? "Change Passphrase…" : "Set Passphrase…") {
                scheduleProtectionEdit(key, info: info, remove: false)
            }.disabled(library.busy)
            if info.protected {
                Button("Remove Passphrase…", role: .destructive) {
                    scheduleProtectionEdit(key, info: info, remove: true)
                }.disabled(library.busy)
            }
        }
    }

    @ViewBuilder private func actions(_ key: SSHKeyRecord) -> some View {
        if key.pendingDeletion != true {
            Button("Copy Public Key") { copyValue(key, publicKey: true) }.disabled(details[key.id] == nil || library.busy)
            Button("Copy Fingerprint") { copyValue(key, publicKey: false) }.disabled(details[key.id] == nil || library.busy)
            Button("Export Key Pair…") { exportKey(key) }.disabled(details[key.id] == nil || library.busy)
            Button("Show in Finder") { showInFinder(key) }.disabled(!key.available)
            Divider()
            if key.available && (details[key.id] != nil || key.passphraseID != nil) {
                protectionActions(key)
                Divider()
            }
            Button("Rename…") { beginRename(key) }.disabled(library.busy)
        }
        Button("Remove…", role: .destructive) { remove(key) }.disabled(library.busy)
    }

    private func scheduleProtectionEdit(_ key: SSHKeyRecord, info: SSHKeyLibrary.Details, remove: Bool) {
        // Resolve the modal parent after AppKit has finished tracking the menu.
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated {
                guard NSApp.modalWindow is ModalSettingsWindow, !library.busy,
                      library.keys.contains(key), key.pendingDeletion != true else { return }
                editProtection(key, info: info, remove: remove)
            }
        }
    }

    private func editProtection(_ key: SSHKeyRecord, info: SSHKeyLibrary.Details, remove: Bool) {
        error = nil
        let panel = KeyPassphrasePanel(key: key, path: library.fileURL(for: key).path,
                                       protected: info.protected, remove: remove)
        guard let (oldSecret, newSecret) = panel.prompt() else { return }
        importJob = Task {
            do {
                let result = try await library.changeProtection(of: key, expected: info, current: oldSecret, new: newSecret)
                details[key.id] = result
                error = nil
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    private func copyValue(_ key: SSHKeyRecord, publicKey: Bool) {
        let value = publicKey ? details[key.id]?.publicKey : details[key.id]?.fingerprint
        if let value { copy(value) }
        else { unlock(key, save: false, copyPublicKey: publicKey) }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func unlock(_ key: SSHKeyRecord, save: Bool, copyPublicKey: Bool? = nil) {
        error = nil
        importJob = Task {
            do {
                let info = try await library.unlockDetails(for: key, saveSecret: save)
                details[key.id] = info
                if let copyPublicKey, let value = copyPublicKey ? info.publicKey : info.fingerprint { copy(value) }
                error = nil
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    private func perform(_ body: () throws -> Void) {
        do { try body(); error = nil } catch { self.error = error.localizedDescription }
    }
    private func exportKey(_ key: SSHKeyRecord) {
        ModalPresentation.schedule {
            guard let settings = NSApp.modalWindow as? ModalSettingsWindow,
                  settings.attachedSheet == nil, !library.busy, library.keys.contains(key) else { return }
            let panel = NSSavePanel()
            panel.title = "Export SSH Key Pair"
            panel.nameFieldStringValue = (key.name as NSString).lastPathComponent
            panel.message = "Choose a name for the private key. The public key will be saved alongside it with .pub appended."
            panel.animationBehavior = .none
            panel.beginSheetModal(for: settings) { response in
                guard response == .OK, let url = panel.url else { return }
                error = nil
                importJob = Task {
                    do {
                        try await library.exportPair(key, to: url) { file in
                            model.confirm("Replace “\(file.lastPathComponent)”?",
                                          text: "A public key already exists at \(file.path).",
                                          action: "Replace")
                        }
                    } catch is CancellationError {
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func add() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.animationBehavior = .none
        let response = ModalPresentation.restoringFocus { panel.runModal() }
        guard response == .OK, let file = panel.url else { return }
        importJob = Task {
            do {
                selected = try await library.addAsync(file: file).id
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
            let response = ConfirmationPanel(title: "Remove Key?", text: notice,
                                             buttons: ["Remove and Use Password", "Cancel", "Remove Key Only"],
                                             cancelIndex: 1).run()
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
