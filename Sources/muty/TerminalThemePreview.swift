import SwiftUI
import AppKit

struct TerminalThemePreview: View {
    let scheme: TerminalColorScheme
    let fontName: String
    let pointSize: CGFloat

    init(scheme: TerminalColorScheme, fontName: String = "", pointSize: CGFloat = 13) {
        self.scheme = scheme
        self.fontName = fontName
        self.pointSize = pointSize
    }

    var body: some View {
        let previewFont = NSFont(name: fontName, size: pointSize)
            ?? .monospacedSystemFont(ofSize: pointSize, weight: .regular)
        let colors = scheme.previewColors

        VStack(alignment: .leading, spacing: 4) {
            Text("$ ls -F")
            HStack(spacing: 12) {
                Text("logs/").foregroundStyle(Color(nsColor: colors[2]))
                Text("deploy*").foregroundStyle(Color(nsColor: colors[1]))
                Text("README.md")
            }
        }
        .font(Font(previewFont))
        .foregroundStyle(Color(nsColor: scheme.foreground))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: scheme.background), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Terminal preview")
    }
}
