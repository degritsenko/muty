import SwiftUI

struct DirectoryPathField: View {
    let directory: String
    let label: String
    let active: Bool
    let highlightPane: Bool
    let request: UUID
    let activate: () -> Void
    let navigate: (String) -> Void
    let restoreFocus: () -> Void

    @ViewState private var draft = ""
    @ViewState private var editing = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled

    private struct Segment: Identifiable {
        let id: Int
        let name: String
        let path: String
    }

    private var segments: [Segment] {
        // Keep remote paths lexical. Never resolve them against the local filesystem.
        var result: [Segment] = []
        if directory.hasPrefix("/") { result.append(Segment(id: 0, name: "/", path: "/")) }
        for part in directory.split(separator: "/") {
            result.append(Segment(id: result.count, name: String(part),
                                  path: String(directory[..<part.endIndex])))
        }
        return result
    }

    private func edit() {
        guard enabled else { return }
        activate()
        draft = directory
        editing = true
    }

    private func visit(_ path: String) {
        activate()
        editing = false
        if path.utf8.elementsEqual(directory.utf8) { restoreFocus() }
        else { navigate(path) }
    }

    private func segment(_ item: Segment) -> some View {
        Button { visit(item.path) } label: {
            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 2).frame(minHeight: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
            .foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private func trail(_ items: [Segment], head: Int, tail: Int) -> some View {
        HStack(spacing: 2) {
            ForEach(items.prefix(head)) { item in
                segment(item)
                separator
            }
            if head + tail < items.count {
                Menu {
                    ForEach(items.dropFirst(head).dropLast(tail)) { item in
                        Button { visit(item.path) } label: { Text(verbatim: item.name) }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Hidden directories")
                separator
            }
            ForEach(items.suffix(tail)) { item in
                if item.id != items.count - tail { separator }
                segment(item)
            }
        }
    }

    var body: some View {
        Group {
            if editing {
                TextField(label, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit { visit(draft) }
                    .onExitCommand { editing = false; restoreFocus() }
                    .onChange(of: focused) { _, value in if !value { editing = false } }
            } else {
                let items = segments
                HStack(spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        trail(items, head: 0, tail: items.count).fixedSize()
                        if items.count > 5 {
                            trail(items, head: 2, tail: 2).fixedSize()
                        }
                        if items.count > 2 {
                            trail(items, head: 1, tail: 1).fixedSize()
                        }
                        trail(items, head: 0, tail: min(1, items.count))
                    }
                    Spacer(minLength: 14)
                }
                .padding(.horizontal, 5)
                .frame(height: 22)
                .background {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .contentShape(Rectangle())
                        .onTapGesture { edit() }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(highlightPane ? Color.accentColor : Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(label)
                .help("Go to Folder (⇧⌘G)")
                .accessibilityAction(named: "Edit Path") { edit() }
            }
        }
        .frame(minWidth: 60, maxWidth: .infinity, minHeight: 24, maxHeight: 24)
        .onChange(of: request) { _, _ in if active && !editing { edit() } }
        .onChange(of: active) { _, value in if !value { editing = false } }
        .onChange(of: directory) { _, _ in editing = false }
    }
}
