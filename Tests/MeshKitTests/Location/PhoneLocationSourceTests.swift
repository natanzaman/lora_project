import XCTest
@testable import MeshKit

final class PhoneLocationSourceTests: XCTestCase {
    func testKindIsPhone() {
        XCTAssertEqual(PhoneLocationSource(provider: LocationFakeProvider()).kind, .phone)
    }

    func testStartAndStopForwardOnceEach() async {
        let provider = LocationFakeProvider()
        let source = PhoneLocationSource(provider: provider)
        XCTAssertEqual(provider.calls, [])
        await source.start()
        XCTAssertEqual(provider.calls, ["start"])
        await source.stop()
        XCTAssertEqual(provider.calls, ["start", "stop"])
    }

    func testStartAndStopAreIdempotent() async {
        let provider = LocationFakeProvider()
        let source = PhoneLocationSource(provider: provider)
        await source.stop()  // never started: provider is not touched
        XCTAssertEqual(provider.calls, [])
        await source.start()
        await source.start()
        XCTAssertEqual(provider.calls, ["start"])
        await source.stop()
        await source.stop()
        XCTAssertEqual(provider.calls, ["start", "stop"])
    }

    func testRestartForwardsAgain() async {
        let provider = LocationFakeProvider()
        let source = PhoneLocationSource(provider: provider)
        await source.start()
        await source.stop()
        await source.start()
        XCTAssertEqual(provider.calls, ["start", "stop", "start"])
    }

    func testFixesForwardedUnchangedWhileStarted() async {
        let provider = LocationFakeProvider()
        let source = PhoneLocationSource(provider: provider)
        await source.start()
        let got = LocationCollector(await source.fixes())
        var fix = locationFix(.phone, lat: 33.5, lng: -117.5, timeMs: 42)
        fix.accuracyM = 6.5
        fix.altitudeM = 12
        provider.emit(fix)
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items[0], fix)
        XCTAssertEqual(got.items[0].source, .phone)
        XCTAssertNil(got.items[0].nodeNum)
    }

    func testNoFixesBeforeStartOrAfterStop() async {
        let provider = LocationFakeProvider()
        let source = PhoneLocationSource(provider: provider)
        let got = LocationCollector(await source.fixes())
        provider.emit(locationFix(.phone, lat: 1))  // before start
        await source.start()
        provider.emit(locationFix(.phone, lat: 2))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        await source.stop()
        provider.emit(locationFix(.phone, lat: 3))  // after stop
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(got.items.map(\.lat), [2])
        let released = await eventually { provider.subscriberCount == 0 }
        XCTAssertTrue(released)
    }

    func testMultipleSubscribers() async {
        let provider = LocationFakeProvider()
        let source = PhoneLocationSource(provider: provider)
        await source.start()
        let a = LocationCollector(await source.fixes())
        let b = LocationCollector(await source.fixes())
        provider.emit(locationFix(.phone, lat: 1))
        let ok = await eventually { a.items.count == 1 && b.items.count == 1 }
        XCTAssertTrue(ok)
    }

    func testConcurrentStartStopStaysOrdered() async {
        let provider = LocationFakeProvider(yieldsInCalls: 5)
        let source = PhoneLocationSource(provider: provider)
        async let a: Void = source.start()
        async let b: Void = source.start()
        _ = await (a, b)
        XCTAssertEqual(provider.calls, ["start"])
    }
}
