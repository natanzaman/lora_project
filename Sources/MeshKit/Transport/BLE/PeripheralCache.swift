import Foundation

/// The peripherals `CoreBluetoothCentral` must keep alive: CoreBluetooth needs the object to
/// connect and silently cancels a pending connect when it is deallocated. Generic so tests need
/// no CoreBluetooth.
///
/// A scan with duplicates on reports an advertisement per packet, so unpinned entries (only
/// seen) are capped, least recently seen first out. Pinned entries (connected, restored, or
/// asked for through `connect` / `knownPeripherals`) are never evicted while pinned, and
/// those are bounded by what the app asks for.
struct PeripheralCache<Peripheral> {
    /// Entries that are only advertisements, at most.
    static var maxUnpinned: Int { 32 }

    private struct Entry {
        var peripheral: Peripheral
        var pinned: Bool
        var lastSeen: Int
    }

    private var entries: [UUID: Entry] = [:]
    private var clock = 0

    var count: Int { entries.count }
    var pinnedCount: Int { entries.values.filter(\.pinned).count }

    /// The peripheral held for `id`, pinned or not. Does not count as a sighting.
    func peripheral(for id: UUID) -> Peripheral? { entries[id]?.peripheral }

    func isPinned(_ id: UUID) -> Bool { entries[id]?.pinned ?? false }

    /// An advertisement: refreshes the entry (a pinned one stays pinned) and evicts the least
    /// recently seen unpinned entries past the cap.
    mutating func seen(_ id: UUID, _ peripheral: Peripheral) {
        clock += 1
        entries[id] = Entry(peripheral: peripheral, pinned: entries[id]?.pinned ?? false, lastSeen: clock)
        evict()
    }

    /// Keeps `peripheral` until `unpin`, or `removeAll`.
    mutating func pin(_ id: UUID, _ peripheral: Peripheral) {
        clock += 1
        entries[id] = Entry(peripheral: peripheral, pinned: true, lastSeen: clock)
    }

    /// Back among the evictable entries, as the most recently seen.
    mutating func unpin(_ id: UUID) {
        guard var entry = entries[id], entry.pinned else { return }
        clock += 1
        entry.pinned = false
        entry.lastSeen = clock
        entries[id] = entry
        evict()
    }

    /// The radio went away: every `CBPeripheral` of that manager is invalid, pinned ones included.
    mutating func removeAll() {
        entries.removeAll()
    }

    private mutating func evict() {
        guard entries.count > Self.maxUnpinned else { return }
        var unpinned = entries.filter { !$0.value.pinned }
        while unpinned.count > Self.maxUnpinned, let oldest = unpinned.min(by: { $0.value.lastSeen < $1.value.lastSeen }) {
            entries[oldest.key] = nil
            unpinned[oldest.key] = nil
        }
    }
}
