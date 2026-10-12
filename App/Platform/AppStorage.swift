import Foundation

/// Where the app keeps its files. Real and simulated runs use different folders, so a
/// simulated run (and its `-SimReset`) can never touch real data.
struct AppStorage {
    let directory: URL
    /// The diagnostic logs: next to the data folder, never inside it, so leaving a crew (`wipe()`)
    /// keeps them. Only "Delete logs" and `-SimReset` (simulated folder) remove them.
    let logsDirectory: URL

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
            directory: base.appendingPathComponent(simulated ? "MeshKitDemo-Simulated" : "MeshKitDemo", isDirectory: true),
            logsDirectory: base.appendingPathComponent(
                simulated ? "MeshKitDemo-Simulated-Logs" : "MeshKitDemo-Logs", isDirectory: true))
    }

    /// Creates the folder with data protection "until first user authentication" and keeps it out of
    /// backups (the delivery queue holds message text; nothing here is secret, but it is private).
    func prepare() throws {
        try Self.prepareFolder(directory)
    }

    /// The logs folder, prepared the same way. Called before the recorder is made, so its first
    /// write already lands in a protected folder.
    func prepareLogs() throws {
        try Self.prepareFolder(logsDirectory)
    }

    private static func prepareFolder(_ directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Deletes every file of this folder (leave crew, `-SimReset`). Not the logs folder.
    func wipe() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// `-SimReset` on the simulated run only.
    func wipeLogs() {
        try? FileManager.default.removeItem(at: logsDirectory)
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
