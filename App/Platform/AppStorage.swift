import Foundation

/// Where the app keeps its files. Real and simulated runs use different folders, so a
/// simulated run (and its `-SimReset`) can never touch real data.
struct AppStorage {
    let directory: URL

    var appStateURL: URL { directory.appendingPathComponent("app-state.json") }
    var nodeMarksURL: URL { directory.appendingPathComponent("node-marks.json") }

    /// One delivery queue per crew key id: a different crew never shares a queue (decisions N22).
    func deliveryURL(keyId: UInt32) -> URL {
        directory.appendingPathComponent("delivery-" + String(format: "%08x", keyId) + ".json")
    }

    /// The real folder, or the simulated one.
    static func standard(simulated: Bool) -> AppStorage {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AppStorage(
            directory: base.appendingPathComponent(simulated ? "MeshKitDemo-Simulated" : "MeshKitDemo", isDirectory: true))
    }

    /// Creates the folder with data protection "until first user authentication" and keeps it out of
    /// backups (the delivery queue holds message text; nothing here is secret, but it is private).
    func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Deletes every file of this folder (leave crew, `-SimReset`).
    func wipe() {
        try? FileManager.default.removeItem(at: directory)
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        // A moved-aside corrupt copy belongs to the same data.
        let prefix = url.lastPathComponent + ".corrupt-"
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            for name in names where name.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }
}
