import SwiftUI

struct TextPreviewContent {
    static let limit = Int(RemoteTextSnapshot.maximumBytes)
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
    let endpoint: String
    let dismiss: () -> Void
    @FocusState private var focused: Bool
    @ViewState private var text: TextPreviewContent?
    @ViewState private var failure: String?

    @ViewState private var search = FileTextSearch(editor: NSTextView())

    static func readLocal(_ file: BrowserFile) async -> TextPreviewContent? {
        await Task.detached(priority: .userInitiated) {
            let path = file.isSymlink ? URL(fileURLWithPath: file.path).resolvingSymlinksInPath().path : file.path
            return try? LocalTextDocument.preview(path)
        }.value
    }

    var body: some View {
        let location = endpoint + " · " + file.path
        let directory = String(location.dropLast(file.name.count))
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button(action: dismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .help("Close")
                (Text(verbatim: directory) + Text(verbatim: file.name).bold())
                    .font(.system(size: 12))
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .help(location)
                if let size = (localText ?? text)?.truncatedSize {
                    Text("Showing first \(TextPreviewContent.limit / 1024 / 1024) MiB of " + SFTPBrowserView.bytes(size))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if (localText ?? text)?.text.isEmpty == false {
                    Button("Find…") { search.findText() }
                }
            }
            Group {
                if let failure {
                    Text(failure).foregroundStyle(.secondary)
                } else if let content = localText ?? text {
                    let text = content.text
                    if text.isEmpty {
                        Text("Empty file").foregroundStyle(.secondary)
                    } else {
                        PreviewTextView(search: search, text: text)
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: 850, maxHeight: 580)
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(0.18))
                .allowsHitTesting(false)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onChange(of: browser.filterFocusRequest) { _, _ in if search.editor.window != nil { search.findText() } }
        .onKeyPress(.space) {
            guard search.bar.isHidden else { return .ignored }
            dismiss()
            return .handled
        }
        .onExitCommand {
            if !search.bar.isHidden { search.closeSearch() }
            else { dismiss() }
        }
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

private struct PreviewTextView: NSViewRepresentable {
    let search: FileTextSearch
    let text: String

    func makeNSView(context: Context) -> NSStackView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.scrollerStyle = .legacy
        scroll.verticalScroller?.controlSize = .small
        let view = search.editor
        view.isEditable = false
        view.isRichText = false
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.string = text
        scroll.documentView = view
        let stack = NSStackView(views: [search.bar, scroll])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .leading
        search.bar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    func updateNSView(_ view: NSStackView, context: Context) {}
}
