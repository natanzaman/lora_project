import Foundation

/// The file mechanics the JSON stores share: an owner-only atomic write, a raw read, and moving a
/// bad file aside as `<name>.corrupt-<ms>`. It holds no version or validation policy: each store
/// decides what is corrupt and when a file must be left alone, then calls this.
///
/// Each URL needs a single owner (one actor): read-then-quarantine is check-then-act, so a second
/// writer to the same URL can have its fresh file moved aside.
public struct AtomicJSONFile: Sendable {
    /// Quarantined copies kept per file when the caller does not say otherwise.
    public static let defaultKeptCorruptFiles = 3

    public let url: URL
    /// Names the quarantined copy (`<ms>` of the move).
    public let clock: MeshClock
    /// Newest quarantined copies kept; older ones are deleted on each quarantine.
    public let keptCorruptFiles: Int

    public init(url: URL, clock: MeshClock = SystemClock(), keptCorruptFiles: Int = AtomicJSONFile.defaultKeptCorruptFiles) {
        self.url = url
        self.clock = clock
        self.keptCorruptFiles = keptCorruptFiles
    }

    /// The bytes on disk; nil when there is no file. A file that exists but cannot be read throws
    /// as it is: it may be fine later, so it is not the caller's cue to quarantine it.
    public func read() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    /// Replaces the file with `data`: a temp file created 0600 next to it, synced, then renamed over
    /// it, so a crash leaves either the old or the new content. The directory is created 0700 if
    /// missing. On failure the temp file is removed and the old file is untouched.
    public func write(_ data: Data) throws {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try writeOwnerOnly(data, to: url)
    }

    /// Moves the file aside as `<name>.corrupt-<ms>` (`-<n>` added on a name clash), owner-only, and
    /// keeps only the newest `keptCorruptFiles` copies. Copies when the move fails: keeping the
    /// evidence matters less than starting, but is still worth a try. Returns the copy's URL, or nil
    /// when nothing was moved or copied.
    @discardableResult
    public func quarantine() -> URL? {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let base = url.lastPathComponent + ".corrupt-\(clock.nowMs())"
        var aside = directory.appendingPathComponent(base)
        var n = 1
        while fm.fileExists(atPath: aside.path) {
            aside = directory.appendingPathComponent("\(base)-\(n)")
            n += 1
        }
        do {
            try fm.moveItem(at: url, to: aside)
        } catch {
            try? fm.copyItem(at: url, to: aside)
        }
        // A moved file keeps its old mode; the copy may hold the same private data as the store.
        chmod(aside.path, 0o600)
        pruneCorruptFiles()
        return fm.fileExists(atPath: aside.path) ? aside : nil
    }

    /// Whether any quarantined copy of this file is on disk.
    public func hasQuarantinedFile() -> Bool {
        let prefix = url.lastPathComponent + ".corrupt-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.contains { $0.hasPrefix(prefix) }
    }

    /// Keeps the newest `keptCorruptFiles` quarantined copies, ordered by `<ms>` then `<n>`.
    private func pruneCorruptFiles() {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        // `<ms>` or `<ms>-<n>`; anything else is not ours and is left alone.
        let ours: [(ms: Int64, n: Int, name: String)] = names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let parts = name.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
            guard let ms = parts.first.flatMap({ Int64($0) }) else { return nil }
            if parts.count == 1 { return (ms, 0, name) }
            guard parts.count == 2, let n = Int(parts[1]) else { return nil }
            return (ms, n, name)
        }
        for old in ours.sorted(by: { ($0.ms, $0.n) > ($1.ms, $1.n) }).dropFirst(max(0, keptCorruptFiles)) {
            try? fm.removeItem(at: directory.appendingPathComponent(old.name))
        }
    }
}

/// At file scope so `write` below is the POSIX call, not `AtomicJSONFile.write`.
private func writeOwnerOnly(_ data: Data, to url: URL) throws {
    let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
    let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw posixError() }
    var isOpen = true
    do {
        // `open`'s mode is masked by the umask; this makes 0600 exact.
        guard fchmod(fd, 0o600) == 0 else { throw posixError() }
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: temp.path)
        #endif
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                offset += n
            }
        }
        guard fsync(fd) == 0 else { throw posixError() }
        isOpen = false
        guard close(fd) == 0 else { throw posixError() }
        guard rename(temp.path, url.path) == 0 else { throw posixError() }
    } catch {
        if isOpen { close(fd) }
        unlink(temp.path)
        throw error
    }
}

private func posixError() -> Error {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
