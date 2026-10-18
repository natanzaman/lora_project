import XCTest
@testable import MeshKit

/// One test per rule of `docs/briefs/location-policy-draft.md` that the pure policy decides, and the
/// switching diagram's A-G each failing alone. Rules 10 (`NodePositionTrustTests`), 11 and 13
/// (`LocationSourceSelectorTests`) are tested where they live.
final class LocationPolicyTests: XCTestCase {
    private typealias Policy = LocationPolicy
    private let now: Int64 = 1_700_000_000_000

    private func nodeFix(ageMs: Int64 = 0, accuracyM: Double? = nil, at nowMs: Int64? = nil) -> LocationFix {
        LocationFix(
            lat: 48, lng: 11, accuracyM: accuracyM, fixTimeMs: (nowMs ?? now) - ageMs, source: .node, nodeNum: 7)
    }

    /// Every one of A-G holds.
    private func eligible(at nowMs: Int64? = nil) -> Policy.Inputs {
        Policy.Inputs(
            allowed: true, nodePaired: true, nodeConnected: true, crewMatch: true,
            nodeFix: nodeFix(at: nowMs), navigating: false, phoneDenied: false)
    }

    /// A policy already on the radio, switched at `now`.
    private func onNode() -> Policy {
        var policy = Policy()
        XCTAssertEqual(policy.decide(eligible(), nowMs: now), .node)
        return policy
    }

    // MARK: - A-G, each failing alone

    private func assertFailsAlone(
        _ condition: Policy.Condition, _ change: (inout Policy.Inputs) -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var inputs = eligible()
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [], file: file, line: line)
        change(&inputs)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [condition], file: file, line: line)
        var fresh = Policy()
        XCTAssertEqual(fresh.decide(inputs, nowMs: now), .phone, "phone must not leave", file: file, line: line)
        var node = onNode()
        XCTAssertEqual(node.decide(inputs, nowMs: now + 1), .phone, "radio must give way", file: file, line: line)
    }

    func testConditionANotAllowedFailsAlone() {
        assertFailsAlone(.allowed) { $0.allowed = false }
    }

    func testConditionBNotPairedFailsAlone() {
        assertFailsAlone(.nodePaired) { $0.nodePaired = false }
    }

    func testConditionCNotConnectedFailsAlone() {
        assertFailsAlone(.nodeConnected) { $0.nodeConnected = false }
    }

    func testConditionDOtherCrewFailsAlone() {
        assertFailsAlone(.crewMatch) { $0.crewMatch = false }
    }

    func testConditionEStaleFixFailsAlone() {
        assertFailsAlone(.freshFix) { $0.nodeFix = self.nodeFix(ageMs: Policy.freshFixMs + 1) }
    }

    func testConditionFInaccurateFixFailsAlone() {
        assertFailsAlone(.accurateFix) { $0.nodeFix = self.nodeFix(accuracyM: 61) }
    }

    func testConditionGNavigatingFailsAlone() {
        assertFailsAlone(.notNavigating) { $0.navigating = true }
    }

    func testNoRadioFixFailsEAndF() {
        var inputs = eligible()
        inputs.nodeFix = nil
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.freshFix, .accurateFix])
    }

    // MARK: - Rules

    func testRule01AllowedIsTheOnOffSetting() {
        var policy = Policy()
        var inputs = eligible()
        inputs.allowed = false
        XCTAssertEqual(policy.decide(inputs, nowMs: now), .phone)
        inputs.allowed = true
        XCTAssertEqual(policy.decide(inputs, nowMs: now), .node)
    }

    func testRule02LaunchesOnThePhone() {
        let policy = Policy()
        XCTAssertEqual(policy.source, .phone)
        XCTAssertNil(policy.lastSwitchMs)
    }

    func testRule03PhoneToRadioOnlyWhenAllOfAToGHold() {
        var policy = Policy()
        var inputs = eligible()
        inputs.nodeConnected = false
        inputs.crewMatch = false
        XCTAssertEqual(policy.decide(inputs, nowMs: now), .phone)
        inputs.nodeConnected = true
        XCTAssertEqual(policy.decide(inputs, nowMs: now), .phone, "D still fails")
        inputs.crewMatch = true
        XCTAssertEqual(policy.decide(inputs, nowMs: now), .node)
        XCTAssertEqual(policy.lastSwitchMs, now)
    }

    func testRule04AFixIsFreshUpToFiveMinutes() {
        XCTAssertEqual(Policy.freshFixMs, 5 * 60_000)
        var inputs = eligible()
        inputs.nodeFix = nodeFix(ageMs: Policy.freshFixMs)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [])
        inputs.nodeFix = nodeFix(ageMs: Policy.freshFixMs + 1)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.freshFix])
        // A radio with no GPS lock stops sending: the same fix goes stale as time passes.
        var policy = onNode()
        let held = eligible()
        XCTAssertEqual(policy.decide(held, nowMs: now + Policy.freshFixMs), .node)
        XCTAssertEqual(policy.decide(held, nowMs: now + Policy.freshFixMs + 1), .phone)
    }

    func testRule05RadioToPhoneAtOnceEvenRightAfterSwitching() {
        var policy = onNode()
        var inputs = eligible()
        inputs.nodeConnected = false
        // 1 ms after the switch to the radio: no hold in this direction.
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 1), .phone)
        XCTAssertEqual(policy.lastSwitchMs, now + 1)
    }

    func testRule06AccuracyLimitIsSixtyMetresAndFullPrecisionPasses() {
        XCTAssertEqual(Policy.maxAccuracyM, 60)
        var inputs = eligible()
        inputs.nodeFix = nodeFix(accuracyM: 60)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [])
        inputs.nodeFix = nodeFix(accuracyM: 60.001)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.accurateFix])
        inputs.nodeFix = nodeFix(accuracyM: nil)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [], "full precision reports no accuracy")
        inputs.nodeFix = nodeFix(accuracyM: .nan)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.accurateFix])
    }

    func testRule06PrecisionBitsFromTheRadio() throws {
        // What `NodeLocationSource` puts in `accuracyM`: 18 bits is too coarse anywhere; 19 bits passes at
        // mid latitudes; 32 bits (full precision) has no accuracy claim.
        let bits18 = try XCTUnwrap(NodePosition.coarseAccuracyM(precisionBits: 18, lat: 48))
        let bits19 = try XCTUnwrap(NodePosition.coarseAccuracyM(precisionBits: 19, lat: 48))
        XCTAssertNil(NodePosition.coarseAccuracyM(precisionBits: 32, lat: 48))
        var inputs = eligible()
        inputs.nodeFix = nodeFix(accuracyM: bits18)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.accurateFix])
        inputs.nodeFix = nodeFix(accuracyM: bits19)
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [])
    }

    func testRule06PrecisionBitsDecideAloneWhenTheFixCarriesThem() {
        XCTAssertEqual(Policy.minPrecisionBits, 19)
        var inputs = eligible()
        var fix = nodeFix(accuracyM: 64.5)
        fix.precisionBits = 19
        inputs.nodeFix = fix
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [])
        fix.precisionBits = 18
        fix.accuracyM = nil
        inputs.nodeFix = fix
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.accurateFix])
        fix.precisionBits = 32
        inputs.nodeFix = fix
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [])
    }

    func testRule06NineteenBitsPassAndEighteenFailAtAnyLatitude() async {
        // Rule 6 is "precision under 19 bits", not a latitude-dependent radius: 19 bits is 64.5 m of
        // half-diagonal at the equator. Through the real node source, as the selector sees it.
        let clock = ManualClock(startMs: now)
        let feed = LocationPositionFeed(myNodeNum: 7)
        let source = feed.makeSource(clock: clock)
        await source.start()
        let got = LocationCollector(await source.fixes())
        let cases: [(lat: Double, bits: UInt32, passes: Bool)] = [
            (0, 19, true), (0, 18, false), (29, 19, true), (29, 18, false), (48, 19, true), (48, 18, false)]
        for (i, c) in cases.enumerated() {
            feed.emit(locationPosition(
                7, lat: c.lat, fixTimeMs: now - Int64(cases.count - i), receivedAtMs: now, precisionBits: c.bits))
        }
        let ok = await eventually { got.items.count == cases.count }
        XCTAssertTrue(ok)
        for (c, fix) in zip(cases, got.items) {
            var inputs = eligible()
            inputs.nodeFix = fix
            XCTAssertEqual(
                Policy.unmet(inputs, nowMs: now), c.passes ? [] : [.accurateFix], "\(c.bits) bits at lat \(c.lat)")
        }
        await source.stop()
    }

    func testRule07SixtySecondHoldBeforePhoneToRadioOnly() {
        XCTAssertEqual(Policy.switchHoldMs, 60_000)
        var policy = onNode()
        var inputs = eligible()
        inputs.nodeConnected = false
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 10_000), .phone)
        inputs = eligible(at: now + 69_999)
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 69_999), .phone, "held: 59.999 s since the last switch")
        inputs = eligible(at: now + 70_000)
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 70_000), .node)
        XCTAssertEqual(policy.lastSwitchMs, now + 70_000)
    }

    func testRule07NoSwitchYetCountsAsSettled() {
        var policy = Policy()
        XCTAssertEqual(policy.decide(eligible(), nowMs: now), .node)
    }

    func testRule08ArrowOrFinderOpenUsesThePhone() {
        var policy = onNode()
        var inputs = eligible()
        inputs.navigating = true
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 1), .phone)
    }

    func testRule09NoGraceAfterConnecting() {
        // Just connected with no fresh fix: the radio does not feed, and a radio already feeding
        // leaves at once when its fix goes stale.
        var policy = Policy()
        var inputs = eligible()
        inputs.nodeFix = nil
        XCTAssertEqual(policy.decide(inputs, nowMs: now), .phone)
        var node = onNode()
        inputs.nodeFix = nodeFix(ageMs: Policy.freshFixMs + 1, at: now + 1)
        XCTAssertEqual(node.decide(inputs, nowMs: now + 1), .phone)
    }

    func testRule13OneSourceAtATime() {
        // The policy names exactly one source; the selector keeps the other's GPS off.
        var policy = Policy()
        for step in 0..<4 {
            var inputs = eligible(at: now + Int64(step) * 70_000)
            inputs.nodeConnected = step.isMultiple(of: 2)
            let source = policy.decide(inputs, nowMs: now + Int64(step) * 70_000)
            XCTAssertEqual(source, step.isMultiple(of: 2) ? .node : .phone)
            XCTAssertEqual(source, policy.source)
        }
    }

    func testRule14PhoneDeniedSkipsGButNotAToF() {
        var policy = onNode()
        var inputs = eligible()
        inputs.navigating = true
        inputs.phoneDenied = true
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [])
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 1), .node)
        inputs.allowed = false
        XCTAssertEqual(Policy.unmet(inputs, nowMs: now), [.allowed])
        XCTAssertEqual(policy.decide(inputs, nowMs: now + 2), .phone, "A still applies with the phone denied")
        var stale = eligible()
        stale.phoneDenied = true
        stale.nodeFix = nodeFix(ageMs: Policy.freshFixMs + 1)
        XCTAssertEqual(Policy.unmet(stale, nowMs: now), [.freshFix])
    }

    func testRule12AFixFromTheOtherSourceIsAging() {
        let radio = nodeFix()
        XCTAssertEqual(Policy.fixState(of: radio, source: .node, nowMs: now), .live)
        XCTAssertEqual(Policy.fixState(of: radio, source: .phone, nowMs: now), .aging)
        let phone = LocationFix(lat: 1, lng: 2, fixTimeMs: now, source: .phone)
        XCTAssertEqual(Policy.fixState(of: phone, source: .node, nowMs: now), .aging)
        XCTAssertEqual(Policy.fixState(of: phone, source: .phone, nowMs: now), .live)
    }

    func testRule15OlderThanFifteenMinutesIsLastSeenWhateverTheSource() {
        XCTAssertEqual(Policy.lastSeenAfterMs, 15 * 60_000)
        let phone = LocationFix(lat: 1, lng: 2, fixTimeMs: now, source: .phone)
        XCTAssertEqual(Policy.fixState(of: phone, source: .phone, nowMs: now + Policy.lastSeenAfterMs), .live)
        XCTAssertEqual(Policy.fixState(of: phone, source: .phone, nowMs: now + Policy.lastSeenAfterMs + 1), .lastSeen)
        XCTAssertEqual(Policy.fixState(of: phone, source: .node, nowMs: now + Policy.lastSeenAfterMs + 1), .lastSeen)
    }

    // RV-5: a fix without a time has an unknown age, not "last seen 1970".
    func testRule15AFixWithoutATimeIsNeverLastSeen() {
        let phone = LocationFix(lat: 1, lng: 2, fixTimeMs: 0, source: .phone)
        XCTAssertEqual(Policy.fixState(of: phone, source: .phone, nowMs: now), .live)
        XCTAssertEqual(Policy.fixState(of: phone, source: .node, nowMs: now), .aging)
    }

    func testRule11RecheckIntervalIsFifteenSeconds() {
        XCTAssertEqual(Policy.recheckIntervalMs, 15_000)
    }
}
