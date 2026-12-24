import SwiftUI
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var terminationPending = false
    @objc private func menuTrackingChanged(_ note: Notification) {
        guard let menu = note.object as? NSMenu else { return }
        if note.name == NSMenu.didBeginTrackingNotification {
            ModalPresentation.trackingMenu = menu
        } else if ModalPresentation.trackingMenu === menu {
            ModalPresentation.trackingMenu = nil
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(menuTrackingChanged(_:)), name: name, object: nil)
        }
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url), icon.isValid {
            NSApplication.shared.applicationIconImage = icon
        }
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            guard let menu = NSApp.mainMenu,
                  let imports = menu.items.first(where: { $0.title == "Import & Backup" }),
                  let windows = menu.items.first(where: { $0.submenu === NSApp.windowsMenu }),
                  imports !== windows else { return }
            menu.removeItem(imports)
            menu.insertItem(imports, at: menu.index(of: windows) + 1)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let main = sender.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "muty" }) {
            main.makeKeyAndOrderFront(nil)
        }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        // Finish our nested modal loop before confirmation or asynchronous shutdown.
        if let window = sender.modalWindow as? ModalSettingsWindow {
            window.close()
            RunLoop.main.perform(inModes: [.default]) { sender.terminate(nil) }
            return .terminateCancel
        }
        guard RemoteTextEditor.allowTermination() else { return .terminateCancel }
        if let model {
            let activeSessions = model.tabs.contains(where: \.running)
            let activeFiles = model.tabs.contains(where: \.hasActiveFilesOperation)
            var notices: [String] = []
            if activeSessions { notices.append("All active sessions will be closed.") }
            if activeFiles { notices.append("Active file operations will be cancelled.") }
            if !notices.isEmpty {
                guard model.confirm("Quit muty?", text: notices.joined(separator: " "), action: "Quit") else { return .terminateCancel }
            }
        }
        guard let model else { return .terminateNow }
        terminationPending = true
        model.shutdown { [self] errors in
            var shouldQuit = true
            if !errors.isEmpty {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Some operations could not finish"
                alert.informativeText = "Sessions have been disconnected. Review these errors before quitting.\n\n" + errors.joined(separator: "\n\n")
                alert.addButton(withTitle: "Return to App")
                alert.addButton(withTitle: "Quit Anyway")
                shouldQuit = alert.runWithoutAnimation() == .alertSecondButtonReturn
            }
            terminationPending = false
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }
}

@main
struct MutyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ViewState private var model = AppModel()
    @ViewState private var updateChecker = UpdateChecker()
    @Bindable private var highlights = OutputHighlightStore.shared
    @ViewState private var showingSettings = false
    @AppStorage("showButtonBar") private var showButtonBar = false
    @AppStorage("showStatusBar") private var showStatusBar = true
    @AppStorage("terminalFontSize") private var fontSize = 13.0

    var body: some Scene {
        Window("muty", id: "main") {
            ContentView(model: model, showingSettings: showingSettings)
            .background(WindowTitleHider().frame(width: 0, height: 0))
            .onAppear { delegate.model = model; model.openStartupSession(); updateChecker.checkOnStartup() }
        }
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width: 1150, height: 740)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About muty") {
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .applicationVersion: Bundle.main.mutyReleaseVersion ?? "",
                        .version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
                    ])
                }
            }
            CommandGroup(after: .appInfo) {
                Button(updateChecker.checking ? "Checking for Updates…" : "Check for Updates…") {
                    updateChecker.check()
                }.disabled(updateChecker.checking)
            }
            CommandGroup(replacing: .appSettings) {}
            CommandGroup(replacing: .systemServices) {}
            CommandGroup(replacing: .newItem) {
                Button("Quick Connect…") { model.requestQuickConnect() }
                    .keyboardShortcut("k")
                Button("New Session") { model.editing = ProfileDraft() }
                    .keyboardShortcut("n").disabled(model.readOnly)
                Button("Connect Local Shell") {
                    var profile = SessionProfile()
                    profile.connectionType = .localShell; profile.name = "Local Shell"
                    model.connect(profile, temporary: true)
                }.keyboardShortcut("l", modifiers: .command)
                Button("New Files Tab") { model.openLocalFiles() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Divider()
                Button("Settings…") { openSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .saveItem) {
                Button(showingSettings ? "Close Settings" : "Close Tab") {
                    if showingSettings { (NSApp.modalWindow as? ModalSettingsWindow)?.performClose(nil) }
                    else if mainWindowIsKey, let tab = model.selectedConnection { model.close(tab) }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(!showingSettings && model.selectedConnection == nil)
            }
            CommandMenu("Import & Backup") {
                Button("Back Up…") { model.beginFullBackupExport() }.disabled(model.readOnly)
                Button("Restore Backup…") { model.chooseConfigurationImport(restoringBackup: true) }.disabled(model.readOnly)
                Divider()
                Button("Import SecureCRT XML…") { model.chooseSecureCRTImport() }.disabled(model.readOnly)
                Button("Import MobaXterm Sessions…") { model.chooseMobaXtermImport() }.disabled(model.readOnly)
            }
            CommandGroup(replacing: .textEditing) {
                Button("Find Saved Session…") {
                    guard mainWindowIsKey, let field = model.savedSessionSearchField,
                          field.window === NSApp.keyWindow else { return }
                    field.selectText(nil)
                }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(showingSettings)
                if model.selectedConnection?.showingSFTP != true {
                    Button("Find…") {
                        if mainWindowIsKey { model.requestFind() }
                    }.keyboardShortcut("f").disabled(showingSettings || model.selectedConnection == nil)
                }
            }
            CommandGroup(after: .toolbar) {
                if let connection = model.selectedConnection, connection.showingSFTP,
                   let browser = connection.fileBrowser {
                    @Bindable var browser = browser
                    Button("Filter Names…") {
                        if mainWindowIsKey { browser.focusFilter() }
                    }.keyboardShortcut("f").disabled(showingSettings)
                    Toggle("Show Hidden Files", isOn: $browser.showHidden)
                        .keyboardShortcut(".", modifiers: [.command, .shift])
                        .disabled(showingSettings)
                    if browser.localOnly {
                        Divider()
                        Button("Swap Panes") {
                            if canUsePaneCommands { browser.swapPanes() }
                        }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                        .disabled(showingSettings || !browser.canArrangePanes)
                        Button("Equalize Panes") {
                            if canUsePaneCommands { browser.equalizePanes() }
                        }
                        .keyboardShortcut("e", modifiers: [.command, .shift])
                        .disabled(showingSettings || !browser.canEqualizePanes)
                    }
                    Divider()
                }
                Toggle("Highlight Output", isOn: $highlights.enabled)
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Divider()
                Toggle("Button Bar", isOn: $showButtonBar)
                Toggle("Status Bar", isOn: $showStatusBar)
                Divider()
                Button("Increase Terminal Font Size") { resizeFont(1) }.keyboardShortcut("=", modifiers: .command)
                Button("Decrease Terminal Font Size") { resizeFont(-1) }.keyboardShortcut("-", modifiers: .command)
                Button("Reset Terminal Font Size") { fontSize = 13 }.keyboardShortcut("0", modifiers: .command)
            }
            CommandGroup(before: .windowSize) {
                if model.tabs.count <= 1 {
                    Button("Split Left / Right") { model.split("right") }.disabled(model.tabs.isEmpty)
                    Button("Split Top / Bottom") { model.split("bottom") }.disabled(model.tabs.isEmpty)
                } else {
                    Menu("Split Left / Right") {
                        if model.splitMode == "none" { Button("Empty Pane") { model.split("right") } }
                        ForEach(model.tabs.filter { $0.id != model.selectedTab }) { tab in
                            Button(model.tabTitle(tab)) { model.split("right", secondary: tab.id) }
                        }
                    }.disabled(model.tabs.count < 2)
                    Menu("Split Top / Bottom") {
                        if model.splitMode == "none" { Button("Empty Pane") { model.split("bottom") } }
                        ForEach(model.tabs.filter { $0.id != model.selectedTab }) { tab in
                            Button(model.tabTitle(tab)) { model.split("bottom", secondary: tab.id) }
                        }
                    }.disabled(model.tabs.count < 2)
                }
                Button("Single Pane") { model.split("none") }.disabled(model.splitMode == "none")
                Divider()
                Button("Focus Previous Pane") { focusPane(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                    .disabled(showingSettings || model.splitGroups.count < 2)
                Button("Focus Next Pane") { focusPane(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                    .disabled(showingSettings || model.splitGroups.count < 2)
                Divider()
                Button("Next Tab") { cycle(1) }.keyboardShortcut(.tab, modifiers: .control)
                Button("Previous Tab") { cycle(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                ForEach(1...9, id: \.self) { number in
                    Button("Select Tab \(number)") {
                        if model.tabs.indices.contains(number - 1) { model.selectTab(model.tabs[number - 1].id) }
                    }.keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                        .disabled(model.tabs.count < number)
                }
                Divider()
            }
        }
    }
    private func openSettings() {
        let candidates = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 } + NSApp.orderedWindows
        guard !showingSettings, NSApp.modalWindow == nil,
              let main = candidates.first(where: { $0.identifier?.rawValue == "main" || $0.title == "muty" }),
              main.attachedSheet == nil else { return }
        let visible = main.screen.map { main.frame.intersection($0.visibleFrame) } ?? main.frame
        let parent = visible.isEmpty ? main.frame : visible
        let size = NSSize(width: min(820, max(760, parent.width - 48)),
                          height: min(460, max(440, parent.height - 80)))
        let window = ModalSettingsWindow(contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Settings"
        window.animationBehavior = .none
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AppSettingsView(model: model, library: model.keyLibrary))
        window.contentMinSize = NSSize(width: 760, height: 440)
        window.setFrameAutosaveName("muty.modalSettings")
        window.setContentSize(size)
        showingSettings = true
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        let frame = window.frame
        window.setFrameOrigin(NSPoint(x: parent.midX - frame.width / 2,
                                      y: parent.midY - frame.height / 2))
        window.alphaValue = 1
        NSApp.runModal(for: window)
        window.orderOut(nil)
        showingSettings = false
        main.makeKeyAndOrderFront(nil)
    }

    private var canUsePaneCommands: Bool {
        mainWindowIsKey && (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable != true
    }

    private var mainWindowIsKey: Bool {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return false }
        return window.identifier?.rawValue == "main" || window.title == "muty"
    }
    private func resizeFont(_ delta: Double) {
        fontSize = min(30, max(9, (fontSize.isFinite ? fontSize : 13) + delta))
    }
    private func focusPane(_ direction: Int) {
        let count = model.splitGroups.count
        guard mainWindowIsKey, count > 1, NSApp.keyWindow?.makeFirstResponder(nil) == true else { return }
        model.focusGroup((model.activeSplitIndex + direction + count) % count)
        if let connection = model.selectedConnection, connection.showingSFTP {
            connection.fileBrowser?.focusActivePane()
        }
    }

    private func cycle(_ direction: Int) {
        model.cycleTab(direction)
    }
}

private struct WindowTitleHider: NSViewRepresentable {
    final class TitleView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titleVisibility = .hidden
            window?.animationBehavior = .none
        }
    }
    func makeNSView(context: Context) -> TitleView { TitleView() }
    func updateNSView(_ view: TitleView, context: Context) { view.window?.titleVisibility = .hidden }
}
