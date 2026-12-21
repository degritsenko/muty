import Foundation

/// Navigation follows the path the user entered. SFTP operations use the server's canonical path.
struct BrowserDirectory: Sendable {
    let logicalPath: String
    let canonicalPath: String

    init(canonicalPath: String, requested: String? = nil) {
        self.canonicalPath = canonicalPath
        guard let requested, requested.hasPrefix("/") else {
            logicalPath = canonicalPath
            return
        }
        let parts = requested.split(separator: "/")
        logicalPath = parts.contains(".") || parts.contains("..")
            ? canonicalPath : "/" + parts.joined(separator: "/")
    }

    var hasAlias: Bool { !logicalPath.utf8.elementsEqual(canonicalPath.utf8) }
    var displayPath: String { hasAlias ? logicalPath + "\nResolved: " + canonicalPath : logicalPath }

    func checkRoute(using client: SFTPClient) throws {
        try Self.checkRoute(logicalPath, expected: canonicalPath, client: client)
    }

    var parentPath: String { (logicalPath as NSString).deletingLastPathComponent }

    func childPath(_ name: String) throws -> String {
        try BrowserFile.join(logicalPath, name)
    }

    var parentEntry: BrowserFile? {
        guard !logicalPath.isEmpty, logicalPath != "/" else { return nil }
        // A logical parent may have the same path as a real row in the target.
        let parent = hasAlias ? logicalPath + "/.." : parentPath
        return BrowserFile(name: "..", path: parent, isDirectory: true, isSymlink: false, size: nil, modified: nil)
    }

    static func checkRoute(_ route: String, expected: String, client: SFTPClient) throws {
        guard !route.utf8.elementsEqual(expected.utf8) else { return }
        guard try client.canonical(route).utf8.elementsEqual(expected.utf8) else {
            throw MutyError("The symbolic link changed. Refresh the directory before continuing.")
        }
    }

    static func resolveDirectory(_ path: String, route: String?, client: SFTPClient) throws -> String {
        if let route {
            try checkRoute((route as NSString).deletingLastPathComponent,
                           expected: (path as NSString).deletingLastPathComponent, client: client)
        }
        return try client.canonical(path)
    }
}

struct DirectoryHistory {
    var paths: [String] = []
    var index = -1

    mutating func record(_ path: String, position: Int? = nil) {
        if let position, paths.indices.contains(position), paths[position] == path {
            index = position
            return
        }
        guard index < 0 || paths[index] != path else { return }
        paths = Array(paths.prefix(index + 1))
        paths.append(path)
        if paths.count > 100 { paths.removeFirst() }
        index = paths.count - 1
    }
}
