import SwiftUI

struct ManagerActionBar<Content: View>: View {
    var height: CGFloat = 36
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .labelStyle(.iconOnly)
            .buttonStyle(PanelIconStyle())
            .controlSize(.regular)
            .padding(.horizontal, 6)
            .frame(height: height)
    }
}

struct PanelIconStyle: ButtonStyle {
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(PanelIconAppearance(active: active, pressed: configuration.isPressed))
    }
}

private struct PanelIconAppearance: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    let active: Bool
    let pressed: Bool

    func body(content: Content) -> some View {
        let color = active ? Color.accentColor : Color.primary
        return content
            .font(.system(size: 13))
            .foregroundStyle(color.opacity(enabled ? (active ? 1 : 0.8) : 0.3))
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .background {
                if enabled && (active || hovered || pressed) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(color.opacity(pressed ? 0.18 : hovered ? 0.12 : 0.08))
                }
            }
            .onHover { hovered = $0 }
    }
}

extension View {
    func panelIconMenu() -> some View {
        menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .modifier(PanelIconAppearance(active: false, pressed: false))
    }

    func panelTitle() -> some View {
        font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
    }
}
