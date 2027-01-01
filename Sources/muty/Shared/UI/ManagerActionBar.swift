import SwiftUI

struct ManagerActionBar<Content: View>: View {
    var height: CGFloat = 36
    var bordered = false
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: bordered ? 6 : 2) { content }
            .labelStyle(.iconOnly)
            .buttonStyle(PanelIconStyle(bordered: bordered))
            .controlSize(.regular)
            .padding(.horizontal, 6)
            .frame(height: height)
    }
}

struct PanelIconStyle: ButtonStyle {
    var active = false
    var bordered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(PanelIconAppearance(active: active, pressed: configuration.isPressed, bordered: bordered))
    }
}

private struct PanelIconAppearance: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    @ViewState private var hovered = false
    let active: Bool
    let pressed: Bool
    var bordered = false

    func body(content: Content) -> some View {
        let color = active ? Color.accentColor : Color.primary
        let shape = RoundedRectangle(cornerRadius: 5)
        return content
            .font(.system(size: 13))
            .foregroundStyle(color.opacity(enabled ? (active ? 1 : 0.8) : 0.3))
            .frame(width: bordered ? 28 : 24, height: 24)
            .contentShape(Rectangle())
            .background {
                if bordered {
                    shape.fill(Color.primary.opacity(0.07))
                        .overlay(shape.strokeBorder(.separator, lineWidth: 0.5))
                        .opacity(enabled ? 1 : 0.45)
                }
                if enabled && (active || hovered || pressed) {
                    shape.fill(color.opacity(pressed ? 0.18 : hovered ? 0.12 : 0.08))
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
