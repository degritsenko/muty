import SwiftUI
import AppKit

struct TerminalPaneLayout {
    let frames: [CGRect]
    let column: CGFloat?
    let row: CGFloat?
    init(mode: String, size: CGSize, x: CGFloat, y: CGFloat) {
        let w = max(1, size.width), h = max(1, size.height)
        let minX = min(0.45, 180 / w), minY = min(0.45, 100 / h)
        let dx = (w * min(1 - minX, max(minX, x))).rounded()
        let dy = (h * min(1 - minY, max(minY, y))).rounded()
        let left = CGRect(x: 0, y: 0, width: dx, height: h)
        let right = CGRect(x: dx + 1, y: 0, width: max(1, w - dx - 1), height: h)
        let top = CGRect(x: 0, y: 0, width: w, height: dy)
        let bottom = CGRect(x: 0, y: dy + 1, width: w, height: max(1, h - dy - 1))
        switch mode {
        case "right": frames = [left, right]; column = dx; row = nil
        case "bottom": frames = [top, bottom]; column = nil; row = dy
        default: frames = [CGRect(origin: .zero, size: size)]; column = nil; row = nil
        }
    }
}

private struct TerminalTabSize: ViewModifier {
    let size: CGSize
    let visible: Bool
    @ViewState private var lastSize: CGSize?

    func body(content: Content) -> some View {
        let displayedSize = visible ? size : (lastSize ?? size)
        content
            .frame(width: displayedSize.width, height: displayedSize.height)
            .onChange(of: displayedSize, initial: true) { _, newSize in
                lastSize = newSize
            }
    }
}

struct TerminalWorkspace<Pane: View>: View {
    private struct TabDrag {
        let id: UUID
        let translation: CGFloat
        let location: CGPoint
    }

    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pane: (SSHConnection) -> Pane
    @ViewState private var sessionPickerIndex: Int?
    @ViewState private var sessionQuery = ""
    @ViewState private var tabDrag: TabDrag?
    @ViewState private var tabFrames: [UUID: CGRect] = [:]
    @ViewState private var stripFrames: [Int: CGRect] = [:]
    private let tabBarHeight: CGFloat = 26
    var body: some View {
        GeometryReader { geometry in
            let layout = TerminalPaneLayout(mode: model.splitMode, size: geometry.size, x: model.splitColumnFraction, y: model.splitRowFraction)
            let split = model.splitMode != "none"
            let groups = split ? model.splitGroups : [.init(tabs: model.tabs.map(\.id), selected: model.selectedTab)]
            let connections = Dictionary(uniqueKeysWithValues: model.tabs.map { ($0.id, $0) })
            ZStack(alignment: .topLeading) {
                // Keep a single view identity per connection as tabs move between groups.
                ForEach(model.tabs) { connection in
                    let index = groups.firstIndex { $0.selected == connection.id }
                    let frame = layout.frames[min(index ?? 0, layout.frames.count - 1)]
                    pane(connection)
                        .modifier(TerminalTabSize(
                            size: CGSize(width: frame.width, height: max(1, frame.height - tabBarHeight)),
                            visible: index != nil
                        ))
                        .clipped()
                        .offset(x: frame.minX, y: frame.minY + tabBarHeight)
                        .opacity(index != nil ? 1 : 0)
                        .allowsHitTesting(index != nil)
                        .accessibilityHidden(index == nil)
                        .simultaneousGesture(TapGesture().onEnded { model.selectTab(connection.id) })
                }
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                ForEach(layout.frames.indices, id: \.self) { index in
                    if groups.indices.contains(index) {
                        let frame = layout.frames[index]
                        let group = groups[index]
                        if group.tabs.isEmpty {
                            Color(nsColor: .windowBackgroundColor)
                                .overlay {
                                    emptyPaneActions(group, index: index)
                                }
                                .frame(width: frame.width, height: max(1, frame.height - tabBarHeight))
                                .contentShape(Rectangle())
                                .onTapGesture { model.focusGroup(index) }
                                .offset(x: frame.minX, y: frame.minY + tabBarHeight)
                        }
                        tabBar(group, connections: connections, index: index, layout: layout, groups: groups)
                            .frame(width: frame.width, height: tabBarHeight)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
                if let drag = tabDrag,
                   let target = layout.frames.indices.first(where: { $0 != groups.firstIndex(where: { $0.tabs.contains(drag.id) }) && layout.frames[$0].contains(drag.location) }) {
                    let frame = layout.frames[target]
                    Text("Move tab here")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .allowsHitTesting(false)
                        .zIndex(2)
                }
                if let x = layout.column {
                    Rectangle().fill(Color.clear).frame(width: 7, height: geometry.size.height)
                        .overlay { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
                        .contentShape(Rectangle()).offset(x: x - 3)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("mutyWorkspace")).onChanged { event in
                            model.splitColumnFraction = min(0.85, max(0.15, event.location.x / max(1, geometry.size.width)))
                        })
                        .onHover { inside in if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
                        .modifier(SplitDividerControls(label: "Resize columns", fraction: $model.splitColumnFraction,
                                                       decrease: .leftArrow, increase: .rightArrow))
                }
                if let y = layout.row {
                    Rectangle().fill(Color.black.opacity(0.001)).frame(maxWidth: .infinity).frame(height: 16)
                        .overlay { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1).allowsHitTesting(false) }
                        .contentShape(Rectangle()).offset(y: y - 8)
                        .zIndex(1)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("mutyWorkspace")).onChanged { event in
                            model.splitRowFraction = min(0.85, max(0.15, event.location.y / max(1, geometry.size.height)))
                        })
                        .onHover { inside in if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() } }
                        .modifier(SplitDividerControls(label: "Resize rows", fraction: $model.splitRowFraction,
                                                       decrease: .upArrow, increase: .downArrow))
                }
            }.sheetWithoutAnimation(isPresented: Binding(get: { sessionPickerIndex != nil }, set: { if !$0 { sessionPickerIndex = nil } })) {
                savedSessionPicker
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .coordinateSpace(name: "mutyWorkspace").clipped()
                .onPreferenceChange(TabFramesKey.self) { tabFrames = $0 }
                .onPreferenceChange(TabStripFramesKey.self) { stripFrames = $0 }
        }
    }

    private func emptyPaneActions(_ group: AppModel.TabGroup, index: Int) -> some View {
        VStack(spacing: 10) {
            Button("Open Saved Session…") {
                sessionQuery = ""
                sessionPickerIndex = index
            }
            Menu("Move Open Tab Here") {
                ForEach(model.tabs.filter { !group.tabs.contains($0.id) }) { connection in
                    Button(model.tabTitle(connection)) {
                        model.moveTab(connection.id, to: index)
                    }
                }
            }
            .disabled(!model.tabs.contains { !group.tabs.contains($0.id) })
            Button("New Local Shell") {
                model.focusGroup(index)
                var profile = SessionProfile()
                profile.connectionType = .localShell
                profile.name = "Local Shell"
                model.connect(profile, manual: true, temporary: true)
            }.buttonStyle(.borderless)
        }.fixedSize()
    }

    private func sessionMenu<MenuLabel: View>(_ group: AppModel.TabGroup, index: Int,
                                          @ViewBuilder label: () -> MenuLabel) -> some View {
        Menu {
            Button("Open Saved Session…") {
                sessionQuery = ""
                sessionPickerIndex = index
            }
            let otherTabs = model.tabs.filter { !group.tabs.contains($0.id) }
            if !otherTabs.isEmpty {
                Menu("Move Open Tab Here") {
                    ForEach(otherTabs) { connection in
                        Button(model.tabTitle(connection)) {
                            model.moveTab(connection.id, to: index)
                        }
                    }
                }
            }
        } label: { label() }
    }

    private var savedSessionPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open Saved Session").font(.headline)
            TextField("Search sessions or folders", text: $sessionQuery)
            SavedSessionPickerTree(model: model, search: sessionQuery) { profile in
                PaneSessionButton(profile: profile) { profile in
                    guard let index = sessionPickerIndex, model.splitGroups.indices.contains(index) else { return }
                    model.focusGroup(index)
                    sessionPickerIndex = nil
                    model.connect(profile)
                }
            }
            HStack { Spacer(); Button("Cancel") { sessionPickerIndex = nil }.keyboardShortcut(.cancelAction) }
        }.padding().frame(width: 420, height: 360)
    }

    private func tabBar(_ group: AppModel.TabGroup, connections: [UUID: SSHConnection], index: Int,
                        layout: TerminalPaneLayout, groups: [AppModel.TabGroup]) -> some View {
        let split = layout.frames.count > 1
        let drag = tabDrag.flatMap { group.tabs.contains($0.id) ? $0 : nil }
        let offset = drag.map { tabDragOffset($0.translation, id: $0.id, pane: index) } ?? 0
        let target = drag.flatMap { reorderTarget($0.id, offset: offset, in: group.tabs) }
        return HStack(spacing: 8) {
            PaneTabStrip(pane: index, tabs: group.tabs, selected: group.selected) {
                ForEach(group.tabs, id: \.self) { id in
                    if let connection = connections[id] {
                        let isDragged = drag?.id == id
                        SessionTab(connection: connection, model: model, selected: group.selected == id,
                                   activePane: !split || model.activeSplitIndex == index,
                                   select: { model.selectTab(id) }, close: { model.close(connection) },
                                   dragHandle: TabDragHandle(
                                       canStart: { stripFrames[index]?.contains($0) == true },
                                       select: { model.selectTab(id) },
                                       move: { translation, location in
                                           tabDrag = TabDrag(id: id, translation: translation, location: location)
                                       },
                                       end: { translation, location in
                                           tabDrag = nil
                                           finishTabDrag(id: id, pane: index, layout: layout, groups: groups,
                                                         translation: translation, location: location)
                                       },
                                       cancel: { if tabDrag?.id == id { tabDrag = nil } }
                                   ))
                            .id(id)
                            .background {
                                if isDragged { RoundedRectangle(cornerRadius: 7).fill(.bar) }
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                                    .opacity(isDragged ? 1 : 0)
                                    .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: isDragged)
                                    .transaction { transaction in
                                        // Animate only the highlight, outside the tab's position and gesture.
                                        transaction.disablesAnimations = reduceMotion
                                    }
                                    .allowsHitTesting(false)
                            }
                            .offset(x: tabOffset(id, drag: drag, offset: offset, target: target, tabs: group.tabs))
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(key: TabFramesKey.self, value: [
                                        id: geometry.frame(in: .named("mutyWorkspace"))
                                    ])
                                }
                            }
                            .zIndex(isDragged ? 1 : 0)
                        }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipped()
            if let id = group.selected, let connection = connections[id],
               connection.profile.connectionType == .ssh, !connection.profile.tunnelOnly,
               connection.profile.sshEnabled, connection.profile.sftpEnabled {
                SessionModePicker(connection: connection, model: model)
                    .fixedSize().layoutPriority(1).padding(.trailing, 8)
            }
            if let id = group.selected, let connection = connections[id],
               !connection.showingSFTP, !connection.profile.tunnelOnly {
                Button {
                    model.selectTab(id)
                    model.requestFind()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.plain)
                .help("Find in terminal (⌘F)")
                .accessibilityLabel("Find in terminal")
                .padding(.trailing, 8)
            }
            if split && !group.tabs.isEmpty {
                sessionMenu(group, index: index) {
                    Image(systemName: "chevron.down").accessibilityLabel("Open or Move Session")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .padding(.trailing, 8)
                .help("Open or Move Session")
            }
            if split {
                Button {
                    model.split("none")
                } label: {
                    Image(systemName: "rectangle")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Merge all tabs into a single pane")
                .accessibilityLabel("Merge all tabs into a single pane")
                .padding(.trailing, 8)
            } else if !group.tabs.isEmpty {
                Menu {
                    Button("Split Right") { model.split("right") }
                    Button("Split Down") { model.split("bottom") }
                } label: {
                    Label("Split", systemImage: "rectangle.split.2x1").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Split")
                .padding(.trailing, 8)
            }
        }
        .background(.bar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(split && model.activeSplitIndex == index ? Color.accentColor : Color(nsColor: .separatorColor))
                .frame(height: 1).allowsHitTesting(false)
        }
        .contentShape(Rectangle())
    }

    private func finishTabDrag(id: UUID, pane: Int, layout: TerminalPaneLayout, groups: [AppModel.TabGroup],
                               translation: CGFloat, location: CGPoint) {
        guard groups.indices.contains(pane), let source = groups[pane].tabs.firstIndex(of: id) else { return }
        if let destination = layout.frames.indices.first(where: { destination in
            guard destination != pane, groups.indices.contains(destination) else { return false }
            let frame = layout.frames[destination]
            let dropArea = frame
            return dropArea.contains(location)
        }) {
            let before = groups[destination].tabs.first {
                (tabFrames[$0]?.midX ?? -.infinity) > location.x
            }
            model.moveTab(id, to: destination, before: before)
            return
        }

        let tabs = groups[pane].tabs
        let offset = tabDragOffset(translation, id: id, pane: pane)
        guard let target = reorderTarget(id, offset: offset, in: tabs) else { return }
        if layout.frames.count == 1 {
            model.reorderTabs(from: id, to: tabs[target])
            return
        }
        let insertion = target > source ? target + 1 : target
        model.moveTab(id, to: pane, before: tabs.indices.contains(insertion) ? tabs[insertion] : nil)
    }

    private func tabDragOffset(_ translation: CGFloat, id: UUID, pane: Int) -> CGFloat {
        guard let frame = tabFrames[id], let strip = stripFrames[pane] else { return 0 }
        // A partly visible tab can start moving without snapping to a strip edge.
        let lower = min(0, strip.minX - frame.minX)
        let upper = max(0, strip.maxX - frame.maxX)
        return min(upper, max(lower, translation))
    }

    private func reorderTarget(_ id: UUID, offset: CGFloat, in tabs: [UUID]) -> Int? {
        guard offset != 0, let source = tabs.firstIndex(of: id), let frame = tabFrames[id] else { return nil }
        if offset > 0 {
            return tabs.indices.dropFirst(source + 1).last {
                guard let neighbor = tabFrames[tabs[$0]] else { return false }
                return frame.maxX + offset > neighbor.midX
            }
        }
        return tabs.indices.prefix(source).first {
            guard let neighbor = tabFrames[tabs[$0]] else { return false }
            return frame.minX + offset < neighbor.midX
        }
    }

    private func tabOffset(_ id: UUID, drag: TabDrag?, offset: CGFloat, target: Int?, tabs: [UUID]) -> CGFloat {
        guard let drag else { return 0 }
        if id == drag.id { return offset }
        guard let target, let source = tabs.firstIndex(of: drag.id),
              let index = tabs.firstIndex(of: id), let frame = tabFrames[drag.id] else { return 0 }
        let distance = frame.width + PaneTabStrip<EmptyView>.tabSpacing
        if index > source && index <= target { return -distance }
        if index < source && index >= target { return distance }
        return 0
    }
}

struct TabDragHandle: NSViewRepresentable {
    var frameInWorkspace = CGRect.zero
    let canStart: (CGPoint) -> Bool
    let select: () -> Void
    let move: (CGFloat, CGPoint) -> Void
    let end: (CGFloat, CGPoint) -> Void
    let cancel: () -> Void

    func workspaceFrame(_ frame: CGRect) -> Self {
        var handle = self
        handle.frameInWorkspace = frame
        return handle
    }

    func makeNSView(context: Context) -> HandleView {
        HandleView()
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.handle = self
    }

    final class HandleView: NSView {
        var handle: TabDragHandle?
        private var start: CGPoint?
        private var startInWorkspace = CGPoint.zero
        private var dragging = false
        override var isFlipped: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let handle else { return }
            let point = convert(event.locationInWindow, from: nil)
            let location = CGPoint(x: handle.frameInWorkspace.minX + point.x,
                                   y: handle.frameInWorkspace.minY + point.y)
            guard bounds.contains(point), handle.canStart(location) else { return }
            start = event.locationInWindow
            startInWorkspace = location
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start, let handle else { return }
            let delta = event.locationInWindow.x - start.x
            let verticalDelta = event.locationInWindow.y - start.y
            guard dragging || max(abs(delta), abs(verticalDelta)) >= 3 else { return }
            dragging = true
            handle.move(delta, CGPoint(x: startInWorkspace.x + delta,
                                       y: startInWorkspace.y - (event.locationInWindow.y - start.y)))
        }

        override func mouseUp(with event: NSEvent) {
            guard let start, let handle else { return }
            self.start = nil
            let point = event.locationInWindow
            if dragging {
                dragging = false
                let delta = point.x - start.x
                handle.end(delta, CGPoint(x: startInWorkspace.x + delta,
                                          y: startInWorkspace.y - (point.y - start.y)))
            } else if bounds.contains(convert(point, from: nil)) {
                handle.select()
            }
        }

        override func viewWillMove(toWindow window: NSWindow?) {
            super.viewWillMove(toWindow: window)
            guard window !== self.window else { return }
            start = nil
            if dragging {
                dragging = false
                let cancel = handle?.cancel
                DispatchQueue.main.async { cancel?() }
            }
        }
    }
}

private enum TabFramesKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private enum TabStripFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] { [:] }
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

struct SavedSessionPickerTree<Row: View>: View {
    @ObservedObject var model: AppModel
    let search: String
    @ViewBuilder var row: (SessionProfile) -> Row
    @AppStorage("sessionManagerFontSize") private var managerFontSize = 12

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let profiles = query.isEmpty
            ? model.profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            : SavedSessionSearch.matches(model.profiles, query: query)
        if profiles.isEmpty {
            Text(query.isEmpty ? "No saved sessions" : "No matching sessions")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    PaneSessionBranch(parent: nil, profiles: profiles, searching: !query.isEmpty, model: model, row: row)
                }
                .disclosureGroupStyle(SavedSessionDisclosureStyle())
                .padding(.horizontal, 6)
            }
            .font(.system(size: CGFloat(min(15, max(10, managerFontSize)))))
            .controlSize(.small)
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)
            .persistentScrollIndicators()
        }
    }
}

private struct SavedSessionDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    configuration.label
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    configuration.content
                }
                .disclosureGroupStyle(SavedSessionDisclosureStyle())
                .padding(.leading, 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PaneSessionBranch<Row: View>: View {
    let parent: String?
    let profiles: [SessionProfile]
    let searching: Bool
    @ObservedObject var model: AppModel
    @ViewBuilder var row: (SessionProfile) -> Row

    private var children: [String] {
        let prefix = parent.map { $0 + "/" } ?? ""
        return Set(profiles.compactMap { profile -> String? in
            guard let folder = profile.folder, folder.hasPrefix(prefix),
                  let next = folder.dropFirst(prefix.count).split(separator: "/").first else { return nil }
            return prefix + next
        }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        ForEach(children, id: \.self) { folder in
            PaneSessionFolder(folder: folder, profiles: profiles, model: model, searching: searching, row: row)
        }
        ForEach(profiles.filter { $0.folder == parent }) { profile in
            row(profile)
        }
    }
}

struct PaneSessionButton: View {
    let profile: SessionProfile
    let select: (SessionProfile) -> Void

    var body: some View {
        Button { select(profile) } label: {
            HStack(spacing: 8) {
                SessionProfileIcon(profile: profile)
                VStack(alignment: .leading) {
                    Text(profile.name)
                    Text(profile.endpoint).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.plain)
    }
}

extension PaneSessionBranch where Row == PaneSessionButton {
    init(parent: String?, profiles: [SessionProfile], searching: Bool, model: AppModel, select: @escaping (SessionProfile) -> Void) {
        self.init(parent: parent, profiles: profiles, searching: searching, model: model, row: {
            PaneSessionButton(profile: $0, select: select)
        })
    }
}

private struct PaneSessionFolder<Row: View>: View {
    @ObservedObject var model: AppModel
    let folder: String
    let profiles: [SessionProfile]
    let row: (SessionProfile) -> Row
    let searching: Bool
    @ViewState private var expanded: Bool

    init(folder: String, profiles: [SessionProfile], model: AppModel, searching: Bool, row: @escaping (SessionProfile) -> Row) {
        self.model = model
        self.folder = folder
        self.profiles = profiles
        self.row = row
        self.searching = searching
        _expanded = State(initialValue: searching)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            AnyView(PaneSessionBranch(parent: folder, profiles: profiles, searching: searching, model: model, row: row))
        } label: {
            Label { Text(String(folder.split(separator: "/").last ?? "")).foregroundStyle(.primary).lineLimit(1) } icon: {
                FolderIconView(icon: model.folderIcon(folder), color: model.folderColor(folder).map(sessionColor) ?? .blue)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
        .onChange(of: searching) { _, searching in expanded = searching }
        .onChange(of: profiles.map(\.id)) { _, _ in
            if searching { expanded = true }
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

private struct SplitDividerControls: ViewModifier {
    let label: String
    @Binding var fraction: CGFloat
    let decrease: SwiftUI.KeyEquivalent
    let increase: SwiftUI.KeyEquivalent

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(decrease) { adjust(-0.05); return .handled }
            .onKeyPress(increase) { adjust(0.05); return .handled }
            .accessibilityLabel(label)
            .accessibilityValue(Double(fraction).formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjust(0.05)
                case .decrement: adjust(-0.05)
                @unknown default: break
                }
            }
    }

    private func adjust(_ delta: CGFloat) {
        let next = min(0.85, max(0.15, fraction + delta))
        guard next != fraction else { return }
        fraction = next
    }
}

private struct PaneTabStrip<Content: View>: View {
    static var tabSpacing: CGFloat { 2 }
    let pane: Int
    let tabs: [UUID]
    let selected: UUID?
    @ViewBuilder var content: () -> Content
    @ViewState private var contentWidth: CGFloat = 0
    @StateObject private var scrolling = TabStripScrolling()

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                let overflowing = contentWidth > geometry.size.width
                HStack(spacing: 2) {
                    if overflowing {
                        Button {
                            scrolling.scroll(direction: -1)
                        } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.plain).help("Scroll tabs left")
                        .accessibilityLabel("Scroll tabs left")
                    }
                    ScrollView(.horizontal) {
                        HStack(spacing: Self.tabSpacing) { content() }
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(TabStripScrollLocator(scrolling: scrolling))
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .scrollIndicators(.hidden)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .background {
                        GeometryReader { viewport in
                            Color.clear.preference(key: TabStripFramesKey.self, value: [
                                pane: viewport.frame(in: .named("mutyWorkspace"))
                            ])
                        }
                    }
                    .clipped()
                    if overflowing {
                        Button {
                            scrolling.scroll(direction: 1)
                        } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(.plain).help("Scroll tabs right")
                        .accessibilityLabel("Scroll tabs right")
                    }
                }
                .frame(height: geometry.size.height)
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                .onChange(of: selected, initial: true) { _, id in reveal(id, proxy: proxy) }
                .onChange(of: tabs) { _, _ in reveal(selected, proxy: proxy) }
                .onChange(of: geometry.size.width) { _, _ in reveal(selected, proxy: proxy) }
                .onChange(of: overflowing) { _, _ in reveal(selected, proxy: proxy) }
            }
        }
    }

    private func reveal(_ id: UUID?, proxy: ScrollViewProxy) {
        guard let id else { return }
        proxy.scrollTo(id, anchor: .center)
    }
}

private final class TabStripScrolling: ObservableObject {
    weak var scrollView: NSScrollView?
    func scroll(direction: CGFloat) {
        guard let scrollView, let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let x = min(max(0, document.bounds.width - clip.bounds.width),
                    max(0, clip.bounds.minX + direction * clip.bounds.width * 0.75))
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
    }
}

private struct TabStripScrollLocator: NSViewRepresentable {
    let scrolling: TabStripScrolling
    func makeNSView(context: Context) -> Locator { Locator() }
    func updateNSView(_ view: Locator, context: Context) {
        view.scrolling = scrolling
        view.locate()
    }
    final class Locator: NSView {
        weak var scrolling: TabStripScrolling?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); locate() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func locate() {
            scrolling?.scrollView = enclosingScrollView
        }
    }
}
