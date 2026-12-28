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
    @ObservationIgnored private var sudoPrompt: NativeSSHPasswordPanel?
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
                let panel = NativeSSHPasswordPanel(endpoint: "SFTP sudo authentication",
                    prompt: "Enter the remote user’s sudo password.", canSave: false, replaceSaved: false,
                    passwordRejected: rejected, submitTitle: "Continue")
                panel.title = "SFTP sudo"
                self.sudoPrompt = panel
                defer { panel.clearSecrets(); self.sudoPrompt = nil }
                guard panel.run() == .OK, !self.disconnected else { return nil }
                self.sudoPasswordInMemory = panel.result?.0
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
        sudoPrompt?.finish(.abort)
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
