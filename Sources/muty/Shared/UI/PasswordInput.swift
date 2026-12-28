import AppKit
import SwiftUI

@MainActor
final class PasswordInput: NSView {
    private let secure = NSSecureTextField()
    private let visible = NSTextField()
    private let reveal = ModalButton()
    private var showing = false

    var stringValue: String {
        get { (showing ? visible : secure).stringValue }
        set { secure.stringValue = newValue; visible.stringValue = newValue }
    }
    var placeholderString: String? {
        get { secure.placeholderString }
        set { secure.placeholderString = newValue; visible.placeholderString = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        secure.translatesAutoresizingMaskIntoConstraints = false
        visible.translatesAutoresizingMaskIntoConstraints = false
        reveal.translatesAutoresizingMaskIntoConstraints = false
        (secure.cell as? NSSecureTextFieldCell)?.allowedInputSourceLocales = nil
        reveal.bezelStyle = .rounded
        reveal.target = self
        reveal.action = #selector(toggle)
        addSubview(secure)
        addSubview(visible)
        addSubview(reveal)
        for field in [secure, visible] {
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor),
                field.trailingAnchor.constraint(equalTo: reveal.leadingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            reveal.trailingAnchor.constraint(equalTo: trailingAnchor),
            reveal.centerYAnchor.constraint(equalTo: centerYAnchor),
            reveal.widthAnchor.constraint(equalToConstant: 30)
        ])
        updateVisibility()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var revealButton: NSButton { reveal }
    var isEditing: Bool { (showing ? visible : secure).currentEditor() != nil }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        window?.makeFirstResponder(showing ? visible : secure) ?? false
    }

    @objc private func toggle() {
        let value = stringValue
        let editor = (showing ? visible : secure).currentEditor()
        let selection = editor?.selectedRange
        showing.toggle()
        stringValue = value
        updateVisibility()
        if editor != nil {
            window?.makeFirstResponder(showing ? visible : secure)
            if let selection { (showing ? visible : secure).currentEditor()?.selectedRange = selection }
        }
    }

    private func updateVisibility() {
        secure.isHidden = showing
        visible.isHidden = !showing
        let title = showing ? "Hide password" : "Show password"
        reveal.image = NSImage(systemSymbolName: showing ? "eye.slash" : "eye", accessibilityDescription: title)
        reveal.toolTip = title
        reveal.setAccessibilityLabel(title)
        let field = showing ? visible : secure
        field.nextKeyView = reveal
        // Preserve the host panel’s next control when toggling visibility.
        if let nextKeyView, nextKeyView !== field, nextKeyView !== reveal { reveal.nextKeyView = nextKeyView }
    }
}

enum PasswordFocus {
    case name, username, includePasswords, includeKeys
    case password, confirmation, save, cancel, reveal, revealConfirmation

    func next(after leading: [Self], canSave: Bool, reverse: Bool, hasConfirmation: Bool = true) -> Self? {
        var order = leading + [.password]
        if hasConfirmation { order.append(.confirmation) }
        if canSave { order.append(.save) }
        order += [.cancel, .reveal]
        if hasConfirmation { order.append(.revealConfirmation) }
        guard let index = order.firstIndex(of: self) else { return nil }
        return order[(index + (reverse ? -1 : 1) + order.count) % order.count]
    }
}

extension View {
    func passwordTabOrder(_ focus: FocusState<PasswordFocus?>.Binding, after leading: [PasswordFocus] = [],
                          canSave: Bool, hasConfirmation: Bool = true) -> some View {
        onKeyPress(keys: [.tab]) { key in
            guard key.modifiers.isEmpty || key.modifiers == .shift,
                  let next = focus.wrappedValue?.next(after: leading, canSave: canSave, reverse: key.modifiers == .shift,
                                                      hasConfirmation: hasConfirmation)
            else { return .ignored }
            focus.wrappedValue = next
            return .handled
        }
    }
}

struct RevealablePasswordField: View {
    let title: String
    @Binding var text: String
    private let confirmation: Binding<String>?
    private let confirmationTitle: String
    private let showTitles: Bool
    @ViewState private var revealed = false
    @ViewState private var confirmationRevealed = false
    private let focus: FocusState<PasswordFocus?>.Binding

    init(_ title: String, text: Binding<String>, focus: FocusState<PasswordFocus?>.Binding,
         confirmation: Binding<String>? = nil,
         confirmationTitle: String = "Confirm password", showTitles: Bool = false) {
        self.title = title
        _text = text
        self.focus = focus
        self.confirmation = confirmation
        self.confirmationTitle = confirmationTitle
        self.showTitles = showTitles
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.rowSpacing) {
            row(title, $text, $revealed, .password, .reveal)
            if let confirmation {
                row(confirmationTitle, confirmation, $confirmationRevealed, .confirmation, .revealConfirmation)
            }
        }
    }

    private func row(_ label: String, _ value: Binding<String>, _ visible: Binding<Bool>,
                     _ input: PasswordFocus, _ button: PasswordFocus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if showTitles { Text(label).font(.callout) }
            HStack(spacing: 4) {
                Group {
                    if visible.wrappedValue { TextField(label, text: value) }
                    else { SecureField(label, text: value) }
                }
                .focused(focus, equals: input)
                Button {
                    let wasFocused = focus.wrappedValue == input
                    visible.wrappedValue.toggle()
                    if wasFocused { focus.wrappedValue = input }
                } label: {
                    Image(systemName: visible.wrappedValue ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .focused(focus, equals: button)
                .help(visible.wrappedValue ? "Hide password" : "Show password")
                .accessibilityLabel(visible.wrappedValue ? "Hide password" : "Show password")
            }
        }
    }
}
