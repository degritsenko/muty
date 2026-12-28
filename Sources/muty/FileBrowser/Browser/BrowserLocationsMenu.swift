import SwiftUI
import Combine

struct BrowserLocationsMenu: View {
    let directory: String
    let visible: Bool
    let active: Bool
    let isSMBVolume: Bool
    let navigate: (String) -> Void

    @ViewState private var cloudPlaces: [(name: String, url: URL)] = []
    @ViewState private var diskPlaces: [(name: String, url: URL)] = []
    @ViewState private var locationsRefresh = UUID()

    private static let disksTitle = "Disks"
    private static let cloudTitle = "Cloud Storage"

    private var currentLocation: (name: String, icon: String) {
        func match(_ places: [Location]) -> Location? {
            places.filter {
                let root = $0.url.path
                return root == "/" || directory == root || directory.hasPrefix(root + "/")
            }.max { $0.url.path.count < $1.url.path.count }
        }
        guard !directory.isEmpty else { return ("Locations", "externaldrive") }
        if let cloud = match(cloudPlaces) { return (cloud.name, "icloud") }
        let disk = match(diskPlaces)
        return (disk?.name ?? "Locations", isSMBVolume ? "network" : disk?.url.path == "/" ? "internaldrive" : "externaldrive")
    }

    var body: some View {
        let location = currentLocation
        return Menu {
            if !cloudPlaces.isEmpty {
                Section(Self.cloudTitle) {
                    ForEach(cloudPlaces, id: \.url) { location in
                        Button(location.name) { navigate(location.url.path) }
                    }
                }
            }
            if !diskPlaces.isEmpty {
                Section(Self.disksTitle) {
                    ForEach(diskPlaces, id: \.url) { location in
                        Button(location.name) { navigate(location.url.path) }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: location.icon)
                Text(verbatim: location.name).panelTitle().lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .foregroundStyle(visible && active ? Color.accentColor : Color.primary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(minWidth: 96, alignment: .leading)
        .help(location.name).accessibilityLabel("Locations, " + location.name)
        .onReceive(Self.volumeChanges) { _ in
            Self.locationsGeneration = UUID()
            locationsRefresh = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if visible { locationsRefresh = UUID() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { note in
            guard visible, let menu = note.object as? NSMenu,
                  menu.items.contains(where: { $0.title == Self.disksTitle || $0.title == Self.cloudTitle }) else { return }
            locationsRefresh = UUID()
        }
        .task(id: visible ? locationsRefresh : nil) {
            guard visible else { return }
            let places = await Self.loadLocations()
            guard !Task.isCancelled else { return }
            cloudPlaces = places.cloud
            diskPlaces = places.disks
        }
    }

    private static let volumeChanges = Publishers.MergeMany(
        [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification]
            .map { NSWorkspace.shared.notificationCenter.publisher(for: $0) }
    )

    private typealias Location = (name: String, url: URL)
    private typealias Locations = (cloud: [Location], disks: [Location])
    @MainActor private static var locationsGeneration = UUID()
    @MainActor private static var locationsLoad: Task<Locations, Never>?

    @MainActor private static func loadLocations() async -> Locations {
        if let locationsLoad { return await locationsLoad.value }
        let load = Task { @MainActor in
            defer { locationsLoad = nil }
            while true {
                let generation = locationsGeneration
                let result = await Task.detached(priority: .utility) {
                    let cloud = cloudLocations()
                    let disks = (FileManager.default.mountedVolumeURLs(
                        includingResourceValuesForKeys: [.volumeLocalizedNameKey], options: [.skipHiddenVolumes]
                    ) ?? []).map { url in
                        let name = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
                        return (name: name ?? url.path, url: url)
                    }
                    return (cloud: cloud, disks: disks)
                }.value
                if generation == locationsGeneration { return result }
            }
        }
        locationsLoad = load
        return await load.value
    }

    nonisolated private static func cloudLocations() -> [(name: String, url: URL)] {
        let manager = FileManager.default
        let library = manager.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let cloudStorage = library.appendingPathComponent("CloudStorage", isDirectory: true)
        let providers = (try? manager.contentsOfDirectory(
            at: cloudStorage, includingPropertiesForKeys: [.isDirectoryKey, .localizedNameKey], options: [.skipsHiddenFiles]
        )) ?? []
        var locations = providers.compactMap { url -> (name: String, url: URL)? in
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .localizedNameKey]),
                  values.isDirectory == true else { return nil }
            return (values.localizedName ?? url.lastPathComponent, url)
        }
        locations.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let iCloud = library.appendingPathComponent("Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: iCloud.path, isDirectory: &isDirectory), isDirectory.boolValue {
            locations.insert(("iCloud Drive", iCloud), at: 0)
        }
        return locations
    }

    static func isSMB(_ current: String) async -> Bool {
        await Task.detached(priority: .utility) { SMBFileSupport.isSMB(current) }.value
    }
}
