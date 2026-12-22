import SwiftUI

struct TextPreviewContent {
    static let limit = 256 * 1024
    let text: String
    let truncatedSize: UInt64?

    init(bytes: Data, attributes: SFTPAttributes) throws {
        truncatedSize = bytes.count == Self.limit && (attributes.size ?? 0) > Self.limit ? attributes.size : nil
        var prefix = bytes
        // Discard only an incomplete UTF-8 scalar at the preview boundary.
        if truncatedSize != nil, let start = prefix.suffix(3).lastIndex(where: { $0 & 0xC0 != 0x80 }) {
            let lead = prefix[start]
            let length = (0xC2...0xDF).contains(lead) ? 2 : (0xE0...0xEF).contains(lead) ? 3 : (0xF0...0xF4).contains(lead) ? 4 : 1
            if prefix.endIndex - start < length { prefix.removeSubrange(start...) }
        }
        do {
            text = try RemoteTextSnapshot(bytes: prefix, attributes: attributes).text
        } catch {
            // Shell histories can contain terminal controls and isolated non-UTF-8
            // bytes. Only the read-only preview may substitute these characters.
            guard (16...Self.limit).contains(prefix.count), !prefix.contains(0) else { throw error }
            var remaining = max(1, prefix.count / 100)
            var display = String()
            display.reserveCapacity(prefix.count)
            for scalar in String(decoding: prefix, as: UTF8.self).unicodeScalars {
                if scalar == "\u{FFFD}" || (scalar.value < 32 && ![9, 10, 13].contains(scalar.value)) {
                    guard remaining > 0 else { throw error }
                    remaining -= 1
                    display.append("\u{FFFD}")
                } else {
                    display.unicodeScalars.append(scalar)
                }
            }
            text = try RemoteTextSnapshot(bytes: Data(display.utf8), attributes: attributes).text
        }
    }
}

struct FileTextPreview: View {
    let file: BrowserFile
    let localText: TextPreviewContent?
    let browser: SFTPBrowserModel
    let dismiss: () -> Void
    @FocusState private var focused: Bool
    @ViewState private var text: TextPreviewContent?
    @ViewState private var failure: String?

    static func readLocal(_ file: BrowserFile) async -> TextPreviewContent? {
        await Task.detached(priority: .userInitiated) {
            let path = file.isSymlink ? URL(fileURLWithPath: file.path).resolvingSymlinksInPath().path : file.path
            return try? LocalTextDocument.preview(path)
        }.value
    }

    var body: some View {
        let textFrame = RoundedRectangle(cornerRadius: 7, style: .continuous)
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "doc.plaintext")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(file.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(file.name)
                Spacer()
                if let size = (localText ?? text)?.truncatedSize {
                    Text("Showing first 256 KiB of " + SFTPBrowserView.bytes(size))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Close") { dismiss() }.keyboardShortcut(.space, modifiers: [])
            }
            .padding(.leading, 3)
            Group {
                if let failure {
                    Text(failure).foregroundStyle(.secondary)
                } else if let content = localText ?? text {
                    let text = content.text
                    if text.isEmpty {
                        Text("Empty file").foregroundStyle(.secondary)
                    } else {
                        ScrollView([.horizontal, .vertical]) {
                            Text(verbatim: text).font(.system(.body, design: .monospaced))
                                .textSelection(.enabled).fixedSize().padding(12)
                        }
                        .scrollIndicators(.visible, axes: [.horizontal, .vertical])
                        .persistentScrollIndicators()
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(textFrame)
            .overlay { textFrame.strokeBorder(.separator).allowsHitTesting(false) }
        }
        .padding(12)
        .frame(maxWidth: 720, maxHeight: 480)
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(0.18))
                .allowsHitTesting(false)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.space) { dismiss(); return .handled }
        .onExitCommand { dismiss() }
        .task {
            guard localText == nil else { return }
            do {
                text = try await browser.previewRemoteText(file)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
