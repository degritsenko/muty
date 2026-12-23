import AppKit
import Observation

@MainActor
@Observable
final class BrowserConnectionLifecycle {
    let listings = BrowserListingCoordinator()
    let linkLookup = RemoteLinkResolver()
    private let localOnly: Bool
    private(set) var disconnected = false
    private(set) var sudoEnabled = false
    @ObservationIgnored private(set) var client: SFTPClient
    @ObservationIgnored private(set) var sudoPasswordInMemory: String?
    @ObservationIgnored private(set) var removalClient: SFTPClient?
    @ObservationIgnored private var cleanupPassword: String?
    @ObservationIgnored private var sudoPrompt: NSAlert?
    @ObservationIgnored private var switchingClient: SFTPClient?
    private var channelCleanup: Task<[String], Never>?
    private var previousChannelCleanup: Task<[String], Never>?
    var canCancelOperation: Bool { channelCleanup == nil && previousChannelCleanup == nil }
    private let normalClient: SFTPClient
    private let sudoArguments: [String]?
    private let sudoPTYArguments: [String]?
    private let sudoReadyMarker: String

    init(client: SFTPClient, localOnly: Bool, sudoArguments: [String]?, sudoPTYArguments: [String]?, sudoReadyMarker: String) {
        self.client = client
        self.localOnly = localOnly
        self.normalClient = client
        self.sudoArguments = sudoArguments
        self.sudoPTYArguments = sudoPTYArguments
        self.sudoReadyMarker = sudoReadyMarker
    }

    var canSwitch: Bool {
        sudoArguments != nil && !disconnected && !listings.loadingCopyDirectory && !listings.hasPendingReads
    }

    func beginSwitch(enabling: Bool) -> SFTPClient? {
        guard canSwitch, let sudoArguments, switchingClient == nil else { return nil }
        let candidate = enabling ? SFTPClient(arguments: sudoArguments, driver: normalClient.driver, sudoPTYArguments: sudoPTYArguments, sudoReadyMarker: sudoReadyMarker, sudoPassword: { [weak self] rejected in
            DispatchQueue.main.sync {
                guard let self, !self.disconnected else { return nil }
                if rejected { self.sudoPasswordInMemory = nil }
                if let password = self.sudoPasswordInMemory { return password }
                let alert = NSAlert()
                alert.messageText = "SFTP sudo authentication"
                alert.informativeText = "Enter your remote user's sudo password. If prompted again, the previous password was not accepted."
                let submit = alert.addButton(withTitle: "Continue")
                let cancel = alert.addButton(withTitle: "Cancel")
                self.sudoPrompt = alert
                defer { self.sudoPrompt = nil }
                let field = PasswordInput(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
                field.placeholderString = "Sudo password"
                alert.accessoryView = field
                field.revealButton.nextKeyView = cancel
                cancel.nextKeyView = submit
                submit.nextKeyView = field
                alert.window.initialFirstResponder = field
                guard alert.runWithoutAnimation() == .alertFirstButtonReturn, !self.disconnected else { return nil }
                self.sudoPasswordInMemory = field.stringValue
                return self.sudoPasswordInMemory
            }
        }) : normalClient.independentChannel()
        linkLookup.cancel()
        switchingClient = candidate
        return candidate
    }

    func abortSwitch(_ candidate: SFTPClient, enabling: Bool) {
        candidate.shutdown()
        guard switchingClient === candidate else { return }
        switchingClient = nil
        if enabling { sudoPasswordInMemory = nil }
    }

    func activate(_ candidate: SFTPClient, enabling: Bool) {
        let previousClient = client
        let previousPassword = sudoPasswordInMemory
        listings.closeCopyListing()
        client = candidate
        switchingClient = nil
        sudoEnabled = enabling
        if !enabling { sudoPasswordInMemory = nil }
        previousChannelCleanup = Task {
            await previousClient.closeAndCleanStagedFiles(cleanupPassword: previousPassword)
        }
    }

    func finishSwitch() async -> String? {
        let remaining = await previousChannelCleanup?.value ?? []
        // On quit, finishForQuit collects the same result for the application.
        guard !disconnected else { return nil }
        previousChannelCleanup = nil
        return remaining.isEmpty ? nil : Self.incompleteCleanup(remaining)
    }

    func beginRemoval() -> SFTPClient {
        let channel = client.independentChannel()
        removalClient = channel
        return channel
    }

    func finishRemoval(_ channel: SFTPClient) {
        guard removalClient === channel else { return }
        removalClient = nil
        channel.shutdown()
    }

    var isSwitching: Bool { switchingClient != nil }

    func cancelChannels() {
        if let switchingClient {
            switchingClient.cancel()
        } else {
            client.cancel()
            removalClient?.cancel()
        }
    }

    func disconnect(preserveCleanupPassword: Bool, stopOperations: () -> Void) {
        if preserveCleanupPassword, let password = sudoPasswordInMemory { cleanupPassword = password }
        stop(stopOperations)
        client.shutdown()
    }

    private func stop(_ stopOperations: () -> Void) {
        guard !disconnected else { return }
        disconnected = true
        linkLookup.cancel()
        listings.disconnect()
        sudoPasswordInMemory = nil
        if let sudoPrompt { ModalPresentation.stop(sudoPrompt.window, with: .abort) }
        switchingClient?.shutdown()
        stopOperations()
        if let removalClient { finishRemoval(removalClient) }
    }

    func finishForQuit(stopOperations: () -> Void) async -> String? {
        let password = cleanupPassword ?? sudoPasswordInMemory
        cleanupPassword = nil
        stop(stopOperations)
        if localOnly {
            if !(await client.finishLocalShutdown()) {
                return "Files is still waiting for a filesystem operation. If you quit now, a temporary .muty-copy folder or file may remain at the destination."
            }
            return nil
        }
        // Interrupt the long cleanup, then retry only outstanding items with the shutdown timeout.
        channelCleanup?.cancel()
        _ = await channelCleanup?.value
        let previous = await previousChannelCleanup?.value ?? []
        previousChannelCleanup = nil
        let current = await client.closeAndCleanStagedFiles(cleanupPassword: password)
        let remaining = previous + current
        return remaining.isEmpty ? nil : Self.incompleteCleanup(remaining)
    }

    func cleanStagedFilesAfterTransfer() async -> String? {
        guard !localOnly, !disconnected else { return nil }
        let client = client
        let password = sudoPasswordInMemory
        let cleanup = Task { await client.cleanStagedFiles(cleanupPassword: password, whileConnected: true) }
        channelCleanup = cleanup
        let remaining = await cleanup.value
        channelCleanup = nil
        return remaining.isEmpty ? nil : Self.incompleteCleanup(remaining)
    }

    private static func incompleteCleanup(_ paths: [String]) -> String {
        "Could not remove \(paths.count) temporary SFTP items:\n" + paths.prefix(8).joined(separator: "\n")
    }
}
