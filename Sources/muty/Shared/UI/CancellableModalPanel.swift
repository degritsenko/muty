import AppKit
import SwiftUI

extension View {
    func sheetWithoutAnimation<Sheet: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Sheet) -> some View {
        sheet(isPresented: isPresented, content: content)
            .withoutPresentationAnimation(when: isPresented.wrappedValue)
    }

    func sheetWithoutAnimation<Item: Identifiable, Sheet: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Sheet) -> some View {
        sheet(item: item, content: content)
            .withoutPresentationAnimation(when: item.wrappedValue?.id)
    }

    func withoutPresentationAnimation(when state: some Equatable) -> some View {
        transaction(value: state) {
            $0.animation = nil
            $0.disablesAnimations = true
        }
    }
}

@MainActor enum ModalPresentation {
    static weak var trackingMenu: NSMenu?

    // Let SwiftUI complete the originating action, including inside Settings.
    static func schedule(_ action: @escaping @MainActor () -> Void) {
        let parent = NSApp.modalWindow
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated {
                guard NSApp.modalWindow === parent else { return }
                action()
            }
        }
    }

    static func restoringFocus<T>(_ action: () -> T) -> T {
        // Cancel only when a dialog is actually about to enter its modal loop.
        trackingMenu?.cancelTrackingWithoutAnimation()
        let parent = NSApp.modalWindow ?? NSApp.keyWindow
        defer {
            if let parent, parent.isVisible, parent.attachedSheet == nil,
               NSApp.modalWindow == nil || NSApp.modalWindow === parent {
                parent.makeKeyAndOrderFront(nil)
            }
        }
        return action()
    }

    static func stop(_ window: NSWindow, with response: NSApplication.ModalResponse) {
        // A disconnect may cancel a parent while another prompt is in front.
        guard NSApp.modalWindow === window else {
            guard window.isVisible, NSApp.modalWindow != nil else { return }
            let retry = Timer(timeInterval: 0.1, repeats: false) { [weak window] _ in
                MainActor.assumeIsolated {
                    if let window { stop(window, with: response) }
                }
            }
            RunLoop.main.add(retry, forMode: .modalPanel)
            return
        }
        NSApp.stopModal(withCode: response)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: true)
        }
    }
}

extension NSAlert {
    @MainActor @discardableResult
    func runWithoutAnimation() -> NSApplication.ModalResponse {
        window.animationBehavior = .none
        return ModalPresentation.restoringFocus { runModal() }
    }
}

@MainActor final class ModalButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled }
}

@MainActor class CancellableModalPanel: NSPanel, NSWindowDelegate {
    private var finished = false
    init(title: String, width: CGFloat, height: CGFloat) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        animationBehavior = .none
        self.title = title; isReleasedWhenClosed = false; delegate = self
    }
    @discardableResult func run() -> NSApplication.ModalResponse {
        guard !finished else { return .cancel }
        return ModalPresentation.restoringFocus {
            positionForPresentation()
            let result = NSApp.runModal(for: self)
            orderOut(nil)
            close()
            return result
        }
    }
    func positionForPresentation() {
        center()
    }
    private var tabStops: [NSView] = []

    func setTabOrder(_ views: [NSView]) {
        tabStops = views.flatMap { view -> [NSView] in
            if let field = view as? PasswordInput { return [field, field.revealButton] }
            return [view]
        }
    }

    override func sendEvent(_ event: NSEvent) {
        guard !tabStops.isEmpty, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            return super.sendEvent(event)
        }
        if event.keyCode == 49, !event.isARepeat, let button = firstResponder as? NSButton,
           tabStops.contains(button), button.isEnabled {
            button.performClick(nil)
            return
        }
        if event.keyCode == 48 {
            let stops = tabStops.filter { !$0.isHiddenOrHasHiddenAncestor && ($0 as? NSControl)?.isEnabled != false }
            let current = stops.firstIndex {
                $0 === firstResponder || ($0 as? PasswordInput)?.isEditing == true ||
                    ($0 as? NSTextField)?.currentEditor() != nil
            }
            let step = event.modifierFlags.contains(.shift) ? -1 : 1
            var index = current ?? (step == 1 ? -1 : 0)
            for _ in stops.indices {
                index = (index + step + stops.count) % stops.count
                if makeFirstResponder(stops[index]) { return }
            }
        }
        super.sendEvent(event)
    }

    private var checking = false

    func verifyPassphrase(_ field: PasswordInput, file: URL, warning: NSTextField,
                          accepted: @escaping @MainActor () -> Void) {
        guard !checking else { return }
        let secret = field.stringValue
        checking = true
        warning.stringValue = "Checking passphrase…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid = !secret.isEmpty && SSHKeyLibrary.canImportPrivateKey(file, passphrase: secret)
            RunLoop.main.perform(inModes: [.modalPanel, .default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.finished else { return }
                    self.checking = false
                    guard field.stringValue.utf8.elementsEqual(secret.utf8) else {
                        warning.stringValue = ""
                        return
                    }
                    if valid { accepted() }
                    else {
                        warning.stringValue = "Incorrect passphrase. Try again."
                        field.stringValue = ""
                        self.makeFirstResponder(field)
                    }
                }
            }
        }
    }

    func finish(_ response: NSApplication.ModalResponse) {
        guard !finished else { return }
        finished = true
        ModalPresentation.stop(self, with: response)
    }
    @objc func cancel(_ sender: Any?) { finish(.cancel) }
    override func cancelOperation(_ sender: Any?) { finish(.cancel) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(.cancel); return false }
    func label(_ text: String, x: CGFloat = 20, y: CGFloat, width: CGFloat, height: CGFloat = 22) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.frame = NSRect(x: x, y: y, width: width, height: height)
        contentView?.addSubview(field)
        return field
    }
    @discardableResult func cancelButton(x: CGFloat, y: CGFloat = 16) -> NSButton {
        let button = ModalButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        button.bezelStyle = .rounded; button.keyEquivalent = "\u{1b}"
        button.frame = NSRect(x: x, y: y, width: 90, height: 28)
        contentView?.addSubview(button)
        return button
    }
}

@MainActor final class NativeVaultPanel: CancellableModalPanel, NSTextFieldDelegate {
    weak var positioningOwner: NSWindow?

    override func positionForPresentation() {
        center()
        orderFront(nil)
        center()
    }

    override func center() {
        guard let owner = positioningOwner, owner !== self else {
            super.center()
            return
        }
        var origin = NSPoint(x: owner.frame.midX - frame.width / 2,
                             y: owner.frame.midY - frame.height / 2)
        if let visible = owner.screen?.visibleFrame {
            origin.x = max(visible.minX, min(origin.x, visible.maxX - frame.width))
            origin.y = max(visible.minY, min(origin.y, visible.maxY - frame.height))
        }
        setFrameOrigin(origin)
    }

    private let vault: VaultStore
    private let mode: VaultAccessMode
    private let protected = ModalButton(checkboxWithTitle: "Use a master password", target: nil, action: nil)
    private let password = NSSecureTextField()
    private let confirmation = NSSecureTextField()
    private let visiblePassword = NSTextField()
    private let visibleConfirmation = NSTextField()
    private let reveal = ModalButton()
    private var showingPassword = false
    private let save = ModalButton()
    private var hint: NSTextField!
    private var error: NSTextField!
    init(vault: VaultStore, mode: VaultAccessMode) {
        self.vault = vault; self.mode = mode
        super.init(title: "Password Storage", width: 450, height: 300)
        let title = label(mode == .unlock ? "Unlock Password Storage" : mode == .setup ? "Set Up Password Storage" : "Change Master Password", y: 254, width: 410, height: 28)
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        protected.frame = NSRect(x: 20, y: 220, width: 410, height: 22)
        protected.state = .on; protected.target = self; protected.action = #selector(refresh(_:))
        contentView?.addSubview(protected)
        password.frame = NSRect(x: 20, y: 184, width: 410, height: 26)
        password.placeholderString = "Master password"; password.delegate = self
        (password.cell as? NSSecureTextFieldCell)?.allowedInputSourceLocales = nil
        (confirmation.cell as? NSSecureTextFieldCell)?.allowedInputSourceLocales = nil
        confirmation.frame = NSRect(x: 20, y: 150, width: 410, height: 26)
        confirmation.placeholderString = "Confirm master password"; confirmation.delegate = self
        contentView?.addSubview(password); contentView?.addSubview(confirmation)
        password.frame.size.width = 374
        confirmation.frame.size.width = 374
        visiblePassword.frame = password.frame
        visibleConfirmation.frame = confirmation.frame
        visiblePassword.placeholderString = password.placeholderString
        visibleConfirmation.placeholderString = confirmation.placeholderString
        visiblePassword.delegate = self; visibleConfirmation.delegate = self
        contentView?.addSubview(visiblePassword); contentView?.addSubview(visibleConfirmation)
        reveal.frame = NSRect(x: 398, y: 184, width: 32, height: 26)
        reveal.bezelStyle = .rounded
        reveal.target = self; reveal.action = #selector(togglePassword(_:))
        contentView?.addSubview(reveal)
        hint = label("", y: 100, width: 410, height: 38); hint.font = .systemFont(ofSize: 12); hint.textColor = .secondaryLabelColor
        error = label("", y: 48, width: 410, height: 44); error.font = .systemFont(ofSize: 12); error.textColor = .systemRed
        let cancel = cancelButton(x: 240)
        save.title = mode == .unlock ? "Unlock" : "Save"; save.bezelStyle = .rounded
        save.target = self; save.action = #selector(submit(_:)); save.keyEquivalent = "\r"
        save.frame = NSRect(x: 340, y: 16, width: 90, height: 28)
        contentView?.addSubview(save)
        setTabOrder([protected, password, visiblePassword, reveal, confirmation, visibleConfirmation, cancel, save])
        initialFirstResponder = password
        refresh(nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func clearSecrets() {
        password.stringValue = ""; confirmation.stringValue = ""
        visiblePassword.stringValue = ""; visibleConfirmation.stringValue = ""
    }
    func controlTextDidChange(_ obj: Notification) {
        if showingPassword {
            password.stringValue = visiblePassword.stringValue
            confirmation.stringValue = visibleConfirmation.stringValue
        } else {
            visiblePassword.stringValue = password.stringValue
            visibleConfirmation.stringValue = confirmation.stringValue
        }
        refresh(nil)
    }
    @objc private func togglePassword(_ sender: Any?) {
        let editingConfirmation = currentEventFieldIsConfirmation()
        showingPassword.toggle()
        refresh(nil)
        makeFirstResponder(editingConfirmation ? (showingPassword ? visibleConfirmation : confirmation) :
                           (showingPassword ? visiblePassword : password))
    }
    private func currentEventFieldIsConfirmation() -> Bool {
        firstResponder === confirmation.currentEditor() || firstResponder === visibleConfirmation.currentEditor()
    }
    @objc private func refresh(_ sender: Any?) {
        let usesMaster = mode == .unlock || protected.state == .on
        protected.isHidden = mode == .unlock
        password.isHidden = !usesMaster || showingPassword
        confirmation.isHidden = mode == .unlock || !usesMaster || showingPassword
        visiblePassword.isHidden = !usesMaster || !showingPassword
        visibleConfirmation.isHidden = mode == .unlock || !usesMaster || !showingPassword
        reveal.isHidden = !usesMaster
        reveal.image = NSImage(systemSymbolName: showingPassword ? "eye.slash" : "eye", accessibilityDescription: showingPassword ? "Hide password" : "Show password")
        reveal.toolTip = showingPassword ? "Hide password" : "Show password"
        hint.frame = NSRect(x: 20, y: usesMaster ? 100 : 152, width: 410, height: usesMaster ? 38 : 55)
        hint.stringValue = usesMaster ? "Unlock once per app launch. A forgotten master password cannot be recovered." : "Without a master password, the key is stored with the vault. Anyone who copies the vault can recover its passwords."
        hint.textColor = usesMaster ? .secondaryLabelColor : .systemOrange
        save.isEnabled = !usesMaster || (!password.stringValue.isEmpty && password.stringValue.utf8.count <= 1024 &&
            (mode == .unlock || password.stringValue.utf8.elementsEqual(confirmation.stringValue.utf8)))
    }
    @objc private func submit(_ sender: Any?) {
        guard save.isEnabled else { return }
        if mode != .unlock && protected.state == .off {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = mode == .change ? "Disable Master Password?" : "Save Without a Master Password?"
            alert.informativeText = hint.stringValue
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: mode == .change ? "Disable" : "Save Without Master Password")
            guard alert.runWithoutAnimation() == .alertSecondButtonReturn else { return }
        }
        do {
            switch mode {
            case .setup: try vault.initialize(masterPassword: protected.state == .on ? password.stringValue : nil)
            case .unlock: try vault.unlock(masterPassword: password.stringValue)
            case .change: try vault.changeProtection(masterPassword: protected.state == .on ? password.stringValue : nil)
            }
            clearSecrets(); finish(.OK)
        } catch { self.error.stringValue = error.localizedDescription }
    }
}

@MainActor final class NativeSSHPasswordPanel: CancellableModalPanel {
    var validationFile: URL?
    private var promptLabel: NSTextField!
    private let password = PasswordInput(frame: .zero)
    private let remember: NSButton
    private let canSave: Bool
    private(set) var result: (String, Bool)?
    init(endpoint: String, prompt: String, canSave: Bool, replaceSaved: Bool, passwordRejected: Bool = false, passphrase: Bool = false) {
        self.canSave = canSave
        remember = ModalButton(checkboxWithTitle: passphrase ? "Save passphrase in vault" : "Save password in muty", target: nil, action: nil)
        let offset: CGFloat = passwordRejected ? 30 : 0
        super.init(title: passphrase ? "SSH Key Passphrase" : "SSH Authentication", width: 380, height: 190 + offset)
        let server = label(endpoint, y: 148 + offset, width: 340)
        server.font = .systemFont(ofSize: 13, weight: .semibold); server.lineBreakMode = .byTruncatingMiddle; server.toolTip = endpoint
        if passwordRejected {
            let warning = label("Authentication failed. Check your password and try again.", y: 148, width: 340, height: 28)
            warning.font = .systemFont(ofSize: 12); warning.textColor = .systemOrange
        }
        promptLabel = label(prompt, y: 119, width: 340)
        password.frame = NSRect(x: 20, y: 86, width: 340, height: 26)
        contentView?.addSubview(password)
        remember.frame = NSRect(x: 20, y: 52, width: 340, height: 24)
        remember.isHidden = !canSave; remember.state = canSave && replaceSaved ? .on : .off
        contentView?.addSubview(remember)
        let cancel = cancelButton(x: 170)
        let connect = ModalButton(title: passphrase ? "Verify" : "Connect", target: self, action: #selector(submit(_:)))
        connect.bezelStyle = .rounded; connect.keyEquivalent = "\r"
        connect.frame = NSRect(x: 270, y: 16, width: 90, height: 28)
        contentView?.addSubview(connect)
        setTabOrder([password, remember, cancel, connect])
        initialFirstResponder = password
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func submit(_ sender: Any?) {
        if let validationFile {
            promptLabel.textColor = .systemOrange
            verifyPassphrase(password, file: validationFile, warning: promptLabel) { [weak self] in self?.complete() }
        } else { complete() }
    }
    private func complete() {
        result = (password.stringValue, canSave && remember.state == .on)
        password.stringValue = ""
        finish(.OK)
    }
    func clearSecrets() { password.stringValue = "" }
}

@MainActor final class SessionPasswordPanel: CancellableModalPanel {
    private let password = PasswordInput(frame: .zero)
    private let confirmation = PasswordInput(frame: .zero)
    private let warning = NSTextField(wrappingLabelWithString: "")
    private let save: (String) throws -> Void
    private var passwordFields: [PasswordInput] { [password, confirmation] }

    init(profile: SessionProfile, save: @escaping (String) throws -> Void) {
        self.save = save
        super.init(title: "Change Password", width: 380, height: 246)
        let heading = label(profile.name, y: 207, width: 340)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let endpoint = label(profile.endpoint, y: 187, width: 340)
        for field in [heading, endpoint] {
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingMiddle
            field.toolTip = field.stringValue
        }
        let hint = label("Updates only the password saved in muty.", y: 166, width: 340)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        password.placeholderString = "New password"
        confirmation.placeholderString = "Confirm new password"
        for (index, field) in passwordFields.enumerated() {
            field.frame = NSRect(x: 20, y: 132 - CGFloat(index * 34), width: 340, height: 26)
            contentView?.addSubview(field)
        }
        warning.frame = NSRect(x: 20, y: 48, width: 340, height: 42)
        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemOrange
        contentView?.addSubview(warning)
        let cancel = cancelButton(x: 170)
        let submit = ModalButton(title: "Save", target: self, action: #selector(accept))
        submit.bezelStyle = .rounded
        submit.keyEquivalent = "\r"
        submit.frame = NSRect(x: 270, y: 16, width: 90, height: 28)
        contentView?.addSubview(submit)
        setTabOrder([password, confirmation, cancel, submit])
        initialFirstResponder = password
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @discardableResult override func run() -> NSApplication.ModalResponse {
        defer { passwordFields.forEach { $0.stringValue = "" } }
        return super.run()
    }

    @objc private func accept() {
        guard !password.stringValue.isEmpty else {
            warning.stringValue = "Enter a new password."
            makeFirstResponder(password)
            return
        }
        guard password.stringValue.utf8.elementsEqual(confirmation.stringValue.utf8) else {
            warning.stringValue = "Passwords do not match."
            makeFirstResponder(confirmation)
            return
        }
        do {
            try save(password.stringValue)
            finish(.OK)
        } catch { warning.stringValue = error.localizedDescription }
    }
}

@MainActor final class KeyPassphrasePanel: CancellableModalPanel {
    private let fields: [PasswordInput]
    private let file: URL
    private let remove: Bool
    private let warning = NSTextField(labelWithString: "")
    private let details = NSPopover()

    init(key: SSHKeyRecord, path: String, protected: Bool, remove: Bool) {
        self.remove = remove
        self.file = URL(fileURLWithPath: path)
        let action = remove ? "Remove" : protected ? "Change" : "Set"
        let prompts = (protected ? ["Current passphrase"] : []) +
            (remove ? [] : ["New passphrase", "Confirm new passphrase"])
        fields = prompts.map { prompt in
            let field = PasswordInput(frame: .zero)
            field.placeholderString = prompt
            return field
        }
        let top = CGFloat(74 + fields.count * 34)
        super.init(title: action + " Passphrase", width: 380, height: top + (remove ? 86 : 66))
        let heading = label(key.name, y: top + (remove ? 50 : 30), width: 340)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.maximumNumberOfLines = 1
        heading.lineBreakMode = .byTruncatingMiddle
        let location = label(key.imported ? "Changes only the copy in muty" : "Modifies original: " + path,
                             y: top + (remove ? 30 : 10), width: 340)
        location.maximumNumberOfLines = 1
        location.lineBreakMode = .byTruncatingMiddle
        location.font = .systemFont(ofSize: 11)
        location.textColor = key.imported ? .secondaryLabelColor : .systemOrange
        location.toolTip = path
        if remove {
            let notice = label("The key will be stored without encryption.", y: top + 10, width: 340)
            notice.font = .systemFont(ofSize: 12, weight: .medium)
            notice.textColor = .systemOrange
        }
        for (index, field) in fields.enumerated() {
            field.frame = NSRect(x: 20, y: top - CGFloat(index + 1) * 34, width: 340, height: 26)
            contentView?.addSubview(field)
        }
        warning.frame = NSRect(x: 20, y: 48, width: 340, height: 19)
        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemOrange
        contentView?.addSubview(warning)
        let help = ModalButton(title: "Details", target: self, action: #selector(showDetails(_:)))
        help.bezelStyle = .inline
        help.frame = NSRect(x: 16, y: 19, width: 62, height: 22)
        contentView?.addSubview(help)
        let cancel = cancelButton(x: 170)
        let submit = ModalButton(title: action, target: self, action: #selector(accept))
        submit.bezelStyle = .rounded
        submit.keyEquivalent = "\r"
        submit.frame = NSRect(x: 270, y: 16, width: 90, height: 28)
        contentView?.addSubview(submit)
        setTabOrder(fields + [help, cancel, submit] as [NSView])
        initialFirstResponder = fields.first
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func prompt() -> (String?, String?)? {
        defer { fields.forEach { $0.stringValue = "" } }
        guard run() == .OK else { return nil }
        return (fields.count == 2 ? nil : fields[0].stringValue, remove ? nil : fields[fields.count - 2].stringValue)
    }

    @objc private func accept() {
        if let empty = fields.first(where: { $0.stringValue.isEmpty }) {
            warning.stringValue = "Complete all fields."
            makeFirstResponder(empty)
        } else if !remove, !fields[fields.count - 2].stringValue.utf8.elementsEqual(fields.last!.stringValue.utf8) {
            warning.stringValue = "New passphrases do not match."
            makeFirstResponder(fields.last)
        } else if fields.count != 2 {
            let values = fields.map { $0.stringValue }
            verifyPassphrase(fields[0], file: file, warning: warning) { [weak self] in
                guard let self else { return }
                guard zip(fields, values).allSatisfy({ $0.stringValue.utf8.elementsEqual($1.utf8) }) else {
                    warning.stringValue = ""
                    return
                }
                finish(.OK)
            }
        } else {
            finish(.OK)
        }
    }

    @objc private func showDetails(_ sender: NSButton) {
        if details.isShown { details.close(); return }
        var text = "OpenSSH comments are preserved. PEM keys are written as PKCS#8."
        if !remove { text += fields.count == 2 ? " New OpenSSH protection uses 32 bcrypt rounds." : " OpenSSH keeps its existing bcrypt rounds." }
        text += remove ? "\n\nSaved passphrases for this file will be deleted." : "\n\nOnly previously saved passphrases will be updated."
        details.contentViewController = NSHostingController(rootView: Text(text).font(.callout).frame(width: 260).fixedSize(horizontal: false, vertical: true).padding(12))
        details.behavior = .transient
        details.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }
}

@MainActor final class NativeSSHInteractivePanel: CancellableModalPanel {
    private var fields: [NSTextField] = []
    var answers: [String] { fields.map(\.stringValue) }
    func clearSecrets() { fields.forEach { $0.stringValue = "" } }

    init(endpoint: String, instructions: String, prompts: [LibSSHDriver.Prompt]) {
        let document = NSView()
        var y: CGFloat = 0
        func addLabel(_ text: String) {
            let label = NSTextField(wrappingLabelWithString: text)
            label.preferredMaxLayoutWidth = 412
            label.frame = NSRect(x: 4, y: y, width: 412, height: max(18, label.fittingSize.height))
            document.addSubview(label)
            y = label.frame.maxY + 6
        }
        var inputs: [NSTextField] = []
        for prompt in prompts.reversed() {
            let input = prompt.echo ? NSTextField() : NSSecureTextField()
            input.frame = NSRect(x: 4, y: y + 5, width: 412, height: 26)
            input.usesSingleLineMode = true
            input.setAccessibilityLabel(prompt.text)
            document.addSubview(input)
            inputs.append(input)
            y = input.frame.maxY + 4
            addLabel(prompt.text.isEmpty ? "Response" : prompt.text)
        }
        if !instructions.isEmpty { addLabel(instructions) }
        document.frame = NSRect(x: 0, y: 0, width: 420, height: y)
        let height = min(380, y)
        super.init(title: "SSH Authentication", width: 480, height: height + 112)
        fields = inputs.reversed()
        let server = label(endpoint, y: height + 73, width: 440)
        server.font = .systemFont(ofSize: 13, weight: .semibold)
        server.lineBreakMode = .byTruncatingMiddle
        server.toolTip = endpoint
        let scroll = NSScrollView(frame: NSRect(x: 20, y: 58, width: 440, height: height))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = y > height
        scroll.documentView = document
        contentView?.addSubview(scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y - height))
        let cancel = cancelButton(x: 270)
        let submit = ModalButton(title: "Continue", target: self, action: #selector(accept))
        submit.bezelStyle = .rounded
        submit.keyEquivalent = "\r"
        submit.frame = NSRect(x: 370, y: 16, width: 90, height: 28)
        contentView?.addSubview(submit)
        setTabOrder(fields + [cancel, submit])
        initialFirstResponder = fields.first
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func accept() { finish(.OK) }
}
