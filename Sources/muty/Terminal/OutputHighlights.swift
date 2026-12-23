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

    enum MatchMode { case text, regex, ipv6 }
    var matchMode: MatchMode {
        get { isIPv6 ? .ipv6 : isRegex == true ? .regex : .text }
        set {
            isIPv6 = newValue == .ipv6
            isRegex = newValue == .regex
            if newValue != .text { wholeWord = false }
        }
    }

    var id = UUID()
    var pattern: String
    var color = "Red"
    var enabled = true
    var wholeWord: Bool?
    var isRegex: Bool?
    var isIPv6 = false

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
            // Rules saved by an earlier implementation used a `patternType` schema. The
            // decoder migrates them; rewrite the stored JSON once so the old shape is gone.
            if ids.count != decoded.count || data.range(of: Data("\"patternType\"".utf8)) != nil,
               let normalized = try? JSONEncoder().encode(rules) {
                defaults.set(normalized, forKey: Keys.rules)
            }
        } else {
            rules = Self.defaultRules
        }
        rebuildRuleSet()
    }

    private var legacyIPv4Index: Int? {
        rules.firstIndex { $0.isRegex == true && $0.pattern == #"\b\d{1,3}(?:\.\d{1,3}){3}\b"# }
    }

    private var missingCommonRules: [OutputHighlightRule] {
        Self.commonRules.filter { preset in
            !rules.contains { $0.isIPv6 == preset.isIPv6 && $0.pattern.caseInsensitiveCompare(preset.pattern) == .orderedSame }
        }
    }

    var canAddExpandedRules: Bool {
        legacyIPv4Index != nil || (rules.count < Self.maxRules && !missingCommonRules.isEmpty)
    }

    func addExpandedRules() {
        var updated = rules
        let legacyIndex = legacyIPv4Index
        if let legacyIndex {
            if updated.contains(where: { $0.isRegex == true && $0.pattern == Self.ipv4.pattern }) {
                updated.remove(at: legacyIndex)
            } else {
                updated[legacyIndex].pattern = Self.ipv4.pattern
            }
        }
        let additions = missingCommonRules.filter { legacyIndex == nil || $0.pattern != Self.ipv4.pattern }
        for var rule in additions.prefix(max(0, Self.maxRules - updated.count)) {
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
    @ViewState private var editing: OutputHighlightRule?
    @ViewState private var deleting: OutputHighlightRule?
    @ViewState private var restoringDefaults = false

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Syntax Highlighting")
            SettingsSwitch("Highlight terminal output", isOn: $store.enabled,
                           hint: "Highlighting applies to new terminal output.")
                .settingsGroup()
                .help("Matches are case-insensitive. Only foreground color changes; copied text and logs are unchanged.")
            List(selection: $selectedRuleID) {
                ForEach($store.rules) { $rule in
                    HStack {
                        Toggle("Enabled", isOn: $rule.enabled).labelsHidden().help("Enable rule")
                        Text(rule.pattern.isEmpty ? "Empty pattern" : rule.pattern).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Circle().fill(Color(nsColor: OutputHighlightStore.color(rule.color))).frame(width: 9, height: 9)
                        Text(rule.color).frame(width: 65, alignment: .leading)
                        Text(rule.isIPv6 ? "Address" : rule.isRegex == true ? "Regex" : (rule.wholeWord == true ? "Whole word" : "Text"))
                            .font(.caption).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                        Button("Edit") { editing = rule }
                        Menu {
                            Button("Duplicate") {
                                var copy = rule; copy.id = UUID(); editing = copy
                            }.disabled(store.rules.count >= OutputHighlightStore.maxRules)
                            Button("Delete…", role: .destructive) { deleting = rule }
                        } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().help("Rule actions")
                    }
                    .contentShape(Rectangle())
                    .tag(rule.id)
                }
            }
            .settingsList()
            HStack {
                Button("Add Rule") { editing = OutputHighlightRule(pattern: "") }.disabled(store.rules.count >= OutputHighlightStore.maxRules)
                Button("Add Expanded Rules") {
                    store.addExpandedRules()
                }.disabled(!store.canAddExpandedRules)
                Spacer()
                Button("Restore Defaults…") { restoringDefaults = true }
            }
        }.padding(SettingsStyle.pageInset)
        .sheetWithoutAnimation(item: $editing) { rule in
            HighlightRuleEditor(rule: rule) { updated in
                if let index = store.rules.firstIndex(where: { $0.id == updated.id }) { store.rules[index] = updated }
                else if store.rules.count < OutputHighlightStore.maxRules { store.rules.append(updated) }
            }
        }
        .alert("Delete Highlight Rule?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete", role: .destructive) {
                if let id = deleting?.id { store.rules.removeAll { $0.id == id } }
                deleting = nil
            }
        } message: { Text(deleting?.pattern ?? "") }
        .alert("Restore Default Highlight Rules?", isPresented: $restoringDefaults) {
            Button("Cancel", role: .cancel) {}
            Button("Restore Defaults", role: .destructive) { store.rules = OutputHighlightStore.defaultRules }
        } message: {
            Text("This replaces all highlight rules, including custom rules.")
        }
        .withoutPresentationAnimation(when: [deleting != nil, restoringDefaults])
    }
}

private struct HighlightRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState private var rule: OutputHighlightRule
    @ViewState private var previewText = "ERROR: connection failed [2001:db8::1]:443"
    let save: (OutputHighlightRule) -> Void

    init(rule: OutputHighlightRule, save: @escaping (OutputHighlightRule) -> Void) {
        _rule = State(initialValue: rule); self.save = save
    }
    private var regexError: String? {
        guard rule.isRegex == true, !rule.pattern.isEmpty else { return nil }
        do { _ = try NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]); return nil }
        catch { return error.localizedDescription }
    }
    private var preview: AttributedString {
        var result = AttributedString(previewText)
        var enabledRule = rule; enabledRule.enabled = true
        let bytes = Array(previewText.utf8)
        let matches = OutputHighlightRuleSet(rules: [enabledRule]).matches(in: bytes, text: previewText, leadingBoundary: true, trailingBoundary: true)
        for match in matches {
            guard let lowerUTF8 = previewText.utf8.index(previewText.utf8.startIndex, offsetBy: match.range.lowerBound, limitedBy: previewText.utf8.endIndex),
                  let upperUTF8 = previewText.utf8.index(previewText.utf8.startIndex, offsetBy: match.range.upperBound, limitedBy: previewText.utf8.endIndex),
                  let lower = String.Index(lowerUTF8, within: previewText), let upper = String.Index(upperUTF8, within: previewText),
                  let start = AttributedString.Index(lower, within: result), let end = AttributedString.Index(upper, within: result) else { continue }
            result[start..<end].foregroundColor = Color(nsColor: OutputHighlightStore.color(rule.color))
        }
        return result
    }
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            SettingsPageTitle("Highlight Rule")
            SettingsSection {
                Picker("Match", selection: $rule.matchMode) {
                    Text("Text").tag(OutputHighlightRule.MatchMode.text)
                    Text("Regular expression").tag(OutputHighlightRule.MatchMode.regex)
                    Text("IPv6 address").tag(OutputHighlightRule.MatchMode.ipv6)
                }
                if !rule.isIPv6 {
                    TextField("Pattern", text: $rule.pattern)
                    if let regexError { Text(regexError).font(.caption).foregroundStyle(.red) }
                    SettingsSwitch("Whole word", isOn: Binding(get: { rule.wholeWord == true }, set: { rule.wholeWord = $0 })).disabled(rule.isRegex == true)
                }
                Picker("Color", selection: $rule.color) {
                    ForEach(["Red", "Yellow", "Green", "Cyan", "Blue", "Magenta", "Purple", "Orange"], id: \.self) { Text($0).tag($0) }
                }
                SettingsSwitch("Enabled", isOn: $rule.enabled)
            }
            SettingsSection {
                TextField("Preview text", text: $previewText)
                Text(preview).font(.system(.body, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: SettingsStyle.cornerRadius))
            }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if rule.isIPv6 { rule.pattern = "IPv6" }
                    save(rule); dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!rule.isIPv6 && (rule.pattern.isEmpty || regexError != nil))
            }
        }.padding(SettingsStyle.pageInset).frame(width: 460)
    }
}
