import SwiftUI
import AppKit

struct TerminalThemePreview: View {
    let scheme: TerminalColorScheme
    let fontName: String
    let pointSize: CGFloat

    var body: some View {
        let previewFont = NSFont(name: fontName, size: pointSize)
            ?? .monospacedSystemFont(ofSize: pointSize, weight: .regular)
        let colors = scheme.previewColors

        HStack(spacing: 20) {
            Text("$ ls -F")
            HStack(spacing: 12) {
                Text("logs/").foregroundStyle(Color(nsColor: colors[2]))
                Text("deploy*").foregroundStyle(Color(nsColor: colors[1]))
                Text("README.md").layoutPriority(-1)
            }
        }
        .lineLimit(1)
        .font(Font(previewFont))
        .foregroundStyle(Color(nsColor: scheme.foreground))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: scheme.background), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Terminal preview")
    }
}
