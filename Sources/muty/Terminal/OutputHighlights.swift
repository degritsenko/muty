import Observation
import SwiftUI
import AppKit

struct OutputHighlightRule: Codable, Identifiable {
    /// Rule format written by an earlier highlighting attempt (`patternType` instead of the
    /// `wholeWord`/`isRegex` pair). Loaded and migrated so saved rules keep their meaning.
    private enum LegacyPatternType: String, Codable {
        case wholeWord = "Whole Word"
        case literal = "Literal"
        case regex = "Regex"
    }

    private enum CodingKeys: String, CodingKey {
        case id, pattern, color, enabled, wholeWord, isRegex, isIPv6, patternType
    }

    static let ipv4Pattern = #"(?<![\w.])(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(?:\.(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])){3}(?!\w|\.[0-9])"#
    static var ipv6: Self {
        var rule = Self(pattern: "IPv6", color: "Magenta")
        rule.isIPv6 = true
        return rule
    }

    enum MatchMode {
        case text, regex, ipv4, ipv6
        var isAddress: Bool { self == .ipv4 || self == .ipv6 }
    }

    var matchMode: MatchMode {
        if isIPv6 { return .ipv6 }
        guard isRegex == true else { return .text }
        return pattern == Self.ipv4Pattern ? .ipv4 : .regex
    }

    var displayPattern: String {
        switch matchMode {
        case .ipv4: return "IPv4"
        case .ipv6: return "IPv6"
        case .text, .regex: return pattern.isEmpty ? "Empty pattern" : pattern
        }
    }

    var matchLabel: String {
        switch matchMode {
        case .ipv4, .ipv6: return "Address"
        case .regex: return "Regex"
        case .text: return wholeWord == true ? "Whole word" : "Text"
        }
    }

    var id = UUID()
    var pattern: String
    var color = "Red"
    var enabled = true
    var wholeWord: Bool?
    var isRegex: Bool?
    var isIPv6 = false
    fileprivate private(set) var wasMigrated = false

    init(pattern: String, color: String = "Red", enabled: Bool = true,
         wholeWord: Bool? = nil, isRegex: Bool? = nil) {
        self.pattern = pattern
        self.color = color
        self.enabled = enabled
        self.wholeWord = wholeWord
        self.isRegex = isRegex
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        pattern = try container.decodeIfPresent(String.self, forKey: .pattern) ?? ""
        color = try container.decodeIfPresent(String.self, forKey: .color) ?? "Red"
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        wholeWord = try container.decodeIfPresent(Bool.self, forKey: .wholeWord)
        isRegex = try container.decodeIfPresent(Bool.self, forKey: .isRegex)
        isIPv6 = try container.decodeIfPresent(Bool.self, forKey: .isIPv6) ?? false
        if let legacy = try container.decodeIfPresent(LegacyPatternType.self, forKey: .patternType) {
            wasMigrated = true
            switch legacy {
            case .wholeWord:
                wholeWord = true
                isRegex = nil
            case .literal:
                wholeWord = nil
                isRegex = nil
            case .regex:
                wholeWord = nil
                isRegex = true
            }
        }
        if !isIPv6, isRegex == true, pattern == #"\b\d{1,3}(?:\.\d{1,3}){3}\b"# {
            pattern = Self.ipv4Pattern
            wasMigrated = true
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if isIPv6 { try container.encode(true, forKey: .isIPv6) }
        try container.encode(id, forKey: .id)
        try container.encode(pattern, forKey: .pattern)
        try container.encode(color, forKey: .color)
        try container.encode(enabled, forKey: .enabled)
        try container.encodeIfPresent(wholeWord, forKey: .wholeWord)
        try container.encodeIfPresent(isRegex, forKey: .isRegex)
    }
}

@MainActor
@Observable
final class OutputHighlightStore {
    static let shared = OutputHighlightStore()
    nonisolated static let maxRules = 96

    private enum Keys {
        static let enabled = "outputHighlightsEnabled"
        static let rules = "outputHighlightRules"
    }

    private static let ipv4 = OutputHighlightRule(
        pattern: OutputHighlightRule.ipv4Pattern,
        color: "Magenta", isRegex: true
    )
    static let defaultRules: [OutputHighlightRule] = {
        let keywords: Set<String> = [
            "ERROR", "FATAL", "CRITICAL", "PANIC", "WARNING", "WARN", "OK", "SUCCESS",
            "INFO", "DEBUG", "TRACE", "PERMISSION DENIED", "CONNECTION REFUSED", "TIMED OUT",
            "OUT OF MEMORY", "NO SUCH FILE", "ERR", "FAIL", "FAILED", "FAILURE", "EXCEPTION",
            "TIMEOUT", "UNREACHABLE", "DENIED", "NO SPACE LEFT ON DEVICE", "NOT FOUND", "NOTICE",
            "SUCCESS=FALSE"
        ]
        return commonRules.filter { keywords.contains($0.pattern) } + [ipv4, .ipv6]
    }()

    // Expanded preset for users who want more keywords.
    static let commonRules: [OutputHighlightRule] = [
        .init(pattern: "ERROR", wholeWord: true),
        .init(pattern: "ERR", wholeWord: true),
        .init(pattern: "FAIL", wholeWord: true),
        .init(pattern: "FAILED", wholeWord: true),
        .init(pattern: "FAILURE", wholeWord: true),
        .init(pattern: "FATAL", wholeWord: true),
        .init(pattern: "CRITICAL", wholeWord: true),
        .init(pattern: "PANIC", wholeWord: true),
        .init(pattern: "EXCEPTION", wholeWord: true),
        .init(pattern: "DENIED", wholeWord: true),
        .init(pattern: "REFUSED", wholeWord: true),
        .init(pattern: "TIMEOUT", wholeWord: true),
        .init(pattern: "TIMED OUT", wholeWord: true),
        .init(pattern: "UNREACHABLE", wholeWord: true),
        .init(pattern: "PERMISSION DENIED", wholeWord: true),
        .init(pattern: "CONNECTION REFUSED", wholeWord: true),
        .init(pattern: "SEGMENTATION FAULT", wholeWord: true),
        .init(pattern: "OUT OF MEMORY", wholeWord: true),
        .init(pattern: "CORRUPTED", wholeWord: true),
        .init(pattern: "INVALID", wholeWord: true),
        .init(pattern: "UNSUPPORTED", wholeWord: true),
        .init(pattern: "ABORTED", wholeWord: true),
        .init(pattern: "NOT PERMITTED", wholeWord: true),
        .init(pattern: "NO SUCH FILE", wholeWord: true),
        .init(pattern: "OUT OF SPACE", wholeWord: true),
        .init(pattern: "NO SPACE LEFT ON DEVICE", wholeWord: true),
        .init(pattern: "CONNECTION RESET", wholeWord: true),
        .init(pattern: "BROKEN PIPE", wholeWord: true),
        .init(pattern: "NO ROUTE TO HOST", wholeWord: true),
        .init(pattern: "READ-ONLY FILE SYSTEM", wholeWord: true),
        .init(pattern: "DISK QUOTA EXCEEDED", wholeWord: true),
        .init(pattern: "KILLED", wholeWord: true),
        .init(pattern: "OOM", wholeWord: true),
        .init(pattern: "CRASHLOOPBACKOFF", wholeWord: true),
        .init(pattern: "IMAGEPULLBACKOFF", wholeWord: true),
        .init(pattern: "ERRIMAGEPULL", wholeWord: true),
        .init(pattern: "OOMKILLED", wholeWord: true),
        .init(pattern: "EVICTED", wholeWord: true),
        .init(pattern: "FORBIDDEN", wholeWord: true),
        .init(pattern: "UNAUTHORIZED", wholeWord: true),
        .init(pattern: "MISSING", wholeWord: true),
        .init(pattern: "MISMATCH", wholeWord: true),
        .init(pattern: "NOT ALLOWED", wholeWord: true),
        .init(pattern: "SUCCESS=FALSE", wholeWord: true),
        .init(pattern: "WARNING", color: "Yellow", wholeWord: true),
        .init(pattern: "WARN", color: "Yellow", wholeWord: true),
        .init(pattern: "CANNOT", color: "Yellow", wholeWord: true),
        .init(pattern: "COULD NOT", color: "Yellow", wholeWord: true),
        .init(pattern: "UNABLE TO", color: "Yellow", wholeWord: true),
        .init(pattern: "NOT FOUND", color: "Yellow", wholeWord: true),
        .init(pattern: "UNEXPECTED", color: "Yellow", wholeWord: true),
        .init(pattern: "UNKNOWN", color: "Yellow", wholeWord: true),
        .init(pattern: "DISABLED", color: "Yellow", wholeWord: true),
        .init(pattern: "DISCONNECTED", color: "Yellow", wholeWord: true),
        .init(pattern: "DEPRECATED", color: "Yellow", wholeWord: true),
        .init(pattern: "RETRY", color: "Yellow", wholeWord: true),
        .init(pattern: "RETRYING", color: "Yellow", wholeWord: true),
        .init(pattern: "PENDING", color: "Yellow", wholeWord: true),
        .init(pattern: "TERMINATED", color: "Yellow", wholeWord: true),
        .init(pattern: "STOPPED", color: "Yellow", wholeWord: true),
        .init(pattern: "CONNECTION CLOSED", color: "Yellow", wholeWord: true),
        .init(pattern: "EXPIRED", color: "Yellow", wholeWord: true),
        .init(pattern: "UNHEALTHY", color: "Yellow", wholeWord: true),
        .init(pattern: "DEGRADED", color: "Yellow", wholeWord: true),
        .init(pattern: "NOT READY", color: "Yellow", wholeWord: true),
        .init(pattern: "NOT CONNECTED", color: "Yellow", wholeWord: true),
        .init(pattern: "NOT HEALTHY", color: "Yellow", wholeWord: true),
        .init(pattern: "NOT RUNNING", color: "Yellow", wholeWord: true),
        .init(pattern: "NOT ENABLED", color: "Yellow", wholeWord: true),
        .init(pattern: "SUCCESS", color: "Green", wholeWord: true),
        .init(pattern: "SUCCESSFUL", color: "Green", wholeWord: true),
        .init(pattern: "SUCCEEDED", color: "Green", wholeWord: true),
        .init(pattern: "OK", color: "Green", wholeWord: true),
        .init(pattern: "ACCEPTED", color: "Green", wholeWord: true),
        .init(pattern: "ALLOWED", color: "Green", wholeWord: true),
        .init(pattern: "ENABLED", color: "Green", wholeWord: true),
        .init(pattern: "CONNECTED", color: "Green", wholeWord: true),
        .init(pattern: "READY", color: "Green", wholeWord: true),
        .init(pattern: "DONE", color: "Green", wholeWord: true),
        .init(pattern: "PASSED", color: "Green", wholeWord: true),
        .init(pattern: "HEALTHY", color: "Green", wholeWord: true),
        .init(pattern: "RUNNING", color: "Green", wholeWord: true),
        .init(pattern: "COMPLETED", color: "Green", wholeWord: true),
        .init(pattern: "RESOLVED", color: "Green", wholeWord: true),
        .init(pattern: "INFO", color: "Cyan", wholeWord: true),
        .init(pattern: "NOTICE", color: "Cyan", wholeWord: true),
        .init(pattern: "DEBUG", color: "Blue", wholeWord: true),
        .init(pattern: "TRACE", color: "Purple", wholeWord: true),
        .init(pattern: "LOCALHOST", color: "Magenta", wholeWord: true),
        ipv4, .ipv6
    ]

    private let defaults: UserDefaults
    var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Keys.enabled) }
    }
    var rules: [OutputHighlightRule] {
        didSet {
            if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: Keys.rules) }
            rebuildRuleSet()
        }
    }
    private(set) var ruleSet = OutputHighlightRuleSet(rules: [])

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // An absent key means the feature was never deliberately disabled, so
        // highlighting starts enabled and only an explicit opt-out turns it off.
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        if let data = defaults.data(forKey: Keys.rules),
           let decoded = try? JSONDecoder().decode([OutputHighlightRule].self, from: data) {
            var ids = Set<UUID>()
            rules = decoded.map { rule in
                if ids.insert(rule.id).inserted { return rule }
                var copy = rule
                copy.id = UUID()
                return copy
            }
            if ids.count != decoded.count || decoded.contains(where: \.wasMigrated),
               let normalized = try? JSONEncoder().encode(rules) {
                defaults.set(normalized, forKey: Keys.rules)
            }
        } else {
            rules = Self.defaultRules
        }
        rebuildRuleSet()
    }

    private var missingCommonRules: [OutputHighlightRule] {
        Self.commonRules.filter { preset in
            !rules.contains { $0.isIPv6 == preset.isIPv6 && $0.pattern.caseInsensitiveCompare(preset.pattern) == .orderedSame }
        }
    }

    var canAddExpandedRules: Bool {
        rules.count < Self.maxRules && !missingCommonRules.isEmpty
    }

    func addExpandedRules() {
        var updated = rules
        for var rule in missingCommonRules.prefix(max(0, Self.maxRules - updated.count)) {
            rule.id = UUID()
            updated.append(rule)
        }
        rules = updated
    }

    private func rebuildRuleSet() {
        ruleSet = OutputHighlightRuleSet(rules: Array(rules.prefix(Self.maxRules)))
    }

    static func color(_ name: String) -> NSColor {
        switch name {
        case "Orange": return .systemOrange
        case "Yellow": return .systemYellow
        case "Green": return .systemGreen
        case "Cyan": return .systemCyan
        case "Blue": return .systemBlue
        case "Magenta": return .magenta
        case "Purple": return .systemPurple
        default: return .systemRed
        }
    }
}

struct OutputHighlightSettings: View {
    @Bindable private var store = OutputHighlightStore.shared
    @ViewState private var selectedRuleID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Syntax Highlighting")
            SettingsSwitch("Highlight terminal output", isOn: $store.enabled,
                           hint: "Highlighting applies to new terminal output.")
                .settingsGroup()
                .help("Matches are case-insensitive. Only foreground color changes; copied text and logs are unchanged.")
            ruleTable
            HStack {
                Button("Add Rule") { edit(OutputHighlightRule(pattern: "")) }.dialogTabStop().disabled(store.rules.count >= OutputHighlightStore.maxRules)
                Button("Add Expanded Rules") {
                    store.addExpandedRules()
                }.dialogTabStop().disabled(!store.canAddExpandedRules)
                Spacer()
                Button("Restore Defaults…") {
                    ModalPresentation.schedule {
                        let panel = ConfirmationPanel(title: "Restore Default Highlight Rules?",
                                                      text: "This replaces all highlight rules, including custom rules.",
                                                      buttons: ["Restore Defaults", "Cancel"], defaultIndex: 1, cancelIndex: 1)
                        if panel.run() == .alertFirstButtonReturn { store.rules = OutputHighlightStore.defaultRules }
                    }
                }.dialogTabStop()
            }
        }.padding(SettingsStyle.pageInset)
    }

    private func edit(_ rule: OutputHighlightRule) {
        ModalPresentation.schedule {
            let panel = CancellableModalPanel(title: "Highlight Rule", width: 460, height: 320)
            let editor = HighlightRuleEditor(rule: rule, save: { [weak panel] updated in
                if let index = store.rules.firstIndex(where: { $0.id == updated.id }) { store.rules[index] = updated }
                else if store.rules.count < OutputHighlightStore.maxRules { store.rules.append(updated) }
                panel?.finish(.OK)
            }, cancel: { [weak panel] in panel?.finish(.cancel) })
            let host = NSHostingView(rootView: editor.dialogTabOrder().fixedSize())
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            panel.run()
        }
    }

    private var ruleTable: some View {
        Table(store.rules, selection: $selectedRuleID) {
            TableColumn("") { rule in
                Toggle("Enabled", isOn: Binding(get: { rule.enabled }, set: { enabled in
                    if let index = store.rules.firstIndex(where: { $0.id == rule.id }) {
                        store.rules[index].enabled = enabled
                    }
                }))
                .toggleStyle(.checkbox).controlSize(.small).labelsHidden().dialogTabStop()
                .accessibilityLabel("Enable \(rule.displayPattern)").help("Enable rule")
            }.width(24)
            TableColumn("Pattern") { rule in
                Text(verbatim: rule.displayPattern)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(rule.displayPattern)
            }
            TableColumn("Color") { rule in
                HStack(spacing: 6) {
                    Circle().fill(Color(nsColor: OutputHighlightStore.color(rule.color))).frame(width: 8, height: 8)
                    Text(rule.color).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }.width(94)
            TableColumn("Match") { rule in
                Text(rule.matchLabel)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.width(90)
        }
        .dialogTabStop()
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let rule = store.rules.first(where: { ids.contains($0.id) }) {
                Button("Edit…") { edit(rule) }
                Button("Duplicate") {
                    var copy = rule
                    copy.id = UUID()
                    edit(copy)
                }.disabled(store.rules.count >= OutputHighlightStore.maxRules)
                Divider()
                Button("Delete…", role: .destructive) { confirmDelete(rule) }
            }
        } primaryAction: { ids in
            if let rule = store.rules.first(where: { ids.contains($0.id) }) { edit(rule) }
        }
        .persistentListScroller()
        .settingsGroup(padding: 4)
    }

    private func confirmDelete(_ rule: OutputHighlightRule) {
        ModalPresentation.schedule {
            let panel = ConfirmationPanel(title: "Delete Highlight Rule?", text: rule.displayPattern,
                                          buttons: ["Delete", "Cancel"], defaultIndex: 1, cancelIndex: 1)
            if panel.run() == .alertFirstButtonReturn { store.rules.removeAll { $0.id == rule.id } }
        }
    }
}

private struct HighlightRuleEditor: View {
    @AppStorage("terminalTheme") private var theme = TerminalColorScheme.mutyDark.rawValue
    @ViewState private var rule: OutputHighlightRule
    @ViewState private var mode: OutputHighlightRule.MatchMode
    @ViewState private var customPreview: String?
    let save: (OutputHighlightRule) -> Void
    let cancel: () -> Void

    init(rule: OutputHighlightRule, save: @escaping (OutputHighlightRule) -> Void, cancel: @escaping () -> Void) {
        _rule = State(initialValue: rule)
        _mode = State(initialValue: rule.matchMode)
        self.save = save
        self.cancel = cancel
    }

    private var configuredRule: OutputHighlightRule {
        var result = rule
        result.isIPv6 = mode == .ipv6
        result.isRegex = mode == .regex || mode == .ipv4
        if mode != .text { result.wholeWord = false }
        if mode == .ipv4 { result.pattern = OutputHighlightRule.ipv4Pattern }
        if mode == .ipv6 { result.pattern = "IPv6" }
        return result
    }

    private var previewText: String {
        if let customPreview { return customPreview }
        switch mode {
        case .text:
            return rule.pattern.isEmpty ? "ERROR: connection failed" : "[12:34:56] \(rule.pattern)"
        case .ipv4:
            return "Connection from 192.168.1.10:22"
        case .ipv6:
            return "Connection from [2001:db8::1]:443"
        case .regex:
            return "ERROR: connection failed 192.168.1.10:22"
        }
    }

    private var regexError: String? {
        guard mode == .regex, !rule.pattern.isEmpty else { return nil }
        do { _ = try NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]); return nil }
        catch { return error.localizedDescription }
    }
    private func preview(_ text: String, color: Color) -> AttributedString {
        var result = AttributedString(text)
        var enabledRule = configuredRule; enabledRule.enabled = true
        let bytes = Array(text.utf8)
        let matches = OutputHighlightRuleSet(rules: [enabledRule]).matches(in: bytes, text: text, leadingBoundary: true, trailingBoundary: true)
        for match in matches {
            guard let lowerUTF8 = text.utf8.index(text.utf8.startIndex, offsetBy: match.range.lowerBound, limitedBy: text.utf8.endIndex),
                  let upperUTF8 = text.utf8.index(text.utf8.startIndex, offsetBy: match.range.upperBound, limitedBy: text.utf8.endIndex),
                  let lower = String.Index(lowerUTF8, within: text), let upper = String.Index(upperUTF8, within: text),
                  let start = AttributedString.Index(lower, within: result), let end = AttributedString.Index(upper, within: result) else { continue }
            result[start..<end].foregroundColor = color
        }
        return result
    }
    var body: some View {
        let scheme = TerminalColorScheme.resolve(theme)
        let color = Color(nsColor: scheme.highlightColor(rule.color))
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            Grid(alignment: .leading, horizontalSpacing: SettingsStyle.columnSpacing, verticalSpacing: SettingsStyle.rowSpacing) {
                GridRow {
                    Text("Match")
                    Picker("Match", selection: $mode) {
                        Text("Text").tag(OutputHighlightRule.MatchMode.text)
                        Text("Regular expression").tag(OutputHighlightRule.MatchMode.regex)
                        Text("IPv4 address").tag(OutputHighlightRule.MatchMode.ipv4)
                        Text("IPv6 address").tag(OutputHighlightRule.MatchMode.ipv6)
                    }.labelsHidden().dialogTabStop()
                }
                if !mode.isAddress {
                    TextField("Pattern", text: $rule.pattern).dialogTabStop()
                    if let regexError { Text(regexError).font(.caption).foregroundStyle(.secondary) }
                    SettingsSwitch("Whole word", isOn: Binding(get: { mode == .text && rule.wholeWord == true }, set: { rule.wholeWord = $0 })).disabled(mode == .regex)
                }
                GridRow {
                    Text("Color")
                    HStack {
                        Picker("Color", selection: $rule.color) {
                            ForEach(["Red", "Yellow", "Green", "Cyan", "Blue", "Magenta", "Purple", "Orange"], id: \.self) { Text($0).tag($0) }
                        }.labelsHidden().dialogTabStop()
                        Circle().fill(color).frame(width: 10, height: 10).accessibilityHidden(true)
                    }
                }
                SettingsSwitch("Enabled", isOn: $rule.enabled)
            }
            .settingsGroup()
            SettingsSection {
                TextField("Preview text", text: Binding(get: { previewText }, set: { customPreview = $0 })).dialogTabStop()
                Text(preview(previewText, color: color))
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color(nsColor: scheme.foreground))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color(nsColor: scheme.background), in: RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius))
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).dialogTabStop().keyboardShortcut(.cancelAction)
                Button("Save") { save(configuredRule) }.dialogTabStop().keyboardShortcut(.defaultAction)
                    .disabled(!mode.isAddress && (rule.pattern.isEmpty || regexError != nil))
            }
        }.padding(SettingsStyle.pageInset).frame(width: 460)
    }
}
