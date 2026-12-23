import Foundation
import Darwin
import SwiftTerm

/// Compiled highlight rules.
///
/// ASCII literals are indexed by their first lowercase byte to avoid scanning the whole
/// text run once per keyword. Unicode literals and custom regexes use Foundation.
struct OutputHighlightRuleSet {
    struct LiteralRule {
        let pattern: String
        /// Lowercased ASCII bytes of the pattern, or `nil` when the pattern is not pure ASCII.
        let patternBytes: [UInt8]?
        let color: String
        let order: Int
        let requiresLeadingBoundary: Bool
        let requiresTrailingBoundary: Bool
    }

    struct RegexRule {
        let isIPv4: Bool
        let expression: NSRegularExpression
        let color: String
        let order: Int
    }

    /// Upper bound on matches considered for one text run. Keeps a very broad user rule
    /// (for example a single-letter literal or the IPv4 expression on IP-heavy output) from
    /// turning a 128 KB read into quadratic work on the main thread.
    static let maxCandidatesPerRun = 4096

    private let asciiRules: [LiteralRule]
    private let asciiByFirstByte: [[Int]]
    private let unicodeRules: [LiteralRule]
    private var ipv6Rule: (color: String, order: Int)?
    var literalRules: [LiteralRule] { asciiRules + unicodeRules }
    let regexRules: [RegexRule]

    var isEmpty: Bool { asciiRules.isEmpty && unicodeRules.isEmpty && regexRules.isEmpty && ipv6Rule == nil }

    init(rules: [OutputHighlightRule]) {
        var literals: [LiteralRule] = []
        var expressions: [RegexRule] = []
        for (order, rule) in rules.enumerated() {
            guard rule.enabled, rule.isIPv6 || !rule.pattern.isEmpty else { continue }
            if rule.isIPv6 {
                ipv6Rule = (rule.color, order)
                continue
            }
            if rule.isRegex == true {
                guard let expression = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else { continue }
                expressions.append(RegexRule(isIPv4: rule.pattern == OutputHighlightRule.ipv4Pattern, expression: expression, color: rule.color, order: order))
                continue
            }
            let wholeWord = rule.wholeWord == true
            let bytes = rule.pattern.utf8.allSatisfy { $0 < 0x80 } ? Array(rule.pattern.lowercased().utf8) : nil
            literals.append(LiteralRule(
                pattern: rule.pattern,
                patternBytes: bytes,
                color: rule.color,
                order: order,
                requiresLeadingBoundary: wholeWord && Self.startsWithWordCharacter(rule.pattern),
                requiresTrailingBoundary: wholeWord && Self.endsWithWordCharacter(rule.pattern)
            ))
        }
        asciiRules = literals.filter { $0.patternBytes != nil }
        var buckets = [[Int]](repeating: [], count: 128)
        for (index, rule) in asciiRules.enumerated() {
            if let first = rule.patternBytes?.first { buckets[Int(first)].append(index) }
        }
        asciiByFirstByte = buckets
        unicodeRules = literals.filter { $0.patternBytes == nil }
        regexRules = expressions
    }

    private static func startsWithWordCharacter(_ pattern: String) -> Bool {
        pattern.first.map(isWordCharacter) ?? false
    }

    private static func endsWithWordCharacter(_ pattern: String) -> Bool {
        pattern.last.map(isWordCharacter) ?? false
    }

    fileprivate static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    fileprivate static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte + 0x20 : byte
    }

    fileprivate static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) ||
        (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F
    }

    /// Whether the UTF-8 character ending just before `end` is a word character. Decodes
    /// non-ASCII neighbours so `ERROR：` (full-width punctuation) is still a word boundary
    /// while `ERRORы` is not.
    fileprivate static func isWordCharacter(before end: Int, in bytes: [UInt8]) -> Bool {
        guard end > 0 else { return false }
        let last = bytes[end - 1]
        if last < 0x80 { return isWordByte(last) }
        var start = end - 1
        while start > 0 && bytes[start] >= 0x80 && bytes[start] < 0xC0 { start -= 1 }
        guard let character = String(bytes: bytes[start..<end], encoding: .utf8)?.first else { return true }
        return isWordCharacter(character)
    }

    /// Whether the UTF-8 character starting at `start` is a word character.
    fileprivate static func isWordCharacter(after start: Int, in bytes: [UInt8]) -> Bool {
        guard start < bytes.count else { return false }
        let first = bytes[start]
        if first < 0x80 { return isWordByte(first) }
        var end = start + 1
        while end < bytes.count && bytes[end] >= 0x80 && bytes[end] < 0xC0 { end += 1 }
        guard let character = String(bytes: bytes[start..<end], encoding: .utf8)?.first else { return true }
        return isWordCharacter(character)
    }
}

extension OutputHighlightRuleSet {
    struct FoundMatch {
        /// Byte range inside the text run.
        let range: Range<Int>
        let color: String
    }

    /// Finds non-overlapping matches in one run of plain terminal text. Longer matches win;
    /// for identical spans the rule listed later wins.
    ///
    /// `leadingBoundary`/`trailingBoundary` describe whether a word boundary exists at the
    /// run edges: the run may continue a word rendered before an escape sequence or in the
    /// next read, or it may end before an escape sequence that does not break the word.
    func matches(in bytes: [UInt8], text: String, leadingBoundary: Bool,
                 trailingBoundary: Bool) -> [FoundMatch] {
        guard !bytes.isEmpty, !isEmpty else { return [] }
        var candidates: [(range: Range<Int>, color: String, order: Int)] = []

        if !asciiRules.isEmpty {
            positions: for start in bytes.indices {
                let first = bytes[start]
                guard first < 128 else { continue }
                rules: for index in asciiByFirstByte[Int(Self.asciiLowercase(first))] {
                    let rule = asciiRules[index]
                    guard let needle = rule.patternBytes, needle.count <= bytes.count - start else { continue }
                    for offset in 1..<needle.count where Self.asciiLowercase(bytes[start + offset]) != needle[offset] {
                        continue rules
                    }
                    let end = start + needle.count
                    guard Self.boundariesOK(rule, start: start, end: end, bytes: bytes,
                                           leadingBoundary: leadingBoundary,
                                           trailingBoundary: trailingBoundary) else { continue }
                    candidates.append((start..<end, rule.color, rule.order))
                    if candidates.count >= Self.maxCandidatesPerRun { break positions }
                }
            }
        }

        for rule in unicodeRules {
            guard candidates.count < Self.maxCandidatesPerRun else { break }
            var searchStart = text.startIndex
            var cursor = text.startIndex
            var byteCursor = 0
            while searchStart < text.endIndex,
                  let found = text.range(of: rule.pattern, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                let start = byteCursor + text[cursor..<found.lowerBound].utf8.count
                let end = start + text[found].utf8.count
                if Self.unicodeBoundariesOK(rule, found, in: text,
                                            leadingBoundary: leadingBoundary,
                                            trailingBoundary: trailingBoundary) {
                    candidates.append((start..<end, rule.color, rule.order))
                }
                cursor = found.upperBound
                byteCursor = end
                searchStart = found.upperBound
                if candidates.count >= Self.maxCandidatesPerRun { break }
            }
        }

        let asciiOnly = bytes.allSatisfy { $0 < 0x80 }
        if let rule = ipv6Rule, candidates.count < Self.maxCandidatesPerRun {
            Self.scanIPv6(bytes) { range in
                candidates.append((range, rule.color, rule.order))
                return candidates.count < Self.maxCandidatesPerRun
            }
        }
        var regexDeadline: TimeInterval = 0
        for rule in regexRules {
            guard candidates.count < Self.maxCandidatesPerRun else { break }
            if rule.isIPv4 && asciiOnly {
                Self.scanIPv4(bytes) { range in
                    candidates.append((range, rule.color, rule.order))
                    return candidates.count < Self.maxCandidatesPerRun
                }
                continue
            }
            if regexDeadline == 0 { regexDeadline = ProcessInfo.processInfo.systemUptime + 0.002 }
            guard ProcessInfo.processInfo.systemUptime < regexDeadline else { break }
            let candidateStart = candidates.count
            var timedOut = false
            var cursor = text.startIndex
            var byteCursor = 0
            rule.expression.enumerateMatches(in: text, options: [.reportProgress],
                                             range: NSRange(location: 0, length: text.utf16.count)) { result, _, stop in
                guard ProcessInfo.processInfo.systemUptime < regexDeadline else {
                    timedOut = true
                    stop.pointee = true
                    return
                }
                guard let range = result?.range, range.length > 0 else { return }
                if asciiOnly {
                    candidates.append((range.location..<NSMaxRange(range), rule.color, rule.order))
                } else if let stringRange = Range(range, in: text) {
                    let start = byteCursor + text[cursor..<stringRange.lowerBound].utf8.count
                    let end = start + text[stringRange].utf8.count
                    candidates.append((start..<end, rule.color, rule.order))
                    cursor = stringRange.upperBound
                    byteCursor = end
                }
                if candidates.count >= Self.maxCandidatesPerRun { stop.pointee = true }
            }
            if timedOut {
                candidates.removeSubrange(candidateStart...)
                break
            }
        }
        guard !candidates.isEmpty else { return [] }

        // Longer matches win over shorter ones; for identical spans the rule listed later wins.
        candidates.sort { lhs, rhs in
            if lhs.range.count != rhs.range.count { return lhs.range.count > rhs.range.count }
            return lhs.order > rhs.order
        }
        var accepted: [(range: Range<Int>, color: String)] = []
        for candidate in candidates {
            var low = 0
            var high = accepted.count
            while low < high {
                let mid = (low + high) / 2
                if accepted[mid].range.lowerBound < candidate.range.lowerBound { low = mid + 1 } else { high = mid }
            }
            let overlapsPrevious = low > 0 && accepted[low - 1].range.upperBound > candidate.range.lowerBound
            let overlapsNext = low < accepted.count && accepted[low].range.lowerBound < candidate.range.upperBound
            if !overlapsPrevious && !overlapsNext {
                accepted.insert((candidate.range, candidate.color), at: low)
            }
        }
        return accepted.map { FoundMatch(range: $0.range, color: $0.color) }
    }

    // The built-in IPv4 regex has Unicode word boundaries. Use this equivalent
    // byte scan only on ASCII runs, leaving ICU in charge of Unicode boundaries.
    private static func scanIPv4(_ bytes: [UInt8], emit: (Range<Int>) -> Bool) {
        func digit(_ b: UInt8) -> Bool { b >= 48 && b <= 57 }
        var i = 0
        while i < bytes.count {
            guard digit(bytes[i]), i == 0 || (bytes[i - 1] != 46 && !isWordByte(bytes[i - 1])) else {
                i += 1
                continue
            }
            let start = i
            for part in 0..<4 {
                let first = i
                var value = 0
                while i < bytes.count && digit(bytes[i]) && i - first < 3 {
                    value = value * 10 + Int(bytes[i] - 48)
                    i += 1
                }
                guard i > first, value <= 255, i == first + 1 || bytes[first] != 48 else { break }
                if part == 3 {
                    if i < bytes.count && isWordByte(bytes[i]) { break }
                    if i + 1 < bytes.count && bytes[i] == 46 && digit(bytes[i + 1]) { break }
                    if !emit(start..<i) { return }
                } else {
                    guard i < bytes.count, bytes[i] == 46 else { break }
                    i += 1
                }
            }
        }
    }

    private static func scanIPv6(_ bytes: [UInt8], emit: (Range<Int>) -> Bool) {
        func hex(_ b: UInt8) -> Bool { (48...57).contains(b) || (97...102).contains(asciiLowercase(b)) }
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 58 else { i += 1; continue }
            let separator = i
            var start = i
            while start > 0 && hex(bytes[start - 1]) { start -= 1 }
            // In "src:2001:db8::1" the trailing c belongs to the field name.
            if isWordCharacter(before: start, in: bytes) {
                start = separator + 1
            }
            var colons = 0
            var compressed = false
            while i < bytes.count {
                if bytes[i] == 58 {
                    colons += 1
                    if i > start && bytes[i - 1] == 58 { compressed = true }
                } else if bytes[i] != 46 && !hex(bytes[i]) { break }
                i += 1
            }
            // Skip timestamps and MAC addresses before allocating a C string.
            guard compressed || (6...7).contains(colons),
                  i - start <= INET6_ADDRSTRLEN,
                  !isWordCharacter(before: start, in: bytes),
                  !isWordCharacter(after: i, in: bytes) else { continue }
            let end = bytes[i - 1] == 46 ? i - 1 : i
            var address = in6_addr()
            guard start < end else { continue }
            let token = String(decoding: bytes[start..<end], as: UTF8.self)
            if inet_pton(AF_INET6, token, &address) == 1 && !emit(start..<end) { return }
        }
    }

    private static func boundariesOK(_ rule: LiteralRule, start: Int, end: Int, bytes: [UInt8],
                                     leadingBoundary: Bool, trailingBoundary: Bool) -> Bool {
        if rule.requiresLeadingBoundary {
            if start == 0 {
                if !leadingBoundary { return false }
            } else if isWordCharacter(before: start, in: bytes) {
                return false
            }
        }
        if rule.requiresTrailingBoundary {
            if end == bytes.count {
                if !trailingBoundary { return false }
            } else if isWordCharacter(after: end, in: bytes) {
                return false
            }
        }
        return true
    }

    private static func unicodeBoundariesOK(_ rule: LiteralRule, _ range: Range<String.Index>, in text: String,
                                            leadingBoundary: Bool, trailingBoundary: Bool) -> Bool {
        if rule.requiresLeadingBoundary {
            if range.lowerBound == text.startIndex {
                if !leadingBoundary { return false }
            } else if isWordCharacter(text[text.index(before: range.lowerBound)]) {
                return false
            }
        }
        if rule.requiresTrailingBoundary {
            if range.upperBound == text.endIndex {
                if !trailingBoundary { return false }
            } else if isWordCharacter(text[range.upperBound]) {
                return false
            }
        }
        return true
    }
}

enum OutputHighlightSegment {
    /// Bytes that must be fed to the terminal untouched.
    case raw([UInt8])
    /// Plain text bytes that should be drawn in `color` while keeping the current background
    /// and character style. The applier wraps these bytes in foreground-only SGR sequences.
    case highlighted([UInt8], color: String, restore: Attribute.Color)
}

/// Rewrites a terminal output stream so that keyword matches are drawn in a different
/// foreground colour, without changing the background, the character attributes, the bytes
/// kept for copy and the original output sent to the session log parser.
///
/// SwiftTerm 1.99 does not expose the active SGR foreground on TerminalView.
/// Track it on the parser queue, even when matching is disabled.
///
/// Known tradeoffs of the byte-stream approach, kept conservative on purpose:
/// - a keyword ending exactly at a read boundary is not highlighted with whole-word matching
///   (the next byte could continue the word); a read boundary is never treated as a word
///   boundary and text is never held back, so echo and prompts stay responsive;
/// - regular-expression rules are evaluated per text run, so `^`, `$` and trailing `\b`
///   refer to the run rather than the visual line;
/// - a text run whose UTF-8 sequence is split by a read boundary is passed through
///   unhighlighted;
/// - under inverse video (SGR 7) the terminal renders the injected foreground as the cell
///   background, so the match appears as a colour band there.
struct OutputHighlightTransformer {
    enum ParserState {
        case ground
        case escape
        case escapeIntermediate
        case csi
        case osc
        case oscEscape
        case string
        case stringEscape
    }

    private(set) var containsVisibleText = false
    private var state: ParserState = .ground
    private var foreground: Attribute.Color = .defaultColor
    private var savedNormal: Attribute.Color = .defaultColor
    private var savedAlternate: Attribute.Color = .defaultColor
    private var alternate = false
    private var savedForeground: Attribute.Color {
        get { alternate ? savedAlternate : savedNormal }
        set { if alternate { savedAlternate = newValue } else { savedNormal = newValue } }
    }
    private var csi: [UInt8] = []
    private var text: [UInt8] = []
    private var lastRenderedWasWord = false
    private var outputSegments: [OutputHighlightSegment] = []
    private var rawBytes: [UInt8] = []

    mutating func process(_ bytes: ArraySlice<UInt8>, ruleSet: OutputHighlightRuleSet) -> [OutputHighlightSegment] {
        guard !bytes.isEmpty else { return [] }
        scan(bytes, ruleSet: ruleSet)
        return outputSegments
    }

    /// Advances parser state without producing output. Used while highlighting is disabled so
    /// that enabling it in the middle of an escape sequence cannot inject bytes into that
    /// sequence.
    mutating func consume(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        scan(bytes, ruleSet: nil)
    }

    private mutating func scan(_ bytes: ArraySlice<UInt8>, ruleSet: OutputHighlightRuleSet?) {
        containsVisibleText = false
        outputSegments.removeAll(keepingCapacity: true)
        rawBytes.removeAll(keepingCapacity: true)
        var index = 0
        for byte in bytes {
            if state == .ground {
                switch byte {
                case 0x1B:
                    let nextIsWord = Self.nextRenderedCharacterIsWord(from: index, in: bytes)
                    flushText(trailingBoundary: nextIsWord == false, ruleSet: ruleSet)
                    rawBytes.append(byte)
                    state = .escape
                case 0x00...0x1F, 0x7F:
                    flushText(trailingBoundary: true, ruleSet: ruleSet)
                    rawBytes.append(byte)
                    lastRenderedWasWord = false
                default:
                    containsVisibleText = true
                    text.append(byte)
                }
            } else {
                rawBytes.append(byte)
                trackForeground(byte)
                Self.advanceSequence(&state, byte)
            }
            index += 1
        }
        if state == .ground, !text.isEmpty {
            flushText(trailingBoundary: false, ruleSet: ruleSet)
        }
        if ruleSet != nil {
            flushRaw()
        } else {
            rawBytes.removeAll(keepingCapacity: true)
        }
    }

    private mutating func flushText(trailingBoundary: Bool, ruleSet: OutputHighlightRuleSet?) {
        guard !text.isEmpty else { return }
        let bytes = text
        text.removeAll(keepingCapacity: true)
        let leadingBoundary = !lastRenderedWasWord
        lastRenderedWasWord = OutputHighlightRuleSet.isWordCharacter(before: bytes.count, in: bytes)
        guard let ruleSet else { return }
        guard let string = String(bytes: bytes, encoding: .utf8) else {
            // A UTF-8 sequence was cut by the read boundary: pass the run through untouched.
            rawBytes.append(contentsOf: bytes)
            return
        }
        let matches = ruleSet.matches(in: bytes, text: string, leadingBoundary: leadingBoundary,
                                      trailingBoundary: trailingBoundary)
        guard !matches.isEmpty else {
            rawBytes.append(contentsOf: bytes)
            return
        }
        flushRaw()
        var cursor = 0
        for match in matches {
            if cursor < match.range.lowerBound {
                outputSegments.append(.raw(Array(bytes[cursor..<match.range.lowerBound])))
            }
            outputSegments.append(.highlighted(Array(bytes[match.range]), color: match.color, restore: foreground))
            cursor = match.range.upperBound
        }
        if cursor < bytes.count {
            rawBytes.append(contentsOf: bytes[cursor...])
        }
    }

    private mutating func flushRaw() {
        guard !rawBytes.isEmpty else { return }
        outputSegments.append(.raw(rawBytes))
        rawBytes.removeAll(keepingCapacity: true)
    }

    private mutating func trackForeground(_ byte: UInt8) {
        if state == .escape {
            switch byte {
            case 0x5B: csi.removeAll(keepingCapacity: true)
            case 0x37: savedForeground = foreground
            case 0x38: foreground = savedForeground
            case 0x63: // RIS
                alternate = false
                foreground = .defaultColor
                savedNormal = .defaultColor
                savedAlternate = .defaultColor
            default: break
            }
            return
        }
        guard state == .csi else { return }
        // Bound storage even if a peer never sends the final byte.
        if (0x20...0x3F).contains(byte) {
            if csi.count < 512 { csi.append(byte) }
            return
        }
        guard csi.count < 512 else { return }
        switch byte {
        case 0x6D: applySGR()
        case 0x73 where csi.isEmpty: savedForeground = foreground
        case 0x75 where csi.isEmpty: foreground = savedForeground
        case 0x70 where csi == [0x21]: // DECSTR
            foreground = .defaultColor
            savedForeground = .defaultColor
        case 0x68, 0x6C:
            guard csi.first == 0x3F else { return }
            let enabled = byte == 0x68
            for mode in csi.dropFirst().split(separator: 0x3B) {
                switch Int(String(decoding: mode, as: UTF8.self)) {
                case 1048:
                    if enabled { savedForeground = foreground } else { foreground = savedForeground }
                case 1049:
                    if enabled { savedForeground = foreground }
                    alternate = enabled
                    if !enabled { foreground = savedNormal }
                case 47, 1047: alternate = enabled
                default: break
                }
            }
        default: break
        }
    }

    private mutating func applySGR() {
        if csi.isEmpty { foreground = .defaultColor; return }
        guard csi.allSatisfy({ (0x30...0x3B).contains($0) }) else { return }
        let fields = csi.split(separator: 0x3B, omittingEmptySubsequences: false)
        func number(_ bytes: ArraySlice<UInt8>) -> Int {
            bytes.reduce(0) { min(65535, $0 * 10 + Int($1) - 48) }
        }
        var index = 0
        while index < fields.count {
            let field = fields[index]
            index += 1
            let code = number(field.prefix { $0 != 0x3A })
            switch code {
            case 0, 39: foreground = .defaultColor
            case 30...37: foreground = .ansi256(code: UInt8(code - 30))
            case 90...97: foreground = .ansi256(code: UInt8(code - 90 + 8))
            case 38, 48, 58:
                // Consume background and underline parameters too: RGB components
                // such as 0 or 31 are not standalone foreground commands.
                let parts: [Int]
                if field.contains(0x3A) {
                    parts = field.split(separator: 0x3A, omittingEmptySubsequences: false).dropFirst().map(number)
                } else {
                    guard index < fields.count else { return }
                    let kind = number(fields[index])
                    let count = kind == 2 ? 4 : (kind == 5 ? 2 : 1)
                    guard index + count <= fields.count else { return }
                    parts = fields[index..<(index + count)].map(number)
                    index += count
                }
                guard code == 38 else { continue }
                if parts.first == 5, parts.count >= 2 {
                    foreground = .ansi256(code: UInt8(clamping: parts[1]))
                } else if parts.first == 2, parts.count >= 4 {
                    let start = parts.count >= 5 ? 2 : 1 // Optional colour-space ID.
                    foreground = .trueColor(red: UInt8(clamping: parts[start]),
                                            green: UInt8(clamping: parts[start + 1]),
                                            blue: UInt8(clamping: parts[start + 2]))
                }
            default: break
            }
        }
    }

    static func advanceSequence(_ state: inout ParserState, _ byte: UInt8) {
        switch state {
        case .ground:
            return
        case .escape:
            switch byte {
            case 0x1B: state = .escape
            case 0x20...0x2F: state = .escapeIntermediate
            case 0x5B: state = .csi
            case 0x5D: state = .osc
            case 0x50, 0x58, 0x5E, 0x5F: state = .string
            default: state = .ground
            }
        case .escapeIntermediate:
            if byte == 0x1B { state = .escape }
            else if byte == 0x18 || byte == 0x1A { state = .ground }
            else if byte < 0x20 || byte > 0x2F { state = .ground }
        case .csi:
            if byte == 0x1B { state = .escape }
            else if byte == 0x18 || byte == 0x1A || (byte >= 0x40 && byte <= 0x7E) { state = .ground }
        case .osc:
            if byte == 0x07 || byte == 0x18 || byte == 0x1A {
                state = .ground
            } else if byte == 0x1B {
                state = .oscEscape
            }
        case .oscEscape:
            if byte == 0x5C || byte == 0x18 || byte == 0x1A {
                state = .ground
            } else if byte != 0x1B {
                state = .osc
            }
        case .string:
            if byte == 0x1B {
                state = .stringEscape
            } else if byte == 0x18 || byte == 0x1A {
                state = .ground
            }
        case .stringEscape:
            if byte == 0x5C || byte == 0x18 || byte == 0x1A {
                state = .ground
            } else if byte != 0x1B {
                state = .string
            }
        }
    }

    /// Looks ahead past the escape sequence starting at `offset` (relative to the start of
    /// `bytes`) and reports whether the next rendered character is a word character. `nil`
    /// means the chunk ends before that character is known.
    private static func nextRenderedCharacterIsWord(from offset: Int, in bytes: ArraySlice<UInt8>) -> Bool? {
        var state = ParserState.escape
        var position = offset + 1
        let base = bytes.startIndex
        while position < bytes.count {
            let absolute = base + position
            let byte = bytes[absolute]
            if state == .ground {
                if byte == 0x1B {
                    state = .escape
                } else if byte < 0x20 || byte == 0x7F {
                    return false
                } else if byte < 0x80 {
                    return OutputHighlightRuleSet.isWordByte(byte)
                } else {
                    var end = absolute + 1
                    while end < bytes.endIndex && bytes[end] >= 0x80 && bytes[end] < 0xC0 { end += 1 }
                    guard let character = String(bytes: bytes[absolute..<end], encoding: .utf8)?.first else { return true }
                    return OutputHighlightRuleSet.isWordCharacter(character)
                }
            } else {
                advanceSequence(&state, byte)
            }
            position += 1
        }
        return nil
    }
}

enum OutputHighlightColorStyle {
    /// ANSI foreground SGR code used for a highlight colour name.
    static func sgrForegroundCode(for name: String) -> Int {
        switch name {
        case "Green": return 92
        case "Yellow": return 93
        case "Blue": return 94
        case "Magenta": return 95
        case "Cyan": return 96
        case "Purple": return 35
        default: return 91
        }
    }

    static func sgr(for name: String) -> String {
        // The legacy rule schema used an "Orange" colour that a 16/256-colour palette cannot
        // represent well; use a true-colour foreground for it.
        if name == "Orange" { return "\u{1B}[38;2;255;165;0m" }
        return "\u{1B}[\(sgrForegroundCode(for: name))m"
    }

    /// Restores the foreground colour that was active before a highlighted run.
    ///
    /// SwiftTerm has no SGR spelling for the internal `.defaultInvertedColor` foreground, so
    /// it falls back to the default foreground (`39`).
    static func restoring(_ color: Attribute.Color) -> String {
        switch color {
        case .defaultColor, .defaultInvertedColor:
            return "\u{1B}[39m"
        case .ansi256(let code):
            if code < 8 { return "\u{1B}[\(30 + Int(code))m" }
            if code < 16 { return "\u{1B}[\(90 + Int(code) - 8)m" }
            return "\u{1B}[38;5;\(Int(code))m"
        case .trueColor(let red, let green, let blue):
            return "\u{1B}[38;2;\(Int(red));\(Int(green));\(Int(blue))m"
        }
    }
}

// Parser state belongs to the serial queue. Only the completed batches cross threads.
final class TerminalOutputPipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "muty.terminal.output", qos: .userInitiated)
    private var transformer = OutputHighlightTransformer()
    private let lock = NSLock()
    private struct Batch {
        let bytes: ArraySlice<UInt8>
        let sourceCount: Int
        let unreadGeneration: UInt64?
        let driver: LibSSHDriver?
    }
    private var completed: [Batch] = []
    @MainActor var readGeneration: UInt64 = 0
    @MainActor private var pendingBytes = 0
    @MainActor private var pendingChunks = 0
    @MainActor var deliver: ((Bool, ArraySlice<UInt8>) -> Void)?

    @MainActor func submit(_ bytes: ArraySlice<UInt8>, rules: OutputHighlightRuleSet?, trackUnread: Bool, driver: LibSSHDriver?) {
        let generation = trackUnread ? readGeneration : nil
        let overloaded = driver == nil && (pendingBytes >= 512 * 1024 || pendingChunks >= 128)
        pendingBytes += bytes.count
        pendingChunks += 1
        queue.async { [weak self] in
            guard let self else { return }
            let display: ArraySlice<UInt8>
            if let rules, !overloaded {
                display = OutputHighlightApplier.render(transformer.process(bytes, ruleSet: rules))[...]
            } else {
                transformer.consume(bytes)
                display = bytes
            }
            let schedule = lock.withLock {
                self.completed.append(Batch(bytes: display, sourceCount: bytes.count,
                                            unreadGeneration: self.transformer.containsVisibleText ? generation : nil,
                                            driver: driver))
                return self.completed.count == 1
            }
            if schedule { DispatchQueue.main.async { [weak self] in self?.drain() } }
        }
    }

    @MainActor func flush() {
        guard pendingChunks > 0 else { return }
        queue.sync {}
        drain()
    }

    @MainActor private func drain() {
        let batches = lock.withLock {
            defer { completed = [] }
            return completed
        }
        for batch in batches {
            pendingBytes -= batch.sourceCount
            pendingChunks -= 1
            deliver?(batch.unreadGeneration == readGeneration, batch.bytes)
            batch.driver?.consumedOutput(batch.sourceCount)
        }
    }
}

enum OutputHighlightApplier {
    static func render(_ segments: [OutputHighlightSegment]) -> [UInt8] {
        if segments.count == 1, case .raw(let bytes) = segments[0] { return bytes }
        var buffer: [UInt8] = []
        for segment in segments {
            switch segment {
            case .raw(let bytes):
                buffer.append(contentsOf: bytes)
            case .highlighted(let bytes, let color, let restore):
                buffer.append(contentsOf: OutputHighlightColorStyle.sgr(for: color).utf8)
                buffer.append(contentsOf: bytes)
                buffer.append(contentsOf: OutputHighlightColorStyle.restoring(restore).utf8)
            }
        }
        return buffer
    }
}
