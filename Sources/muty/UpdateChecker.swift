import Observation
import AppKit
import Foundation

extension Bundle {
    var mutyReleaseVersion: String? {
        object(forInfoDictionaryKey: "MutyReleaseVersion") as? String
            ?? object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }
}

@MainActor
@Observable
final class UpdateChecker {
    private(set) var checking = false
    private var startupCheckStarted = false
    private var checkTask: Task<Void, Never>?

    init() {
        UserDefaults.standard.register(defaults: ["checkUpdatesOnLaunch": true])
    }

    func checkOnStartup() {
        guard !startupCheckStarted else { return }
        startupCheckStarted = true
        if UserDefaults.standard.bool(forKey: "checkUpdatesOnLaunch") { check(automatically: true) }
    }

    private let releasesURL = URL(string: "https://github.com/degritsenko/muty/releases/latest")!

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    func check(automatically: Bool = false) {
        guard !checking else { return }
        checkTask?.cancel()
        checking = true
        checkTask = Task {
            defer { if !Task.isCancelled { checking = false } }
            do {
                var request = URLRequest(url: URL(string: "https://api.github.com/repos/degritsenko/muty/releases/latest")!)
                request.timeoutInterval = 20
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("muty", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw MutyError("Invalid update response.") }
                guard http.statusCode == 200 else {
                    throw MutyError(http.statusCode == 403 || http.statusCode == 429
                        ? "GitHub temporarily limited update checks. Try again later."
                        : "Could not check for updates (HTTP \(http.statusCode)).")
                }
                let release = try JSONDecoder().decode(Release.self, from: data)
                let latest = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
                guard !release.draft, !release.prerelease,
                      let remote = Self.version(latest),
                      let baseVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                      let current = Self.version(baseVersion),
                      let currentString = Bundle.main.mutyReleaseVersion else {
                    throw MutyError("Could not determine the release version.")
                }
                let alert = NSAlert()
                if current.lexicographicallyPrecedes(remote) || (current == remote && currentString.hasPrefix(baseVersion + "-rc.")) {
                    if automatically {
                        checking = false
                        while !NSApp.isActive || NSApp.modalWindow != nil || NSApp.keyWindow?.attachedSheet != nil {
                            try await Task.sleep(for: .seconds(1))
                        }
                        try Task.checkCancellation()
                        guard UserDefaults.standard.bool(forKey: "checkUpdatesOnLaunch") else { return }
                    }
                    alert.messageText = "muty \(latest) is available"
                    alert.informativeText = "You are using \(currentString). Open GitHub Releases to read the changes and download the update. Install it manually."
                    alert.addButton(withTitle: "Open Release")
                    alert.addButton(withTitle: "Later")
                    if alert.runWithoutAnimation() == .alertFirstButtonReturn { NSWorkspace.shared.open(releasesURL) }
                } else {
                    guard !automatically else { return }
                    alert.messageText = "You’re up to date"
                    alert.informativeText = "You are using muty \(currentString). Latest version: \(latest)."
                    alert.addButton(withTitle: "OK")
                    alert.runWithoutAnimation()
                }
            } catch {
                guard !Task.isCancelled else { return }
                guard !automatically else { return }
                let alert = NSAlert()
                alert.messageText = "Could Not Check for Updates"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Open Releases")
                if alert.runWithoutAnimation() == .alertSecondButtonReturn { NSWorkspace.shared.open(releasesURL) }
            }
        }
    }

    private static func version(_ string: String) -> [Int]? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        return numbers.count == 3 ? numbers : nil
    }
}
