import AppKit
import SwiftTerm
import Darwin
import os

// A separate delegate per launch prevents a late PTY batch reaching a replacement shell.
// LocalProcess delivers callbacks on .main and queries the size synchronously at launch.
private final class ShellSession: LocalProcessDelegate {
    weak var view: ReconnectTerminalView?
    lazy var process = LocalProcess(delegate: self, dispatchQueue: .main)

    func getWindowSize() -> winsize {
        MainActor.assumeIsolated { view?.ptySize ?? winsize() }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated {
            guard let view, view.shell === self else { return }
            view.receiveOutput(slice, driver: nil)
        }
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated {
            guard let view, view.shell === self else { return }
            view.shell = nil
            view.onExit?(exitCode)
        }
    }
}

final class ReconnectTerminalView: TerminalView, TerminalViewDelegate {
    fileprivate var shell: ShellSession?
    private var driver: LibSSHDriver?
    var onTitle: ((String) -> Void)?
    var onExit: ((Int32?) -> Void)?
    private var historyLimit: Int?

    func setHistoryLimit(_ lines: Int) {
        guard historyLimit != lines else { return }
        cachedViewportRow = nil
        closeReview()
        shellRows = nil
        initialPadding = nil
        changeScrollback(lines)
        historyLimit = lines
    }

    fileprivate var ptySize: winsize {
        let grid = terminalDimensions
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let size = getOptimalFrameSize().size
        return winsize(ws_row: UInt16(clamping: grid.rows), ws_col: UInt16(clamping: grid.cols),
                       ws_xpixel: UInt16(clamping: Int(size.width * scale)),
                       ws_ypixel: UInt16(clamping: Int(size.height * scale)))
    }

    func startShell(_ executable: String, environment: [String], directory: String) throws -> pid_t {
        guard shell == nil else { throw MutyError("Shell is already running.") }
        let session = ShellSession()
        session.view = self
        let process = session.process
        process.killEscalationDelay = 0.25
        try process.startProcessChecked(executable: executable, args: ["-l"],
                                        environment: environment, currentDirectory: directory).get()
        shell = session
        return process.shellPid
    }

    func stopShell() {
        guard let shell else { return }
        self.shell = nil
        shell.process.terminate()
        // Keep the PTY reader alive while the shell exits. Tearing it down immediately
        // can strand macOS in waitid. Bound the grace period so deinit can still escalate.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { withExtendedLifetime(shell) {} }
    }

    var foregroundGroup: pid_t {
        guard let shell, case let .success(fd?) = shell.process.duplicatePrimaryDescriptor() else { return -1 }
        defer { Darwin.close(fd) }
        return tcgetpgrp(fd)
    }

    enum InputTarget: Equatable { case process(pid_t), native(ObjectIdentifier) }
    var inputTarget: InputTarget? {
        if let driver { return .native(ObjectIdentifier(driver)) }
        guard let pid = shell?.process.shellPid, pid > 0 else { return nil }
        return .process(pid)
    }
    func attachNative(_ driver: LibSSHDriver) {
        cancelPendingPaste()
        self.driver = driver
        let grid = terminalDimensions
        driver.resize(cols: grid.cols, rows: grid.rows)
    }
    func detachNative() {
        cancelPendingPaste()
        driver = nil
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        cachedViewportRow = nil
        closeReview()
        initialPadding = nil
        driver?.resize(cols: newCols, rows: newRows)
        if let shell {
            var size = ptySize
            shell.process.updateWindowSize(&size)
        }
    }
    func setTerminalTitle(source: TerminalView, title: String) { onTitle?(title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        cachedViewportRow = nil
        // SwiftTerm schedules a frame after scrolling. Refresh the thumb in viewWillDraw.
    }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        guard isReview, notifyUpdateChanges else { return }
        notifyUpdateChanges = false
        alphaValue = 1
    }
    func clipboardCopy(source: TerminalView, content: Data) {
        // Ignore OSC 52 writes. Explicit Copy and Copy on Select use copyToClipboard.
    }
    func clipboardRead(source: TerminalView) -> Data? {
        // Never answer OSC 52 reads. User-initiated paste reads the pasteboard separately.
        nil
    }

    var onTransportInput: ((ArraySlice<UInt8>) -> Void)? { didSet { cancelPendingPaste() } }
    var onConsoleInput: ((String) -> Void)?
    var onConsolePaste: ((String, MultilinePasteOptions) -> Void)?

    func feedOutput(_ bytes: ArraySlice<UInt8>) {
        if review != nil && reviewRow == nil { closeReview() }
        cachedViewportRow = nil
        feed(byteArray: bytes)
    }

    // SwiftTerm queues terminal replies separately from keyboard and clipboard input.
    // Vim treats focus reports inside bracketed paste as literal document text.
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        guard data.last == 0x49 || data.last == 0x4f,
              data.dropLast().elementsEqual([0x1b, 0x5b]) || data.dropLast().elementsEqual([0x9b]) else {
            super.send(source: source, data: data)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.bracketTarget != nil {
                self.deferredFocus = data
            } else {
                self.send(source: self, data: data)
            }
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let driver {
            if !driver.send(data) { NSSound.beep() }
        } else if let onTransportInput {
            onTransportInput(data)
        } else if let onConsoleInput {
            onConsoleInput(String(decoding: data, as: UTF8.self))
        } else {
            shell?.process.send(data: data)
        }
    }

    private var alternateScroller: NSScroller?
    private var alternateScrollRemainder: CGFloat = 0
    private var scrollMonitor: Any?

    // A SwiftTerm state snapshot materializes every visible cell. Reuse its row
    // across redraws and drag events until the viewport can actually move.
    private var cachedViewportRow: Int?
    private nonisolated let activationPending = OSAllocatedUnfairLock(initialState: false)

    private func viewportRow(_ info: TerminalContentSnapshot) -> Int {
        let history = info.liveTopRow - info.capturedRange.lowerBound
        guard history > 0 else { return 0 }
        if info.bufferKind == .normal {
            return Int((scrollPosition * Double(history)).rounded())
        }
        if let cachedViewportRow { return min(history, cachedViewportRow) }
        let row = terminalStateSnapshot().viewportRow
        cachedViewportRow = row
        return row
    }

    nonisolated override func bufferActivated(source: Terminal) {
        // SwiftTerm holds the parser lock here. Never retain the mutable buffer.
        if source.isCurrentBufferAlternate {
            source.buffer.changeHistorySize(source.options.scrollback)
        }
        super.bufferActivated(source: source)
        guard activationPending.withLock({ pending in
            if pending { return false }
            pending = true
            return true
        }) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activationPending.withLock { $0 = false }
            self.cachedViewportRow = nil
            self.closeReview()
            self.shellRows = nil
            self.initialPadding = nil
            self.alternateScrollRemainder = 0
            self.dragAnchor = nil
            guard let info = self.terminalContentSnapshot(region: .rows(0..<0)) else { return }
            self.scrollTo(row: self.viewportRow(info))
            self.updateAlternateScroller()
        }
    }

    private func scrollAlternateBuffer(with event: NSEvent) -> Bool {
        let forceHistory = event.modifierFlags.contains(.option)
        guard let state = terminalInputStateSnapshot(), state.isAlternateBuffer,
              review != nil || !allowMouseReporting || state.mouseMode == .off || forceHistory else {
            alternateScrollRemainder = 0
            return false
        }
        let delta = event.scrollingDeltaY * scrollSensitivity
        guard delta != 0 else { return true }
        let lines: Int
        if event.hasPreciseScrollingDeltas {
            let cellHeight = getOptimalFrameSize().height / CGFloat(max(1, state.dimensions.rows))
            guard cellHeight > 0 else { return true }
            alternateScrollRemainder += delta / cellHeight
            lines = Int(alternateScrollRemainder)
            alternateScrollRemainder -= CGFloat(lines)
        } else {
            lines = delta > 0 ? max(1, Int(delta)) : min(-1, Int(delta))
        }
        guard lines != 0, let info = terminalContentSnapshot(region: .rows(0..<0)),
              info.inputState.isAlternateBuffer else { return true }
        scrollHistory(lines: lines, info: info, forceHistory: forceHistory)
        return true
    }

    private func scrollHistory(lines: Int, info: TerminalContentSnapshot, forceHistory: Bool) {
        let layout = historyLayout(info)
        if reviewRow != nil || forceHistory || layout.padding > 0 || info.liveTopRow == info.capturedRange.lowerBound {
            showRow(layout.row - lines, in: info)
        } else if lines > 0 {
            scrollUp(lines: lines)
        } else {
            scrollDown(lines: -lines)
        }
    }

    private var initialPadding: Int?

    private func historyLayout(_ info: TerminalContentSnapshot) -> (padding: Int, history: Int, row: Int) {
        let shell = retainedShellRows().count
        let live = info.liveTopRow - info.capturedRange.lowerBound
        let rows = info.dimensions.rows
        // Some pagers start writing on the last row of a fresh alternate screen.
        // Overlap only untouched cells with shell history, never edit the live buffer.
        let canOverlap = shell > 0 && live > 0 && rows > 1 && info.capturedRange.lowerBound == 0 &&
            info.inputState.mouseMode == .off
        if canOverlap, initialPadding == nil,
           let page = terminalContentSnapshot(region: .rows(0..<rows), buffer: .alt)?.rows {
            let emptyTop = page.dropLast().allSatisfy { $0.cells.allSatisfy(\.isBlank) }
            initialPadding = emptyTop && page.last?.cells.contains(where: { !$0.isBlank }) == true ? rows - 1 : 0
        }
        let padding = canOverlap ? initialPadding ?? 0 : 0
        // Even a short shell and file need one step back to the live screen.
        let history = padding > 0 ? max(1, shell + live - padding) : shell + live
        return (padding, history, reviewRow ?? max(0, history - live + viewportRow(info)))
    }

    private var shellRows: Range<Int>?
    private var reviewRow: Int?
    private var review: ReconnectTerminalView?
    private var isReview = false
    var searchView: ReconnectTerminalView { review ?? self }

    private func retainedShellRows() -> Range<Int> {
        if let shellRows { return shellRows }
        guard let normal = terminalContentSnapshot(region: .rows(0..<0), buffer: .normal) else { return 0..<0 }
        let start = normal.capturedRange.lowerBound
        var end = max(start, normal.cursorRow)
        // The shell normally leaves an empty line after the launch command.
        if let row = terminalContentSnapshot(region: .rows(end..<(end + 1)), buffer: .normal)?.rows.first,
           row.cells.contains(where: { !$0.isBlank && !$0.text.allSatisfy(\.isWhitespace) }) { end += 1 }
        shellRows = start..<end
        return start..<end
    }

    private func closeReview() {
        guard let review else { return }
        if window?.firstResponder === review { window?.makeFirstResponder(self) }
        review.removeFromSuperview()
        self.review = nil
        reviewRow = nil
        needsDisplay = true
    }

    private func showRow(_ requested: Int, in info: TerminalContentSnapshot, livePage: Bool = false) {
        let normal = retainedShellRows()
        let layout = historyLayout(info)
        let first = info.capturedRange.lowerBound + layout.padding
        if review != nil, reviewRow == nil, requested >= layout.history { return }
        let target = min(max(0, requested), layout.history)
        guard target < normal.count, livePage || target < layout.history else {
            closeReview()
            scrollTo(row: target - normal.count + layout.padding)
            return
        }
        let start = normal.lowerBound + target
        let end = min(normal.upperBound, start + info.dimensions.rows)
        guard let shell = terminalContentSnapshot(region: .rows(start..<end), buffer: .normal),
              shell.inputState.isAlternateBuffer else { return }
        let remaining = info.dimensions.rows - shell.rows.count
        let tail = remaining > 0 ? terminalContentSnapshot(region: .rows(first..<(first + remaining)), buffer: .alt)?.rows ?? [] : []

        // Render just the requested page in a disconnected view. No bytes from
        // the snapshot ever reach the live parser, its PTY or its log.
        let page: ReconnectTerminalView
        if let review { page = review }
        else {
            page = ReconnectTerminalView(frame: bounds)
            page.isReview = true
            page.terminalDelegate = page
            page.font = font
            page.fallbackFonts = fallbackFonts
            page.scrollerStyle = .legacy
            page.nativeBackgroundColor = nativeBackgroundColor
            page.nativeForegroundColor = nativeForegroundColor
            page.installColors(Array(shell.palette.prefix(16)))
            page.selectedTextBackgroundColor = selectedTextBackgroundColor
            page.selectedTextForegroundColor = selectedTextForegroundColor
            page.onTerminalClick = onTerminalClick
            page.onFindRequested = onFindRequested
            page.linkReporting = .explicit
            page.highlightsAllSearchMatches = true
            // SwiftTerm prepares the first drawing snapshot after feed returns.
            page.alphaValue = 0
            page.notifyUpdateChanges = true
        }
        // SwiftTerm defers resizing the hidden normal buffer until Vim exits.
        let cols = info.dimensions.cols
        let rows = (shell.rows + tail).enumerated().map { index, row in
            TerminalContentRowSnapshot(absoluteRow: index, cells: Array(row.cells.prefix(cols)),
                isWrapped: index != shell.rows.count && row.isWrapped && row.cells.count == cols)
        }
        let snapshot = TerminalContentSnapshot(inputState: info.inputState, capturedRange: 0..<rows.count,
                                               liveTopRow: 0, rows: rows)
        page.selectNone()
        page.feed(text: "\u{1b}[?25l\u{1b}[0m\u{1b}[2J\u{1b}[H" + snapshot.ansiRepresentation())
        if review == nil {
            addSubview(page, positioned: .below, relativeTo: alternateScroller)
            review = page
        }
        // A live preview expires on output. Only manual scrollback pins a row.
        reviewRow = livePage ? nil : target
        needsDisplay = true
    }

    private func updateAlternateScroller() {
        guard let bar = alternateScroller else { return }
        guard terminalInputStateSnapshot()?.isAlternateBuffer == true,
              let info = terminalContentSnapshot(region: .rows(0..<0)) else {
            if !bar.isHidden { bar.isHidden = true }
            return
        }
        let (padding, history, row) = historyLayout(info)
        let rows = info.dimensions.rows
        // A short less page (including piped psql output) can end before the
        // first wheel event. Fill its untouched top with the preceding shell.
        let prompt = "(END)"
        if review == nil, padding > info.liveTopRow, row == history,
           info.cursorRow == info.liveTopRow + rows - 1, info.cursorColumn == prompt.count,
           terminalContentSnapshot(region: .rows(info.cursorRow..<(info.cursorRow + 1)), buffer: .alt)?.rows.first?.text == prompt,
           let top = terminalContentSnapshot(region: .rows(info.liveTopRow..<padding), buffer: .alt),
           top.rows.allSatisfy({ $0.cells.allSatisfy(\.isBlank) }) {
            let start = retainedShellRows().count + info.liveTopRow - padding
            showRow(start, in: info, livePage: true)
        }
        guard history > 0 else { bar.isHidden = true; return }
        let proportion = CGFloat(rows) / CGFloat(rows + history)
        let position = Double(row) / Double(history)
        if bar.knobProportion != proportion { bar.knobProportion = proportion }
        if bar.doubleValue != position { bar.doubleValue = position }
        if bar.isHidden { bar.isHidden = false }
    }

    override func viewWillDraw() {
        updateAlternateScroller()
        super.viewWillDraw()
    }

    @objc private func alternateScrollerActivated(_ bar: NSScroller) {
        guard let info = terminalContentSnapshot(region: .rows(0..<0)), info.inputState.isAlternateBuffer else { return }
        let (_, history, row) = historyLayout(info)
        switch bar.hitPart {
        case .knob, .knobSlot: showRow(Int((bar.doubleValue * Double(history)).rounded()), in: info)
        case .decrementPage: showRow(row - info.dimensions.rows, in: info)
        case .incrementPage: showRow(row + info.dimensions.rows, in: info)
        case .decrementLine: showRow(row - 1, in: info)
        case .incrementLine: showRow(row + 1, in: info)
        default: break
        }
    }

    func configureScrollBar() {
        scrollerStyle = .legacy
        guard let scroller = subviews.compactMap({ $0 as? NSScroller }).first else { return }
        scroller.appearance = NSAppearance(named: .darkAqua)
        scroller.knobStyle = .light
        scroller.controlSize = .small
        if let width = scroller.constraints.first(where: { $0.firstAttribute == .width && $0.secondItem == nil }) {
            width.constant = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        }
        guard alternateScroller == nil else { return }
        // SwiftTerm disables its own scroller in the alternate buffer.
        let alternate = NSScroller()
        alternate.scrollerStyle = .legacy
        alternate.controlSize = .small
        alternate.appearance = scroller.appearance
        alternate.knobStyle = scroller.knobStyle
        alternate.isEnabled = true
        alternate.isHidden = true
        alternate.target = self
        alternate.action = #selector(alternateScrollerActivated(_:))
        alternate.translatesAutoresizingMaskIntoConstraints = false
        addSubview(alternate, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            alternate.leadingAnchor.constraint(equalTo: scroller.leadingAnchor),
            alternate.trailingAnchor.constraint(equalTo: scroller.trailingAnchor),
            alternate.topAnchor.constraint(equalTo: scroller.topAnchor),
            alternate.bottomAnchor.constraint(equalTo: scroller.bottomAnchor)
        ])
        alternateScroller = alternate
        updateAlternateScroller()
    }

    private lazy var outputPipeline: TerminalOutputPipeline = {
        let pipeline = TerminalOutputPipeline()
        pipeline.deliver = { [weak self] visible, bytes in
            guard let self else { return }
            if visible { onVisibleOutput?() }
            self.feedOutput(bytes)
        }
        return pipeline
    }()

    var highlightStore: OutputHighlightStore?
    func flushPendingOutput() { outputPipeline.flush() }
    private var normalSelectionColors: (background: NSColor, foreground: NSColor)?

    func setSearchSelectionHighlight(_ enabled: Bool) {
        if enabled {
            if normalSelectionColors == nil {
                normalSelectionColors = (selectedTextBackgroundColor, selectedTextForegroundColor)
            }
            selectedTextBackgroundColor = NSColor(srgbRed: 1, green: 0.82, blue: 0.12, alpha: 1)
            selectedTextForegroundColor = .black
        } else if let colors = normalSelectionColors {
            selectedTextBackgroundColor = colors.background
            selectedTextForegroundColor = colors.foreground
            normalSelectionColors = nil
        }
    }

    var onTerminalClick: (() -> Void)?
    private var dragAnchor: Position?
    private var triplePress: NSEvent?
    private var heldPress: (down: NSEvent, dragged: Bool)?

    // SwiftTerm clamps a character selection to cols - 1. Its painter includes
    // that cell, but getSelection() treats the same endpoint as exclusive.
    private nonisolated let selectionSuffix = OSAllocatedUnfairLock<String?>(initialState: nil)

    nonisolated override func selectionChanged(source: Terminal) {
        selectionSuffix.withLock { $0 = nil }
        super.selectionChanged(source: source)
    }

    private func selectedText() -> String? {
        guard let text = getSelection() else { return nil }
        return text + (selectionSuffix.withLock { $0 } ?? "")
    }

    // Use the same right-edge correction as manual Copy, only after a user gesture.
    func selectionFinished(source: TerminalView) {
        guard UserDefaults.standard.bool(forKey: "terminalCopyOnSelect"),
              let text = selectedText(), !text.allSatisfy({ $0.isWhitespace }) else { return }
        copyToClipboard(text)
    }

    override func copy(_ sender: Any) {
        guard let text = selectedText() else { return }
        copyToClipboard(text)
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // Keep an absolute row while the viewport scrolls during a drag.
    private func pointerCell(_ event: NSEvent, in info: TerminalContentSnapshot) -> Position? {
        let grid = info.dimensions
        guard grid.rows > 0, grid.cols > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let size = getOptimalFrameSize().size
        let gutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        let width = (size.width - gutter) / CGFloat(grid.cols)
        let height = size.height / CGFloat(grid.rows)
        guard width > 0, height > 0, point.x.isFinite, point.y.isFinite else { return nil }
        let col = min(grid.cols - 1, max(0, Int(floor(point.x / width))))
        let offset = Int(floor((frame.height - point.y) / height))
        let first = info.capturedRange.lowerBound
        let row = first + viewportRow(info) + offset
        return Position(col: col, row: min(info.liveTopRow + grid.rows - 1, max(first, row)))
    }

    private func selectText(from anchor: Position, through hit: Position, in info: TerminalContentSnapshot) {
        let first = info.capturedRange.lowerBound
        guard anchor.row >= first else { return }
        let backwards = Position.compare(hit, anchor) == .before
        var lower = backwards ? hit : anchor
        var upper = backwards ? anchor : hit
        guard let cells = terminalContentSnapshot(region: .rows(upper.row..<(upper.row + 1)))?.rows.first?.cells,
              !cells.isEmpty else { return }
        let single = lower.row == upper.row
        var start = single ? min(lower.col, cells.count) : 0
        var end = min(upper.col + 1, cells.count)
        if start > 0, cells[start - 1].width == 2 { start -= 1 }
        func blank(_ cell: TerminalCellSnapshot) -> Bool {
            cell.isBlank || cell.text.allSatisfy { $0.isWhitespace }
        }
        while end > start && blank(cells[end - 1]) { end -= 1 }
        while start < end && blank(cells[start]) { start += 1 }
        if single && start == end { selectNone(); return }
        if end > start, cells[end - 1].width == 2 { end = min(cells.count, end + 1) }
        if single { lower.col = start }
        upper.col = end
        lower.row -= first
        upper.row -= first
        // A forward selection ending at the last column includes that cell.
        let reverse = (backwards && end < info.dimensions.cols) || (single && end == info.dimensions.cols - 1)
        setSelectionRange(start: reverse ? upper : lower, end: reverse ? lower : upper)
        // Wide glyphs already start before the clamped endpoint.
        if end == info.dimensions.cols, let last = cells.last, !last.isBlank, last.width == 1 {
            selectionSuffix.withLock { $0 = last.text }
        }
    }

    private var handledRightClick = false

    override func rightMouseDown(with event: NSEvent) {
        handledRightClick = false
        let flags = event.modifierFlags.intersection([.option, .shift, .command, .control])
        guard flags.isEmpty, UserDefaults.standard.bool(forKey: "terminalPasteOnRightClick"),
              !allowMouseReporting || currentMouseMode == .off,
              inputTarget != nil || onTransportInput != nil || onConsolePaste != nil else {
            return super.rightMouseDown(with: event)
        }
        handledRightClick = true
        onTerminalClick?()
        window?.makeFirstResponder(self)
        paste(self)
    }

    override func rightMouseDragged(with event: NSEvent) {
        if !handledRightClick { super.rightMouseDragged(with: event) }
    }

    override func rightMouseUp(with event: NSEvent) {
        defer { handledRightClick = false }
        if !handledRightClick { super.rightMouseUp(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        setSearchSelectionHighlight(false)
        onTerminalClick?()
        dragAnchor = nil
        triplePress = nil
        heldPress = nil
        let plain = event.modifierFlags.intersection([.option, .shift, .command, .control]).isEmpty
        let reporting = allowMouseReporting && currentMouseMode != .off
        // Wait for a click or drag before sending a press that could put Vim in Visual mode.
        if plain, reporting, let info = terminalContentSnapshot(region: .rows(0..<0)),
           let hit = pointerCell(event, in: info) {
            heldPress = (event, false)
            dragAnchor = hit
            selectNone()
            return
        }
        if plain, !reporting, event.clickCount == 3,
           let info = terminalContentSnapshot(region: .rows(0..<0)),
           let hit = pointerCell(event, in: info) {
            // Avoid SwiftTerm's whole-row selection, including its trailing blank cells.
            triplePress = event
            selectNone()
            selectText(from: Position(col: 0, row: hit.row),
                       through: Position(col: info.dimensions.cols - 1, row: hit.row), in: info)
            return
        }
        super.mouseDown(with: event)
        guard plain, !reporting else { return }
        if event.clickCount == 1, let info = terminalContentSnapshot(region: .rows(0..<0)) {
            dragAnchor = pointerCell(event, in: info)
        } else if getSelection()?.allSatisfy({ $0.isWhitespace || $0 == "\0" }) == true {
            selectNone()
        }
    }

    private func updateHeldSelection(with event: NSEvent) {
        guard let press = heldPress, let dragAnchor,
              let info = terminalContentSnapshot(region: .rows(0..<0)),
              let hit = pointerCell(event, in: info),
              press.dragged || hit != dragAnchor else { return }
        heldPress?.dragged = true
        selectText(from: dragAnchor, through: hit, in: info)
    }

    override func mouseDragged(with event: NSEvent) {
        if heldPress != nil { return updateHeldSelection(with: event) }
        if let down = triplePress {
            // Let SwiftTerm handle a deliberate multi-row drag as before.
            guard hypot(event.locationInWindow.x - down.locationInWindow.x,
                        event.locationInWindow.y - down.locationInWindow.y) >= 3 else { return }
            triplePress = nil
            super.mouseDown(with: down)
        }
        super.mouseDragged(with: event)
        guard let dragAnchor, selectionActive,
              let info = terminalContentSnapshot(region: .rows(0..<0)),
              let hit = pointerCell(event, in: info) else { return }
        selectText(from: dragAnchor, through: hit, in: info)
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragAnchor = nil; heldPress = nil; triplePress = nil }
        if heldPress != nil {
            guard dragAnchor != nil else { return }
            updateHeldSelection(with: event)
        }
        if triplePress != nil || heldPress?.dragged == true {
            if selectionActive { selectionFinished(source: self) }
            return
        }
        if let press = heldPress { super.mouseDown(with: press.down) }
        super.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let existingMenu = super.menu(for: event)
        guard let url = selectedWebURL() else { return existingMenu }
        let menu = existingMenu?.copy() as? NSMenu ?? NSMenu()
        if menu.items.isEmpty {
            let copy = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
        }
        let item = NSMenuItem(title: "Open Link in Browser", action: #selector(openSelectedWebURL(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.insertItem(item, at: 0)
        return menu
    }

    private func selectedWebURL() -> URL? {
        guard let selection = selectedText(), selection.utf8.prefix(4097).count <= 4096 else { return nil }
        let text = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    @objc private func openSelectedWebURL(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    var onFindRequested: (() -> Void)?
    override func performFindPanelAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, item.tag == Int(NSFindPanelAction.showFindPanel.rawValue), let onFindRequested {
            onFindRequested(); return
        }
        super.performFindPanelAction(sender)
    }
    var onOutput: ((Data) -> Void)?
    var onVisibleOutput: (() -> Void)?
    var tracksUnreadOutput: (() -> Bool)?
    func markOutputRead() { outputPipeline.readGeneration &+= 1 }

    func receiveOutput(_ slice: ArraySlice<UInt8>, driver: LibSSHDriver?) {
        guard !slice.isEmpty else { return }
        onOutput?(Data(slice))
        let store = highlightStore ?? OutputHighlightStore.shared
        let rules = store.enabled && !store.ruleSet.isEmpty ? store.ruleSet : nil
        outputPipeline.submit(slice, rules: rules, trackUnread: tracksUnreadOutput?() ?? true, driver: driver)
    }
    var reconnectOnReturn: (() -> Bool)?
    private var keyMonitor: Any?
    private var pasteTask: Task<Void, Never>?
    private var pasteGeneration = UUID()
    private var bracketTarget: InputTarget?
    private var deferredFocus: ArraySlice<UInt8>?

    func cancelPendingPaste() {
        pasteTask?.cancel(); pasteTask = nil; pasteGeneration = UUID()
        if let target = bracketTarget, inputTarget != nil, inputTarget == target {
            send(txt: "\u{1b}[201~")
            if let deferredFocus { send(source: self, data: deferredFocus) }
        }
        deferredFocus = nil
        bracketTarget = nil
    }
    override func paste(_ sender: Any) {
        closeReview()
        guard inputTarget != nil || onConsolePaste != nil || onTransportInput != nil,
              let text = NSPasteboard.general.string(forType: .string) else { return }
        cancelPendingPaste()
        guard PasteSafety.needsConfirmation(text) else {
            if let onTransportInput { onTransportInput(Array(text.utf8)[...]) }
            else if let onConsolePaste { onConsolePaste(text, MultilinePasteOptions.load()) }
            else { sendConfirmedPaste(text, options: MultilinePasteOptions()) }
            return
        }
        let target = inputTarget
        let generation = pasteGeneration
        var pastedText = text
        var options = MultilinePasteOptions.load()
        if options.confirm || PasteSafety.firstControl(text) != nil {
            let panel = MultilinePastePanel(text: text, options: options)
            defer { panel.clearContents() }
            guard panel.run() == .OK, let result = panel.result, let edited = panel.pastedText else { return }
            pastedText = edited
            options = result
            options.save()
        }
        guard pasteGeneration == generation else { return }
        if let onTransportInput {
            sendTransportPaste(pastedText, options: options, send: onTransportInput)
            return
        }
        if let onConsolePaste {
            onConsolePaste(pastedText, options)
            return
        }
        // Send the confirmed editor contents, never a newer clipboard value or a new process.
        guard inputTarget != nil, inputTarget == target else { return }
        sendConfirmedPaste(pastedText, options: options)
    }
    private func sendTransportPaste(_ text: String, options: MultilinePasteOptions,
                                    send: @escaping (ArraySlice<UInt8>) -> Void) {
        guard options.delayEnabled && options.delayMilliseconds > 0 else {
            send(Array(text.utf8)[...])
            return
        }
        let chunks = PasteSafety.lineChunks(text)
        let generation = pasteGeneration
        pasteTask = Task { [weak self] in
            defer { if self?.pasteGeneration == generation { self?.cancelPendingPaste() } }
            for (index, chunk) in chunks.enumerated() {
                guard !Task.isCancelled, self?.pasteGeneration == generation else { return }
                send(Array(chunk.utf8)[...])
                if index + 1 < chunks.count {
                    do { try await Task.sleep(nanoseconds: UInt64(options.delayMilliseconds) * 1_000_000) }
                    catch { return }
                }
            }
        }
    }

    func sendConfirmedPaste(_ text: String, options: MultilinePasteOptions) {
        cancelPendingPaste()
        guard inputTarget != nil, !text.isEmpty else { return }
        let target = inputTarget
        let bracketed = terminalInputStateSnapshot()?.bracketedPasteMode == true
        if bracketed { send(txt: "\u{1b}[200~") }
        let delayed = options.delayEnabled && options.delayMilliseconds > 0
        guard driver != nil || delayed else {
            send(txt: text)
            if bracketed { send(txt: "\u{1b}[201~") }
            return
        }
        if bracketed { bracketTarget = target }
        let generation = pasteGeneration
        let milliseconds = options.delayMilliseconds
        let chunks = delayed ? PasteSafety.lineChunks(text) : [text]
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pasteGeneration == generation { self.cancelPendingPaste() } }
            for (index, chunk) in chunks.enumerated() {
                guard !Task.isCancelled, self.pasteGeneration == generation,
                      self.inputTarget != nil, self.inputTarget == target else { return }
                if let driver = self.driver {
                    var bytes = chunk.utf8[...]
                    while !bytes.isEmpty {
                        let part = Array(bytes.prefix(32768))
                        while true {
                            guard !Task.isCancelled, self.pasteGeneration == generation, self.inputTarget == target else { return }
                            switch driver.enqueuePaste(part[...]) {
                            case .closed: return
                            case .sent: break
                            case .wait:
                                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                                continue
                            }
                            break
                        }
                        bytes = bytes.dropFirst(part.count)
                    }
                } else {
                    self.send(txt: chunk)
                }
                if index < chunks.count - 1 {
                    do { try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000) }
                    catch { return }
                }
            }
        }
    }
    func sendButtonActions(_ actions: [SendStringAction], canContinue: @escaping @MainActor () -> Bool) {
        cancelPendingPaste()
        guard inputTarget != nil else { return }
        let target = inputTarget
        let generation = pasteGeneration
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pasteGeneration == generation { self.cancelPendingPaste() } }
            for action in actions {
                guard !Task.isCancelled, self.pasteGeneration == generation, canContinue(),
                      self.inputTarget != nil, self.inputTarget == target else { return }
                switch action {
                case .text(let text): self.send(txt: text)
                case .pause:
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                    catch { return }
                }
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if isReview { return }
        if window == nil { closeReview(); cancelPendingPaste() }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor); self.scrollMonitor = nil }
        guard window != nil else { return }
        // SwiftTerm does not expose an overridable scrollWheel method.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window,
                  let content = self.window?.contentView,
                  let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil)
                                            ?? event.locationInWindow),
                  hit === self || hit.isDescendant(of: self),
                  self.scrollAlternateBuffer(with: event) else { return event }
            return nil
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  let responder = self.window?.firstResponder,
                  responder === self || responder === self.review else { return event }
            if let review = self.review, event.modifierFlags.contains(.command),
               event.charactersIgnoringModifiers?.lowercased() == "v", responder === review {
                self.closeReview()
            }
            if self.review != nil && !event.modifierFlags.contains(.command) {
                let wasReviewing = self.reviewRow != nil
                self.closeReview()
                if wasReviewing && event.keyCode == 53 { return nil }
            }
            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               event.charactersIgnoringModifiers?.lowercased() == "f", let onFindRequested = self.onFindRequested {
                onFindRequested(); return nil
            }
            if self.pasteTask != nil { self.cancelPendingPaste() }
            guard self.onConsoleInput == nil, (event.keyCode == 36 || event.keyCode == 76),
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  self.reconnectOnReturn?() == true else { return event }
            return nil
        }
    }
    deinit {
        pasteTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
    }
}
