import Foundation
import AppKit
import SwiftUI
import SwiftTerm
import Darwin
@testable import muty

private final class LockedCredentials: CredentialStore {
    var accesses = 0
    func read(id: UUID) throws -> String? { accesses += 1; throw MutyError("locked") }
    func write(id: UUID, password: String) throws { accesses += 1; throw MutyError("locked") }
    func delete(id: UUID) throws { accesses += 1; throw MutyError("locked") }
}

private final class BulkForgetCredentials: CredentialStore {
    var secrets: [UUID: String] = [:]
    var failDelete: UUID?
    var failWrite: UUID?
    func read(id: UUID) throws -> String? { secrets[id] }
    func write(id: UUID, password: String) throws {
        if id == failWrite { throw MutyError("Injected restoration failure") }
        secrets[id] = password
    }
    func delete(id: UUID) throws {
        if id == failDelete { throw MutyError("Injected deletion failure") }
        secrets[id] = nil
    }
}

private final class DisposableCredentials: CredentialStore {
    var reads = 0
    func read(id: UUID) throws -> String? { reads += 1; return "throwaway-broker-secret" }
    func write(id: UUID, password: String) throws {}
    func delete(id: UUID) throws {}
}

private final class PTYObserver: NSObject, LocalProcessTerminalViewDelegate {
    var ended = false
    var status: Int32?
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { status = exitCode; ended = true }
}

final class RegressionTests {
    @MainActor func testFilesBrowserCopyEntryPoint() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp/muty-copy-entry-" + UUID().uuidString)
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        for directory in [left, right] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 42, count: 16 * 1024 * 1024)
        try bytes.write(to: left.appendingPathComponent("file"))
        let folder = left.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try bytes.write(to: folder.appendingPathComponent("data"))
        let app = AppModel(store: ProfileStore(directory: root.appendingPathComponent("profiles")), keychain: LockedCredentials())
        let queue = app.transferQueue(for: UUID(), profileID: nil, endpoint: "Local Files", jump: nil)
        queue.localPath = left.path; queue.remotePath = right.path
        let session = UUID()
        let browser = SFTPBrowserModel(localOnly: true, client: SFTPClient(localFilesystem: true, arguments: []), app: app, sessionID: session, transferQueue: queue)
        defer {
            browser.disconnect()
            for side in ["local", "remote"] { UserDefaults.standard.removeObject(forKey: "sftp-" + side + "-" + session.uuidString) }
        }
        browser.start()
        try runSFTPTest { while browser.busy || browser.loadingLocal { try await Task.sleep(for: .milliseconds(5)) } }
        browser.localSelection = [browser.localFiles.first { $0.name == "demo" }!.id]
        var started = false
        let observation = queue.$running.sink { if $0 { started = true } }
        defer { observation.cancel() }
        DispatchQueue.main.async { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
        browser.uploadSelection()
        try runSFTPTest { while browser.busy || browser.loadingLocal { try await Task.sleep(for: .milliseconds(5)) } }
        assert(browser.error == nil, browser.error ?? "")
        assert(started, "Queue never started")
        let copied = try Data(contentsOf: right.appendingPathComponent("demo/data"))
        assert(copied == bytes)
        let link = left.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing-target")
        let navigation = browser.navigateLocal(left.path)
        try runSFTPTest { await navigation?.value }
        browser.localSelection = [browser.localFiles.first { $0.name == "link" }!.id]
        DispatchQueue.main.async { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
        browser.uploadSelection()
        try runSFTPTest { while browser.busy || browser.loadingLocal { try await Task.sleep(for: .milliseconds(5)) } }
        let copiedLink = try FileManager.default.destinationOfSymbolicLink(atPath: right.appendingPathComponent("link").path)
        assert(copiedLink == "missing-target")
        let pipe = left.appendingPathComponent("unsupported")
        guard mkfifo(pipe.path, 0o600) == 0 else { throw POSIXError(.EIO) }
        let reload = browser.navigateLocal(left.path)
        try runSFTPTest { await reload?.value }
        browser.localSelection = [browser.localFiles.first { $0.name == "unsupported" }!.id]
        DispatchQueue.main.async { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
        browser.uploadSelection()
        try runSFTPTest { while browser.busy || browser.loadingLocal { try await Task.sleep(for: .milliseconds(5)) } }
        assert(browser.error?.contains("Only regular") == true, "Planning error disappeared")
        let cancellable = left.appendingPathComponent("cancellable")
        try Data(repeating: 42, count: 64 * 1024 * 1024).write(to: cancellable)
        let refresh = browser.navigateLocal(left.path)
        try runSFTPTest { await refresh?.value }
        browser.localSelection = [browser.localFiles.first { $0.name == "cancellable" }!.id]
        var paused = false
        let progressObservation = browser.$progress.sink { value in
            guard let value, value.bytes > 0, !paused else { return }
            paused = true
            browser.pauseTransfers()
            assert(queue.running && queue.paused)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { browser.cancel() }
        }
        defer { progressObservation.cancel() }
        browser.copyFiles(browser.localSelection, remote: false, cut: false)
        browser.pasteFiles(remote: true)
        try runSFTPTest { while browser.busy || browser.loadingLocal || queue.paused { try await Task.sleep(for: .milliseconds(5)) } }
        assert(paused, "Copy did not publish progress")
        assert(!FileManager.default.fileExists(atPath: right.appendingPathComponent("cancellable").path))

    }

    @MainActor func testLocalCopyMetadataAndCancellation() throws {
        let root = URL(fileURLWithPath: "/private/tmp/muty-metadata-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
        let file = source.appendingPathComponent("data")
        try Data(repeating: 42, count: 1048576).write(to: file)
        let marker = Data("metadata".utf8)
        let quarantine = Data("0081;5f5e1000;muty;12345678-1234-1234-1234-123456789abc".utf8)
        for name in ["com.apple.metadata:muty-test", "com.apple.ResourceFork", "com.apple.quarantine"] {
            let marker = name == "com.apple.quarantine" ? quarantine : marker
            let result = marker.withUnsafeBytes { setxattr(file.path, name, $0.baseAddress, $0.count, 0, 0) }
            assert(result == 0)
        }
        let date = Date(timeIntervalSince1970: 1600000000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let client = SFTPClient(localFilesystem: true, arguments: [])
        defer { client.shutdown() }
        let adapter = SFTPTransferAdapter(client: client, localOnly: true)
        try runSFTPTest {
            let jobs = try await adapter.plan(.upload([source], to: destination.path))
            assert(jobs.count == 1 && jobs[0].atomicDirectory == true)
            try await adapter.copy(jobs[0], to: jobs[0].destination, replace: false, progress: { _ in })
            let copied = destination.appendingPathComponent("source/data")
            for name in ["com.apple.metadata:muty-test", "com.apple.ResourceFork", "com.apple.quarantine"] {
                let marker = name == "com.apple.quarantine" ? quarantine : marker
                var buffer = [UInt8](repeating: 0, count: marker.count)
                let size = getxattr(copied.path, name, &buffer, buffer.count, 0, 0)
                if name == "com.apple.quarantine" {
                    let value = String(decoding: buffer.prefix(max(0, size)), as: UTF8.self)
                    assert(size > 0 && value.hasPrefix("0081;") && value.contains("12345678-1234-1234-1234-123456789abc"))
                } else {
                    assert(size == marker.count && Data(buffer) == marker)
                }
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: copied.path)
            assert(attrs[.modificationDate] as? Date == date)
            let mode = try FileManager.default.attributesOfItem(atPath: destination.appendingPathComponent("source").path)[.posixPermissions] as! NSNumber
            assert(mode.intValue & 0o777 == 0o755)
            let cancelled = root.appendingPathComponent("cancelled")
            do {
                try await client.perform { channel in
                    try channel.upload(source, to: cancelled.path, replace: false) { _, _, _ in channel.cancel() }
                }
                assertionFailure("Copy did not cancel")
            } catch is CancellationError { }
            assert(!FileManager.default.fileExists(atPath: cancelled.path))
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            assert(!leftovers.contains { $0.hasPrefix(".muty-copy-") })
            let broken = root.appendingPathComponent("broken")
            try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: false)
            guard mkfifo(broken.appendingPathComponent("pipe").path, 0o600) == 0 else { throw POSIXError(.EIO) }
            let failedTarget = root.appendingPathComponent("failed")
            do {
                try await client.perform { channel in
                    try channel.upload(broken, to: failedTarget.path, replace: false, progress: { _, _, _ in })
                }
                assertionFailure("Unsupported child accepted")
            } catch is MutyError { }
            assert(!FileManager.default.fileExists(atPath: failedTarget.path))
            let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
            assert(!remaining.contains { $0.hasPrefix(".muty-copy-") })
            let text = root.appendingPathComponent("text")
            try Data("before".utf8).write(to: text)
            let result = marker.withUnsafeBytes { setxattr(text.path, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, 0) }
            assert(result == 0)
            let snapshot = try LocalTextDocument.read(text.path)
            _ = try LocalTextDocument.save(text.path, bytes: Data("after".utf8), expected: snapshot)
            var buffer = [UInt8](repeating: 0, count: marker.count)
            let size = getxattr(text.path, "com.apple.ResourceFork", &buffer, buffer.count, 0, 0)
            assert(size == marker.count && Data(buffer) == marker)
        }
    }

    @MainActor func testLocalPaneTransferSafety() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("muty-local-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let file = source.appendingPathComponent("config")
        let bytes = Data("original\n".utf8)
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let client = SFTPClient(localFilesystem: true, arguments: [])
        defer { client.shutdown() }
        let adapter = SFTPTransferAdapter(client: client, localOnly: true)
        try runSFTPTest {
            let jobs = try await adapter.plan(.upload([file], to: target.path))
            assert(jobs.count == 1)
            try await adapter.copy(jobs[0], to: jobs[0].destination, replace: false, progress: { _ in })
            let uploaded = try Data(contentsOf: target.appendingPathComponent("config")); assert(uploaded == bytes)
            let same = SFTPTransfer(kind: .upload, source: file.path, destination: file.path)
            do { try await adapter.copy(same, to: file.path, replace: true, progress: { _ in }); assertionFailure("Self overwrite accepted") }
            catch { assert(error.localizedDescription.contains("itself")) }
            let hardlink = target.appendingPathComponent("alias")
            try FileManager.default.linkItem(at: file, to: hardlink)
            do { try await adapter.copy(same, to: hardlink.path, replace: true, progress: { _ in }); assertionFailure("Hardlink overwrite accepted") }
            catch { assert(error.localizedDescription.contains("itself")) }
            do { _ = try await adapter.plan(.upload([source], to: source.path)); assertionFailure("Descendant copy accepted") }
            catch { assert(error.localizedDescription.contains("subfolders")) }
            let volumeAlias = "/System/Volumes/Data" + source.path
            if FileManager.default.fileExists(atPath: volumeAlias) {
                do { _ = try await adapter.plan(.upload([source], to: volumeAlias)); assertionFailure("APFS descendant copy accepted") }
                catch { assert(error.localizedDescription.contains("subfolders")) }
            }
            let listing = try await client.perform { try $0.list($0.canonical(source.path)) }
            let remoteFile = listing.first { $0.name == "config" }!
            let downloads = try await adapter.plan(.download([remoteFile], to: target.path))
            let copied = target.appendingPathComponent("downloaded")
            try await adapter.copy(downloads[0], to: copied.path, replace: false, progress: { _ in })
            let downloaded = try Data(contentsOf: copied); assert(downloaded == bytes)
            let mode = try FileManager.default.attributesOfItem(atPath: copied.path)[.posixPermissions] as! NSNumber
            assert(mode.intValue & 0o777 == 0o755)
            let original = try Data(contentsOf: file); assert(original == bytes)
        }
    }

    @MainActor func testLocalShellTabHostName() {
        let host = SSHConnection.localShellHostName()
        assert(!host.isEmpty && !host.contains(" ") && !host.contains("\n"))
    }

    func testTerminalColorSchemeCatalog() {
        assert(TerminalColorScheme.allCases.count == 16)
        assert(TerminalColorScheme.allCases.allSatisfy { $0.ansiColors.count == 16 })
        assert(TerminalColorScheme.resolve("Dark") == .mutyDark)
        assert(TerminalColorScheme.resolve("Light") == .mutyLight)
        assert(TerminalColorScheme.resolve("unknown") == .mutyDark)
    }

    func testSavedSessionSearch() {
        var first = SessionProfile(); first.name = "ASA edge"; first.host = "10.0.0.1"; first.folder = "Cisco  West/KOR"
        var second = SessionProfile(); second.name = "Backup"; second.host = "asa-backup.invalid"
        var third = SessionProfile(); third.name = "Other"; third.host = "other.invalid"; third.folder = "Archive/ASA"
        let profiles = [third, second, first]
        assert(SavedSessionSearch.matches(profiles, query: "").isEmpty)
        assert(SavedSessionSearch.matches(profiles, query: "  ").isEmpty)
        assert(SavedSessionSearch.matches(profiles, query: " ASA ").map(\.id) == [first.id, second.id, third.id])
        assert(SavedSessionSearch.matches(profiles, query: "cisco  west/kor").map(\.id) == [first.id])
        assert(SavedSessionSearch.matches(profiles, query: "cisco west kor").map(\.id) == [first.id])
        assert(SavedSessionSearch.matches(profiles, query: "archive").map(\.id) == [third.id])
        assert(SavedSessionSearch.matches(profiles, query: "10.0.0.1").map(\.id) == [first.id])
        assert(SavedSessionSearch.matches(profiles, query: "missing.invalid").isEmpty)
        var linux = SessionProfile(); linux.name = "Database"; linux.host = "db.invalid"; linux.folder = "linux_MSR/ERSL"
        var lin = SessionProfile(); lin.name = "lin.gritsenko.me"; lin.host = "lin.gritsenko.me"
        assert(SavedSessionSearch.matches([linux, lin], query: "lin").map(\.id) == [lin.id, linux.id])
        assert(SavedSessionSearch.matches([linux, lin], query: "lin.").map(\.id) == [lin.id])
    }
    @MainActor func testEditorEscapeAndCompletedTransfers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppModel(store: ProfileStore(directory: directory), keychain: LockedCredentials())
        let queue = SFTPTransferQueue()
        try runSFTPTest {
            let owner = UUID()
            queue.attach(owner: owner, executor: MemoryTransferExecutor())
            try await queue.run(owner: owner, request: SFTPQueueTests.request(["test.txt"]), resolveConflict: SFTPQueueTests.replace)
        }
        let sessionID = UUID()
        let browser = SFTPBrowserModel(client: SFTPClient(arguments: []), app: app, sessionID: sessionID, transferQueue: queue)
        defer {
            browser.disconnect()
            UserDefaults.standard.removeObject(forKey: "sftp-local-" + sessionID.uuidString)
        }
        let view = NSHostingView(rootView: SFTPTransfersView(queue: queue, browser: browser))
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 180)
        view.layoutSubtreeIfNeeded()
        let before = view.fittingSize.height
        queue.clearFinished()
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        assert(before > 10 && before < 70 && view.fittingSize.height < 10)
        let snapshot = try RemoteTextSnapshot(bytes: Data("test\n".utf8), attributes: SFTPAttributes())
        let editor = RemoteTextEditor(path: "/test.txt", snapshot: snapshot, readOnly: false, tabGroupID: UUID()) { _, expected in
            fatalError("Escape must not save an unchanged file")
        }
        var closed = false
        editor.onClose = { closed = true }
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: editor.window!.windowNumber, context: nil,
                                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        editor.window!.sendEvent(event)
        assert(closed)

        let disconnectingEditor = RemoteTextEditor(path: "/disconnect.txt", snapshot: snapshot, readOnly: false, tabGroupID: UUID()) { _, _ in
            fatalError("A disconnected editor must retain its draft instead of saving")
        }
        let dirtyWindow = disconnectingEditor.window!
        defer { dirtyWindow.close() }
        func textView(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            return view.subviews.lazy.compactMap { textView(in: $0) }.first
        }
        guard let draft = textView(in: dirtyWindow.contentView!) else {
            throw MutyError("Remote editor text view is missing")
        }
        draft.string = "unsaved draft\n"
        var draftClosed = false
        var selectedSaveAfterDisconnect = false
        disconnectingEditor.onClose = { draftClosed = true }
        let application = NSApplication.shared
        let disconnectDuringPrompt = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !selectedSaveAfterDisconnect, let prompt = application.modalWindow else { return }
                disconnectingEditor.connectionEnded()
                selectedSaveAfterDisconnect = true
                application.stopModal(withCode: .alertFirstButtonReturn)
                prompt.orderOut(nil)
            }
        }
        RunLoop.main.add(disconnectDuringPrompt, forMode: .modalPanel)
        defer { disconnectDuringPrompt.invalidate() }
        dirtyWindow.performClose(nil)
        assert(selectedSaveAfterDisconnect && !draftClosed)
        assert(draft.string == "unsaved draft\n")
    }
    @MainActor func testIndependentKnownHosts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty host keys " + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = directory.appendingPathComponent("host")
        let generate = Process()
        generate.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        generate.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", key.path]
        try generate.run(); generate.waitUntilExit()
        assert(generate.terminationStatus == 0)
        let publicKey = try String(contentsOf: key.appendingPathExtension("pub"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let source = directory.appendingPathComponent("openssh")
        try Data(("host.invalid " + publicKey + "\n@revoked old.invalid " + publicKey +
                  "\n@cert-authority *.test.invalid " + publicKey + "\n").utf8).write(to: source)
        let hash = Process()
        hash.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        hash.arguments = ["-H", "-f", source.path]
        hash.standardOutput = FileHandle.nullDevice; hash.standardError = FileHandle.nullDevice
        try hash.run(); hash.waitUntilExit()
        assert(hash.terminationStatus == 0)
        let original = try Data(contentsOf: source)
        let file = directory.appendingPathComponent("muty/known_hosts")
        let store = KnownHostsStore(file: file)
        let imported = try store.importFrom(source)
        let repeated = try store.importFrom(source)
        let preserved = try Data(contentsOf: source)
        assert(imported == 3 && repeated == 0 && preserved == original)
        assert(store.entries.count == 3 && store.entries.contains { $0.marker == "@revoked" })
        assert(store.entries.contains { $0.marker == "@cert-authority" })
        assert(store.entries.contains { $0.hosts.hasPrefix("|1|") && $0.matches("host.invalid") })
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        assert(mode?.intValue == 0o600)
        let backup = try store.remove([store.entries[0].id])
        assert(FileManager.default.fileExists(atPath: backup.path))
        assert(store.entries.count == 2)
        let afterRemoval = try Data(contentsOf: source)
        assert(afterRemoval == original)
        var profile = SessionProfile(); profile.user = "tester"
        let options = try SSHNetworking.transportArguments(profile, knownHostsFile: file)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = options + ["-G", "host.invalid"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let config = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        assert(process.terminationStatus == 0)
        assert(config.contains("userknownhostsfile " + file.path))
        assert(config.contains("globalknownhostsfile /dev/null"))
        let link = directory.appendingPathComponent("symlink")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        do { try KnownHostsStore.prepare(file: link); fatalError("Host-key symlinks must be rejected") }
        catch is POSIXError {}
    }
    @MainActor func testSwitchToIdentityDoesNotRequireOldKeychainPassword() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var profile = SessionProfile()
        profile.host = "example.invalid"; profile.user = "tester"
        profile.savePassword = true; profile.authentication = .password
        try store.save([profile])
        let credentials = LockedCredentials()
        let model = AppModel(store: store, keychain: credentials)
        profile.authentication = .identityFile; profile.identityFile = "/tmp/test-key"
        // Keep the stale flag from the saved password profile.
        try model.save(profile, password: "", reuse: false)
        assert(credentials.accesses == 0)
        let loaded = try store.load()
        assert(loaded.first?.authentication == .identityFile)
    }
    @MainActor func testDragMoveAndFavoritePersist() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var p = SessionProfile(); p.host = "example.invalid"; p.user = "tester"
        try store.save([p])
        let model = AppModel(store: store, keychain: LockedCredentials())
        assert(model.dropSessions(["muty-session:" + p.id.uuidString], into: "Prod/DB"))
        assert(!model.dropSessions([UUID().uuidString], into: "Bad"))
        model.toggleFavorite(p)
        let saved = try store.load()
        assert(saved[0].folder == "Prod/DB" && saved[0].favorite)
        model.toggleFavorite(saved[0])
        let removed = try store.load()
        assert(!removed[0].favorite)
        assert(model.dropSessions(["muty-session:" + p.id.uuidString], into: nil))
        let root = try store.load()
        assert(root[0].folder == nil)
        assert(model.profiles(in: nil).contains { $0.id == p.id })
        model.createFolder("Source/Empty")
        model.createFolder("Target")
        assert(model.dropSessions(["muty-session:" + p.id.uuidString], into: "Source"))
        assert(!model.dropSessions(["muty-folder:Source"], into: "Source/Empty"))
        assert(model.dropSessions(["muty-folder:Source"], into: "Target"))
        assert(model.folders.contains("Target/Source/Empty"))
        assert(!model.folders.contains("Source"))
        let moved = try store.load()
        assert(moved[0].id == p.id && moved[0].folder == "Target/Source")
        let savedFolders = try store.loadFolders()
        assert(savedFolders.contains("Target/Source/Empty"))
    }
    @MainActor func testCorruptProfilesAreNotOverwritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ProfileStore(directory: directory)
        let broken = Data("{broken-json".utf8)
        try broken.write(to: store.file)
        let model = AppModel(store: store, keychain: LockedCredentials())
        assert(model.readOnly)
        var p = SessionProfile(); p.host = "example.invalid"; p.user = "tester"
        do { try model.save(p, password: "", reuse: false); fatalError("save must fail") } catch {}
        let actual = try Data(contentsOf: store.file)
        assert(actual == broken)
    }

    @MainActor func testRepeatedSaveAsNeverOverwritesProfile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: ProfileStore(directory: directory), keychain: LockedCredentials())
        var p = SessionProfile(); p.host = "example.invalid"; p.user = "tester"
        let connection = SSHConnection(profile: p, manual: true, temporary: true, credentials: LockedCredentials())
        model.saveTemporaryProfile(connection)
        guard let first = model.editing?.profile else { fatalError("missing draft") }
        assert(model.editing?.fromTemporaryTab == true && model.editing?.original == nil)
        try model.save(first, password: "", reuse: false)
        model.saveTemporaryProfile(connection)
        guard let second = model.editing?.profile else { fatalError("missing draft") }
        assert(first.id != second.id && second.id != connection.profile.id)
        assert(!second.savePassword)
        assert(model.profiles.count == 1)
    }

    @MainActor func testRealBrokerAndHelper() throws {
        let credentials = DisposableCredentials()
        let broker = AskpassBroker(credentials: credentials)
        let env = try broker.start(connectionID: UUID(), profileID: UUID())
        defer { broker.stop() }
        let path = env["MUTY_ASKPASS_SOCKET"]!
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("muty-askpass")
        func invoke(_ prompt: String, token: String? = nil) throws -> (Int32, Data) {
            let process = Process()
            process.executableURL = helper
            process.arguments = [prompt]
            var environment = ProcessInfo.processInfo.environment
            environment.merge(env) { _, new in new }
            environment["SSH_ASKPASS_PROMPT"] = ""
            if let token { environment["MUTY_ASKPASS_TOKEN"] = token }
            process.environment = environment
            let output = Pipe(); process.standardOutput = output; process.standardError = Pipe()
            try process.run()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            guard !process.isRunning else {
                process.terminate(); broker.stop(); process.waitUntilExit()
                throw MutyError("Broker helper timed out")
            }
            return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile())
        }
        let invalid = try invoke("tester@localhost's password: ", token: "wrong")
        assert(invalid.0 != 0 && invalid.1.isEmpty && credentials.reads == 0)
        let passphrase = try invoke("Enter passphrase for key '/tmp/key': ")
        assert(passphrase.0 != 0 && passphrase.1.isEmpty && credentials.reads == 0)
        let first = try invoke("tester@localhost's password: ")
        assert(first.0 == 0 && first.1 == Data("throwaway-broker-secret\n".utf8))
        assert(credentials.reads == 1)
        let replay = try invoke("tester@localhost's password: ")
        assert(replay.0 != 0 && replay.1.isEmpty && credentials.reads == 1)
        broker.stop()
        assert(!FileManager.default.fileExists(atPath: path))
        assert(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path))
    }

    @MainActor func testBrokerRestartRevokesSocket() throws {
        let broker = AskpassBroker(credentials: LockedCredentials())
        defer { broker.stop() }
        var previous: String?
        var tokens = Set<String>()
        for _ in 0..<50 {
            let environment = try broker.start(connectionID: UUID(), profileID: UUID())
            if let previous { assert(!FileManager.default.fileExists(atPath: previous)) }
            let path = environment["MUTY_ASKPASS_SOCKET"]!
            assert(FileManager.default.fileExists(atPath: path))
            let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber
            assert(mode.intValue == 0o600)
            assert(tokens.insert(environment["MUTY_ASKPASS_TOKEN"]!).inserted)
            previous = path
        }
        broker.stop(); broker.stop()
        assert(!FileManager.default.fileExists(atPath: previous!))
    }

    @MainActor func testPasswordRetryAndCancellation() throws {
        let credentials = BulkForgetCredentials()
        let broker = AskpassBroker(credentials: credentials)
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("muty-askpass")
        defer { broker.stop() }
        func invoke(_ environment: [String: String], _ prompt: String) throws -> (Int32, String) {
            let process = Process(), output = Pipe()
            process.executableURL = helper
            process.arguments = [prompt]
            var env = ProcessInfo.processInfo.environment
            env.merge(environment) { _, new in new }
            env["SSH_ASKPASS_PROMPT"] = ""
            process.environment = env
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            guard !process.isRunning else {
                process.terminate(); broker.stop(); process.waitUntilExit()
                throw MutyError("Askpass helper timed out")
            }
            return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        let passwordPrompt = "tester@localhost's password: "
        var retryFlags: [Bool] = []
        broker.interactivePrompt = { _, _, _, retry in
            retryFlags.append(retry)
            return retryFlags.count == 1 ? "wrong-test-password" : "correct-test-password"
        }
        let firstEnvironment = try broker.start(connectionID: UUID(), profileID: UUID())
        let first = try invoke(firstEnvironment, passwordPrompt)
        let second = try invoke(firstEnvironment, passwordPrompt)
        guard first.0 == 0, second.0 == 0, retryFlags == [false, true] else {
            throw MutyError("Interactive password retry state was not preserved")
        }
        let passphrase = try invoke(firstEnvironment, "Enter passphrase for key '/tmp/key': ")
        guard passphrase.0 == 0, retryFlags == [false, true, false] else {
            throw MutyError("Password warning leaked to passphrase prompt")
        }
        var cancelledPrompts = 0
        broker.interactivePrompt = { _, _, _, _ in cancelledPrompts += 1; return nil }
        let secondEnvironment = try broker.start(connectionID: UUID(), profileID: UUID())
        let cancelled = try invoke(secondEnvironment, passwordPrompt)
        let repeated = try invoke(secondEnvironment, passwordPrompt)
        guard cancelled.0 != 0, repeated.0 != 0, cancelled.1.isEmpty, repeated.1.isEmpty,
              cancelledPrompts == 1 else {
            throw MutyError("Cancelled authentication reopened a password prompt")
        }
    }

    @MainActor func testRestoreSavedPasswordIntoEmptyStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceStore = ProfileStore(directory: root.appendingPathComponent("source"))
        var profile = SessionProfile()
        profile.host = "backup.invalid"; profile.user = "tester"
        profile.authentication = .password; profile.savePassword = true
        try sourceStore.save([profile])
        let sourceVault = VaultStore(directory: sourceStore.directory)
        try sourceVault.initialize(masterPassword: nil)
        try sourceVault.write(id: profile.id, password: "disposable-backup-password")
        let source = AppModel(store: sourceStore)
        let destinationStore = ProfileStore(directory: root.appendingPathComponent("destination"))
        let destination = AppModel(store: destinationStore)
        try destination.vault.initialize(masterPassword: nil)
        try runSFTPTest {
            let snapshot = try await source.makeFullBackup()
            let archive = try BackupArchive.encode(snapshot, masterPassword: "disposable-archive-password")
            let backup = try BackupArchive.decode(archive, masterPassword: "disposable-archive-password")
            let plan = try destination.prepareRestore(backup, selected: [profile.id], keyBindings: [:], restorePasswords: true)
            try destination.applyRestore(plan)
            let restored = try destinationStore.load()
            guard let session = restored.first, restored.count == 1, session.savePassword,
                  try destination.vault.read(id: session.id) == "disposable-backup-password" else {
                throw MutyError("The restored session did not retain its saved password.")
            }
        }
    }

    @MainActor func testSFTPUnicodeDeletion() throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixtures = env["MUTY_TEST_FIXTURES"], let port = env["MUTY_TEST_PORT"] else {
            throw MutyError("Unicode deletion test requires the disposable SSH server.")
        }
        let client = SFTPClient(arguments: [
            "-F", "/dev/null", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "UserKnownHostsFile=" + fixtures + "/known_hosts",
            "-o", "StrictHostKeyChecking=yes", "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes",
            "-p", port, "-i", fixtures + "/client", "-s", "tester@127.0.0.1", "sftp"
        ])
        defer { client.shutdown() }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("fixture".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let prefix = UUID().uuidString
        let first = "/tmp/" + prefix + "-caf\u{e9}"
        let second = "/tmp/" + prefix + "-cafe\u{301}"
        try runSFTPTest {
            try await client.perform { sftp in
                for path in [first, second] {
                    try sftp.upload(source, to: path, replace: false) { _, _, _ in }
                }
                let selected = Set([BrowserFile.selectionID(first)])
                let matches = try sftp.list("/tmp").filter { selected.contains($0.id) }
                guard matches.count == 1 else { throw MutyError("SFTP selection matched both Unicode forms.") }
                try sftp.removeTree(matches[0].path)
                guard try sftp.attributes(first) == nil, try sftp.attributes(second) != nil else {
                    throw MutyError("SFTP deletion removed the wrong Unicode filename.")
                }
            }
        }
    }

    @MainActor func testUnreadableBookmarks() throws {
        let key = "sftp-bookmarks"
        let defaults = UserDefaults.standard
        let broken = Data("{".utf8)
        defaults.set(broken, forKey: key)
        defer { defaults.removeObject(forKey: key) }
        let store = SFTPBookmarks.shared
        assert(store.loadError != nil)
        do {
            try store.save([], for: SFTPBookmarks.filesDestination)
            preconditionFailure("Overwrote unreadable bookmarks")
        } catch is MutyError {
            assert(defaults.data(forKey: key) == broken)
        }
    }

    func testRealVaultRoundTrip() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("muty-vault-check-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VaultStore(directory: directory)
        try store.initialize(masterPassword: nil)
        let id = UUID()
        defer { try? store.delete(id: id) }
        let absent = try store.read(id: id)
        assert(absent == nil)
        try store.write(id: id, password: "disposable-first")
        let first = try store.read(id: id)
        assert(first == "disposable-first")
        try store.write(id: id, password: "disposable-updated")
        let second = try store.read(id: id)
        assert(second == "disposable-updated")
        try store.delete(id: id)
        let deleted = try store.read(id: id)
        assert(deleted == nil)
        try store.delete(id: id)
    }

    @MainActor func testPTYSSH() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MUTY_TEST_PORT"], let fixtures = env["MUTY_TEST_FIXTURES"] else {
            throw MutyError("PTY test requires disposable stand")
        }
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let observer = PTYObserver(); view.processDelegate = observer
        view.startProcess(executable: "/usr/bin/ssh", args: [
            "-F", "/dev/null", "-o", "GlobalKnownHostsFile=/dev/null", "-tt", "-p", port, "-i", fixtures + "/client",
            "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=3",
            "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + fixtures + "/known_hosts",
            "tester@127.0.0.1", "test -t 0 && stty size && printf 'MUTY_PTY_OK Привет\\n'"
        ], environment: ["PATH=/usr/bin:/bin", "TERM=xterm-256color", "LC_ALL=en_US.UTF-8"])
        let pid = view.process.shellPid
        defer { if !observer.ended { view.terminate() } }
        let deadline = Date().addingTimeInterval(12)
        while !observer.ended && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard observer.ended else { throw MutyError("PTY SSH timeout") }
        // Allow ordered terminal data callbacks to finish after process exit.
        for _ in 0..<10 { _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        let output = String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self)
        guard observer.status == 0, output.contains("MUTY_PTY_OK Привет") else {
            throw MutyError("PTY SSH failed: status \(observer.status.map(String.init) ?? "nil")")
        }
        assert(pid > 0)
        assert(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @MainActor func testIsolatedHostKeyConnections() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MUTY_TEST_PORT"].flatMap(Int.init), let fixtures = env["MUTY_TEST_FIXTURES"] else {
            throw MutyError("Host-key integration requires the disposable stand")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty host integration " + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let trusted = try String(contentsOfFile: fixtures + "/known_hosts", encoding: .utf8)
        let source = KnownHostsStore(file: URL(fileURLWithPath: fixtures + "/known_hosts"))
        guard let first = source.entries.first else { throw MutyError("Missing test host key") }
        let line = trusted.components(separatedBy: "\n")[first.id]
        let fields = line.split(whereSeparator: \.isWhitespace)
        let actualKey = fields.dropFirst().joined(separator: " ")
        let wrongKeyFile = directory.appendingPathComponent("wrong")
        let generate = Process()
        generate.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        generate.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", wrongKeyFile.path]
        try generate.run(); generate.waitUntilExit()
        guard generate.terminationStatus == 0 else { throw MutyError("Test key generation failed") }
        let wrongKey = try String(contentsOf: wrongKeyFile.appendingPathExtension("pub"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for scenario in ["direct", "jump", "changedTarget", "changedJump"] {
            let throughJump = scenario != "direct"
            let file = directory.appendingPathComponent(scenario + "/known_hosts")
            try KnownHostsStore.prepare(file: file)
            let jumpKey = scenario == "changedJump" ? wrongKey : actualKey
            let targetKey = scenario == "changedTarget" ? wrongKey : actualKey
            try Data(("[127.0.0.1]:\(port) \(jumpKey)\n127.0.0.1 \(targetKey)\n").utf8).write(to: file)
            var jump = SessionProfile()
            jump.host = "127.0.0.1"; jump.port = port; jump.user = "tester"
            jump.authentication = .identityFile; jump.identityFile = fixtures + "/client"
            var target = jump
            target.id = UUID(); target.sftpEnabled = true
            if throughJump { target.port = 22; target.jumpHostID = jump.id }
            let connection = SSHConnection(profile: target, manual: false, credentials: LockedCredentials(), knownHostsFile: file, sshOptions: ["-v"])
            connection.resolveJumpProfile = { _ in jump }
            defer {
                connection.disconnect()
                UserDefaults.standard.removeObject(forKey: "sftp-local-" + target.id.uuidString)
                UserDefaults.standard.removeObject(forKey: "sftp-remote-" + target.id.uuidString)
            }
            connection.start()
            let rejected = scenario.hasPrefix("changed")
            let deadline = Date().addingTimeInterval(12)
            while connection.running && !connection.canOpenSFTP && Date() < deadline {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            if rejected {
                let output = String(decoding: connection.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
                guard !connection.running, !connection.transportReady,
                      output.contains("HOST IDENTIFICATION HAS CHANGED") || output.contains("Host key verification failed") else {
                    throw MutyError("Changed host key was not rejected: " + scenario)
                }
            } else {
                guard connection.transportReady else {
                    let output = String(decoding: connection.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
                    throw MutyError("Isolated host-key SSH failed: \(scenario); \(connection.error ?? connection.status); \(output.suffix(3000))")
                }
                let app = AppModel(store: ProfileStore(directory: directory.appendingPathComponent(scenario + "/profile")), keychain: LockedCredentials())
                connection.openFileBrowser(app: app)
                let sftpDeadline = Date().addingTimeInterval(10)
                while connection.fileBrowser?.remotePath.isEmpty == true && connection.fileBrowser?.error == nil && Date() < sftpDeadline {
                    _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
                }
                guard let browser = connection.fileBrowser, !browser.remotePath.isEmpty, browser.error == nil else {
                    throw MutyError("SFTP over isolated host-key SSH failed: " + scenario)
                }
            }
            connection.disconnect()
        }
        guard try String(contentsOfFile: fixtures + "/known_hosts", encoding: .utf8) == trusted else {
            throw MutyError("Source known_hosts was modified")
        }
    }

    @MainActor private func waitForInteractiveShell(_ connection: SSHConnection) throws {
        let deadline = Date().addingTimeInterval(12)
        while connection.running && connection.terminal.process.shellPid <= 0 && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard connection.running, connection.terminal.process.shellPid > 0 else {
            throw MutyError("Interactive shell did not start: " + (connection.error ?? connection.status))
        }
    }

    @MainActor func testFullPasswordConnection(wrongPassword: Bool = false) throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MUTY_TEST_PORT"].flatMap(Int.init), let fixtures = env["MUTY_TEST_FIXTURES"] else {
            throw MutyError("Full connection test requires disposable stand")
        }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("muty-auth-vault-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VaultStore(directory: directory)
        try store.initialize(masterPassword: nil)
        var profile = SessionProfile()
        profile.host = "127.0.0.1"; profile.port = port; profile.user = "tester"
        profile.authentication = .password; profile.savePassword = true
        let password = try String(contentsOfFile: fixtures + "/password", encoding: .utf8)
        try store.write(id: profile.id, password: wrongPassword ? "deliberately-wrong-test-password" : password)
        defer { try? store.delete(id: profile.id) }
        let connection = SSHConnection(profile: profile, manual: false, credentials: store,
            knownHostsFile: URL(fileURLWithPath: fixtures + "/known_hosts"))
        defer { connection.disconnect() }
        connection.terminal.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        connection.start()
        guard connection.running else { throw MutyError(connection.error ?? "SSHConnection failed to launch") }
        if wrongPassword {
            let application = NSApplication.shared
            var prompts = 0
            var sawWarning = false
            let cancelRetry = Timer(timeInterval: 0.02, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let panel = application.modalWindow as? NativeSSHPasswordPanel else { return }
                    prompts += 1
                    sawWarning = panel.contentView?.subviews.compactMap { $0 as? NSTextField }
                        .contains { $0.stringValue == "Authentication failed. Check your password and try again." } == true
                    panel.cancel(nil)
                }
            }
            RunLoop.main.add(cancelRetry, forMode: .modalPanel)
            defer { cancelRetry.invalidate() }
            let deadline = Date().addingTimeInterval(10)
            while connection.running && Date() < deadline {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            guard prompts == 1, !connection.running else {
                throw MutyError("Expected one password prompt and one Cancel; saw \(prompts), running=\(connection.running)")
            }
            guard sawWarning else { throw MutyError("Missing warning after rejected saved password") }
            guard try store.read(id: profile.id) == "deliberately-wrong-test-password" else {
                throw MutyError("Cancelling retry changed saved password")
            }
            let cleanup = Date().addingTimeInterval(4)
            while !connection.disconnectFinished && Date() < cleanup {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            assert(connection.disconnectFinished)
            return
        }
        try waitForInteractiveShell(connection)
        let pid = connection.terminal.process.shellPid
        connection.terminal.send(txt: "printf 'MUTY_FULL_CHAIN_OK\\n'\n")
        let deadline = Date().addingTimeInterval(12)
        var succeeded = false
        while connection.running && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            let text = String(decoding: connection.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
            // Marker alone is echoed before auth. Require a separate output line.
            if text.components(separatedBy: "\n").contains(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == "MUTY_FULL_CHAIN_OK"
            }) { succeeded = true; break }
        }
        guard succeeded else { throw MutyError("Full password chain did not produce command output: \(connection.status)") }
        connection.disconnect()
        let cleanupDeadline = Date().addingTimeInterval(4)
        while Date() < cleanupDeadline && kill(pid, 0) == 0 {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        assert(!connection.running)
        assert(kill(pid, 0) == -1 && errno == ESRCH)
        assert(connection.status == "Disconnected")
    }

    @MainActor func testLifecycleStress() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MUTY_TEST_PORT"].flatMap(Int.init), let fixtures = env["MUTY_TEST_FIXTURES"] else {
            throw MutyError("Lifecycle test requires stand")
        }
        var profile = SessionProfile()
        profile.host = "127.0.0.1"; profile.port = port; profile.user = "tester"
        profile.authentication = .identityFile; profile.identityFile = fixtures + "/client"
        var connections: [SSHConnection] = []
        defer { connections.forEach { $0.disconnect() } }
        for _ in 0..<12 {
            let c = SSHConnection(profile: profile, manual: false, credentials: LockedCredentials(),
                knownHostsFile: URL(fileURLWithPath: fixtures + "/known_hosts"))
            connections.append(c)
            c.start()
            guard c.running else { throw MutyError("Lifecycle transport did not start") }
            c.disconnect(); c.disconnect()
        }
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline && connections.contains(where: { !$0.disconnectFinished }) {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        assert(connections.allSatisfy { !$0.running && $0.status == "Disconnected" })
        assert(connections.allSatisfy { $0.disconnectFinished })
        // A subsequent session must still authenticate after cancellation stress.
        try testPTYSSH()
    }

    @MainActor func testAuthCancellationAndParallelSessions() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MUTY_TEST_PORT"].flatMap(Int.init), let fixtures = env["MUTY_TEST_FIXTURES"] else {
            throw MutyError("Parallel test requires stand")
        }
        let knownHosts = URL(fileURLWithPath: fixtures + "/known_hosts")
        var profile = SessionProfile()
        profile.host = "127.0.0.1"; profile.port = port; profile.user = "tester"
        profile.authentication = .password
        let waiting = SSHConnection(profile: profile, manual: true, credentials: LockedCredentials(), knownHostsFile: knownHosts)
        profile.authentication = .identityFile; profile.identityFile = fixtures + "/client"
        let first = SSHConnection(profile: profile, manual: false, credentials: LockedCredentials(), knownHostsFile: knownHosts)
        let second = SSHConnection(profile: profile, manual: false, credentials: LockedCredentials(), knownHostsFile: knownHosts)
        let all = [waiting, first, second]
        defer { all.forEach { $0.disconnect() } }
        all.forEach { $0.start() }
        try waitForInteractiveShell(first)
        try waitForInteractiveShell(second)
        let pids = all.map { $0.terminal.process.shellPid }
        func output(_ c: SSHConnection) -> String {
            String(decoding: c.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
        }
        func wait(_ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(10)
            while !predicate() && Date() < deadline {
                _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            return predicate()
        }
        first.terminal.send(txt: "printf 'PARALLEL_ONE\\n'\n")
        second.terminal.send(txt: "printf 'PARALLEL_TWO\\n'\n")
        func marker(_ c: SSHConnection, _ value: String) -> Bool {
            output(c).components(separatedBy: "\n").contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == value
            }
        }
        guard wait({ output(waiting).contains("password:") && marker(first, "PARALLEL_ONE") && marker(second, "PARALLEL_TWO") }) else {
            throw MutyError("Parallel/auth-prompt setup failed")
        }
        waiting.disconnect(); first.disconnect()
        guard wait({ waiting.disconnectFinished && first.disconnectFinished && kill(pids[1], 0) == -1 }) else {
            throw MutyError("Cancelled sessions leaked processes")
        }
        assert(second.running)
        second.terminal.send(txt: "printf 'STILL_ALIVE\\n'\n")
        guard wait({ marker(second, "STILL_ALIVE") }) else { throw MutyError("Neighbor session was disrupted") }
        second.terminal.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        let terminal = second.terminal.getTerminal()
        second.terminal.send(txt: "stty size; printf 'RESIZE_DONE\\n'\n")
        guard wait({ marker(second, "RESIZE_DONE") }) else { throw MutyError("Resize command stalled") }
        let expectedSize = "\(terminal.rows) \(terminal.cols)"
        assert(output(second).contains(expectedSize))
        second.terminal.send(txt: "sleep 30\n")
        let pause = Date().addingTimeInterval(0.3)
        while Date() < pause { _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        second.terminal.send(txt: "\u{3}")
        second.terminal.send(txt: "printf 'CTRL_C_OK\\n'\n")
        guard wait({ marker(second, "CTRL_C_OK") }) else { throw MutyError("Ctrl-C did not restore shell input") }
        second.terminal.send(txt: "seq 1 5000; printf 'FLOOD_DONE\\n'\n")
        guard wait({ marker(second, "FLOOD_DONE") }) else { throw MutyError("Output flood stalled") }
        second.terminal.send(txt: "vim -Nu NONE -n /tmp/muty-vim-check\n")
        guard wait({ second.terminal.getTerminal().isCurrentBufferAlternate }) else { throw MutyError("vim did not open alternate screen") }
        second.terminal.send(txt: "iPTY_VIM_TEXT")
        guard wait({ output(second).contains("PTY_VIM_TEXT") }) else { throw MutyError("vim did not accept text") }
        second.terminal.send(txt: "\u{1b}")
        second.terminal.send(txt: ":wq\n")
        guard wait({ !second.terminal.getTerminal().isCurrentBufferAlternate }) else { throw MutyError("vim did not return to shell") }
        second.terminal.send(txt: "grep -qx PTY_VIM_TEXT /tmp/muty-vim-check && printf 'VIM_OK\\n'\n")
        guard wait({ marker(second, "VIM_OK") }) else { throw MutyError("vim saved text verification failed") }
        second.terminal.send(txt: "top -d 1\n")
        let topPause = Date().addingTimeInterval(0.5)
        while Date() < topPause { _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        second.terminal.send(txt: "q")
        second.terminal.send(txt: "printf 'TOP_EXIT_OK\\n'\n")
        guard wait({ marker(second, "TOP_EXIT_OK") }) else { throw MutyError("top exit failed") }
        second.terminal.send(txt: "printf 'PASTE_ONE\\n'\nprintf 'PASTE_TWO\\n'\n")
        guard wait({ marker(second, "PASTE_ONE") && marker(second, "PASTE_TWO") }) else { throw MutyError("multiline terminal input failed") }
        second.disconnect()
        guard wait({ kill(pids[2], 0) == -1 }) else { throw MutyError("Final child leaked") }
    }

    @MainActor func testServerTermination(blackhole: Bool = false) throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MUTY_TEST_PORT"].flatMap(Int.init), let fixtures = env["MUTY_TEST_FIXTURES"],
              let container = env["MUTY_TEST_CONTAINER"], container.hasPrefix("muty-test-") else {
            throw MutyError("Network test requires disposable container")
        }
        var profile = SessionProfile()
        profile.host = "127.0.0.1"; profile.port = port; profile.user = "tester"
        profile.authentication = .identityFile; profile.identityFile = fixtures + "/client"
        let c = SSHConnection(profile: profile, manual: false, credentials: LockedCredentials(),
            knownHostsFile: URL(fileURLWithPath: fixtures + "/known_hosts"),
            sshOptions: ["-o", "ServerAliveInterval=1", "-o", "ServerAliveCountMax=2"])
        defer { c.disconnect() }
        c.start()
        try waitForInteractiveShell(c)
        let pid = c.terminal.process.shellPid
        c.terminal.send(txt: "printf 'NETWORK_READY\\n'\n")
        let deadline = Date().addingTimeInterval(10)
        var ready = false
        while c.running && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            let text = String(decoding: c.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
            if text.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "NETWORK_READY" }) { ready = true; break }
        }
        guard ready else { throw MutyError("Network test did not authenticate") }
        let stop = Process()
        stop.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        stop.arguments = ["docker", blackhole ? "pause" : "kill", container]
        stop.standardOutput = FileHandle.nullDevice; stop.standardError = FileHandle.nullDevice
        try stop.run()
        let end = Date().addingTimeInterval(8)
        while (c.running || !c.disconnectFinished || kill(pid, 0) == 0 || stop.isRunning) && Date() < end {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard !stop.isRunning, stop.terminationStatus == 0 else { throw MutyError("Could not stop disposable server") }
        assert(!c.running && c.error == nil && c.status == "Disconnected")
        assert(pid > 0 && kill(pid, 0) == -1 && errno == ESRCH)
    }

    @MainActor func testManagedKeysPreserveEncryptionAndPermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("encrypted-key")
        let generate = Process(); generate.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        generate.arguments = ["-q", "-t", "ed25519", "-N", "throwaway-test-passphrase", "-f", source.path]
        try generate.run(); generate.waitUntilExit(); assert(generate.terminationStatus == 0)
        let original = try Data(contentsOf: source)
        let vault = VaultStore(directory: directory)
        let library = SSHKeyLibrary(directory: directory.appendingPathComponent("library"), vault: vault)
        let imported = try library.add(file: source, copy: true)
        let stored = try library.path(for: imported.id)
        let actual = try Data(contentsOf: URL(fileURLWithPath: stored))
        assert(actual == original)
        let mode = try FileManager.default.attributesOfItem(atPath: stored)[.posixPermissions] as! NSNumber
        assert(mode.intValue == 0o600)
        let reloaded = SSHKeyLibrary(directory: library.directory, vault: vault)
        assert(reloaded.keys.count == 1 && reloaded.keys[0].fingerprint.hasPrefix("SHA256:"))
        var profile = SessionProfile(); profile.host = "example.invalid"; profile.user = "qa"
        profile.authentication = .identityFile; profile.keyID = imported.id
        let validated = try profile.validated(); assert(validated.keyID == imported.id)
        try library.remove(imported)
        assert(!FileManager.default.fileExists(atPath: stored))
        assert(FileManager.default.fileExists(atPath: source.path))
        let reference = try library.add(file: source, copy: false)
        try library.remove(reference)
        let remaining = try Data(contentsOf: source); assert(remaining == original)
        do { _ = try library.add(file: source.appendingPathExtension("pub"), copy: true); fatalError("public key accepted") } catch {}
    }

    func testQuickAddressAndPasteSafety() throws {
        do {
            _ = try ConnectionAddress.parse("example.invalid", defaultUser: "", defaultPort: 22)
            throw MutyError("Missing username accepted")
        } catch {
            assert(error.localizedDescription == "Enter an SSH username.")
        }
        let embedded = try ConnectionAddress.parse("ops@example.invalid", defaultUser: "", defaultPort: 22)
        assert(embedded.user == "ops")
        let selected = try ConnectionAddress.parse("example.invalid", defaultUser: "credential-user", defaultPort: 22)
        assert(selected.user == "credential-user")
        let address = try ConnectionAddress.parse("ops@example.invalid:2222", defaultUser: "default", defaultPort: 22)
        assert(address.user == "ops" && address.host == "example.invalid" && address.port == 2222)
        let ipv6 = try ConnectionAddress.parse("ops@[::1]:2200", defaultUser: "default", defaultPort: 22)
        assert(ipv6.host == "::1" && ipv6.port == 2200)
        for input in ["user@@host", "host:bad", "host:70000", "[::1", "-oBad"] {
            do { _ = try ConnectionAddress.parse(input, defaultUser: "qa", defaultPort: 22); fatalError("Invalid address accepted") } catch {}
        }
        assert(!PasteSafety.needsConfirmation("echo safe"))
        assert(PasteSafety.needsConfirmation("echo one\necho two"))
        assert(PasteSafety.needsConfirmation("echo run\r"))
        var p = SessionProfile(); p.color = "Red"
        let decoded = try JSONDecoder().decode(SessionProfile.self, from: JSONEncoder().encode(p))
        assert(decoded.color == "Red")
    }

    func testLegacyProfilePreservesPasswordMode() throws {
        let json = "{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"old\",\"host\":\"example.invalid\",\"port\":22,\"user\":\"tester\",\"savePassword\":true}"
        let profile = try JSONDecoder().decode(SessionProfile.self, from: Data(json.utf8))
        assert(profile.authentication == .password)
        assert(!profile.favorite)
        var legacyCombined = profile
        legacyCombined.authentication = .agentAndPassword
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-legacy-combined-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        try store.save([legacyCombined])
        let loaded = try store.load()
        assert(loaded.count == 1 && loaded[0].authentication == .agentAndPassword && loaded[0].keyID == nil)
        assert(!profile.x11Forwarding)
        var enabled = profile
        enabled.x11Forwarding = true
        let stored = try JSONDecoder().decode(SessionProfile.self, from: JSONEncoder().encode(enabled))
        assert(stored.x11Forwarding)
        let portable = PortableSession(enabled, keyName: nil, keyFingerprint: nil)
        let restored = try JSONDecoder().decode(PortableSession.self, from: JSONEncoder().encode(portable)).profile(keyID: nil)
        assert(restored.x11Forwarding)
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(portable)) as! [String: Any]
        legacy.removeValue(forKey: "x11Forwarding")
        let oldBackup = try JSONDecoder().decode(PortableSession.self, from: JSONSerialization.data(withJSONObject: legacy)).profile(keyID: nil)
        assert(!oldBackup.x11Forwarding)
    }
    func testFavoriteRowIdentityIsDistinct() {
        let id = UUID()
        let tree = SessionRowID(profileID: id, location: .sessions)
        let favorite = SessionRowID(profileID: id, location: .favorites)
        assert(tree != favorite)
        assert(tree.profileID == favorite.profileID)
        assert(Set([tree, favorite]).count == 2)
    }
    @MainActor func testButtonSetsMigrationAndBackup() throws {
        let suite = "muty-button-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var legacy = SendStringButton()
        legacy.title = "Status"; legacy.string = "uptime\\r"
        defaults.set(try JSONEncoder().encode([legacy]), forKey: "sendStringButtons")
        let store = SendStringButtonStore(defaults: defaults)
        assert(store.document.buttons.count == 1 && store.document.buttons[0].setID == nil)
        let set = try store.saveSet(name: "Linux")
        var legacyDocument = try store.snapshot()
        legacyDocument.folderSets["Prod"] = set
        try store.restore(legacyDocument)
        legacy.setID = set; legacy.confirm = true; legacy.color = "Orange"
        try store.save(legacy)
        try store.duplicate(legacy)
        let copy = store.document.buttons[1]
        assert(copy.id != legacy.id && copy.confirm == true && copy.setID == set)
        let moved = try store.move(copy.id, before: legacy.id)
        assert(moved)
        assert(store.document.buttons.first?.id == copy.id)
        let document = try store.snapshot()
        let backup = FullBackup(configuration: ConfigurationBackup(sessions: [], folders: [], buttonBar: document), passwords: [])
        let decoded = try BackupArchive.decode(BackupArchive.encode(backup, masterPassword: nil))
        assert(decoded.buttonBar?.buttons.count == 2 && decoded.buttonBar?.folderSets["Prod"] == set)
        let movedFolders = try store.movingFolders(["Prod": "Archive/Prod"])
        try store.replace(movedFolders)
        assert(store.document.folderSets["Prod"] == nil)
        assert(store.document.folderSets["Archive/Prod"] == set)
        let corruptData = Data("invalid-json".utf8)
        defaults.set(corruptData, forKey: "buttonBarDocument")
        let damaged = SendStringButtonStore(defaults: defaults)
        assert(damaged.loadError != nil)
        let checkpoint = damaged.checkpoint()
        try damaged.restore(document)
        assert(damaged.loadError == nil && damaged.document.buttons.count == 2)
        damaged.rollback(checkpoint)
        assert(damaged.loadError != nil && defaults.data(forKey: "buttonBarDocument") == corruptData)
        try damaged.restore(document)
        let reloaded = SendStringButtonStore(defaults: defaults)
        assert(reloaded.document.buttons.first?.id == copy.id)
        try store.removeSet(set)
        assert(store.document.buttons.allSatisfy { $0.setID == nil })
        assert(store.document.folderSets.isEmpty)
    }
    @MainActor func testRevocationCancelsConnectingSSH() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muty-revoke-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = SessionProfile()
        profile.host = "revocation.invalid"; profile.user = "tester"
        let connection = SSHConnection(profile: profile, manual: true, credentials: LockedCredentials(),
                                       knownHostsFile: directory.appendingPathComponent("known_hosts"),
                                       sshOptions: ["-o", "ProxyCommand=/usr/bin/false"])
        connection.start()
        defer { connection.disconnect() }
        assert(connection.running && !connection.transportReady)
        connection.revokeAuthentication()
        assert(!connection.running, "Revoked authentication left a pending SSH connection running")
        try runSFTPTest { await connection.waitForDisconnect() }
        assert(!connection.transportReady && !connection.authenticationReusable)
        connection.start()
        assert(!connection.running, "A revoked connection restarted")
    }

    @MainActor func testSFTPTransfersWaitForRemoval() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp/muty-transfer-removal-" + UUID().uuidString)
        let local = root.appendingPathComponent("local")
        let remote = root.appendingPathComponent("remote")
        for directory in [local, remote] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("tree"), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: directory.appendingPathComponent("tree/file"))
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(store: ProfileStore(directory: root.appendingPathComponent("profiles")), keychain: LockedCredentials())
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-d", remote.path])
        let queue = SFTPTransferQueue()
        queue.localPath = local.path
        let session = UUID()
        let browser = SFTPBrowserModel(client: client, app: app, sessionID: session, transferQueue: queue)
        defer {
            browser.disconnect()
            for side in ["local", "remote"] { UserDefaults.standard.removeObject(forKey: "sftp-" + side + "-" + session.uuidString) }
        }
        browser.start()
        try runSFTPTest { while browser.busy || browser.loadingLocal { try await Task.sleep(for: .milliseconds(5)) } }
        browser.remoteSelection = [remote.appendingPathComponent("tree").path]
        DispatchQueue.main.async { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
        browser.removeSelection(remote: true)
        assert(browser.removing && !browser.busy)
        DispatchQueue.main.async {
            if NSApp.modalWindow != nil { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
        }
        browser.upload([local.appendingPathComponent("tree")])
        assert(!browser.busy && !queue.running && queue.items.isEmpty,
               "A transfer started while its destination tree was being removed")
        try runSFTPTest { while browser.removing || browser.busy { try await Task.sleep(for: .milliseconds(5)) } }
        assert(!FileManager.default.fileExists(atPath: remote.appendingPathComponent("tree").path))
    }
    @MainActor func testBulkForgetPasswords() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var first = SessionProfile()
        first.host = "example.invalid"; first.user = "tester"; first.savePassword = true
        first = try first.validated()
        var second = first; second.id = UUID(); second.savePassword = false
        var shared = first; shared.id = UUID(); shared.savePassword = false; shared.credentialID = UUID()
        var outside = shared; outside.id = UUID()
        var local = SessionProfile(); local.connectionType = .localShell
        local = try local.validated()
        let original = [first, second, shared, outside, local]
        try store.save(original)
        let credentials = BulkForgetCredentials()
        credentials.secrets = [first.id: "first", second.id: "second", shared.id: "old-session", shared.credentialID!: "shared"]
        let model = AppModel(store: store, keychain: credentials)
        let connection = SSHConnection(profile: first, manual: true, credentials: credentials, deferredStart: true)
        model.tabs = [connection]
        let request = BulkEditRequest(folder: nil, profiles: [first, second, shared, local])
        credentials.failDelete = second.id
        let statusBeforeFailedForget = connection.status
        do {
            try model.forgetBulkSavedPasswords(request)
            assertionFailure("Expected deletion failure")
        } catch {}
        assert(credentials.secrets[first.id] == "first" && credentials.secrets[second.id] == "second")
        assert(model.profiles.first { $0.id == first.id }?.savePassword == true)
        assert(connection.status == statusBeforeFailedForget)
        credentials.failWrite = first.id
        do {
            try model.forgetBulkSavedPasswords(request)
            assertionFailure("Expected rollback failure")
        } catch {}
        assert(connection.status == "Settings Changed")
        credentials.secrets[first.id] = "first"
        credentials.failWrite = nil
        credentials.failDelete = nil
        try model.forgetBulkSavedPasswords(request)
        assert(credentials.secrets[first.id] == nil && credentials.secrets[second.id] == nil)
        assert(credentials.secrets[shared.id] == nil)
        assert(credentials.secrets[shared.credentialID!] == "shared")
        assert(model.profiles.first { $0.id == shared.id }?.credentialID == nil)
        assert(model.profiles.first { $0.id == outside.id } == outside)
        assert(model.profiles.first { $0.id == local.id } == local)
        assert(connection.status == "Settings Changed")
        let saved = try store.load()
        assert(saved.filter { [first.id, second.id, shared.id].contains($0.id) }.allSatisfy { !$0.savePassword && $0.credentialID == nil })
        do {
            try model.forgetBulkSavedPasswords(request)
            assertionFailure("Expected stale request rejection")
        } catch {}

        let failedSaveDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: failedSaveDirectory) }
        let failedSaveStore = ProfileStore(directory: failedSaveDirectory)
        try failedSaveStore.save([first])
        let failedSaveCredentials = BulkForgetCredentials()
        failedSaveCredentials.secrets[first.id] = "original"
        let failedSaveModel = AppModel(store: failedSaveStore, keychain: failedSaveCredentials)
        let failedSaveConnection = SSHConnection(profile: first, manual: true, credentials: failedSaveCredentials, deferredStart: true)
        failedSaveModel.tabs = [failedSaveConnection]
        let statusBeforeFailedSave = failedSaveConnection.status
        try FileManager.default.removeItem(at: failedSaveStore.file)
        try FileManager.default.createDirectory(at: failedSaveStore.file, withIntermediateDirectories: true)
        do {
            try failedSaveModel.save(first, password: "replacement", reuse: false)
            assertionFailure("Expected catalog save failure")
        } catch {}
        assert(failedSaveCredentials.secrets[first.id] == "original")
        assert(failedSaveConnection.status == statusBeforeFailedSave)
    }

    @MainActor func testFilesConfirmedRemoval() throws {
        let manager = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("muty-files-remove-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data("delete".utf8).write(to: file)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.625)], ofItemAtPath: file.path)
        let folder = root.appendingPathComponent("folder")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let client = SFTPClient(localFilesystem: true, arguments: [])
        defer { client.shutdown() }
        var selected: [BrowserFile] = []
        try runSFTPTest { selected = try await client.perform { try $0.list(root.path) } }
        guard let selectedFile = selected.first(where: { $0.path == file.path }),
              let selectedFolder = selected.first(where: { $0.path == folder.path }) else {
            throw MutyError("Missing selected test entries")
        }
        try runSFTPTest { try await client.perform { try $0.removeTree(file.path, confirmed: selectedFile) } }
        assert(!manager.fileExists(atPath: file.path))
        try manager.moveItem(at: folder, to: root.appendingPathComponent("original"))
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let marker = folder.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: marker)
        do {
            try runSFTPTest { try await client.perform { try $0.removeTree(folder.path, confirmed: selectedFolder) } }
            assertionFailure("A replacement folder must not be deleted")
        } catch {
            assert(manager.fileExists(atPath: marker.path))
        }
    }

    @MainActor func testSFTPRemoveTree() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("muty-remove-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("nested/empty"), withIntermediateDirectories: true)
        let external = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: external.appendingPathComponent("keep"))
        try Data("delete".utf8).write(to: directory.appendingPathComponent("nested/file"))
        for index in 0..<200 {
            try Data("delete".utf8).write(to: directory.appendingPathComponent("nested/file-\(index)"))
        }
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: external)
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: [])
        defer { client.shutdown() }
        let changed = root.appendingPathComponent("changed")
        try Data("old".utf8).write(to: changed)
        try runSFTPTest {
            let selected = try await client.perform { client in
                guard let file = try client.list(root.path).first(where: { $0.path == changed.path }) else {
                    throw MutyError("Expected the selected file in the SFTP listing.")
                }
                return file
            }
            try FileManager.default.removeItem(at: changed)
            try FileManager.default.createDirectory(at: changed, withIntermediateDirectories: false)
            let sentinel = changed.appendingPathComponent("keep")
            try Data("keep".utf8).write(to: sentinel)
            do {
                try await client.perform { try $0.removeTree(changed.path, confirmed: selected) }
                preconditionFailure("A replacement directory was removed.")
            } catch {
                assert(error.localizedDescription.contains("selected item changed"))
                assert(FileManager.default.fileExists(atPath: sentinel.path))
            }
        }
        try runSFTPTest { try await client.perform { try $0.removeTree(directory.path) } }
        assert(!FileManager.default.fileExists(atPath: directory.path))
        assert(FileManager.default.fileExists(atPath: external.appendingPathComponent("keep").path))
    }

    @MainActor func testSFTPPipelinedTransfers() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("muty-pipeline-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let payload = Data((0..<(2 * 1024 * 1024 + 123)).map { UInt8(truncatingIfNeeded: $0 / 32768 + $0) })
        let source = root.appendingPathComponent("source")
        try payload.write(to: source)
        let uploaded = root.appendingPathComponent("uploaded")
        let downloaded = root.appendingPathComponent("downloaded")
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: [])
        defer { client.shutdown() }
        try runSFTPTest {
            try await client.perform { client in
                try client.upload(source, to: uploaded.path, replace: false, progress: { _, _, _ in })
                try client.download(uploaded.path, to: downloaded, replace: false, progress: { _, _, _ in })
                let copy = root.appendingPathComponent("copy")
                guard try client.copyRemote(uploaded.path, to: copy.path, progress: { _, _, _ in }) else {
                    throw MutyError("The local OpenSSH test server did not advertise copy-data.")
                }
                let copiedFileMatches = try Data(contentsOf: copy) == payload
                assert(copiedFileMatches)
                let empty = root.appendingPathComponent("empty")
                try Data().write(to: empty)
                let emptyCopy = root.appendingPathComponent("empty-copy")
                let copiedEmptyOnServer = try client.copyRemote(empty.path, to: emptyCopy.path, progress: { _, _, _ in })
                assert(copiedEmptyOnServer)
                let emptyCopyIsEmpty = try Data(contentsOf: emptyCopy).isEmpty
                assert(emptyCopyIsEmpty)
                let folder = root.appendingPathComponent("folder")
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("nested"), withIntermediateDirectories: true)
                try payload.write(to: folder.appendingPathComponent("nested/data"))
                let folderCopy = root.appendingPathComponent("folder-copy")
                let copiedFolderOnServer = try client.copyRemote(folder.path, to: folderCopy.path, progress: { _, _, _ in })
                assert(copiedFolderOnServer)
                let copiedFolderMatches = try Data(contentsOf: folderCopy.appendingPathComponent("nested/data")) == payload
                assert(copiedFolderMatches)
            }
        }
        let uploadedMatches = try Data(contentsOf: uploaded) == payload
        assert(uploadedMatches)
        let downloadedMatches = try Data(contentsOf: downloaded) == payload
        assert(downloadedMatches)

        // Ordinary WRITE failures must drain the whole window before cleanup
        // and the next request reuse the channel.
        let denied = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-P", "write"])
        defer { denied.shutdown() }
        try runSFTPTest {
            try await denied.perform { client in
                do {
                    try client.upload(source, to: root.appendingPathComponent("denied").path,
                                      replace: false, progress: { _, _, _ in })
                    assertionFailure("Expected denied WRITE")
                } catch let error as SFTPStatus { assert(error.code != 0) }
                let channelStillUsable = try client.attributes(root.path)?.isDirectory == true
                assert(channelStillUsable)
            }
        }
        try runSFTPTest {
            do {
                try await client.perform { client in
                    try client.upload(source, to: root.appendingPathComponent("cancelled").path, replace: false) { _, bytes, _ in
                        if bytes > 0 { client.cancel() }
                    }
                }
                assertionFailure("Expected cancelled upload with pending replies")
            } catch is CancellationError {}
            try await client.perform { client in
                try client.upload(source, to: root.appendingPathComponent("retry").path,
                                  replace: false, progress: { _, _, _ in })
            }
        }
        let retried = try Data(contentsOf: root.appendingPathComponent("retry"))
        assert(retried == payload)
        assert(!FileManager.default.fileExists(atPath: root.appendingPathComponent("cancelled").path))
        let quitting = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: [])
        try runSFTPTest {
            do {
                try await quitting.perform { client in
                    try client.upload(source, to: root.appendingPathComponent("quit").path, replace: false) { _, bytes, _ in
                        if bytes > 0 { client.cancel() }
                    }
                }
                assertionFailure("Expected an interrupted upload")
            } catch is CancellationError {}
            let interruptedFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
            assert(interruptedFiles.contains { $0.hasPrefix(".muty-upload-") })
            let remaining = await quitting.closeAndCleanStagedFiles()
            assert(remaining.isEmpty)
        }
        assert(!FileManager.default.fileExists(atPath: root.appendingPathComponent("quit").path))
        let deniedClose = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-P", "close"])
        defer { deniedClose.shutdown() }
        try runSFTPTest {
            do {
                try await deniedClose.perform { client in
                    _ = try client.copyRemote(source.path, to: root.appendingPathComponent("uncommitted").path,
                                              progress: { _, _, _ in })
                }
                assertionFailure("Expected failed destination CLOSE")
            } catch let error as SFTPStatus { assert(error.code != 0) }
        }
        assert(!FileManager.default.fileExists(atPath: root.appendingPathComponent("uncommitted").path))
        let remnants = try FileManager.default.contentsOfDirectory(atPath: root.path)
        assert(!remnants.contains { $0.hasPrefix(".muty-") })
    }

    @MainActor func testSFTPRemovalRevalidatesParents() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("muty-remove-race-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("tree")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        for index in 0..<100 {
            try Data("delete".utf8).write(to: directory.appendingPathComponent("file-\(index)"))
            try Data("keep".utf8).write(to: outside.appendingPathComponent("file-\(index)"))
        }
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: [])
        defer { client.shutdown() }
        try runSFTPTest {
            try await client.perform { client in
                var replaced = false
                do {
                    try client.removeTree(directory.path) { path in
                        guard !replaced, path != directory.path else { return }
                        try! FileManager.default.moveItem(at: directory, to: root.appendingPathComponent("moved"))
                        try! FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
                        replaced = true
                    }
                    assertionFailure("Expected changed parent rejection")
                } catch { assert(replaced) }
                // file-99 belongs to a later request window.
                let outsideFilePreserved = try Data(contentsOf: outside.appendingPathComponent("file-99")) == Data("keep".utf8)
                assert(outsideFilePreserved)
                let channelStillUsable = try client.attributes(root.path)?.isDirectory == true
                assert(channelStillUsable)
            }
        }
    }

    @MainActor func testSFTPBrowseWhileCopying() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("muty-live-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var local = root.appendingPathComponent("local")
        let remote = root.appendingPathComponent("remote")
        for path in [local, remote] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let app = AppModel(store: ProfileStore(directory: root.appendingPathComponent("profiles")), keychain: DisposableCredentials())
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-d", remote.path])
        let queue = SFTPTransferQueue(); queue.localPath = local.path
        let sessionID = UUID()
        let browser = SFTPBrowserModel(client: client, app: app, sessionID: sessionID, transferQueue: queue)
        var releaseCopy = false
        defer {
            releaseCopy = true
            browser.disconnect(); client.shutdown()
            for side in ["local", "remote"] { UserDefaults.standard.removeObject(forKey: "sftp-" + side + "-" + sessionID.uuidString) }
        }
        var waitIndex = 0
        func wait(_ condition: @escaping @MainActor () -> Bool) throws {
            waitIndex += 1
            do { try runSFTPTest { while !condition() { try await Task.sleep(for: .milliseconds(5)) } } }
            catch { throw MutyError("Wait \(waitIndex): busy=\(browser.busy), copying=\(browser.copyingFiles), running=\(queue.running), states=\(queue.items.map(\.state)), local=\(browser.localPath), remote=\(browser.remotePath), error=\(browser.error ?? "none")") }
        }
        browser.start(); try wait { !browser.busy && !browser.loadingLocal }
        local = URL(fileURLWithPath: browser.localPath)
        // Hold one copy in progress after its destination folder becomes visible.
        let executor = MemoryTransferExecutor()
        executor.failure = "/source/held"
        queue.attach(owner: browser.id, executor: executor, privilege: .user)
        try runSFTPTest { try await queue.run(owner: browser.id, request: SFTPQueueTests.request(["held"]), resolveConflict: SFTPQueueTests.replace) }
        executor.failure = nil
        executor.copyHook = {
            for path in [local, remote] {
                try! FileManager.default.createDirectory(at: path.appendingPathComponent("arriving"), withIntermediateDirectories: true)
                try! Data("ready".utf8).write(to: path.appendingPathComponent("arriving/first.txt"))
            }
            while !releaseCopy { try? await Task.sleep(for: .milliseconds(5)) }
        }
        browser.retryTransfers()
        try wait { browser.busy && queue.running && FileManager.default.fileExists(atPath: local.appendingPathComponent("arriving").path) }
        try wait { browser.localFiles.contains { $0.name == "arriving" } && browser.remoteFiles.contains { $0.name == "arriving" } }
        assert(browser.copyingFiles && browser.canBrowse)
        let status = browser.status
        browser.navigateLocal(local.appendingPathComponent("arriving").path)
        browser.navigateRemote(remote.appendingPathComponent("arriving").path)
        try wait { browser.localPath == local.appendingPathComponent("arriving").path && browser.remotePath == remote.appendingPathComponent("arriving").path }
        assert(browser.busy && queue.running && browser.status == status)
        assert(browser.localFiles.contains { $0.name == "first.txt" } && browser.remoteFiles.contains { $0.name == "first.txt" })
        for path in [local, remote] { try Data("next".utf8).write(to: path.appendingPathComponent("arriving/next.txt")) }
        browser.localSelection = [local.appendingPathComponent("arriving/first.txt").path]
        browser.remoteSelection = [remote.appendingPathComponent("arriving/first.txt").path]
        try wait { browser.localFiles.contains { $0.name == "next.txt" } && browser.remoteFiles.contains { $0.name == "next.txt" } }
        assert(browser.localSelection.count == 1 && browser.remoteSelection.count == 1)
        // A superseded remote request must not jump back after the next one.
        browser.navigateRemote(remote.path)
        browser.navigateRemote(remote.appendingPathComponent("arriving").path)
        try wait { !browser.loadingCopyDirectory }
        assert(browser.remotePath == remote.appendingPathComponent("arriving").path)
        browser.navigateLocal(local.path)
        releaseCopy = true
        try wait { !browser.busy && !browser.copyingFiles && !browser.loadingCopyDirectory && !browser.loadingLocal }
        assert(browser.localPath == local.path && browser.remotePath == remote.appendingPathComponent("arriving").path)
        assert(queue.items.isEmpty)
    }

    func testLocalTextDocument() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("muty-local-editor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("config.txt")
        try Data("old\r\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let snapshot = try LocalTextDocument.read(file.path)
        let saved = try LocalTextDocument.save(file.path, bytes: snapshot.encode("new\n"), expected: snapshot)
        assert(saved.bytes == Data("new\r\n".utf8) && saved.attributes.permissions! & 0o777 == 0o640)
        try Data("external".utf8).write(to: file)
        do { _ = try LocalTextDocument.save(file.path, bytes: Data("draft".utf8), expected: saved); assertionFailure("Overwrote external changes") }
        catch is RemoteTextConflict { }
        let external = try Data(contentsOf: file)
        assert(external == Data("external".utf8))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        do { _ = try LocalTextDocument.read(link.path); assertionFailure("Opened symlink") } catch { }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        assert(!entries.contains { $0.hasPrefix(".muty-editor-") })
    }

    @MainActor func testSFTPCopyNamesAndEditorProtection() throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("muty-editor-protection-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("local")
        let remote = root.appendingPathComponent("remote")
        for directory in [local, remote] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder.ext"), withIntermediateDirectories: true)
            for name in ["config.cfg", ".env", "archive.tar.gz"] {
                try Data(name.utf8).write(to: directory.appendingPathComponent(name))
            }
        }
        let app = AppModel(store: ProfileStore(directory: root.appendingPathComponent("profiles")), keychain: DisposableCredentials())
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-d", remote.path])
        let queue = SFTPTransferQueue(); queue.localPath = local.path
        let sessionID = UUID()
        let browser = SFTPBrowserModel(client: client, app: app, sessionID: sessionID, transferQueue: queue)
        defer {
            for window in NSApplication.shared.windows where window.tabbingIdentifier == "muty.sftp.editor." + browser.id.uuidString {
                window.close()
            }
            browser.disconnect(); client.shutdown()
            for side in ["local", "remote"] { UserDefaults.standard.removeObject(forKey: "sftp-" + side + "-" + sessionID.uuidString) }
        }
        func waitForBrowser() throws {
            try runSFTPTest {
                while browser.busy || browser.loadingLocal { try await Task.sleep(nanoseconds: 5_000_000) }
            }
        }
        browser.start(); try waitForBrowser()
        for isRemote in [false, true] {
            let directory = isRemote ? remote : local
            let files = isRemote ? browser.remoteFiles : browser.localFiles
            browser.copyFiles(Set(files.map(\.id)), remote: isRemote, cut: false)
            for suffix in ["_copy", "_copy_2"] {
                browser.pasteFiles(remote: isRemote); try waitForBrowser()
                assert(browser.error == nil)
                for name in ["config.cfg", ".env", "archive.tar.gz"] {
                    let original = try Data(contentsOf: directory.appendingPathComponent(name))
                    let copied = try Data(contentsOf: directory.appendingPathComponent(name + suffix))
                    assert(original == copied)
                }
                assert(FileManager.default.fileExists(atPath: directory.appendingPathComponent("folder.ext" + suffix).path))
            }
        }
        let file = browser.remoteFiles.first { $0.name == "config.cfg" }!
        browser.copyFiles([file.id], remote: true, cut: true)
        browser.openEditor(file, readOnly: false); try waitForBrowser()
        assert(browser.openEditorCount == 1)
        browser.remoteSelection = [file.id]
        browser.removeSelection(remote: true)
        assert(browser.error?.contains("Close the remote editor") == true && !browser.removing)
        browser.error = nil
        browser.pasteFiles(remote: false)
        assert(browser.error?.contains("Close the remote editor") == true && !browser.busy)
        try runSFTPTest {
            do { _ = try await browser.renameItem(file, to: "renamed.cfg", remote: true); assertionFailure("Renamed an open document") }
            catch { assert(error.localizedDescription.contains("Close the remote editor")) }
        }
        browser.navigateRemote(root.path); try waitForBrowser()
        browser.remoteSelection = [remote.path]
        browser.removeSelection(remote: true)
        assert(browser.error?.contains("Close the remote editor") == true && !browser.removing)
        assert(FileManager.default.fileExists(atPath: file.path))
        let window = NSApplication.shared.windows.first { $0.tabbingIdentifier == "muty.sftp.editor." + browser.id.uuidString }!
        window.orderOut(nil)
        browser.activateEditorIfOpen()
        assert(window.isVisible && window.firstResponder is NSTextView)
        window.close()
        assert(browser.openEditorCount == 0)
        try runSFTPTest { _ = try await browser.renameItem(browser.remoteFiles.first { $0.path == remote.path }!, to: "renamed", remote: true) }
        assert(FileManager.default.fileExists(atPath: root.appendingPathComponent("renamed/config.cfg").path))
    }

    @MainActor func testSFTPCutConflicts() throws {
        let root = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().appendingPathComponent("muty-cut-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("move".utf8).write(to: source.appendingPathComponent("file"))
        try Data("keep".utf8).write(to: destination.appendingPathComponent("file"))
        let app = AppModel(store: ProfileStore(directory: root.appendingPathComponent("profile")), keychain: DisposableCredentials())
        let client = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: [])
        defer { client.shutdown() }
        let browser = SFTPBrowserModel(client: client, app: app, sessionID: UUID(), transferQueue: SFTPTransferQueue())
        browser.start()
        try runSFTPTest {
            while browser.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        let localNavigationSource = browser.navigateLocal(source.path)
        try runSFTPTest { await localNavigationSource?.value }
        browser.copyFiles([source.appendingPathComponent("file").path], remote: false, cut: true)
        let localNavigationDestination = browser.navigateLocal(destination.path)
        try runSFTPTest { await localNavigationDestination?.value }
        browser.pasteFiles(remote: false)
        try runSFTPTest {
            while browser.busy { try await Task.sleep(nanoseconds: 5_000_000) }
            await Task.yield()
        }
        assert(browser.error == nil)
        let existingFilePreserved = try Data(contentsOf: destination.appendingPathComponent("file")) == Data("keep".utf8)
        assert(existingFilePreserved)
        let movedFileMatches = try Data(contentsOf: destination.appendingPathComponent("file_copy")) == Data("move".utf8)
        assert(movedFileMatches)
        assert(!FileManager.default.fileExists(atPath: source.appendingPathComponent("file").path))
        assert(!browser.canPasteFiles)

        // A committed copy survives failed cleanup. Retry removes only
        // the original source and requires the saved copy to be unchanged.
        let remoteParent = root.appendingPathComponent("remote")
        let remoteFolder = remoteParent.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: remoteFolder, withIntermediateDirectories: true)
        try Data("preserve".utf8).write(to: remoteFolder.appendingPathComponent("data"))
        let movingClient = SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-P", "remove"])
        defer { movingClient.shutdown() }
        let moving = SFTPBrowserModel(client: movingClient, app: app, sessionID: UUID(), transferQueue: SFTPTransferQueue())
        moving.navigateRemote(remoteParent.path)
        try runSFTPTest {
            while moving.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        let localNavigationMove = moving.navigateLocal(destination.path)
        try runSFTPTest { await localNavigationMove?.value }
        moving.copyFiles(Set(moving.remoteFiles.filter { $0.name == "folder" }.map(\.id)), remote: true, cut: true)
        moving.pasteFiles(remote: false)
        try runSFTPTest {
            while moving.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        assert(moving.error?.contains("Copy saved at") == true)
        assert(moving.error?.contains("folder") == true)
        assert(!moving.canPasteFiles)
        let committed = destination.appendingPathComponent("folder/data")
        let copied = try Data(contentsOf: committed)
        assert(copied == Data("preserve".utf8))
        assert(FileManager.default.fileExists(atPath: remoteFolder.appendingPathComponent("data").path))
        moving.pasteFiles(remote: false)
        assert(moving.canRetryMoveCleanup)
        try FileManager.default.removeItem(at: remoteFolder.appendingPathComponent("data"))
        let extra = committed.deletingLastPathComponent().appendingPathComponent("extra")
        try Data().write(to: extra)
        moving.retryMoveCleanup()
        try runSFTPTest {
            while moving.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        assert(moving.error?.contains("The saved copy changed") == true)
        assert(FileManager.default.fileExists(atPath: remoteFolder.path))
        try FileManager.default.removeItem(at: extra)
        moving.keepMoveCopy()
        assert(moving.moveCleanupNotice == nil)
        assert(!moving.canPasteFiles)
        assert(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("folder_copy").path))

        // A second move can finish cleanup once the blocked child is gone.
        try Data("retry".utf8).write(to: remoteFolder.appendingPathComponent("data"))
        moving.navigateRemote(remoteParent.path)
        try runSFTPTest {
            while moving.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        moving.copyFiles(Set(moving.remoteFiles.filter { $0.name == "folder" }.map(\.id)), remote: true, cut: true)
        moving.pasteFiles(remote: false)
        try runSFTPTest {
            while moving.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        assert(moving.canRetryMoveCleanup)
        try FileManager.default.removeItem(at: remoteFolder.appendingPathComponent("data"))
        moving.retryMoveCleanup()
        try runSFTPTest {
            while moving.busy { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        assert(moving.error == nil)
        assert(moving.moveCleanupNotice == nil)
        assert(!moving.canPasteFiles)
        assert(!FileManager.default.fileExists(atPath: remoteFolder.path))
        let retriedCopy = try Data(contentsOf: destination.appendingPathComponent("folder_copy/data"))
        assert(retriedCopy == Data("retry".utf8))
        let destinationEntries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        assert(destinationEntries.count == 4)
    }

    @MainActor func testUnreadTerminalOutput() throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("muty-activity-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: ProfileStore(directory: directory))
        let a = SSHConnection(profile: SessionProfile(), manual: true, credentials: LockedCredentials(), deferredStart: true)
        let b = SSHConnection(profile: SessionProfile(), manual: true, credentials: LockedCredentials(), deferredStart: true)
        model.tabs = [a, b]; model.selectedTab = a.id
        model.noteTerminalOutput(a); assert(!a.hasUnreadOutput)
        a.showingSFTP = true; model.noteTerminalOutput(a); assert(!a.hasUnreadOutput)
        a.showingSFTP = false; a.hasUnreadOutput = false
        var parser = OutputHighlightTransformer()
        parser.consume(Array("\u{1b}[3".utf8)[...]); assert(!parser.containsVisibleText)
        parser.consume(Array("1m\u{1b}]0;title\u{07}".utf8)[...]); assert(!parser.containsVisibleText)
        parser.consume(Array("hello".utf8)[...]); assert(parser.containsVisibleText)
        model.noteTerminalOutput(b); assert(b.hasUnreadOutput)
        model.selectTab(b.id); assert(!b.hasUnreadOutput)
        model.split("right", secondary: a.id)
        model.noteTerminalOutput(a); model.noteTerminalOutput(b)
        assert(!a.hasUnreadOutput && !b.hasUnreadOutput)
        model.split("none"); model.noteTerminalOutput(a)
        assert(a.hasUnreadOutput == (model.selectedTab != a.id))
    }

    @MainActor func testSessionAppearancePersistence() throws {
        var profile = SessionProfile()
        profile.host = "example.invalid"; profile.user = "tester"
        let legacy = try JSONEncoder().encode(profile)
        let legacyProfile = try JSONDecoder().decode(SessionProfile.self, from: legacy)
        assert(legacyProfile.terminalTheme == nil)
        profile.terminalTheme = "nord"; profile.color = "Green"
        let decoded = try JSONDecoder().decode(SessionProfile.self, from: JSONEncoder().encode(profile))
        assert(decoded == profile)
        let portable = PortableSession(profile, keyName: nil, keyFingerprint: nil)
        let restored = try JSONDecoder().decode(PortableSession.self, from: JSONEncoder().encode(portable)).profile(keyID: nil)
        assert(restored.terminalTheme == "nord" && restored.color == "Green")
        var legacyBackup = try JSONSerialization.jsonObject(with: JSONEncoder().encode(portable)) as! [String: Any]
        legacyBackup.removeValue(forKey: "terminalTheme")
        let oldBackup = try JSONDecoder().decode(PortableSession.self, from: JSONSerialization.data(withJSONObject: legacyBackup))
        let oldProfile = try oldBackup.profile(keyID: nil)
        assert(oldProfile.terminalTheme == nil)
        profile.terminalTheme = "unknown-future-scheme"
        let normalized = try profile.validated()
        assert(normalized.terminalTheme == nil)
    }

    @MainActor func testBulkSessionAppearance() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var ssh = SessionProfile()
        ssh.host = "example.invalid"; ssh.user = "tester"; ssh.folder = "Group"
        var local = SessionProfile()
        local.connectionType = .localShell; local.name = "Local"; local.folder = "Group/Sub"
        var other = ssh; other.id = UUID(); other.folder = "Other"
        ssh = try ssh.validated(); local = try local.validated(); other = try other.validated()
        try store.save([ssh, local, other])
        let credentials = LockedCredentials()
        let model = AppModel(store: store, keychain: credentials)
        let connection = SSHConnection(profile: ssh, manual: true, credentials: credentials, deferredStart: true)
        let outsideConnection = SSHConnection(profile: other, manual: true, credentials: credentials, deferredStart: true)
        let temporaryConnection = SSHConnection(profile: ssh, manual: true, temporary: true, credentials: credentials, deferredStart: true)
        connection.buttonBarSelection = .defaultSet
        outsideConnection.buttonBarSelection = .defaultSet
        temporaryConnection.buttonBarSelection = .defaultSet
        model.profiles = [ssh, local, other]
        model.tabs = [connection, outsideConnection, temporaryConnection]
        model.editFolderSessions("Group")
        assert(model.bulkEditing!.profiles.count == 2)
        try model.applyBulkEdit(model.bulkEditing!, user: nil, keyID: nil, changeJump: false, jumpID: nil,
                                changeColor: true, color: "Blue", changeTheme: true, terminalTheme: "nord",
                                changeIcon: true, icon: SessionIcon.kubernetes.rawValue)
        assert(connection.status == "Restored")
        assert(connection.buttonBarSelection == .defaultSet)
        assert(model.profiles[0].user == ssh.user && model.profiles[1].user == local.user)
        assert(model.profiles[0].color == "Blue" && model.profiles[1].terminalTheme == "nord")
        assert(model.profiles.prefix(2).allSatisfy { $0.icon == SessionIcon.kubernetes.rawValue })
        assert(model.profiles[2] == other)
        let saved = try store.load()
        assert(Set(saved.map(\.id)) == Set(model.profiles.map(\.id)))
        for item in saved { assert(model.profiles.first { $0.id == item.id } == item) }
        model.editFolderSessions("Group")
        try model.applyBulkEdit(model.bulkEditing!, user: nil, keyID: nil, changeJump: false, jumpID: nil,
                                changeButtonBar: true, buttonBarSet: "", changeIcon: true, icon: nil)
        assert(connection.buttonBarSelection == nil, "Bulk Edit left a stale tab button-set override")
        assert(outsideConnection.buttonBarSelection == .defaultSet)
        assert(temporaryConnection.buttonBarSelection == .defaultSet)
        assert(model.profiles.prefix(2).allSatisfy { $0.icon == nil && $0.color == "Blue" && $0.terminalTheme == "nord" })
        model.editFolderSessions("Group")
        try model.applyBulkEdit(model.bulkEditing!, user: "changed", keyID: nil, changeJump: false, jumpID: nil,
                                sshEnabled: false, sftpEnabled: true, changeColor: true, changeTheme: true)
        assert(model.profiles[0].user == "changed" && !model.profiles[0].sshEnabled)
        assert(model.profiles[1].user == local.user && model.profiles[1].sshEnabled == local.sshEnabled)
        assert(model.profiles.prefix(2).allSatisfy { $0.color == nil && $0.terminalTheme == nil })
        assert(connection.status == "Settings Changed")
        assert(credentials.accesses == 0)
    }

    @MainActor func testFolderIconCopy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var profile = SessionProfile()
        profile.host = "icons.invalid"; profile.user = "tester"; profile.folder = "Group/Sub"
        profile.icon = SessionIcon.router.rawValue
        try store.save([profile])
        let model = AppModel(store: store, keychain: LockedCredentials())
        model.setFolderIcon(SessionIcon.kubernetes.rawValue, for: "Group")
        model.setFolderIcon(SessionIcon.database.rawValue, for: "Group/Sub")
        model.copySessionItems([.folder("Group")], cut: false)
        model.pasteSessionItems(into: nil)
        assert(model.errorMessage == nil)
        assert(model.folderIcon("Group") == SessionIcon.kubernetes.rawValue)
        assert(model.folderIcon("Group Copy") == SessionIcon.kubernetes.rawValue)
        assert(model.folderIcon("Group Copy/Sub") == SessionIcon.database.rawValue)
        assert(model.profiles.first { $0.folder == "Group Copy/Sub" }?.icon == SessionIcon.router.rawValue)
        let reloaded = AppModel(store: store, keychain: LockedCredentials())
        assert(reloaded.folderIcon("Group Copy/Sub") == SessionIcon.database.rawValue)
        reloaded.setFolderColor("Red", for: "Group Copy")
        reloaded.setFolderIcon(nil, for: "Group Copy")
        assert(reloaded.folderIcon("Group Copy") == nil && reloaded.folderColor("Group Copy") == "Red")
    }

    @MainActor func testTemporaryTabSettings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: ProfileStore(directory: directory), keychain: LockedCredentials())
        func waitForReplacement(_ connection: SSHConnection) throws {
            try runSFTPTest {
                while model.tabs.contains(where: { $0 === connection }) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
        }
        var profile = SessionProfile()
        profile.connectionType = .localShell; profile.name = "Local Shell"
        let connection = SSHConnection(profile: profile, manual: true, temporary: true, credentials: LockedCredentials(), deferredStart: true)
        connection.tabName = "slowhands.local"
        model.tabs = [connection]
        var appearance = profile; appearance.color = "Blue"; appearance.terminalTheme = "nord"
        try model.updateTemporaryTab(connection, profile: appearance)
        assert(model.tabs.first === connection)
        assert(connection.profile.color == "Blue" && connection.profile.terminalTheme == "nord")
        assert(connection.tabName == "slowhands.local" && connection.status == "Restored")

        var changedTransport = appearance; changedTransport.connectionType = .ssh
        changedTransport.host = "example.invalid"; changedTransport.user = "tester"
        model.confirmSessionSettingsChange = { _, _ in false }
        try model.updateTemporaryTab(connection, profile: changedTransport)
        assert(model.tabs.first === connection && connection.profile.connectionType == .localShell)
        let sibling = SSHConnection(profile: profile, manual: true, temporary: true, credentials: LockedCredentials(), deferredStart: true)
        model.tabs.append(sibling)
        model.selectedTab = connection.id
        model.split("right", secondary: sibling.id)
        model.confirmSessionSettingsChange = { _, _ in true }
        try model.updateTemporaryTab(connection, profile: changedTransport)
        try waitForReplacement(connection)
        assert(model.tabs.first !== connection)
        assert(model.tabs.first?.profile.host == "example.invalid")
        assert(model.tabs.first?.tabName == "slowhands.local")
        assert(model.splitSlots == [model.tabs.first!.id, sibling.id])
        assert(model.selectedTab == model.tabs.first!.id)
        assert(model.tabs[1] === sibling)
        model.reconnect(sibling)
        try waitForReplacement(sibling)
        assert(model.tabs[1] !== sibling)
        assert(model.splitSlots == model.tabs.map { Optional($0.id) })
        assert(model.selectedTab == model.tabs[1].id)
        model.split("none")
        let current = model.tabs[1]
        model.reconnect(current)
        try waitForReplacement(current)
        assert(model.splitSlots.isEmpty && model.splitMode == "none")
        assert(model.selectedTab == model.tabs[1].id)

        try model.vault.initialize(masterPassword: nil)
        let firstCredential = SavedCredential(title: "First", username: "tester", password: "disposable-first")
        var secondCredential = SavedCredential(title: "Second", username: "tester", password: "disposable-second")
        try model.vault.saveCredential(firstCredential)
        try model.vault.saveCredential(secondCredential)
        var ssh = SessionProfile()
        ssh.host = "example.invalid"; ssh.credentialID = firstCredential.id
        ssh = try model.effectiveProfile(ssh).validated()
        let shared = SSHConnection(profile: ssh, manual: false, temporary: true, credentials: model.vault, deferredStart: true)
        model.tabs = [shared]; model.selectedTab = shared.id
        var cosmetic = ssh; cosmetic.color = "Blue"
        try model.updateTemporaryTab(shared, profile: cosmetic)
        assert(model.tabs.first === shared && shared.profile.credentialID == firstCredential.id)
        assert(shared.profile.user == "tester" && shared.profile.savePassword)

        var changedCredential = cosmetic; changedCredential.credentialID = secondCredential.id
        try model.updateTemporaryTab(shared, profile: changedCredential)
        try waitForReplacement(shared)
        let reassigned = model.tabs[0]
        assert(reassigned !== shared && reassigned.profile.credentialID == secondCredential.id)
        assert(reassigned.resolveJumpProfile != nil && reassigned.onTerminalOutput != nil)
        secondCredential.username = "another-user"
        try model.vault.saveCredential(secondCredential)
        try model.updateTemporaryTab(reassigned, profile: reassigned.profile)
        try waitForReplacement(reassigned)
        let renamedUser = model.tabs[0]
        assert(renamedUser !== reassigned && renamedUser.profile.user == "another-user")

        var forwarding = renamedUser.profile; forwarding.forwards = [PortForward()]
        model.confirmSessionSettingsChange = { _, _ in false }
        try model.updateTemporaryTab(renamedUser, profile: forwarding)
        assert(model.tabs.first === renamedUser && renamedUser.profile.forwards.isEmpty)
        model.confirmSessionSettingsChange = { _, _ in true }
        try model.updateTemporaryTab(renamedUser, profile: forwarding)
        try waitForReplacement(renamedUser)
        let forwarded = model.tabs[0]
        assert(forwarded !== renamedUser && forwarded.profile.forwards == forwarding.forwards)
        forwarding.tunnelOnly = true
        try model.updateTemporaryTab(forwarded, profile: forwarding)
        try waitForReplacement(forwarded)
        assert(model.tabs.first !== forwarded && model.tabs.first?.profile.tunnelOnly == true)

        var manuallyStarted = PortForward(); manuallyStarted.enabled = false
        var manuallyStopped = PortForward(); manuallyStopped.enabled = true; manuallyStopped.listenPort = 8081
        var tunnelProfile = SessionProfile()
        tunnelProfile.host = "tunnel-test.invalid"; tunnelProfile.user = "tester"
        tunnelProfile.forwards = [manuallyStarted, manuallyStopped]
        let transport = try SSHSharedTransport(profile: tunnelProfile)
        defer { try? FileManager.default.removeItem(at: transport.directory) }
        let manager = ActiveTunnelManager(transport: transport, rules: tunnelProfile.forwards)
        // Model successful manual Start/Stop without opening any network listeners.
        manager.entries[0].active = true
        manager.entries[0].reconnectEnabled = true
        manager.entries[1].active = false
        manager.entries[1].reconnectEnabled = false
        let overrides = [manuallyStarted.id: true, manuallyStopped.id: false]
        assert(manager.reconnectOverrides(for: tunnelProfile.forwards) == overrides)
        manager.connectionEnded()
        assert(manager.entries.allSatisfy { !$0.active })
        assert(manager.reconnectOverrides(for: tunnelProfile.forwards) == overrides)
        var editedRule = manuallyStarted; editedRule.destinationPort = 443
        assert(manager.reconnectOverrides(for: [editedRule, manuallyStopped]) == [manuallyStopped.id: false])
        assert(manager.reconnectOverrides(for: []) == [:])

        model.profiles = [tunnelProfile]
        let tunnelConnection = SSHConnection(profile: tunnelProfile, manual: false, credentials: LockedCredentials(), deferredStart: true)
        tunnelConnection.initialTunnelStartOverrides = manager.reconnectOverrides(for: tunnelProfile.forwards)
        model.tabs = [tunnelConnection]; model.selectedTab = tunnelConnection.id
        model.reconnect(tunnelConnection)
        try waitForReplacement(tunnelConnection)
        assert(model.tabs[0].initialTunnelStartOverrides == overrides)
        assert(model.tabs[0].profile.forwards == tunnelProfile.forwards)
        assert(model.profiles[0].forwards == tunnelProfile.forwards)
    }

    @MainActor func testCurrentFolderAndAtomicProfileSave() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var profile = SessionProfile()
        profile.host = "example.invalid"; profile.user = "tester"; profile.folder = "Prod"
        try store.save([profile])
        let model = AppModel(store: store, keychain: LockedCredentials())
        let connection = SSHConnection(profile: profile, manual: true, credentials: LockedCredentials(), deferredStart: true)
        model.move(profile, to: nil)
        assert(model.currentFolder(for: connection) == nil)
        model.move(profile, to: "Archive/Prod")
        assert(model.currentFolder(for: connection) == "Archive/Prod")
        let permissions = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int
        assert(permissions == 0o600)
        let original = try Data(contentsOf: store.file)
        let blocked = ProfileStore(directory: directory.appendingPathComponent("blocked"))
        try FileManager.default.createDirectory(at: blocked.file, withIntermediateDirectories: true)
        let marker = blocked.file.appendingPathComponent("marker")
        try original.write(to: marker)
        do {
            try blocked.save([profile])
            fatalError("Replacing a directory must fail")
        } catch is POSIXError {}
        let preserved = try Data(contentsOf: marker)
        assert(preserved == original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: blocked.directory.path)
        assert(!leftovers.contains(where: { $0.hasPrefix(".profiles-") }))
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        assert(!contents.contains(where: { $0.hasPrefix(".profiles-") }))
        assert(!original.isEmpty)
    }
    @MainActor func testFolderColorPersistenceAndInheritance() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory)
        var profile = SessionProfile()
        profile.host = "example.invalid"; profile.user = "tester"; profile.folder = "Prod"
        try store.save([profile], folders: ["Prod", "Prod/DB"])
        let model = AppModel(store: store, keychain: LockedCredentials())
        model.setFolderColor("Green", for: "Prod")
        assert(model.folderColor("Prod/DB") == "Green")
        model.setFolderColor("Purple", for: "Prod/DB")
        assert(model.folderColor("Prod/DB") == "Purple")
        model.setFolderColor(nil, for: "Prod/DB")
        assert(model.folderColor("Prod/DB") == "Green")
        model.renameFolder("Prod", to: "Archive")
        assert(model.folderColor("Archive") == "Green")
        assert(model.folderColor("Archive/DB") == "Green")
        var edited = model.profiles[0]
        edited.name = "Edited"
        try model.save(edited, password: "", reuse: false)
        let colorsAfterSave = try store.loadFolderColors()
        assert(colorsAfterSave["Archive"] == "Green")
        model.toggleFavorite(edited)
        try model.applyBulkEdit(
            BulkEditRequest(folder: "Archive", profiles: model.profiles), user: nil, keyID: nil,
            changeJump: false, jumpID: nil, changeTheme: true, terminalTheme: "nord"
        )
        let colors = try store.loadFolderColors()
        assert(colors["Archive"] == "Green")
        let reopened = AppModel(store: store, keychain: LockedCredentials())
        assert(reopened.folderColor("Archive/DB") == "Green")
    }
    func testFolderCanonicalization() {
        assert(SessionProfile.canonicalFolder(" / Prod // DB / ") == "Prod/DB")
        assert(SessionProfile.canonicalFolder("///") == nil)
    }
    func testLegacyConfigurationBackupWithoutFolderColors() throws {
        let backup = ConfigurationBackup(sessions: [], folders: ["Prod"])
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as! [String: Any]
        object.removeValue(forKey: "folderColors")
        object.removeValue(forKey: "folderIcons")
        let decoded = try JSONDecoder().decode(ConfigurationBackup.self, from: JSONSerialization.data(withJSONObject: object))
        assert(decoded.version == 1 && decoded.folderColors.isEmpty && decoded.folderIcons.isEmpty && decoded.folders == ["Prod"])
    }
    func testConfigurationImportChecksJumpRoute() throws {
        var oldJump = SessionProfile()
        oldJump.host = "old-jump.invalid"; oldJump.user = "tester"
        var newJump = oldJump
        newJump.id = UUID(); newJump.host = "new-jump.invalid"
        var current = SessionProfile()
        current.host = "internal.invalid"; current.user = "tester"; current.jumpHostID = oldJump.id
        var incoming = current
        incoming.jumpHostID = newJump.id

        let backup = ConfigurationBackup(sessions: [incoming, newJump].map {
            PortableSession($0, keyName: nil, keyFingerprint: nil)
        }, folders: [])
        let conflict = ConfigurationImportPlan(backup: backup, existing: [current, oldJump],
                                               selected: [incoming.id], keyBindings: [:], availableKeys: [])
        assert(!conflict.existingIDs.contains(incoming.id))

        oldJump.host = newJump.host
        let match = ConfigurationImportPlan(backup: backup, existing: [current, oldJump],
                                            selected: [incoming.id], keyBindings: [:], availableKeys: [])
        assert(match.existingIDs.contains(incoming.id))
    }

    @MainActor func testConfigurationRestorePreservesFolderColors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var local = SessionProfile()
        local.name = "Local"; local.host = "local.invalid"; local.user = "tester"; local.folder = "Local"
        let store = ProfileStore(directory: directory)
        try store.save([local])
        let model = AppModel(store: store, keychain: LockedCredentials())
        model.setFolderColor("Blue", for: "Local")

        var incoming = SessionProfile()
        incoming.name = "Imported"; incoming.host = "imported.invalid"; incoming.user = "tester"
        incoming.icon = SessionIcon.database.rawValue
        incoming.folder = "Imported/Only"
        let backup = ConfigurationBackup(
            sessions: [PortableSession(incoming, keyName: nil, keyFingerprint: nil)],
            folders: [], folderColors: ["Imported": "Red", "Imported/Only": "Green"],
            folderIcons: ["Imported/Only": FolderIcon.database.rawValue]
        )
        let stale = try model.prepareRestore(backup, selected: [incoming.id], keyBindings: [:])
        model.setFolderColor("Purple", for: "Local")
        model.setFolderIcon("kubernetes", for: "Local")
        do {
            try model.applyRestore(stale)
            preconditionFailure("Stale restore plan was applied.")
        } catch {
            assert(error.localizedDescription.contains("Configuration changed"))
        }
        let persistedAfterRejection = try store.loadCatalog()
        assert(persistedAfterRejection.profiles.map(\.id) == [local.id])
        assert(persistedAfterRejection.folderColors["Local"] == "Purple")
        assert(persistedAfterRejection.folderIcons["Local"] == "kubernetes")
        model.setFolderColor("Blue", for: "Local")
        let plan = try model.prepareRestore(backup, selected: [incoming.id], keyBindings: [:])
        try model.applyRestore(plan)

        assert(model.folderColor("Local") == "Blue")
        assert(model.folderColor("Imported") == "Red")
        assert(model.folderColor("Imported/Only") == "Green")
        assert(model.folderIcon("Local") == "kubernetes")
        assert(model.folderIcon("Imported/Only") == FolderIcon.database.rawValue)
        assert(model.profiles.first(where: { $0.id == incoming.id })?.icon == SessionIcon.database.rawValue)
        let persisted = try store.loadFolderColors()
        assert(persisted["Local"] == "Blue" && persisted["Imported/Only"] == "Green")
        let persistedCatalog = try store.loadCatalog()
        assert(persistedCatalog.folderIcons["Imported/Only"] == FolderIcon.database.rawValue)
    }
    @MainActor func testWorkspaceSplitTabs() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(store: ProfileStore(directory: directory), keychain: LockedCredentials())
        let first = SSHConnection(profile: SessionProfile(), manual: false, credentials: LockedCredentials(), deferredStart: true)
        let second = SSHConnection(profile: SessionProfile(), manual: false, credentials: LockedCredentials(), deferredStart: true)
        model.tabs = [first, second]
        model.selectTab(first.id)
        model.split("right", secondary: second.id)
        assert(model.splitSlots == [first.id, second.id])
        model.moveTab(first.id, to: 1)
        assert(model.splitSlots == [nil, first.id])
        model.cycleTab(-1)
        assert(model.splitSlots == [nil, second.id])
        model.cycleTab(1)
        assert(model.splitSlots == [nil, first.id])
        model.moveTab(first.id, to: 0)
        let groups = model.splitGroups.map(\.tabs)
        model.split("bottom")
        assert(model.splitMode == "bottom")
        assert(model.splitGroups.map(\.tabs) == groups && model.selectedTab == first.id)
        let layout = TerminalPaneLayout(mode: "bottom", size: CGSize(width: 800, height: 600), x: 0.5, y: 0.5)
        assert(layout.frames.map(\.height) == [300, 299] && layout.column == nil && layout.row == 300)
        model.split("none")
        assert(model.tabs.first === first)
        assert(model.splitSlots.isEmpty)
    }

    func testMobaXtermSessions() throws {
        let export = [
            "[Bookmarks]", "SubRep=", "ImgNum=42",
            "Root=#109#0%root.example%22%operator",
            "[Bookmarks_1]", "SubRep=Prod\\DB",
            "Database=#109#0%db.example%2222%",
            "Desktop=#91#4%desktop.example%3389%operator",
            "Bad port=#109#0%broken.example%70000%operator"
        ].joined(separator: "\r\n")
        let preview = try MobaXtermImport.parse(export)
        assert(preview.folders == ["Prod/DB"])
        assert(preview.sessions.count == 2 && preview.skipped == 2)
        assert(preview.sessions[0].folder == nil && preview.sessions[0].user == "operator")
        assert(preview.sessions[1].folder == "Prod/DB" && preview.sessions[1].user.isEmpty)
        assert(preview.sessions[1].host == "db.example" && preview.sessions[1].port == 2222)
        assert(preview.sessions.allSatisfy { !$0.savePassword && $0.credentialID == nil })
    }
    func testInvalidEndpointRejected() {
        var p = SessionProfile(); p.host = "-oProxyCommand=bad"; p.user = "tester"
        do { _ = try p.validated(); fatalError("Expected validation failure") } catch {}
    }
    func testOutputHighlightRewriter() {
        func compile(_ rules: [OutputHighlightRule]) -> OutputHighlightRuleSet {
            OutputHighlightRuleSet(rules: rules)
        }
        func rebuild(_ segments: [OutputHighlightSegment]) -> (Data, [(String, String)]) {
            var data = Data()
            var highlighted: [(String, String)] = []
            for segment in segments {
                switch segment {
                case .raw(let bytes):
                    data.append(contentsOf: bytes)
                case .highlighted(let bytes, let color):
                    data.append(contentsOf: bytes)
                    highlighted.append((String(decoding: bytes, as: UTF8.self), color))
                }
            }
            return (data, highlighted)
        }
        let error = OutputHighlightRule(pattern: "ERROR", color: "Red", wholeWord: true)
        let warning = OutputHighlightRule(pattern: "warning", color: "Yellow", wholeWord: true)
        let ip = OutputHighlightRule(pattern: "\\b\\d{1,3}(?:\\.\\d{1,3}){3}\\b", color: "Magenta", isRegex: true)
        var transformer = OutputHighlightTransformer()

        var result = rebuild(transformer.process(Array("start ERROR end\n".utf8)[...], ruleSet: compile([error, warning, ip])))
        assert(result.0 == Data("start ERROR end\n".utf8))
        assert(result.1.count == 1 && result.1[0].0 == "ERROR" && result.1[0].1 == "Red")

        result = rebuild(transformer.process(Array("errors and ERROR\n".utf8)[...], ruleSet: compile([error, warning, ip])))
        assert(result.0 == Data("errors and ERROR\n".utf8))
        assert(result.1.map(\.0) == ["ERROR"])

        result = rebuild(transformer.process(Array("Warning: warning\n".utf8)[...], ruleSet: compile([error, warning, ip])))
        assert(result.1.map(\.0) == ["Warning", "warning"])

        result = rebuild(transformer.process(Array("host 10.20.30.40 up\n".utf8)[...], ruleSet: compile([error, warning, ip])))
        assert(result.0 == Data("host 10.20.30.40 up\n".utf8))
        assert(result.1.count == 1 && result.1[0].0 == "10.20.30.40" && result.1[0].1 == "Magenta")

        let escapeInput = "\u{1B}[31mERROR\u{1B}[0m\n"
        result = rebuild(transformer.process(Array(escapeInput.utf8)[...], ruleSet: compile([error])))
        assert(result.0 == Data(escapeInput.utf8))
        assert(result.1.map(\.0) == ["ERROR"])

        let oscInput = "\u{1B}]0;ERROR\u{07}ERROR\n"
        result = rebuild(transformer.process(Array(oscInput.utf8)[...], ruleSet: compile([error])))
        assert(result.0 == Data(oscInput.utf8))
        assert(result.1.map(\.0) == ["ERROR"])

        // No rules means a byte-for-byte pass-through.
        result = rebuild(transformer.process(Array("ERROR\n".utf8)[...], ruleSet: compile([])))
        assert(result.0 == Data("ERROR\n".utf8) && result.1.isEmpty)

        // A word split across two terminal reads must not be highlighted or corrupted.
        var split = OutputHighlightTransformer()
        let first = rebuild(split.process(Array("ERRO".utf8)[...], ruleSet: compile([error])))
        let second = rebuild(split.process(Array("R\n".utf8)[...], ruleSet: compile([error])))
        assert(first.1.isEmpty && second.1.isEmpty)
        assert(first.0 + second.0 == Data("ERROR\n".utf8))

        // Whole word never fires inside a longer word at a read boundary.
        let short = OutputHighlightRule(pattern: "ERR", color: "Red", wholeWord: true)
        var boundary = OutputHighlightTransformer()
        let boundaryFirst = rebuild(boundary.process(Array("ERRO".utf8)[...], ruleSet: compile([short])))
        assert(boundaryFirst.1.isEmpty && boundaryFirst.0 == Data("ERRO".utf8))
    }
    func testOutputHighlightBoundaries() {
        func compile(_ rules: [OutputHighlightRule]) -> OutputHighlightRuleSet {
            OutputHighlightRuleSet(rules: rules)
        }
        func rebuild(_ segments: [OutputHighlightSegment]) -> (Data, [(String, String)]) {
            var data = Data()
            var highlighted: [(String, String)] = []
            for segment in segments {
                switch segment {
                case .raw(let bytes):
                    data.append(contentsOf: bytes)
                case .highlighted(let bytes, let color):
                    data.append(contentsOf: bytes)
                    highlighted.append((String(decoding: bytes, as: UTF8.self), color))
                }
            }
            return (data, highlighted)
        }
        let error = OutputHighlightRule(pattern: "ERROR", color: "Red", wholeWord: true)
        let def = OutputHighlightRule(pattern: "def", color: "Cyan", wholeWord: true)
        let redSet = compile([error])

        // A word rendered next to SGR changes keeps its real word boundaries.
        var transformer = OutputHighlightTransformer()
        var input = "\u{1B}[31mERROR\u{1B}[0mS\n"
        var result = rebuild(transformer.process(Array(input.utf8)[...], ruleSet: redSet))
        assert(result.0 == Data(input.utf8) && result.1.isEmpty)
        input = "\u{1B}[31mERROR\u{1B}[0m next\n"
        result = rebuild(transformer.process(Array(input.utf8)[...], ruleSet: redSet))
        assert(result.0 == Data(input.utf8) && result.1.map(\.0) == ["ERROR"])

        // Text before an escape sequence joins the word, colour change or not.
        var defTransformer = OutputHighlightTransformer()
        let defSet = compile([def])
        input = "abc\u{1B}[0mdef\n"
        result = rebuild(defTransformer.process(Array(input.utf8)[...], ruleSet: defSet))
        assert(result.0 == Data(input.utf8) && result.1.isEmpty)
        input = "abc\u{1B}[0m def\n"
        result = rebuild(defTransformer.process(Array(input.utf8)[...], ruleSet: defSet))
        assert(result.0 == Data(input.utf8) && result.1.map(\.0) == ["def"])

        // Leading boundary is carried across reads and across escape sequences.
        var chunked = OutputHighlightTransformer()
        let first = rebuild(chunked.process(Array("x\u{1B}".utf8)[...], ruleSet: redSet))
        let second = rebuild(chunked.process(Array("[0mERROR\n".utf8)[...], ruleSet: redSet))
        assert(first.1.isEmpty && second.1.isEmpty)
        assert(first.0 + second.0 == Data("x\u{1B}[0mERROR\n".utf8))
        var spaced = OutputHighlightTransformer()
        let spacedFirst = rebuild(spaced.process(Array("x ".utf8)[...], ruleSet: redSet))
        let spacedSecond = rebuild(spaced.process(Array("ERROR\n".utf8)[...], ruleSet: redSet))
        assert(spacedFirst.1.isEmpty && spacedSecond.1.map(\.0) == ["ERROR"])

        // An escape sequence split across reads is still passed through and state is kept.
        var escapeSplit = OutputHighlightTransformer()
        let escapeFirst = rebuild(escapeSplit.process(Array("\u{1B}[3".utf8)[...], ruleSet: redSet))
        let escapeSecond = rebuild(escapeSplit.process(Array("1mERROR\n".utf8)[...], ruleSet: redSet))
        assert(escapeFirst.1.isEmpty && escapeSecond.1.map(\.0) == ["ERROR"])
        assert(escapeFirst.0 + escapeSecond.0 == Data("\u{1B}[31mERROR\n".utf8))

        // OSC payload split across reads is not treated as terminal text.
        var oscSplit = OutputHighlightTransformer()
        let oscFirst = rebuild(oscSplit.process(Array("\u{1B}]0;ER".utf8)[...], ruleSet: redSet))
        let oscSecond = rebuild(oscSplit.process(Array("ROR\u{07}ERROR\n".utf8)[...], ruleSet: redSet))
        assert(oscFirst.1.isEmpty && oscSecond.1.map(\.0) == ["ERROR"])
        assert(oscFirst.0 + oscSecond.0 == Data("\u{1B}]0;ERROR\u{07}ERROR\n".utf8))

        // CAN aborts a CSI sequence, matching SwiftTerm's parser.
        input = "\u{1B}[31\u{18}ERROR\n"
        result = rebuild(transformer.process(Array(input.utf8)[...], ruleSet: redSet))
        assert(result.0 == Data(input.utf8) && result.1.map(\.0) == ["ERROR"])

        // A restarted escape sequence stays an escape sequence.
        input = "\u{1B}\u{1B}[31mERROR\n"
        result = rebuild(transformer.process(Array(input.utf8)[...], ruleSet: redSet))
        assert(result.0 == Data(input.utf8) && result.1.map(\.0) == ["ERROR"])

        // Whole words ending exactly at a read boundary are skipped conservatively.
        var boundaryEnd = OutputHighlightTransformer()
        let endFirst = rebuild(boundaryEnd.process(Array("ERROR".utf8)[...], ruleSet: redSet))
        let endSecond = rebuild(boundaryEnd.process(Array(" again\n".utf8)[...], ruleSet: redSet))
        assert(endFirst.1.isEmpty && endSecond.1.isEmpty)
        assert(endFirst.0 + endSecond.0 == Data("ERROR again\n".utf8))

        // Non-ASCII neighbours: full-width punctuation is a boundary, letters are not.
        result = rebuild(transformer.process(Array("ERROR\u{FF1A}\n".utf8)[...], ruleSet: redSet))
        assert(result.1.map(\.0) == ["ERROR"])
        result = rebuild(transformer.process(Array("ERROR\u{044B}\n".utf8)[...], ruleSet: redSet))
        assert(result.1.isEmpty)
        result = rebuild(transformer.process(Array("ERROR\u{1B}[0m\u{FF1A}\n".utf8)[...], ruleSet: redSet))
        assert(result.1.map(\.0) == ["ERROR"])

        // Earlier rules win on overlapping matches.
        let fail = OutputHighlightRule(pattern: "FAIL", color: "Red", wholeWord: true)
        let failed = OutputHighlightRule(pattern: "FAILED", color: "Green", wholeWord: true)
        let prioritySet = compile([fail, failed])
        var priorityTransformer = OutputHighlightTransformer()
        result = rebuild(priorityTransformer.process(Array("FAILED\n".utf8)[...], ruleSet: prioritySet))
        assert(result.1.count == 1 && result.1[0].0 == "FAILED" && result.1[0].1 == "Green")

        // Longer matches win over shorter overlapping ones, and identical spans resolve to the
        // rule listed later (keeps specific rules ahead of broad ones).
        let shortRule = OutputHighlightRule(pattern: "ERROR", color: "Blue")
        let longRule = OutputHighlightRule(pattern: "ERROR CODE", color: "Green", wholeWord: true)
        var overlapTransformer = OutputHighlightTransformer()
        result = rebuild(overlapTransformer.process(Array("ERROR CODE\n".utf8)[...], ruleSet: compile([shortRule, longRule])))
        assert(result.1.count == 1 && result.1[0].0 == "ERROR CODE" && result.1[0].1 == "Green")
        let firstOK = OutputHighlightRule(pattern: "OK", color: "Red")
        let secondOK = OutputHighlightRule(pattern: "OK", color: "Green")
        var tieTransformer = OutputHighlightTransformer()
        result = rebuild(tieTransformer.process(Array("OK\n".utf8)[...], ruleSet: compile([firstOK, secondOK])))
        assert(result.1.count == 1 && result.1[0].1 == "Green")

        // A very broad rule is capped instead of producing unbounded work.
        let broad = compile([OutputHighlightRule(pattern: "a", color: "Red")])
        var broadTransformer = OutputHighlightTransformer()
        let broadResult = rebuild(broadTransformer.process(Array(String(repeating: "a", count: 20000).utf8)[...], ruleSet: broad))
        assert(!broadResult.1.isEmpty && broadResult.1.count <= OutputHighlightRuleSet.maxCandidatesPerRun)
        assert(broadResult.0 == Data(String(repeating: "a", count: 20000).utf8))

        // Disabled, empty and invalid rules compile to an empty rule set.
        assert(compile([]).isEmpty)
        assert(compile([OutputHighlightRule(pattern: "ERROR", enabled: false)]).isEmpty)
        assert(compile([OutputHighlightRule(pattern: "(", isRegex: true)]).isEmpty)
        let effective = compile([OutputHighlightRule(pattern: "(", isRegex: true), error])
        assert(effective.regexRules.isEmpty && effective.literalRules.count == 1)
    }
    @MainActor func testOutputHighlightForegroundOnly() {
        let suiteName = "muty-output-highlight-tests-" + UUID().uuidString
        guard let suite = UserDefaults(suiteName: suiteName) else { fatalError("Cannot create defaults suite") }
        defer { suite.removePersistentDomain(forName: suiteName) }

        let store = OutputHighlightStore(defaults: suite)
        assert(store.enabled)
        assert(!store.ruleSet.isEmpty)
        assert(store.rules.contains { $0.pattern == "ERROR" && $0.color == "Red" })
        assert(store.rules.contains { $0.isRegex == true && $0.color == "Magenta" })
        assert(!store.ruleSet.regexRules.isEmpty)

        suite.set(false, forKey: "outputHighlightsEnabled")
        assert(OutputHighlightStore(defaults: suite).enabled == false)

        // Rules persisted by the previous version decode unchanged.
        let legacy = try! JSONEncoder().encode([OutputHighlightRule(pattern: "legacy", color: "Cyan", wholeWord: true)])
        suite.set(legacy, forKey: "outputHighlightRules")
        let migrated = OutputHighlightStore(defaults: suite)
        assert(migrated.rules.count == 1 && migrated.rules[0].pattern == "legacy" && migrated.rules[0].isRegex == nil)

        // End-to-end: the terminal buffer keeps the background/style and gets the new foreground.
        let red = OutputHighlightRuleSet(rules: [OutputHighlightRule(pattern: "ERROR", color: "Red", wholeWord: true)])
        var transformer = OutputHighlightTransformer()
        let headless = HeadlessTerminal { _ in }
        OutputHighlightApplier.feed(transformer.process(Array("ERROR tail\n".utf8)[...], ruleSet: red), currentForeground: { headless.terminal.currentAttribute.fg }, feed: { headless.terminal.feed(byteArray: $0) })
        let line = headless.terminal.getLine(row: 0)!
        assert(line[0].attribute.fg == .ansi256(code: 9))
        assert(line[0].attribute.bg == .defaultColor)
        assert(line[0].attribute.style == .none)
        assert(line[6].attribute.fg == .defaultColor)

        // A coloured background is preserved: only the foreground is rewritten.
        var colouredBackground = OutputHighlightTransformer()
        let third = HeadlessTerminal { _ in }
        OutputHighlightApplier.feed(colouredBackground.process(Array("\u{1B}[44mERROR\u{1B}[0m\n".utf8)[...], ruleSet: red), currentForeground: { third.terminal.currentAttribute.fg }, feed: { third.terminal.feed(byteArray: $0) })
        let thirdLine = third.terminal.getLine(row: 0)!
        assert(thirdLine[0].attribute.fg == .ansi256(code: 9))
        assert(thirdLine[0].attribute.bg == .ansi256(code: 4))

        // The remote's own foreground colour is restored after the highlighted word.
        let green = OutputHighlightRuleSet(rules: [OutputHighlightRule(pattern: "OK", color: "Green", wholeWord: true)])
        var coloured = OutputHighlightTransformer()
        let second = HeadlessTerminal { _ in }
        OutputHighlightApplier.feed(coloured.process(Array("\u{1B}[32mOK then\n".utf8)[...], ruleSet: green), currentForeground: { second.terminal.currentAttribute.fg }, feed: { second.terminal.feed(byteArray: $0) })
        let secondLine = second.terminal.getLine(row: 0)!
        assert(secondLine[0].attribute.fg == .ansi256(code: 10))
        assert(secondLine[1].attribute.fg == .ansi256(code: 10))
        assert(secondLine[3].attribute.fg == .ansi256(code: 2))
        assert(second.terminal.currentAttribute.fg == .ansi256(code: 2))
    }
    @MainActor func testOutputHighlightLegacyRuleMigration() throws {
        let suiteName = "muty-output-highlight-legacy-" + UUID().uuidString
        guard let suite = UserDefaults(suiteName: suiteName) else { fatalError("Cannot create defaults suite") }
        defer { suite.removePersistentDomain(forName: suiteName) }
        let legacyRules: [[String: Any]] = [
            ["id": UUID().uuidString, "pattern": "ERROR", "color": "Red", "enabled": true, "patternType": "Whole Word"],
            ["id": UUID().uuidString, "pattern": "OK", "color": "Green", "enabled": true, "patternType": "Whole Word"],
            ["id": UUID().uuidString, "pattern": "failed", "color": "Red", "enabled": true, "patternType": "Whole Word"],
            ["id": UUID().uuidString, "pattern": "\\b\\d{1,3}(?:\\.\\d{1,3}){3}\\b", "color": "Magenta", "enabled": true, "patternType": "Regex"],
            ["id": UUID().uuidString, "pattern": "(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}", "color": "Magenta", "enabled": true, "patternType": "Regex"],
            ["id": UUID().uuidString, "pattern": "\\d{2}:\\d{2}:\\d{2}", "color": "Orange", "enabled": true, "patternType": "Regex"]
        ]
        suite.set(try JSONSerialization.data(withJSONObject: legacyRules), forKey: "outputHighlightRules")
        let store = OutputHighlightStore(defaults: suite)

        assert(store.rules.count == legacyRules.count)
        assert(store.rules[0].wholeWord == true && store.rules[0].isRegex == nil)
        assert(store.rules[3].isRegex == true && store.rules[3].wholeWord == nil)
        assert(store.ruleSet.regexRules.count == 3)

        // The stored JSON is rewritten in the current schema exactly once.
        let normalized = try JSONSerialization.jsonObject(with: suite.data(forKey: "outputHighlightRules")!) as! [[String: Any]]
        assert(normalized.allSatisfy { $0["patternType"] == nil })
        assert(normalized[0]["wholeWord"] as? Bool == true)
        assert(normalized[3]["isRegex"] as? Bool == true)

        // End-to-end with migrated rules: whole words only, IPs from regex rules, stable
        // timestamp colour, and no "ok" inside "token"/"invoke".
        var transformer = OutputHighlightTransformer()
        let line = "token invoke ok failed 10.0.0.1 192.168.1.44 12:00:02 fe80::1a2b:3cff:fe4d:5e6f\n"
        let segments = transformer.process(Array(line.utf8)[...], ruleSet: store.ruleSet)
        var highlighted: [(String, String)] = []
        for segment in segments {
            if case .highlighted(let bytes, let color) = segment {
                highlighted.append((String(decoding: bytes, as: UTF8.self), color))
            }
        }
        assert(highlighted.map(\.0) == ["ok", "failed", "10.0.0.1", "192.168.1.44", "12:00:02", "fe80::1a2b:3cff:fe4d:5e6f"])
        assert(highlighted[0].1 == "Green")
        assert(highlighted[1].1 == "Red")
        assert(highlighted[2].1 == "Magenta" && highlighted[3].1 == "Magenta")
        assert(highlighted[4].1 == "Orange")
        assert(highlighted[5].1 == "Magenta")
        assert(OutputHighlightColorStyle.sgr(for: "Orange") == "\u{1B}[38;2;255;165;0m")
    }
    @MainActor func testOutputHighlightTerminalWiring() {
        let suiteName = "muty-output-highlight-wiring-" + UUID().uuidString
        guard let suite = UserDefaults(suiteName: suiteName) else { fatalError("Cannot create defaults suite") }
        defer { suite.removePersistentDomain(forName: suiteName) }
        let store = OutputHighlightStore(defaults: suite)
        let view = ReconnectTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        view.highlightStore = store

        view.dataReceived(slice: Array("\rERROR tail\n".utf8)[...])
        let first = view.getTerminal().getLine(row: 0)!
        assert(first[0].attribute.fg == .ansi256(code: 9))
        assert(first[6].attribute.fg == .defaultColor)

        // Disabling through the store makes the terminal receive raw output again.
        store.enabled = false
        view.dataReceived(slice: Array("\rERROR\n".utf8)[...])
        let second = view.getTerminal().getLine(row: 1)!
        assert(second[0].attribute.fg == .defaultColor)

        // Re-enabling resumes highlighting.
        store.enabled = true
        view.dataReceived(slice: Array("\rERROR\n".utf8)[...])
        let third = view.getTerminal().getLine(row: 2)!
        assert(third[0].attribute.fg == .ansi256(code: 9))

        // Enabling in the middle of an OSC must not inject SGR bytes into the OSC payload.
        store.enabled = false
        view.dataReceived(slice: Array("\u{1B}]0;".utf8)[...])
        store.enabled = true
        view.dataReceived(slice: Array("ERROR\u{07}\rERROR\n".utf8)[...])
        let fourth = view.getTerminal().getLine(row: 3)!
        assert(fourth[0].attribute.fg == .ansi256(code: 9))
    }
}

@main struct Runner {
    @MainActor static func main() throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: env["MUTY_TEST_HOME"] ?? "/").resolvingSymlinksInPath().path
        guard let home = env["MUTY_TEST_HOME"], home.hasPrefix("/private/tmp/muty-case-"),
              env["HOME"] == home, env["CFFIXED_USER_HOME"] == home, env["SSH_AUTH_SOCK"] == nil,
              FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path == root,
              URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path == root,
              ProfileStore().directory.resolvingSymlinksInPath().path == root + "/Library/Application Support/muty",
              SSHNetworking.knownHostsFile.resolvingSymlinksInPath().path == root + "/Library/Application Support/muty/known_hosts"
        else { throw MutyError("Test home isolation failed. Run via Tests/Support/isolated_run.py.") }
        let tests = RegressionTests()
        if CommandLine.arguments.dropFirst().first == "integration.isolatedHostKeys" {
            try tests.testIsolatedHostKeyConnections()
            print("PASS isolated host keys: direct/jump SSH and SFTP, changed target/jump rejection")
            return
        }
        if CommandLine.arguments.dropFirst().first == "integration.sftpUnicodeDeletion" {
            try tests.testSFTPUnicodeDeletion()
            return
        }
        let cases: [(String, () throws -> Void)] = [
            ("backups.restoreSavedPasswordIntoEmptyStore", tests.testRestoreSavedPasswordIntoEmptyStore),
            ("integration.realVault", tests.testRealVaultRoundTrip),
            ("files.unreadableBookmarks", tests.testUnreadableBookmarks),
            ("files.browserCopyEntryPoint", tests.testFilesBrowserCopyEntryPoint),
            ("files.metadataAndCancellation", tests.testLocalCopyMetadataAndCancellation),
            ("files.localPaneTransferSafety", tests.testLocalPaneTransferSafety),
            ("credentials.bulkForgetPasswords", tests.testBulkForgetPasswords),
            ("credentials.revokeConnectingSSH", tests.testRevocationCancelsConnectingSSH),
            ("sftp.transfersWaitForRemoval", tests.testSFTPTransfersWaitForRemoval),
            ("sftp.removeTree", tests.testSFTPRemoveTree),
            ("files.confirmedRemoval", tests.testFilesConfirmedRemoval),
            ("sftp.pipelinedTransfers", tests.testSFTPPipelinedTransfers),
            ("sftp.removalRevalidatesParents", tests.testSFTPRemovalRevalidatesParents),
            ("sftp.cutConflicts", tests.testSFTPCutConflicts),
            ("sftp.copyNamesAndEditorProtection", tests.testSFTPCopyNamesAndEditorProtection),
            ("editor.localDocument", tests.testLocalTextDocument),
            ("sftp.browseWhileCopying", tests.testSFTPBrowseWhileCopying),
            ("terminal.unreadOutput", tests.testUnreadTerminalOutput),
            ("profiles.sessionAppearancePersistence", tests.testSessionAppearancePersistence),
            ("profiles.folderIconCopy", tests.testFolderIconCopy),
            ("sessions.bulkAppearance", tests.testBulkSessionAppearance),
            ("sessions.temporaryTabSettings", tests.testTemporaryTabSettings),
            ("sessions.localShellTabHostName", tests.testLocalShellTabHostName),
            ("sftp.queueConflictsAndRetry", SFTPQueueTests.conflictsAndRetry),
            ("sftp.queueRetryRequiresPrivilegeApproval", SFTPQueueTests.retryRequiresPrivilegeApproval),
            ("sftp.queuePauseCancelAndRetry", SFTPQueueTests.pauseCancelAndRetry),
            ("sftp.queueOwnerReplacement", SFTPQueueTests.ownerReplacement),
            ("sftp.queueRecovery", SFTPQueueTests.recovery),
            ("terminal.colorSchemeCatalog", tests.testTerminalColorSchemeCatalog),
            ("sessions.savedSessionSearch", tests.testSavedSessionSearch),
            ("ui.editorEscapeAndCompletedTransfers", tests.testEditorEscapeAndCompletedTransfers),
            ("hosts.independentStorageAndImport", tests.testIndependentKnownHosts),
            ("profiles.legacy", tests.testLegacyProfilePreservesPasswordMode),
            ("ui.quickAddressPasteAndColor", tests.testQuickAddressAndPasteSafety),
            ("profiles.folderCanonicalization", tests.testFolderCanonicalization),
            ("backups.legacyFolderColors", tests.testLegacyConfigurationBackupWithoutFolderColors),
            ("backups.credentialIdentityConflicts", BackupRestoreTests.credentialIdentityConflicts),
            ("backups.oversizedVaultPreservesOriginal", BackupRestoreTests.oversizedVaultPreservesOriginal),
            ("backups.partialRestoreDoesNotRequireVault", BackupRestoreTests.partialRestoreDoesNotRequireVault),
            ("backups.unchangedVaultIsNotRewritten", BackupRestoreTests.unchangedVaultIsNotRewritten),
            ("backups.importChecksJumpRoute", tests.testConfigurationImportChecksJumpRoute),
            ("backups.restoreFolderColors", tests.testConfigurationRestorePreservesFolderColors),
            ("profiles.currentFolderAndAtomicSave", tests.testCurrentFolderAndAtomicProfileSave),
            ("workspace.splitTabs", tests.testWorkspaceSplitTabs),
            ("folders.colorPersistenceAndInheritance", tests.testFolderColorPersistenceAndInheritance),
            ("buttons.setsMigrationAndBackup", tests.testButtonSetsMigrationAndBackup),
            ("sessions.importMobaXterm", tests.testMobaXtermSessions),
            ("profiles.rejectInvalidEndpoint", tests.testInvalidEndpointRejected),
            ("credentials.switchToKeyWithLockedKeychain", tests.testSwitchToIdentityDoesNotRequireOldKeychainPassword),
            ("sessions.dragAndFavoritesPersistence", tests.testDragMoveAndFavoritePersist),
            ("sessions.distinctFavoriteRowIdentity", tests.testFavoriteRowIdentityIsDistinct),
            ("profiles.corruptionPreservesFile", tests.testCorruptProfilesAreNotOverwritten),
            ("credentials.saveAsNeverOverwrites", tests.testRepeatedSaveAsNeverOverwritesProfile),
            ("ipc.realBrokerHelperSingleUseAndCleanup", tests.testRealBrokerAndHelper),
            ("ipc.restartRevokesSocketAndCapability", tests.testBrokerRestartRevokesSocket),
            ("ipc.passwordRetryAndSingleCancel", tests.testPasswordRetryAndCancellation),
            ("keys.encryptedImportReferenceAndPermissions", tests.testManagedKeysPreserveEncryptionAndPermissions),
            ("terminal.outputHighlightRewriter", tests.testOutputHighlightRewriter),
            ("terminal.outputHighlightForegroundOnly", tests.testOutputHighlightForegroundOnly),
            ("terminal.outputHighlightBoundaries", tests.testOutputHighlightBoundaries),
            ("terminal.outputHighlightLegacyMigration", tests.testOutputHighlightLegacyRuleMigration),
            ("terminal.outputHighlightWiring", tests.testOutputHighlightTerminalWiring)
        ]
        if CommandLine.arguments.dropFirst().first == "integration.blackhole" {
            try tests.testServerTermination(blackhole: true)
            print("PASS silent transport loss via paused test server and accelerated keepalive"); return
        }
        if CommandLine.arguments.dropFirst().first == "integration.parallel" {
            try tests.testAuthCancellationAndParallelSessions()
            print("PASS auth-prompt cancellation and parallel session isolation"); return
        }
        if CommandLine.arguments.dropFirst().first == "integration.lifecycle" {
            try tests.testLifecycleStress(); print("PASS 12 immediate/double disconnect cycles and fresh login"); return
        }
        if CommandLine.arguments.dropFirst().first == "integration.serverTermination" {
            try tests.testServerTermination(); print("PASS server termination detected and child reaped"); return
        }
        if CommandLine.arguments.dropFirst().first == "integration.fullWrongPassword" {
            try tests.testFullPasswordConnection(wrongPassword: true)
            print("PASS wrong-password SSHConnection exits without orphan"); return
        }
        if CommandLine.arguments.dropFirst().first == "integration.fullPassword" {
            try tests.testFullPasswordConnection(); print("PASS full SSHConnection password chain and disconnect"); return
        }
        if CommandLine.arguments.dropFirst().first == "integration.ptySSH" {
            try tests.testPTYSSH(); return
        }
        if CommandLine.arguments.dropFirst().first == "--list" {
            cases.forEach { print($0.0) }; return
        }
        guard let name = CommandLine.arguments.dropFirst().first,
              let test = cases.first(where: { $0.0 == name }) else {
            throw MutyError("Unknown or missing test case")
        }
        try test.1()
    }
}
