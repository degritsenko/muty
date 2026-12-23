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

struct RevealablePasswordField: View {
    let title: String
    @Binding var text: String
    @ViewState private var revealed = false
    @FocusState private var focused: Bool

    init(_ title: String, text: Binding<String>) {
        self.title = title
        _text = text
    }

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if revealed { TextField(title, text: $text) }
                else { SecureField(title, text: $text) }
            }
            .focused($focused)
            Button {
                let wasFocused = focused
                revealed.toggle()
                if wasFocused { focused = true }
            } label: {
                Image(systemName: revealed ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(revealed ? "Hide password" : "Show password")
            .accessibilityLabel(revealed ? "Hide password" : "Show password")
        }
    }
}
