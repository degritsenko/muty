import Foundation

extension BrowserFile {
    enum LinkTarget: Sendable { case directory, file }
    var displaysAsFolder: Bool { isDirectory || linkTarget == .directory }

    func resolvingLocalLink() -> Self {
        guard isSymlink, let target = try? SFTPClient.localAttributes(path, followLinks: true) else { return self }
        var entry = self
        if target.isDirectory { entry.linkTarget = .directory }
        else if target.isRegular { entry.linkTarget = .file }
        return entry
    }

    static func absoluteLinkTarget(_ target: String, link: String) -> String {
        guard !target.hasPrefix("/") else { return target }
        var parent = link.split(separator: "/").dropLast()
        var parts = target.split(separator: "/")[...]
        while let first = parts.first, first == "." || first == ".." {
            if first == "..", !parent.isEmpty { parent = parent.dropLast() }
            parts = parts.dropFirst()
        }
        return "/" + (parent + parts).joined(separator: "/")
    }
}

@MainActor
final class RemoteLinkResolver {
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
    }

    func resolve(_ files: [BrowserFile], client: SFTPClient, cachedPassword: String?,
                 apply: @escaping ([BrowserFile]) -> Void) {
        cancel()
        guard files.contains(where: { $0.isSymlink }) else { return }
        let channel = client.linkLookupChannel(cachedPassword: cachedPassword)
        task = Task {
            defer { channel.shutdown() }
            // Optional enrichment must never hold a stalled channel indefinitely.
            let timeout = Task {
                try await Task.sleep(for: .seconds(30))
                channel.shutdown()
            }
            defer { timeout.cancel() }
            let resolved = try? await withTaskCancellationHandler {
                try await channel.perform { try $0.resolvingLinks(in: files) }
            } onCancel: {
                channel.shutdown()
            }
            guard !Task.isCancelled, let resolved,
                  resolved.contains(where: { $0.linkTarget != nil }) else { return }
            apply(resolved)
        }
    }
}
