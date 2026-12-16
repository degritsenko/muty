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

extension NSAlert {
    @MainActor @discardableResult
    func runWithoutAnimation() -> NSApplication.ModalResponse {
        window.animationBehavior = .none
        return runModal()
    }
}

@MainActor class CancellableModalPanel: NSPanel, NSWindowDelegate {
    private var finished = false
    init(title: String, width: CGFloat, height: CGFloat) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        animationBehavior = .none
        self.title = title; isReleasedWhenClosed = false; delegate = self
    }
    @discardableResult func run() -> NSApplication.ModalResponse {
        center()
        let result = NSApp.runModal(for: self)
        orderOut(nil)
        return result
    }
    func finish(_ response: NSApplication.ModalResponse) {
        guard !finished else { return }
        finished = true
        orderOut(nil)
        close()
        NSApp.stopModal(withCode: response)
        // Accessibility and asynchronous callbacks may run outside the modal event loop.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: windowNumber, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: true)
        }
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
        let button = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        button.bezelStyle = .rounded; button.keyEquivalent = "\u{1b}"
        button.frame = NSRect(x: x, y: y, width: 90, height: 28)
        contentView?.addSubview(button)
        return button
    }
}

@MainActor final class NativeVaultPanel: CancellableModalPanel, NSTextFieldDelegate {
    weak var positioningOwner: NSWindow?

    override func run() -> NSApplication.ModalResponse {
        center()
        orderFront(nil)
        center()
        let response = NSApp.runModal(for: self)
        orderOut(nil)
        return response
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
    private let protected = NSButton(checkboxWithTitle: "Use a master password", target: nil, action: nil)
    private let password = NSSecureTextField()
    private let confirmation = NSSecureTextField()
    private let visiblePassword = NSTextField()
    private let visibleConfirmation = NSTextField()
    private let reveal = NSButton()
    private var showingPassword = false
    private let save = NSButton()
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
        protected.nextKeyView = password
        password.nextKeyView = confirmation
        confirmation.nextKeyView = cancel
        cancel.nextKeyView = save
        save.nextKeyView = protected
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
        let first = showingPassword ? visiblePassword : password
        let second = showingPassword ? visibleConfirmation : confirmation
        protected.nextKeyView = first
        first.nextKeyView = mode == .unlock ? reveal : second
        second.nextKeyView = reveal
        reveal.nextKeyView = save
        hint.frame = NSRect(x: 20, y: usesMaster ? 100 : 152, width: 410, height: usesMaster ? 38 : 55)
        hint.stringValue = usesMaster ? "Unlock once per app launch. A forgotten master password cannot be recovered." : "Without a master password, the key is stored with the vault. Anyone who copies the vault can recover its passwords."
        hint.textColor = usesMaster ? .secondaryLabelColor : .systemOrange
        save.isEnabled = !usesMaster || (!password.stringValue.isEmpty && password.stringValue.utf8.count <= 1024 &&
            (mode == .unlock || password.stringValue == confirmation.stringValue))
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
    private let password = PasswordInput(frame: .zero)
    private let remember: NSButton
    private let canSave: Bool
    private(set) var result: (String, Bool)?
    init(endpoint: String, prompt: String, canSave: Bool, replaceSaved: Bool, passwordRejected: Bool = false, passphrase: Bool = false) {
        self.canSave = canSave
        remember = NSButton(checkboxWithTitle: passphrase ? "Save passphrase in vault" : "Save password in muty", target: nil, action: nil)
        let offset: CGFloat = passwordRejected ? 30 : 0
        super.init(title: passphrase ? "SSH Key Passphrase" : "SSH Authentication", width: 380, height: 190 + offset)
        let server = label(endpoint, y: 148 + offset, width: 340)
        server.font = .systemFont(ofSize: 13, weight: .semibold); server.lineBreakMode = .byTruncatingMiddle; server.toolTip = endpoint
        if passwordRejected {
            let warning = label("Authentication failed. Check your password and try again.", y: 148, width: 340, height: 28)
            warning.font = .systemFont(ofSize: 12); warning.textColor = .systemOrange
        }
        _ = label(prompt, y: 119, width: 340)
        password.frame = NSRect(x: 20, y: 86, width: 340, height: 26)
        contentView?.addSubview(password)
        remember.frame = NSRect(x: 20, y: 52, width: 340, height: 24)
        remember.isHidden = !canSave; remember.state = canSave && replaceSaved ? .on : .off
        contentView?.addSubview(remember)
        cancelButton(x: 170)
        let connect = NSButton(title: passphrase ? "Verify" : "Connect", target: self, action: #selector(submit(_:)))
        connect.bezelStyle = .rounded; connect.keyEquivalent = "\r"
        connect.frame = NSRect(x: 270, y: 16, width: 90, height: 28)
        contentView?.addSubview(connect)
        initialFirstResponder = password
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func submit(_ sender: Any?) {
        result = (password.stringValue, canSave && remember.state == .on)
        password.stringValue = ""
        finish(.OK)
    }
    func clearSecrets() { password.stringValue = "" }
}
