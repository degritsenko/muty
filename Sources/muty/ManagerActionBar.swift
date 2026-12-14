import SwiftUI

struct ManagerActionBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 2) { content }
            .labelStyle(ManagerActionLabelStyle())
            .buttonStyle(.borderless)
            .controlSize(.regular)
            .font(.system(size: 13))
            .padding(.horizontal, 6)
            .frame(height: 36)
    }
}

private struct ManagerActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label {
            configuration.title
        } icon: {
            configuration.icon.frame(width: 24, height: 24)
        }
        .labelStyle(.iconOnly)
        .contentShape(Rectangle())
    }
}
