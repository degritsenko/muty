import SwiftUI

struct SFTPTransfersView: View {
    let queue: SFTPTransferQueue
    let browser: SFTPBrowserModel
    @ViewState private var expanded = false
    @ViewState private var selectedTransferID: UUID?

    private var move: MoveProgress? { browser.moveProgress }
    private var items: [SFTPTransfer] { move?.items ?? queue.items }
    private var progress: (summary: String, fraction: Double?) {
        guard let move else {
            var fraction: Double?
            if let bytes = queue.totalFileBytes, bytes > 0 {
                fraction = min(1, queue.copiedFileBytes / bytes)
            } else if queue.fileCount > 0 {
                fraction = Double(queue.completedFileCount) / Double(queue.fileCount)
            }
            return (summary, fraction)
        }

        var copied = 0, moved = 0
        for item in move.items {
            switch item.state {
            case .done: moved += 1
            case .copied, .removing: copied += 1
            default: break
            }
        }
        copied += moved
        let total = move.items.count
        let known = move.pendingFolders == 0 && total > 0
        let count = known ? "\(moved)/\(total)" : "\(moved)"
        let fraction = known ? Double(copied + moved) / (2 * Double(total)) : nil
        return ("\(count) moved · \(copied) copied", fraction)
    }

    private var canDismiss: Bool {
        !queue.running && !queue.paused && queue.items.allSatisfy(\.isFinished)
    }

    private var copyingFolder: Bool {
        browser.localOnly && queue.running && !queue.cancelled &&
            queue.items.contains { $0.atomicDirectory == true && $0.state == .copying }
    }

    private var interrupted: [UUID] { queue.items.filter { $0.state == .interrupted }.map(\.id) }
    private var failures: [UUID] { queue.items.filter { $0.state == .failed || $0.state == .cancelled }.map(\.id) }
    private var waiting: Int { queue.items.filter { $0.state == .waiting }.count }
    private var failedCount: Int { queue.items.filter { $0.state == .failed }.count }
    private var cancelledCount: Int { queue.items.filter { $0.state == .cancelled }.count }
    private var skippedCount: Int { queue.items.filter { $0.state == .skipped }.count }
    private var outcome: String? {
        guard !queue.running, !queue.items.isEmpty else { return nil }
        if failedCount > 0 { return "\(failedCount) failed" }
        if !interrupted.isEmpty { return "Interrupted" }
        if waiting > 0 || queue.items.contains(where: { $0.state == .copying }) { return nil }
        if cancelledCount > 0 { return "Cancelled" }
        return skippedCount > 0 ? "Completed with skipped items" : "Completed"
    }
    private var retryTarget: String {
        if failedCount == 0 { return "Cancelled" }
        if cancelledCount == 0 { return "Failed" }
        return "Failed and Cancelled"
    }
    private var actionsDisabled: Bool { browser.busy || browser.removing || browser.disconnected }
    private var summary: String {
        let directions = Set(queue.items.map { browser.localOnly ? ($0.isUpload ? "Copy →" : "← Copy") : ($0.isUpload ? "Upload" : "Download") })
        var counts = [directions.count == 1 ? directions.first! : "Transfers"]
        if copyingFolder {
            let count = browser.progress?.filesCopied ?? 0
            counts.append(count == 1 ? "1 file copied" : "\(count) files copied")
            if let progress = browser.progress {
                counts.append("Copying: " + (progress.name as NSString).lastPathComponent)
            }
        } else if browser.localOnly && queue.items.count == 1 && queue.items.first?.atomicDirectory == true {
            counts.append("1 folder")
        } else {
            counts.append("\(queue.completedFileCount)/\(queue.fileCount) " + (browser.localOnly ? "items" : "files"))
        }
        if let outcome { counts.append(outcome) }
        if queue.running && failedCount > 0 { counts.append("\(failedCount) failed") }
        if skippedCount > 0 { counts.append("\(skippedCount) skipped") }
        if waiting > 0 { counts.append("\(waiting) waiting") }
        let cancelledFiles = queue.items.filter { $0.countsProgress && $0.state == .cancelled }.count
        if cancelledFiles > 1 || (cancelledFiles == 1 && outcome != "Cancelled") {
            counts.append("\(cancelledFiles) cancelled")
        }
        if !interrupted.isEmpty { counts.append("\(interrupted.count) interrupted") }
        if let total = queue.totalFileBytes {
            counts.append(Self.bytes(queue.copiedFileBytes) + " / " + Self.bytes(total))
        }
        if queue.running && !queue.paused, let rate = queue.bytesPerSecond {
            counts.append(Self.bytes(rate) + "/s")
        }
        if let seconds = queue.remainingSeconds, seconds.isFinite, seconds < Double(Int.max) {
            counts.append(seconds < 60 ? "~\(max(1, Int(seconds))) s left" : "~\(Int(seconds / 60)) min left")
        }
        return counts.joined(separator: " · ")
    }

    private static func bytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(Double(Int64.max - 1024), max(0, value))), countStyle: .file)
    }

    var body: some View {
        let showsItems = move != nil || (!items.isEmpty && !browser.transferStatusDismissed)
        if showsItems {
            VStack(spacing: 4) {
                HStack {
                    let display = progress
                    Text(display.summary).font(.caption).monospacedDigit().lineLimit(1).help(display.summary)
                    if move == nil && queue.paused { Text("Paused").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if let fraction = display.fraction, move != nil || queue.running {
                        ProgressView(value: fraction).frame(width: 110)
                    }
                    if move == nil {
                        copyControls
                    } else {
                        Button("Cancel") { browser.cancel() }.disabled(!browser.canCancelOperation)
                    }
                    Button(expanded ? "Hide Details" : "Details") { expanded.toggle() }
                    if move == nil && canDismiss {
                        Button {
                            browser.transferStatusDismissed = true
                            expanded = false
                        } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .help("Dismiss transfer status")
                            .accessibilityLabel("Dismiss transfer status")
                    }
                    if move == nil && expanded {
                        Button("Clear") { queue.clearFinished(includingInterrupted: true) }.disabled(browser.busy || !queue.canClear)
                    }
                }
                if expanded {
                    List(items, selection: $selectedTransferID) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: browser.localOnly ? (item.isUpload ? "arrow.right" : "arrow.left") : (item.isUpload ? "arrow.up" : "arrow.down"))
                                Text((item.source as NSString).lastPathComponent).lineLimit(1).help(item.destination.isEmpty ? item.source : item.source + " → " + item.destination)
                                Spacer()
                                if item.state == .failed && item.error == nil {
                                    IssueLabel(status(item)).font(.caption)
                                } else {
                                    Text(status(item)).font(.caption)
                                }
                                if move == nil && item.canRetry {
                                    Button(item.state == .interrupted ? "Restart" : "Retry") { browser.retryTransfers(id: item.id) }
                                        .disabled(actionsDisabled)
                                        .help("Transfer this item from the beginning")
                                }
                            }
                            if item.state != .cancelled, let error = item.error {
                                BrowserIssueRow(browser: browser, issue: BrowserIssue(error, isFailure: item.state == .failed))
                            }
                        }
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded { selectedTransferID = item.id })
                    }.scrollBounceBehavior(.basedOnSize, axes: .vertical)
                        .persistentListScroller()
                        .frame(height: 100)
                }
            }.controlSize(.small)
                .padding(.horizontal, 6).padding(.vertical, expanded ? 6 : 2)
                .onChange(of: queue.running) { _, running in
                    if running { expanded = false }
                }
                .onChange(of: move != nil) { expanded = false; selectedTransferID = nil }
                .onAppear { expanded = false }
        }
    }

    private func status(_ item: SFTPTransfer) -> String {
        if move != nil { return item.state == .done ? "Moved" : item.state.rawValue }
        return item.state.rawValue + " · " + (item.privilege?.rawValue ?? "unknown privileges")
    }

    @ViewBuilder private var copyControls: some View {
        if queue.paused {
            Button("Resume") { browser.resumeTransfers() }.disabled(browser.removing || browser.disconnected)
        } else if queue.running {
            Button("Pause") { browser.pauseTransfers() }.help("Pause transfers")
                .disabled(queue.cancelled)
        } else if queue.awaitingStart && waiting > 0 {
            Button("Start Queue") { browser.startTransfers() }.disabled(actionsDisabled)
        }
        if !browser.canCancelOperation {
            Text("Cleaning up…").font(.caption).foregroundStyle(.secondary)
        } else if queue.running && queue.cancelled {
            Text("Cancelling…").font(.caption).foregroundStyle(.secondary)
        }
        if queue.running {
            Button("Cancel") { browser.cancel() }
                .disabled(!browser.canCancelOperation || queue.cancelled)
        }
        if !failures.isEmpty {
            Button((queue.awaitingStart ? "Queue " : "Retry ") + retryTarget) { browser.retryTransfers() }
                .disabled(actionsDisabled)
                .help(queue.awaitingStart ? "Add these transfers to the waiting queue. Use Start Queue to run them." :
                      "Retry these transfers now")
        }
    }
}
