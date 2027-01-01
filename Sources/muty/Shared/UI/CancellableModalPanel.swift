import AppKit
import SwiftUI

extension View {
    func sheetWithoutAnimation<Sheet: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Sheet) -> some View {
        sheet(isPresented: isPresented) { content().dialogTabOrder() }
            .withoutPresentationAnimation(when: isPresented.wrappedValue)
    }

    func sheetWithoutAnimation<Item: Identifiable, Sheet: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Sheet) -> some View {
        sheet(item: item) { content($0).dialogTabOrder() }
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
    static func schedule(requireSameParent: Bool = true, _ action: @escaping @MainActor () -> Void) {
        let parent = NSApp.modalWindow
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated {
                guard !requireSameParent || NSApp.modalWindow === parent else { return }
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

@MainActor final class ModalButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled }
}

extension NSWindow {
    var visibleWindowFrame: NSRect {
        let visible = screen.map { frame.intersection($0.visibleFrame) } ?? frame
        return visible.isEmpty ? frame : visible
    }

    func showCentered(in owner: NSWindow) {
        let parent = owner.visibleWindowFrame
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        var origin = NSPoint(x: parent.midX - frame.width / 2, y: parent.midY - frame.height / 2)
        if let visible = owner.screen?.visibleFrame {
            origin.x = max(visible.minX, min(origin.x, visible.maxX - frame.width))
            origin.y = max(visible.minY, min(origin.y, visible.maxY - frame.height))
        }
        setFrameOrigin(origin)
        alphaValue = 1
    }
}

@MainActor class CancellableModalPanel: NSPanel, NSWindowDelegate {
    weak var centerOwner: NSWindow?
    private(set) var finished = false
    init(title: String, width: CGFloat, height: CGFloat) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        animationBehavior = .none
        self.title = title; isReleasedWhenClosed = false; delegate = self
    }
    @discardableResult func run() -> NSApplication.ModalResponse {
        guard !finished else { return .cancel }
        return ModalPresentation.restoringFocus {
            if let owner = centerOwner ?? NSApp.modalWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
               owner !== self, owner.isVisible {
                showCentered(in: owner)
            } else {
                center()
            }
            let result = NSApp.runModal(for: self)
            orderOut(nil)
            close()
            return result
        }
    }
    private var tabStops: [NSView] = []

    func setTabOrder(_ views: [NSView]) {
        tabStops = views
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

@MainActor class ConfirmationPanel: CancellableModalPanel {
    let submit: ModalButton

    static func makeButtons(_ titles: [String], defaultIndex: Int? = nil) -> [ModalButton] {
        titles.enumerated().map { index, title in
            let button = ModalButton(title: title, target: nil, action: nil)
            button.bezelStyle = .rounded
            if index == defaultIndex {
                button.bezelColor = NSColor(name: nil) { appearance in
                    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    return NSColor(white: dark ? 0.32 : 0.82, alpha: 1)
                }
                button.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            }
            button.setFrameSize(NSSize(width: max(90, ceil(button.fittingSize.width)), height: 28))
            return button
        }
    }

    init(title: String, width: CGFloat = 460, height: CGFloat, actions: [ModalButton],
         defaultIndex: Int = 0, cancelIndex: Int? = nil, input: NSTextField? = nil, checkbox: NSButton? = nil) {
        submit = actions[defaultIndex]
        super.init(title: title, width: width, height: height)
        var right = width - 20
        for (index, button) in actions.enumerated() {
            button.tag = index
            button.target = self
            button.action = index == cancelIndex ? #selector(cancel(_:)) : #selector(choose(_:))
            if index == defaultIndex { button.keyEquivalent = "\r" }
            else if index == cancelIndex { button.keyEquivalent = "\u{1b}" }
            button.setFrameOrigin(NSPoint(x: right - button.frame.width, y: 16))
            right = button.frame.minX - 10
            contentView?.addSubview(button)
        }
        if let input {
            input.target = self
            input.action = #selector(accept)
            contentView?.addSubview(input)
        }
        if let checkbox { contentView?.addSubview(checkbox) }
        setTabOrder(([input as NSView?, checkbox as NSView?].compactMap { $0 }) + actions)
        initialFirstResponder = input ?? submit
    }

    convenience init(title: String, text: String, action: String, cancel: String) {
        self.init(title: title, text: text, buttons: [action, cancel], cancelIndex: 1)
    }

    convenience init(title: String, text: String = "", buttons: [String], defaultIndex: Int = 0,
                     cancelIndex: Int? = nil, input: NSTextField? = nil, checkbox: NSButton? = nil,
                     textHeightLimit: CGFloat = 240) {
        let titleWidth = NSTextField(labelWithString: title).fittingSize.width
        let actions = Self.makeButtons(buttons, defaultIndex: defaultIndex)
        let buttonRowWidth = actions.reduce(CGFloat(40)) { $0 + $1.frame.width } + CGFloat(actions.count - 1) * 10
        let minimumWidth = max(300, buttonRowWidth, (checkbox?.fittingSize.width ?? 0) + 40)
        let longTitle = titleWidth + 100 > max(460, minimumWidth)
        let message = NSTextField(wrappingLabelWithString: longTitle ? title + (text.isEmpty ? "" : "\n\n" + text) : text)
        let sizingField = input ?? message
        let font = sizingField.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let textWidth = (sizingField.stringValue as NSString).size(withAttributes: [.font: font]).width
        let contentWidth = ceil(textWidth) + (input == nil ? 44 : 56)
        let width = max(minimumWidth, min(460, max(ceil(titleWidth) + 100, contentWidth)))
        message.preferredMaxLayoutWidth = width - 40
        message.isSelectable = true
        let height = max(20, ceil(message.fittingSize.height))
        let visible = min(height, textHeightLimit)
        let accessoryHeight: CGFloat = (input == nil ? 0 : 36) + (checkbox == nil ? 0 : 30)
        let compact = height == 20
        let baseHeight = message.stringValue.isEmpty ? 60 : (compact ? 60 : 74) + visible
        let shortTitle = buttons[buttons.indices.first { $0 != cancelIndex } ?? defaultIndex]
        self.init(title: longTitle ? shortTitle : title, width: width, height: baseHeight + accessoryHeight,
                  actions: actions, defaultIndex: defaultIndex, cancelIndex: cancelIndex, input: input, checkbox: checkbox)
        var y: CGFloat = 54
        if let checkbox {
            checkbox.frame = NSRect(x: 20, y: y, width: width - 40, height: 22)
            y += 30
        }
        if let input {
            input.frame = NSRect(x: 20, y: y, width: width - 40, height: 24)
        }
        guard !message.stringValue.isEmpty else { return }
        let messageY = (compact ? 48 : 54) + accessoryHeight
        message.frame = NSRect(x: 20, y: messageY, width: width - 40, height: height)
        if height > visible {
            let scroll = NSScrollView(frame: NSRect(x: 20, y: 54 + accessoryHeight, width: width - 40, height: visible))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            message.preferredMaxLayoutWidth = scroll.contentSize.width
            message.frame = NSRect(origin: .zero, size: NSSize(width: scroll.contentSize.width, height: ceil(message.fittingSize.height)))
            scroll.documentView = message
            contentView?.addSubview(scroll)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: message.isFlipped ? 0 : max(0, message.frame.height - visible)))
        } else {
            contentView?.addSubview(message)
        }
    }

    static func prompt(title: String, text: String = "", placeholder: String, value: String = "", action: String) -> String? {
        let field = NSTextField()
        field.usesSingleLineMode = true
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.stringValue = value
        let panel = ConfirmationPanel(title: title, text: text, buttons: [action, "Cancel"], cancelIndex: 1, input: field)
        return panel.run() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            cancel(nil)
            return
        }
        super.sendEvent(event)
    }

    @objc private func accept() {
        if submit.action == #selector(cancel(_:)) { cancel(nil) }
        else { choose(submit) }
    }

    @objc private func choose(_ sender: NSButton) {
        guard sender.isEnabled, makeFirstResponder(sender), sender.isEnabled else { return }
        finish(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + sender.tag))
    }
}

@MainActor class FormPanel: CancellableModalPanel {
    private var rows: [(view: NSView, height: CGFloat?, spacing: CGFloat)] = []
    private let message = NSTextField(wrappingLabelWithString: "")
    let submitButton: ModalButton
    let cancelAction: ModalButton
    let rowWidth: CGFloat

    init(title: String, width: CGFloat = 340, submitTitle: String, action: Selector) {
        let buttons = ConfirmationPanel.makeButtons([submitTitle, "Cancel"])
        submitButton = buttons[0]
        cancelAction = buttons[1]
        rowWidth = width - 40
        super.init(title: title, width: width, height: 60)
        message.font = .systemFont(ofSize: 12)
        message.isHidden = true
        contentView?.addSubview(message)
        cancelAction.keyEquivalent = "\u{1b}"
        cancelAction.action = #selector(cancel(_:))
        submitButton.keyEquivalent = "\r"
        submitButton.action = action
        var right = width - 20
        for button in buttons {
            button.target = self
            button.setFrameOrigin(NSPoint(x: right - button.frame.width, y: 16))
            right = button.frame.minX - 10
            contentView?.addSubview(button)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func addRow(_ view: NSView, height: CGFloat, spacing: CGFloat = 8) {
        rows.append((view, height, spacing))
        contentView?.addSubview(view)
    }

    @discardableResult func addText(_ text: String, font: NSFont = .systemFont(ofSize: 13),
                                    color: NSColor = .labelColor, spacing: CGFloat = 8) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = font
        field.textColor = color
        rows.append((field, nil, spacing))
        contentView?.addSubview(field)
        return field
    }

    func addIdentity(_ text: String, bold: Bool = true, spacing: CGFloat = 8) {
        let field = addText(text, font: .systemFont(ofSize: 13, weight: bold ? .semibold : .regular), spacing: spacing)
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = text
    }

    func showMessage(_ text: String, isFailure: Bool = false) {
        message.stringValue = text
        message.textColor = isFailure ? .labelColor : .secondaryLabelColor
        message.isHidden = text.isEmpty
        message.setAccessibilityLabel(isFailure ? "Error, " + text : nil)
        fitRows()
    }

    func fitRows() {
        var y: CGFloat = 56
        func place(_ view: NSView, height: CGFloat?, spacing: CGFloat) {
            if let label = view as? NSTextField, height == nil {
                label.preferredMaxLayoutWidth = rowWidth
            }
            let h = height ?? ceil(view.fittingSize.height)
            view.frame = NSRect(x: 20, y: y, width: rowWidth, height: h)
            y += h + spacing
        }
        if !message.isHidden { place(message, height: nil, spacing: 8) }
        for row in rows.reversed() where !row.view.isHidden {
            place(row.view, height: row.height, spacing: row.spacing)
        }
        // Keep the top edge and the focused field steady when a message appears.
        let delta = y + 8 - contentRect(forFrameRect: frame).height
        guard delta != 0 else { return }
        var target = frame
        target.size.height += delta
        target.origin.y -= delta
        if isVisible, let screen { target = constrainFrameRect(target, to: screen) }
        setFrame(target, display: isVisible)
    }
}

@MainActor class AuthenticationPanel: FormPanel {
    private var checking = false

    func verifyPassphrase(_ field: PasswordInput, file: URL,
                          accepted: @escaping @MainActor () -> Void) {
        guard !checking else { return }
        let secret = field.stringValue
        checking = true
        showMessage("Checking passphrase…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid = !secret.isEmpty && SSHKeyLibrary.canImportPrivateKey(file, passphrase: secret)
            RunLoop.main.perform(inModes: [.modalPanel, .default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.finished else { return }
                    self.checking = false
                    guard field.stringValue.utf8.elementsEqual(secret.utf8) else {
                        self.showMessage("")
                        return
                    }
                    if valid { accepted() }
                    else {
                        self.showMessage("Incorrect passphrase. Try again.")
                        field.stringValue = ""
                        self.makeFirstResponder(field)
                    }
                }
            }
        }
    }

}

@MainActor final class NativeVaultPanel: AuthenticationPanel, NSTextFieldDelegate {
    private let vault: VaultStore
    private let mode: VaultAccessMode
    private let protected = ModalButton(checkboxWithTitle: "Use a master password", target: nil, action: nil)
    private let password = NSSecureTextField()
    private let confirmation = NSSecureTextField()
    private let visiblePassword = NSTextField()
    private let visibleConfirmation = NSTextField()
    private let reveal = ModalButton()
    private var showingPassword = false
    private let inputs = NSView()
    private var hint: NSTextField!
    init(vault: VaultStore, mode: VaultAccessMode) {
        self.vault = vault; self.mode = mode
        let title: String
        switch mode {
        case .setup: title = "Set Up Password Storage"
        case .unlock: title = "Unlock Password Storage"
        case .change: title = vault.masterPasswordActionTitle
        }
        super.init(title: title, width: mode == .unlock ? 340 : 380,
                   submitTitle: mode == .unlock ? "Unlock" : "Save", action: #selector(submit(_:)))
        protected.state = .on
        protected.target = self
        protected.action = #selector(refresh(_:))
        protected.isHidden = mode == .unlock || (mode == .change && !vault.isProtected)
        addRow(protected, height: 22)
        let inputHeight: CGFloat = mode == .unlock ? 26 : 60
        addRow(inputs, height: inputHeight)
        password.frame = NSRect(x: 0, y: inputHeight - 26, width: rowWidth - 36, height: 26)
        password.placeholderString = "Master password"; password.delegate = self
        (password.cell as? NSSecureTextFieldCell)?.allowedInputSourceLocales = nil
        (confirmation.cell as? NSSecureTextFieldCell)?.allowedInputSourceLocales = nil
        confirmation.frame = NSRect(x: 0, y: 0, width: rowWidth - 36, height: 26)
        confirmation.placeholderString = "Confirm master password"; confirmation.delegate = self
        inputs.addSubview(password); inputs.addSubview(confirmation)
        visiblePassword.frame = password.frame
        visibleConfirmation.frame = confirmation.frame
        visiblePassword.placeholderString = password.placeholderString
        visibleConfirmation.placeholderString = confirmation.placeholderString
        visiblePassword.delegate = self; visibleConfirmation.delegate = self
        inputs.addSubview(visiblePassword); inputs.addSubview(visibleConfirmation)
        reveal.frame = NSRect(x: rowWidth - 32, y: inputHeight - 26, width: 32, height: 26)
        reveal.bezelStyle = .rounded
        reveal.target = self; reveal.action = #selector(togglePassword(_:))
        inputs.addSubview(reveal)
        hint = addText("", font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        setTabOrder([protected, password, visiblePassword, confirmation, visibleConfirmation, submitButton, cancelAction, reveal])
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
        updateSubmit()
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
        inputs.isHidden = !usesMaster
        password.isHidden = !usesMaster || showingPassword
        confirmation.isHidden = mode == .unlock || !usesMaster || showingPassword
        visiblePassword.isHidden = !usesMaster || !showingPassword
        visibleConfirmation.isHidden = mode == .unlock || !usesMaster || !showingPassword
        reveal.isHidden = !usesMaster
        reveal.image = NSImage(systemSymbolName: showingPassword ? "eye.slash" : "eye", accessibilityDescription: showingPassword ? "Hide password" : "Show password")
        reveal.toolTip = showingPassword ? "Hide password" : "Show password"
        hint.stringValue = usesMaster ? "Unlock once per app launch. A forgotten master password cannot be recovered." : "Without a master password, the key is stored with the vault. Anyone who copies the vault can recover its passwords."
        if sender != nil { showMessage("") } else { fitRows() }
        updateSubmit()
    }
    private func updateSubmit() {
        submitButton.isEnabled = protected.state == .off || (!password.stringValue.isEmpty && password.stringValue.utf8.count <= 1024 &&
            (mode == .unlock || password.stringValue.utf8.elementsEqual(confirmation.stringValue.utf8)))
    }
    @objc private func submit(_ sender: Any?) {
        guard submitButton.isEnabled else { return }
        if mode != .unlock && protected.state == .off {
            let panel = ConfirmationPanel(title: mode == .change ? "Disable Master Password?" : "Save Without a Master Password?",
                                          text: hint.stringValue,
                                          buttons: ["Cancel", mode == .change ? "Disable" : "Save Without Master Password"],
                                          cancelIndex: 0)
            guard panel.run() == .alertSecondButtonReturn else { return }
        }
        do {
            switch mode {
            case .setup: try vault.initialize(masterPassword: protected.state == .on ? password.stringValue : nil)
            case .unlock: try vault.unlock(masterPassword: password.stringValue)
            case .change: try vault.changeProtection(masterPassword: protected.state == .on ? password.stringValue : nil)
            }
            clearSecrets(); finish(.OK)
        } catch {
            showMessage(error.localizedDescription, isFailure: !(error is ProtectedStorage.UnlockFailure))
        }
    }
}

@MainActor final class NativeSSHPasswordPanel: AuthenticationPanel {
    var validationFile: URL?
    private let password = PasswordInput(frame: .zero)
    private let remember: NSButton
    private let canSave: Bool
    private(set) var result: (String, Bool)?
    init(endpoint: String?, prompt: String, canSave: Bool, replaceSaved: Bool, passwordRejected: Bool = false,
         passphrase: Bool = false, submitTitle: String? = nil) {
        self.canSave = canSave
        let passwordTitle = replaceSaved ? "Replace saved password" : "Save password in muty"
        remember = ModalButton(checkboxWithTitle: passphrase ? "Save passphrase in vault" : passwordTitle, target: nil, action: nil)
        super.init(title: passphrase ? "SSH Key Passphrase" : "SSH Authentication",
                   width: endpoint == nil ? 320 : 340, submitTitle: submitTitle ?? (passphrase ? "Verify" : "Connect"),
                   action: #selector(submit(_:)))
        if let endpoint { addIdentity(endpoint) }
        if passwordRejected {
            addText("Authentication failed. Try again.", font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        }
        addText(prompt)
        addRow(password, height: 26)
        remember.isHidden = !canSave
        addRow(remember, height: 22)
        fitRows()
        setTabOrder([password, submitButton, cancelAction, password.revealButton, remember])
        initialFirstResponder = password
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func submit(_ sender: Any?) {
        if let validationFile {
            verifyPassphrase(password, file: validationFile) { [weak self] in self?.complete() }
        } else { complete() }
    }
    private func complete() {
        result = (password.stringValue, canSave && remember.state == .on)
        password.stringValue = ""
        finish(.OK)
    }
    func clearSecrets() { password.stringValue = "" }
}

@MainActor final class SessionPasswordPanel: AuthenticationPanel {
    private let password = PasswordInput(frame: .zero)
    private let confirmation = PasswordInput(frame: .zero)
    private let save: (String) throws -> Void
    private var passwordFields: [PasswordInput] { [password, confirmation] }

    init(profile: SessionProfile, save: @escaping (String) throws -> Void) {
        self.save = save
        super.init(title: "Change Password", submitTitle: "Save", action: #selector(accept))
        addIdentity(profile.name)
        addIdentity(profile.displayEndpoint(), bold: false, spacing: 3)
        addText("Updates only the password saved in muty.", font: .systemFont(ofSize: 11),
                color: .secondaryLabelColor, spacing: 4)
        password.placeholderString = "New password"
        confirmation.placeholderString = "Confirm new password"
        for field in passwordFields { addRow(field, height: 26) }
        fitRows()
        setTabOrder([password, confirmation, submitButton, cancelAction, password.revealButton, confirmation.revealButton])
        initialFirstResponder = password
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @discardableResult override func run() -> NSApplication.ModalResponse {
        defer { passwordFields.forEach { $0.stringValue = "" } }
        return super.run()
    }

    @objc private func accept() {
        guard !password.stringValue.isEmpty else {
            showMessage("Enter a new password.")
            makeFirstResponder(password)
            return
        }
        guard password.stringValue.utf8.elementsEqual(confirmation.stringValue.utf8) else {
            showMessage("Passwords do not match.")
            makeFirstResponder(confirmation)
            return
        }
        do {
            try save(password.stringValue)
            finish(.OK)
        } catch { showMessage(error.localizedDescription, isFailure: true) }
    }
}

@MainActor final class KeyPassphrasePanel: AuthenticationPanel {
    private let fields: [PasswordInput]
    private let file: URL
    private let remove: Bool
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
        super.init(title: action + " Passphrase", submitTitle: action, action: #selector(accept))
        addIdentity(key.name)
        let location = addText("Changes only the copy in muty", font: .systemFont(ofSize: 11),
                               color: .secondaryLabelColor, spacing: 4)
        location.toolTip = path
        if remove {
            addText("The key will be stored without encryption.", font: .systemFont(ofSize: 12, weight: .medium),
                    color: .secondaryLabelColor)
        }
        for field in fields { addRow(field, height: 26) }
        fitRows()
        let help = ModalButton(title: "Details", target: self, action: #selector(showDetails(_:)))
        help.bezelStyle = .inline
        help.frame = NSRect(x: 16, y: 19, width: 62, height: 22)
        contentView?.addSubview(help)
        let reveals = fields.map(\.revealButton)
        let actions = [submitButton, cancelAction] + reveals + [help]
        setTabOrder(fields + (actions as [NSView]))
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
            showMessage("Complete all fields.")
            makeFirstResponder(empty)
        } else if !remove, !fields[fields.count - 2].stringValue.utf8.elementsEqual(fields.last!.stringValue.utf8) {
            showMessage("New passphrases do not match.")
            makeFirstResponder(fields.last)
        } else if fields.count != 2 {
            let values = fields.map { $0.stringValue }
            verifyPassphrase(fields[0], file: file) { [weak self] in
                guard let self else { return }
                guard zip(fields, values).allSatisfy({ $0.stringValue.utf8.elementsEqual($1.utf8) }) else {
                    showMessage("")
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

@MainActor final class NativeSSHInteractivePanel: AuthenticationPanel {
    private var fields: [NSTextField] = []
    var answers: [String] { fields.map(\.stringValue) }
    func clearSecrets() { fields.forEach { $0.stringValue = "" } }

    init(endpoint: String, instructions: String, prompts: [LibSSHDriver.Prompt]) {
        super.init(title: "SSH Authentication", width: 360, submitTitle: "Continue", action: #selector(accept))
        addIdentity(endpoint)
        let document = NSView()
        let documentWidth = rowWidth - 20
        let fieldWidth = documentWidth - 8
        var y: CGFloat = 0
        func addLabel(_ text: String) {
            let label = NSTextField(wrappingLabelWithString: text)
            label.preferredMaxLayoutWidth = fieldWidth
            label.frame = NSRect(x: 4, y: y, width: fieldWidth, height: max(18, ceil(label.fittingSize.height)))
            document.addSubview(label)
            y = label.frame.maxY + 6
        }
        var inputs: [NSTextField] = []
        for prompt in prompts.reversed() {
            let input = prompt.echo ? NSTextField() : NSSecureTextField()
            input.frame = NSRect(x: 4, y: y + 5, width: fieldWidth, height: 26)
            input.usesSingleLineMode = true
            input.setAccessibilityLabel(prompt.text)
            document.addSubview(input)
            inputs.append(input)
            y = input.frame.maxY + 4
            addLabel(prompt.text.isEmpty ? "Response" : prompt.text)
        }
        if !instructions.isEmpty { addLabel(instructions) }
        document.frame = NSRect(x: 0, y: 0, width: documentWidth, height: y)
        let height = min(380, y)
        fields = inputs.reversed()
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = y > height
        scroll.documentView = document
        if height > 0 { addRow(scroll, height: height, spacing: 4) }
        fitRows()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y - height))
        setTabOrder(fields + [submitButton, cancelAction])
        initialFirstResponder = fields.first
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func accept() { finish(.OK) }
}
