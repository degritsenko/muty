import SwiftUI

struct SFTPBookmark: Codable, Identifiable {
    var id = UUID()
    let name: String
    let localPath: String
    let remotePath: String
    var directoryPath: String? = nil
}

@MainActor
@Observable
final class SFTPBookmarks {
    static let shared = SFTPBookmarks()
    static let filesDestination = "local-files"
    private(set) var byDestination: [String: [SFTPBookmark]]
    private let key = "sftp-bookmarks"

    private(set) var loadError: String?

    private init() {
        guard let value = UserDefaults.standard.object(forKey: key) else {
            byDestination = [:]
            return
        }
        guard let data = value as? Data,
              let stored = try? JSONDecoder().decode([String: [SFTPBookmark]].self, from: data) else {
            byDestination = [:]
            loadError = "Could not read bookmarks. Restore the saved data and restart muty to edit bookmarks."
            return
        }
        let migrated = Self.mergingFilesBookmarks(stored)
        byDestination = migrated
        if Set(migrated.keys) != Set(stored.keys),
           let data = try? JSONEncoder().encode(migrated) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func mergingFilesBookmarks(_ stored: [String: [SFTPBookmark]]) -> [String: [SFTPBookmark]] {
        var result = stored
        var merged = stored[filesDestination] ?? []
        let legacyKeys = stored.keys.filter { key in
            guard key.hasSuffix("|11:Local Files") else { return false }
            let scope = String(key.dropLast("|11:Local Files".count))
            return scope == "quick-connect" || UUID(uuidString: scope) != nil
        }.sorted()
        for key in legacyKeys {
            for bookmark in stored[key] ?? [] {
                let path = bookmark.directoryPath ?? bookmark.localPath
                guard !merged.contains(where: {
                    $0.id == bookmark.id ||
                    ($0.name == bookmark.name && ($0.directoryPath ?? $0.localPath) == path)
                }) else { continue }
                merged.append(bookmark)
            }
            result.removeValue(forKey: key)
        }
        if !merged.isEmpty { result[filesDestination] = merged }
        return result
    }

    func save(_ bookmarks: [SFTPBookmark], for destination: String) throws {
        if let loadError { throw MutyError(loadError) }
        var updated = byDestination
        updated[destination] = bookmarks.isEmpty ? nil : bookmarks
        UserDefaults.standard.set(try JSONEncoder().encode(updated), forKey: key)
        byDestination = updated
    }
}

struct SFTPBookmarksMenu: View {
    let browser: SFTPBrowserModel
    let remote: Bool
    private let bookmarks = SFTPBookmarks.shared

    private var destinationBookmarks: [SFTPBookmark] {
        guard let destination = browser.bookmarkDestination(remote: remote) else { return [] }
        return (bookmarks.byDestination[destination] ?? []).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var body: some View {
        Menu("Bookmarks", systemImage: "bookmark") {
            if let error = bookmarks.loadError {
                Text(error)
            } else {
                Button(browser.localOnly || !remote ? "Add Current Folder…" : "Add Current Directories…") {
                    browser.promptForBookmark(remote: remote)
                }
            }
            if !destinationBookmarks.isEmpty {
                Divider()
                ForEach(destinationBookmarks) { bookmark in
                    if browser.localOnly || !remote, bookmark.directoryPath == nil, bookmark.localPath != bookmark.remotePath {
                        Menu(bookmark.name) {
                            Button("Left · " + bookmark.localPath) {
                                browser.openBookmark(bookmark, remote: remote, directoryPath: bookmark.localPath)
                            }
                            Button("Right · " + bookmark.remotePath) {
                                browser.openBookmark(bookmark, remote: remote, directoryPath: bookmark.remotePath)
                            }
                        }
                    } else {
                        Button(bookmark.name) { browser.openBookmark(bookmark, remote: remote) }
                    }
                }
                Menu("Remove Bookmark") {
                    ForEach(destinationBookmarks) { bookmark in
                        Button(bookmark.name, role: .destructive) { browser.removeBookmark(bookmark, remote: remote) }
                    }
                }
            }
        }
        .labelStyle(.iconOnly)
        .panelIconMenu()
        .help("Bookmarks")
        .accessibilityLabel("Bookmarks")
        .disabled(browser.busy || browser.disconnected || (remote ? browser.remotePath : browser.localPath).isEmpty)
    }
}
