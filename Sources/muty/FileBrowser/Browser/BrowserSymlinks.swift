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
