import Foundation
import Darwin
import SwiftUI

// Apply shell line edits before committing a line. Escape sequences and UTF-8
// characters can span any number of PTY reads.
private struct LogTranscript {
    private var state = OutputHighlightTransformer.ParserState.ground
    private var parameters: [UInt8] = []
    private var printable: [UInt8] = []
    private var line: [Character] = []
    private var cursor = 0
    private static let limit = 65536

    // A PTY exposes screen updates, not the remote process name. Only opt in
    // known readers/editors. Unknown alternate screens stay out of the log.
    private enum Reader { case pager, vim, nano, ignore }
    private var lastLine = ""
    private var scrollBottom: Int?
    private var pagerHistory: [String] = []
    private var repaintRemaining = 0
    private var reader: Reader?
    private var rows = 24
    private var row = 1
    private var page: [Int: [Character]] = [:]
    private var previousPage: [String] = []
    private var savedLine: [Character] = []
    private var savedCursor = 0
    private var alternate: Bool
    private var columns: Int
    private static let wide = try! NSRegularExpression(pattern: #"^[\p{ea=W}\p{ea=F}]"#)

    init(alternate: Bool = false, columns: Int = 80) {
        self.alternate = alternate
        self.columns = columns
    }

    mutating func consume(_ data: Data, columns: Int? = nil, rows: Int = 24) -> Data {
        self.rows = min(512, max(1, rows))
        if let columns { self.columns = columns }
        var output = Data()
        for byte in data {
            if state != .ground {
                if state == .escape && byte == 0x4d && reader == .pager {
                    repaintRemaining = 1 // reverse index while paging backwards
                }
                if state == .csi {
                    if byte >= 0x40 && byte <= 0x7e {
                        edit(byte, into: &output)
                    } else if parameters.count < 32 {
                        parameters.append(byte)
                    }
                }
                OutputHighlightTransformer.advanceSequence(&state, byte)
                if state != .csi { parameters.removeAll(keepingCapacity: true) }
                continue
            }
            if alternate && reader == .ignore && byte != 0x1b { continue }
            if byte >= 0x20 && byte != 0x7f {
                if printable.count >= Self.limit && byte & 0xc0 != 0x80 { render(into: &output) }
                if printable.count >= Self.limit + 4 { render(into: &output) }
                printable.append(byte)
                continue
            }
            render(into: &output)
            switch byte {
            case 0x1b: state = .escape
            case 0x08: cursor = max(0, cursor - 1)
            case 0x09: cursor = min(Self.limit, (cursor / 8 + 1) * 8)
            case 0x0d: cursor = 0
            case 0x0a:
                if alternate {
                    if reader == .pager {
                        emitPagerLine(into: &output)
                    } else if reader == .vim && row == scrollBottom && row > 1 {
                        // Vim scrolls just the document, leaving the status row fixed.
                        emitPage(into: &output)
                        page[row] = line
                        for index in 1..<row { page[index] = page[index + 1] }
                        page[row] = nil
                        line = []
                        cursor = 0
                    } else {
                        move(to: row + 1, column: 0)
                    }
                } else {
                    lastLine = String(line.suffix(512))
                    flush(into: &output)
                    output.append(0x0a)
                }
            default: break
            }
        }
        return output
    }

    mutating func finish() -> Data {
        var output = Data()
        render(into: &output)
        if alternate { leaveScreen(into: &output) }
        flush(into: &output)
        return output
    }

    // A snapshot must not consume a partial UTF-8 scalar or change the edit cursor.
    func snapshot() -> Data {
        var copy = self
        if let start = copy.printable.lastIndex(where: { $0 & 0xc0 != 0x80 }) {
            let byte = copy.printable[start]
            let length = byte >= 0xf0 ? 4 : byte >= 0xe0 ? 3 : byte >= 0xc0 ? 2 : 1
            if copy.printable.count - start < length { copy.printable.removeSubrange(start...) }
        }
        return copy.finish()
    }

    private func isWide(_ character: Character) -> Bool {
        guard !character.isASCII else { return false }
        let text = String(character)
        return character.unicodeScalars.contains("\u{fe0f}") ||
            Self.wide.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    // NUL marks the second cell of a wide glyph. PTY control bytes never enter line.
    private mutating func eraseSplitGlyph(at index: Int) {
        guard index > 0, index < line.count, line[index] == "\0" else { return }
        line[index - 1] = " "
        line[index] = " "
    }

    private mutating func render(into output: inout Data) {
        guard !printable.isEmpty else { return }
        for character in String(decoding: printable, as: UTF8.self) {
            let width = isWide(character) ? 2 : 1
            if alternate && cursor + width > 2048 { break }
            if cursor + width > Self.limit { flush(into: &output) }
            if cursor >= line.count {
                if cursor > line.count { line.append(contentsOf: repeatElement(" ", count: cursor - line.count)) }
                line.append(character)
                if width == 2 { line.append("\0") }
            } else {
                eraseSplitGlyph(at: cursor)
                eraseSplitGlyph(at: cursor + width)
                line[cursor] = character
                if width == 2 {
                    if cursor + 1 == line.count { line.append("\0") }
                    else { line[cursor + 1] = "\0" }
                }
            }
            cursor += width
        }
        printable.removeAll(keepingCapacity: true)
    }

    private mutating func flush(into output: inout Data) {
        output.append(contentsOf: String(line.lazy.filter { $0 != "\0" }).utf8)
        line.removeAll(keepingCapacity: true)
        cursor = 0
    }

    private static func commandSegments(_ text: String) -> [Substring] {
        var segments: [Substring] = []
        var start = text.startIndex
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped {
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if let activeQuote = quote {
                if character == activeQuote { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if "|;&".contains(character) {
                segments.append(text[start..<index])
                start = text.index(after: index)
            }
        }
        segments.append(text[start...])
        return segments
    }

    private static func commandHint(_ text: String) -> Reader? {
        for segment in commandSegments(text).reversed() {
            let words = segment.split(whereSeparator: \.isWhitespace)
            let promptEnd = words.firstIndex { $0 == "$" || $0 == "%" || $0.hasSuffix("$") || $0.hasSuffix("#") }
            let commandWords = promptEnd.map { words.dropFirst($0 + 1) } ?? words[...]
            guard let word = commandWords.first else { continue }
            switch word.split(separator: "/").last {
            case "less", "more", "man", "journalctl": return .pager
            case "vim", "vi", "nvim", "view", "vimdiff": return .vim
            case "nano", "pico": return .nano
            case "top", "htop", "btop", "watch", "iotop", "iftop", "nmon", "mc", "ranger": return .ignore
            default: continue
            }
        }
        return nil
    }

    private mutating func move(to target: Int, column: Int) {
        let next = min(rows, max(1, target))
        if next != row {
            if reader == nil && row == 1 {
                let header = String(line.prefix(60))
                if header.contains("GNU nano") || header.contains("UW PICO") { reader = .nano }
            }
            if reader == .vim || reader == .nano { page[row] = line }
            line = page.removeValue(forKey: next) ?? []
            row = next
        }
        cursor = min(2048, max(0, column))
    }

    private static func text(_ cells: [Character]) -> String {
        var end = cells.endIndex
        while end > 0 && cells[end - 1] == " " { end -= 1 }
        return String(cells[..<end].filter { $0 != "\0" })
    }

    private mutating func emitPagerLine(into output: inout Data) {
        let text = Self.text(line)
        defer { line.removeAll(keepingCapacity: true); cursor = 0 }
        if text == "...skipping..." { repaintRemaining = rows - 1; return }
        if repaintRemaining > 0 {
            repaintRemaining -= 1
            if pagerHistory.contains(text) { return }
        }
        // A pager prompt is left on the screen and overwritten or cleared.
        // A line terminated by LF can contain the same text as the prompt.
        if pagerHistory.count >= rows * 2 { pagerHistory.removeFirst() }
        pagerHistory.append(text)
        output.append(contentsOf: text.utf8)
        output.append(10)
    }

    private mutating func emitPage(into output: inout Data) {
        guard reader == .vim || reader == .nano else { return }
        let first = reader == .nano ? 3 : 1
        let last = rows - (reader == .nano ? 3 : 1)
        guard first <= last else { return }
        var lines = (first...last).map { Self.text($0 == row ? line : page[$0] ?? []) }
        while let last = lines.last, last.isEmpty || last == "~" { lines.removeLast() }
        guard !lines.isEmpty, lines != previousPage else { return }
        // Keep repeated lines within a document, suppress overlap between pages.
        var overlap = min(lines.count, previousPage.count)
        while overlap > 0 && !previousPage.suffix(overlap).elementsEqual(lines.prefix(overlap)) { overlap -= 1 }
        for text in lines.dropFirst(overlap) {
            output.append(contentsOf: text.utf8)
            output.append(10)
        }
        previousPage = lines
    }

    private mutating func leaveScreen(into output: inout Data) {
        emitPage(into: &output)
        page.removeAll()
        previousPage.removeAll()
        pagerHistory.removeAll()
        repaintRemaining = 0
        scrollBottom = nil
        line = savedLine
        savedLine = []
        cursor = savedCursor
        alternate = false
        reader = nil
    }

    private mutating func edit(_ command: UInt8, into output: inout Data) {
        if parameters.first == 0x3f, command == 0x68 || command == 0x6c {
            let modes = String(decoding: parameters.dropFirst(), as: UTF8.self).split(separator: ";")
            if modes.contains(where: { $0 == "47" || $0 == "1047" || $0 == "1049" }) {
                if command == 0x68 && !alternate {
                    savedLine = line
                    savedCursor = cursor
                    line = []
                    cursor = 0
                    row = 1
                    alternate = true
                    reader = Self.commandHint(lastLine)
                    lastLine = ""
                } else if command == 0x6c && alternate {
                    leaveScreen(into: &output)
                }
            } else if alternate && reader == nil && row == rows && command == 0x68 && modes.contains("1") {
                // less starts in the last row, then enables application cursor keys.
                reader = .pager
            }
            return
        }
        if alternate {
            guard reader != .ignore else { return }
            if reader == nil && command == 0x6d && parameters == Array(">4;2".utf8) { reader = .vim }
            if command == 0x72 { // DECSTBM
                let region = String(decoding: parameters, as: UTF8.self).split(separator: ";")
                scrollBottom = region.count == 2 && region[0] == "1" ? Int(region[1]) : nil
                return
            }
            if command == 0x48 || command == 0x66 { // CUP / HVP
                let parts = String(decoding: parameters, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
                let y = parts.first.flatMap { Int($0) } ?? 1
                let x = parts.dropFirst().first.flatMap { Int($0) } ?? 1
                move(to: y, column: max(1, x) - 1)
                return
            }
            if command == 0x4a && (parameters == [50] || (row == 1 && cursor == 0)) {
                emitPage(into: &output)
                page.removeAll()
                line.removeAll()
                return
            }
        }
        guard let value = parameters.isEmpty ? 0 : Int(String(decoding: parameters, as: UTF8.self)),
              (0...Self.limit).contains(value) else { return }
        let count = max(1, value)
        // Bound synthetic whitespace independently of the size of the input stream.
        let right = min(Self.limit - 1, max(line.count, min(512, max(1, columns) - 1)))
        switch command {
        case 0x41 where alternate: move(to: row - count, column: cursor)
        case 0x42 where alternate: move(to: row + count, column: cursor)
        case 0x43: cursor = min(right, cursor + count) // CUF
        case 0x44: cursor = max(0, cursor - count) // CUB
        case 0x47: cursor = min(right, count - 1) // CHA
        case 0x50 where cursor < line.count: // DCH
            eraseSplitGlyph(at: cursor)
            eraseSplitGlyph(at: cursor + count)
            line.removeSubrange(cursor..<min(line.count, cursor + count))
        case 0x4b: // EL
            if value == 0 { eraseSplitGlyph(at: cursor); line.removeSubrange(min(cursor, line.count)..<line.count) }
            if value == 1 {
                eraseSplitGlyph(at: cursor + 1)
                for index in 0..<min(cursor + 1, line.count) { line[index] = " " }
            }
            if value == 2 { line.removeAll(keepingCapacity: true) }
        default: break
        }
    }
}

// Output-only streaming transcript. Input and askpass responses never reach this writer.
final class SessionOutputLog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "muty.session-log", qos: .utility)
    private let lock = NSLock()
    private var pendingBytes = 0
    private var accepting = true
    private var failure: Error?
    private let onError: @Sendable (Error) -> Void
    private static let maxPendingBytes = 4 * 1024 * 1024
    let url: URL
    private var descriptor: Int32 = -1
    private var transcript: LogTranscript
    private var committed: off_t = 0
    private var previewScheduled = false
    private var previewEnd: off_t = 0
    private var size: Int64 = 0
    var byteCount: Int64 { lock.withLock { size } }
    let started = Date()

    init(url: URL, alternate: Bool, onError: @escaping @Sendable (Error) -> Void) throws {
        transcript = LogTranscript(alternate: alternate)
        self.url = url
        self.onError = onError
        let fd = open(url.path, O_WRONLY | O_EXLOCK | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd); throw MutyError("Choose a regular file for the session log.")
        }
        guard fchmod(fd, 0o600) == 0, ftruncate(fd, 0) == 0 else {
            let code = errno; Darwin.close(fd); throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }
    func write(_ data: Data, columns: Int, rows: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }
        guard data.count <= Self.maxPendingBytes - pendingBytes else {
            throw MutyError("Session log stopped because the disk cannot keep up with terminal output.")
        }
        pendingBytes += data.count
        queue.async { [self] in
            defer {
                lock.lock()
                pendingBytes -= data.count
                lock.unlock()
            }
            guard failure == nil else { return }
            do {
                var chunk = data[...]
                while !chunk.isEmpty {
                    let part = chunk.prefix(4096)
                    try writeToFile(transcript.consume(part, columns: columns, rows: rows))
                    chunk = chunk.dropFirst(part.count)
                }
                schedulePreview()
            } catch { fail(error) }
        }
    }

    private func fail(_ error: Error) {
        failure = error
        lock.withLock { accepting = false }
        onError(error)
    }

    private func schedulePreview() {
        guard !previewScheduled else { return }
        previewScheduled = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, descriptor >= 0, failure == nil else { return }
            previewScheduled = false
            do { try writeToFile(transcript.snapshot(), preview: true) }
            catch { fail(error) }
        }
    }

    // Committed lines overwrite the previous editable tail at the same file offset.
    private func writeToFile(_ data: Data, preview: Bool = false) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.pwrite(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, committed + off_t(offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += count
            }
        }
        guard preview || !data.isEmpty else { return }
        let end = committed + off_t(data.count)
        if end < previewEnd, ftruncate(descriptor, end) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        previewEnd = end
        if !preview { committed = end }
        lock.withLock { size = end }
    }

    func finish(completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        accepting = false
        queue.async { [self] in
            guard descriptor >= 0 else { completion(failure); return }
            if failure == nil {
                do { try writeToFile(transcript.finish(), preview: true) }
                catch { failure = error }
            }
            let fd = descriptor
            descriptor = -1
            let synced = fsync(fd)
            let syncError = errno
            let closed = Darwin.close(fd)
            if failure == nil {
                if synced != 0 { failure = POSIXError(POSIXErrorCode(rawValue: syncError) ?? .EIO) }
                else if closed != 0 { failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            completion(failure)
        }
        lock.unlock()
    }
    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }
}

extension AppModel {
    func openSessionLog(_ url: URL) {
        let workspace = NSWorkspace.shared
        // Never launch a script if the log was saved with an executable extension.
        let useDefault = ["log", "txt"].contains(url.pathExtension.lowercased())
        let app = useDefault ? workspace.urlForApplication(toOpen: url)
            : workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
        guard let app else {
            errorMessage = "No application available to open " + url.lastPathComponent
            return
        }
        workspace.open([url], withApplicationAt: app, configuration: .init()) { [weak self] _, error in
            if let error {
                DispatchQueue.main.async { self?.errorMessage = "Cannot open log: " + error.localizedDescription }
            }
        }
    }
}

struct SessionTabHelp: ViewModifier {
    @ObservedObject var connection: SSHConnection
    let title: String

    func body(content: Content) -> some View {
        TimelineView(.periodic(from: .now, by: connection.isLogging ? 1 : 86400)) { _ in
            content.help(title + connection.logTooltip)
        }
    }
}

struct SessionLoggingMenu: View {
    @ObservedObject var connection: SSHConnection
    let model: AppModel
    var body: some View {
        if connection.finishingLog {
            Button("Saving Log…") {}.disabled(true)
        } else if connection.isLogging {
            Button("Stop Logging") { connection.stopLogging() }
        } else {
            Button("Start Logging…") { connection.startLogging() }.disabled(!connection.running)
        }
        if let url = connection.logURL {
            Button("Open Log") { model.openSessionLog(url) }
                .disabled(connection.finishingLog)
            Button("Show Log in Finder") { connection.showLogFile() }
        }
    }
}
