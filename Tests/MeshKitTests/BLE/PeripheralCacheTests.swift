import Foundation
import XCTest
@testable import MeshKit

/// B1: `CoreBluetoothCentral` used to keep a `CBPeripheral` per advertisement ever seen. The cache
/// type is generic, so this needs no CoreBluetooth (and never touches real Bluetooth).
final class PeripheralCacheTests: XCTestCase {
    private func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }

    private var cap: Int { PeripheralCache<String>.maxUnpinned }

    func testTheCapIs32() {
        XCTAssertEqual(cap, 32)
    }

    /// A scan with duplicates on reports thousands of advertisements: memory stays bounded.
    func testSeenEntriesAreCappedAndTheLeastRecentlySeenGoesFirst() {
        var cache = PeripheralCache<String>()
        for n in 0..<(cap + 10) { cache.seen(id(n), "p\(n)") }
        XCTAssertEqual(cache.count, cap)
        for n in 0..<10 { XCTAssertNil(cache.peripheral(for: id(n)), "\(n) was the least recently seen") }
        for n in 10..<(cap + 10) { XCTAssertEqual(cache.peripheral(for: id(n)), "p\(n)") }
    }

    /// Recency is the last sighting, not the first.
    func testASightingRefreshesAnEntry() {
        var cache = PeripheralCache<String>()
        for n in 0..<cap { cache.seen(id(n), "p\(n)") }
        cache.seen(id(0), "p0")  // 0 is now the newest; 1 the oldest
        cache.seen(id(1000), "new")
        XCTAssertEqual(cache.peripheral(for: id(0)), "p0")
        XCTAssertNil(cache.peripheral(for: id(1)))
        XCTAssertEqual(cache.count, cap)
    }

    func testRepeatedAdvertisementsOfOneDeviceStayOneEntry() {
        var cache = PeripheralCache<String>()
        for _ in 0..<1_000 { cache.seen(id(1), "same") }
        XCTAssertEqual(cache.count, 1)
    }

    /// Connected, restored or asked-for peripherals are kept however many others are seen.
    func testPinnedEntriesAreNeverEvicted() {
        var cache = PeripheralCache<String>()
        cache.pin(id(1), "connected")
        cache.pin(id(2), "restored")
        for n in 100..<(100 + 5 * cap) { cache.seen(id(n), "p\(n)") }
        XCTAssertEqual(cache.peripheral(for: id(1)), "connected")
        XCTAssertEqual(cache.peripheral(for: id(2)), "restored")
        XCTAssertEqual(cache.count, cap + 2, "the cap counts the others only")
        XCTAssertEqual(cache.pinnedCount, 2)
    }

    /// An advertisement of a pinned peripheral refreshes the object but does not unpin it.
    func testASightingOfAPinnedEntryKeepsItPinned() {
        var cache = PeripheralCache<String>()
        cache.pin(id(1), "old")
        cache.seen(id(1), "new")
        XCTAssertTrue(cache.isPinned(id(1)))
        XCTAssertEqual(cache.peripheral(for: id(1)), "new")
        for n in 100..<(100 + 2 * cap) { cache.seen(id(n), "p\(n)") }
        XCTAssertEqual(cache.peripheral(for: id(1)), "new")
    }

    /// A seen entry that is then asked for (connect, knownPeripherals) is kept from then on.
    func testPinningASeenEntryProtectsIt() {
        var cache = PeripheralCache<String>()
        cache.seen(id(1), "p1")
        cache.pin(id(1), "p1")
        for n in 100..<(100 + 2 * cap) { cache.seen(id(n), "p\(n)") }
        XCTAssertEqual(cache.peripheral(for: id(1)), "p1")
        XCTAssertEqual(cache.count, cap + 1)
    }

    /// When the link ends the entry is evictable again, as the most recently seen.
    func testUnpinnedEntryIsEvictableAgain() {
        var cache = PeripheralCache<String>()
        cache.pin(id(1), "p1")
        for n in 0..<cap { cache.seen(id(100 + n), "p\(n)") }
        cache.unpin(id(1))
        XCTAssertFalse(cache.isPinned(id(1)))
        XCTAssertEqual(cache.count, cap, "one over the cap: the least recently seen other went")
        XCTAssertNil(cache.peripheral(for: id(100)))
        XCTAssertEqual(cache.peripheral(for: id(1)), "p1")
        for n in 0..<cap { cache.seen(id(500 + n), "q\(n)") }
        XCTAssertNil(cache.peripheral(for: id(1)))
    }

    func testRemoveAllDropsPinnedEntriesToo() {
        var cache = PeripheralCache<String>()
        cache.pin(id(1), "p1")
        cache.seen(id(2), "p2")
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertNil(cache.peripheral(for: id(1)))
    }

    /// The peripherals are held strongly while cached, and released once evicted: the point of the cap.
    func testEvictedPeripheralsAreReleased() {
        final class Object {}
        weak var weakFirst: Object?
        var cache = PeripheralCache<Object>()
        do {
            let first = Object()
            weakFirst = first
            cache.seen(id(0), first)
        }
        XCTAssertNotNil(weakFirst, "held while cached")
        for n in 1...cap { cache.seen(id(n), Object()) }
        XCTAssertNil(weakFirst, "released once evicted")
    }
}
