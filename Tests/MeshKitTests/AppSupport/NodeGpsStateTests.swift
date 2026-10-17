import Foundation
import MeshProto
import XCTest
@testable import MeshKit

final class NodeGpsStateTests: XCTestCase {
    private let now: Int64 = 1_700_000_000_000
    private let own: UInt32 = 0xA1

    private func fix(
        fixTimeMs: Int64 = 0, receivedAtMs: Int64 = 0, sats: UInt32? = nil, gpsTimestampMs: Int64? = nil,
        sendTimeOnly: Bool = false
    ) -> NodePosition {
        // By default the node says when the GPS solution was taken, as `fixTimeMs`.
        let gpsTimestampMs = gpsTimestampMs ?? (sendTimeOnly || fixTimeMs == 0 ? nil : fixTimeMs)
        return NodePosition(
            nodeNum: own, lat: 37.1, lng: -122.2, fixTimeMs: fixTimeMs, receivedAtMs: receivedAtMs,
            satsInView: sats, gpsTimestampMs: gpsTimestampMs)
    }

    private func state(_ raw: Int?, _ position: NodePosition?, unsettled: Bool = false) -> NodeGpsState {
        NodeGpsState.make(rawGpsMode: raw, ownPosition: position, nowMs: now, nodeUnsettled: unsettled)
    }

    // MARK: Derivation

    func testNilModeIsUnknownWhateverThePosition() {
        XCTAssertEqual(state(nil, nil), .unknown)
        XCTAssertEqual(state(nil, fix(fixTimeMs: now)), .unknown)
    }

    func testUnrecognisedRawValueIsUnknown() {
        XCTAssertEqual(state(7, nil), .unknown)
        XCTAssertEqual(state(7, fix(fixTimeMs: now)), .unknown)
        XCTAssertEqual(state(-1, nil), .unknown)
    }

    func testNotPresent() {
        XCTAssertEqual(state(Int(Config.PositionConfig.GpsMode.notPresent.rawValue), nil), .notPresent)
        XCTAssertEqual(state(2, fix(fixTimeMs: now)), .notPresent)
    }

    func testDisabledIsOffEvenWithAPosition() {
        XCTAssertEqual(state(0, nil), .off)
        XCTAssertEqual(state(0, fix(fixTimeMs: now - 1_000, sats: 6)), .off)
    }

    func testEnabledWithoutPositionIsNoFix() {
        XCTAssertEqual(state(1, nil), .onNoFix)
    }

    func testAZeroZeroPositionIsNoFix() {
        // The session never builds a NodePosition from 0/0: the init returns nil.
        var zero = Position()
        zero.latitudeI = 0
        zero.longitudeI = 0
        let position = NodePosition(nodeNum: own, position: zero, receivedAtMs: now, origin: .packet)
        XCTAssertNil(position)
        XCTAssertEqual(state(1, position), .onNoFix)
    }

    func testEnabledWithPositionCarriesSatsAndAge() {
        XCTAssertEqual(
            state(1, fix(fixTimeMs: now - 120_000, sats: 7)), .onFix(sats: 7, fixAgeMs: 120_000))
        XCTAssertEqual(state(1, fix(fixTimeMs: now - 5_000)), .onFix(sats: nil, fixAgeMs: 5_000))
    }

    func testReceivedTimeIsNeverUsedAsAnAge() {
        // receivedAtMs is reset at each handshake: "just now" would be a lie.
        let st = state(1, fix(fixTimeMs: 0, receivedAtMs: now))
        XCTAssertEqual(st, .onFix(sats: nil, fixAgeMs: nil))
        XCTAssertEqual(st.crewCardLine, "GPS on, fix")
        XCTAssertFalse(st.crewCardLine?.contains("ago") ?? true)
    }

    func testTheGpsTimestampBeatsTheSendTime() {
        let st = state(1, fix(fixTimeMs: now, gpsTimestampMs: now - 7_200_000))
        XCTAssertEqual(st, .onFix(sats: nil, fixAgeMs: 7_200_000))
        XCTAssertEqual(st.crewCardLine, "GPS on, last fix 2 h ago")
    }

    func testOnlyASendTimeSaysPositionSent() {
        let st = state(1, fix(fixTimeMs: now - 300_000, sendTimeOnly: true))
        XCTAssertEqual(st, .onFix(sats: nil, fixAgeMs: 300_000, ageIsSendTime: true))
        XCTAssertEqual(st.crewCardLine, "GPS on, position sent 5 min ago")
        XCTAssertEqual(st.mapLine, "Node GPS: position sent 5 min ago")
        let old = state(1, fix(fixTimeMs: now - 7_200_000, sendTimeOnly: true))
        XCTAssertEqual(old.crewCardLine, "GPS on, last position sent 2 h ago")
        XCTAssertTrue(old.isOldFix)
    }

    func testNodePositionSetsTheGpsTimestampFromThePacket() {
        var p = Position()
        p.latitudeI = 100
        p.longitudeI = 100
        p.time = 1_000
        XCTAssertNil(NodePosition(nodeNum: own, position: p, receivedAtMs: 1, origin: .packet)?.gpsTimestampMs)
        p.timestamp = 500
        XCTAssertEqual(NodePosition(nodeNum: own, position: p, receivedAtMs: 1, origin: .packet)?.gpsTimestampMs, 500_000)
    }

    func testAnUnsettledNodeIsUnknown() {
        XCTAssertEqual(state(0, nil, unsettled: true), .unknown)
        XCTAssertEqual(state(1, fix(fixTimeMs: now), unsettled: true), .unknown)
        XCTAssertEqual(state(0, nil, unsettled: false), .off)
    }

    func testFixAgeIsNilWhenBothTimesAreZero() {
        XCTAssertEqual(state(1, fix(fixTimeMs: 0, receivedAtMs: 0)), .onFix(sats: nil, fixAgeMs: nil))
    }

    func testAFutureFixTimeClampsToZero() {
        XCTAssertEqual(state(1, fix(fixTimeMs: now + 90_000)), .onFix(sats: nil, fixAgeMs: 0))
    }

    func testOldFixBoundaryIsOneHour() {
        let fresh = state(1, fix(fixTimeMs: now - 3_599_999))
        let old = state(1, fix(fixTimeMs: now - 3_600_000))
        XCTAssertFalse(fresh.isOldFix)
        XCTAssertTrue(old.isOldFix)
        XCTAssertEqual(NodeGpsState.oldFixAfterMs, 3_600_000)
        // Both are still a fix.
        XCTAssertEqual(old, .onFix(sats: nil, fixAgeMs: 3_600_000))
        XCTAssertFalse(NodeGpsState.onFix(sats: 5, fixAgeMs: nil).isOldFix)
        XCTAssertFalse(NodeGpsState.onNoFix.isOldFix)
    }

    // MARK: Text

    func testCrewCardLines() {
        XCTAssertNil(NodeGpsState.unknown.crewCardLine)
        XCTAssertEqual(NodeGpsState.notPresent.crewCardLine, "This node has no GPS")
        XCTAssertEqual(NodeGpsState.off.crewCardLine, "GPS is off")
        XCTAssertEqual(
            NodeGpsState.onNoFix.crewCardLine, "GPS on, no fix yet (needs open sky, can take several minutes)")
        XCTAssertEqual(
            NodeGpsState.onFix(sats: 7, fixAgeMs: 120_000).crewCardLine, "GPS on, fix 2 min ago, 7 satellites")
        XCTAssertEqual(
            NodeGpsState.onFix(sats: 1, fixAgeMs: 120_000).crewCardLine, "GPS on, fix 2 min ago, 1 satellite")
        XCTAssertEqual(NodeGpsState.onFix(sats: nil, fixAgeMs: 120_000).crewCardLine, "GPS on, fix 2 min ago")
        XCTAssertEqual(NodeGpsState.onFix(sats: 7, fixAgeMs: nil).crewCardLine, "GPS on, fix, 7 satellites")
        XCTAssertEqual(NodeGpsState.onFix(sats: nil, fixAgeMs: nil).crewCardLine, "GPS on, fix")
        XCTAssertEqual(
            NodeGpsState.onFix(sats: 9, fixAgeMs: 7_500_000).crewCardLine, "GPS on, last fix 2 h ago")
        XCTAssertEqual(
            NodeGpsState.onFix(sats: nil, fixAgeMs: 3_599_999).crewCardLine, "GPS on, fix 59 min ago")
        XCTAssertEqual(
            NodeGpsState.onFix(sats: nil, fixAgeMs: 3_600_000).crewCardLine, "GPS on, last fix 1 h ago")
    }

    func testMapLines() {
        XCTAssertNil(NodeGpsState.unknown.mapLine)
        XCTAssertNil(NodeGpsState.notPresent.mapLine)
        XCTAssertEqual(NodeGpsState.off.mapLine, "Node GPS is off. Tap to fix.")
        XCTAssertEqual(NodeGpsState.onNoFix.mapLine, "Node GPS: no fix yet")
        XCTAssertEqual(NodeGpsState.onFix(sats: 7, fixAgeMs: 120_000).mapLine, "Node GPS: fix 2 min ago")
        XCTAssertEqual(NodeGpsState.onFix(sats: nil, fixAgeMs: nil).mapLine, "Node GPS: fix")
        XCTAssertEqual(NodeGpsState.onFix(sats: 7, fixAgeMs: 7_500_000).mapLine, "Node GPS: last fix 2 h ago")
    }

    func testStatusValues() {
        XCTAssertEqual(NodeGpsState.unknown.statusValue, "unknown")
        XCTAssertEqual(NodeGpsState.notPresent.statusValue, "no GPS")
        XCTAssertEqual(NodeGpsState.off.statusValue, "off")
        XCTAssertEqual(NodeGpsState.onNoFix.statusValue, "on, no fix yet")
        XCTAssertEqual(
            NodeGpsState.onFix(sats: 7, fixAgeMs: 120_000).statusValue, "on, fix 2 min ago, 7 satellites")
        XCTAssertEqual(NodeGpsState.onFix(sats: nil, fixAgeMs: nil).statusValue, "on, fix")
        XCTAssertEqual(NodeGpsState.onFix(sats: 7, fixAgeMs: 7_500_000).statusValue, "on, last fix 2 h ago")
    }

    func testOnlyOffIsAWarning() {
        XCTAssertTrue(NodeGpsState.off.isWarning)
        for other: NodeGpsState in [.unknown, .notPresent, .onNoFix, .onFix(sats: 3, fixAgeMs: 4_000_000)] {
            XCTAssertFalse(other.isWarning, "\(other)")
        }
    }

    func testSharingNoteFollowsTheBroadcastValue() {
        XCTAssertEqual(
            NodeGpsState.sharingNote(),
            "Your node shares its position about every 2 min, or sooner after moving 25 m, so the crew may not see you move at once.")
        XCTAssertEqual(AirtimePolicy().normalPositionBroadcastSecs, 120)
        XCTAssertTrue(NodeGpsState.sharingNote(broadcastSecs: 120).contains("about every 2 min,"))
        XCTAssertTrue(NodeGpsState.sharingNote(broadcastSecs: 90).contains("about every 90 s,"))
        XCTAssertTrue(NodeGpsState.sharingNote(broadcastSecs: 600, smartDistanceM: 40).contains("moving 40 m"))
    }

    func testSharingNoteForANodeStillAtTheOldInterval() {
        let note = NodeGpsState.sharingNote(broadcastSecs: 600)
        XCTAssertTrue(note.contains("about every 10 min,"))
        XCTAssertTrue(note.hasSuffix("\nCheck node to update it."))
        XCTAssertFalse(NodeGpsState.sharingNote(broadcastSecs: 120).contains("Check node"))
        XCTAssertFalse(NodeGpsState.sharingNote().contains("Check node"))
    }

    // MARK: Fix GPS gate

    private func gate(
        _ state: NodeGpsState = .off, link: Bool = true, crew: Bool = true, pin: Bool = true,
        marked: Bool = false, busy: Bool = false, match: Bool? = true, rereading: Bool = false
    ) -> (visible: Bool, enabled: Bool, caption: String?) {
        FixGpsGate.evaluate(
            state: state, linkReady: link, crewPresent: crew, crewMatch: match, pinSaved: pin,
            nodeMarked: marked, busy: busy, rereading: rereading)
    }

    func testGateIsHiddenUnlessTheGpsIsOff() {
        for other: NodeGpsState in [.unknown, .notPresent, .onNoFix, .onFix(sats: nil, fixAgeMs: nil)] {
            let g = gate(other)
            XCTAssertFalse(g.visible, "\(other)")
            XCTAssertFalse(g.enabled)
            XCTAssertNil(g.caption)
        }
        XCTAssertTrue(gate().visible)
    }

    func testGateEnabledWhenEverythingHolds() {
        let g = gate()
        XCTAssertTrue(g.enabled)
        XCTAssertNil(g.caption)
    }

    func testGateIsDisabledForAnotherCrewsNodeOrAnUnknownMatch() {
        for match in [false, nil] as [Bool?] {
            let g = gate(match: match)
            XCTAssertTrue(g.visible)
            XCTAssertFalse(g.enabled)
            XCTAssertEqual(g.caption, "Set up this node for your crew first.")
        }
    }

    func testGateCaptionsAndTheirOrder() {
        XCTAssertEqual(gate(crew: false).caption, "Create or join a crew first.")
        XCTAssertEqual(gate(link: false).caption, "Connect to the node first.")
        XCTAssertEqual(gate(pin: false).caption, RestartButtonGate.savePinCaption)
        XCTAssertEqual(gate(marked: true).caption, "Restart the node first (card above).")
        let busy = gate(busy: true)
        XCTAssertTrue(busy.visible)
        XCTAssertFalse(busy.enabled)
        XCTAssertNil(busy.caption)
        for g in [gate(crew: false), gate(link: false), gate(pin: false), gate(marked: true)] {
            XCTAssertFalse(g.enabled)
        }
        // First match wins.
        XCTAssertEqual(gate(link: false, crew: false, pin: false, marked: true, busy: true).caption,
                       FixGpsGate.noCrewCaption)
        XCTAssertEqual(gate(link: false, pin: false, marked: true, busy: true).caption,
                       FixGpsGate.notConnectedCaption)
        XCTAssertEqual(gate(pin: false, marked: true, busy: true).caption, RestartButtonGate.savePinCaption)
        XCTAssertEqual(gate(marked: true, busy: true).caption, FixGpsGate.markedCaption)
    }

    // MARK: Check node re-reads the config (N42)

    func testRereadingKeepsThePreviousStateWhileTheSessionReportsNoMode() {
        for previous: NodeGpsState in [.off, .onNoFix, .onFix(sats: 5, fixAgeMs: 1_000)] {
            XCTAssertEqual(
                NodeGpsState.make(rawGpsMode: nil, ownPosition: nil, nowMs: now, previous: previous, rereading: true),
                previous)
        }
    }

    func testRereadingWithNothingPreviousOrAnUnsettledNodeIsUnknown() {
        XCTAssertEqual(
            NodeGpsState.make(rawGpsMode: nil, ownPosition: nil, nowMs: now, previous: nil, rereading: true), .unknown)
        XCTAssertEqual(
            NodeGpsState.make(
                rawGpsMode: nil, ownPosition: nil, nowMs: now, nodeUnsettled: true, previous: .off, rereading: true),
            .unknown)
        XCTAssertEqual(
            NodeGpsState.make(
                rawGpsMode: 0, ownPosition: nil, nowMs: now, nodeUnsettled: true, previous: .off, rereading: true),
            .unknown)
    }

    func testNotRereadingAndNoModeIsUnknownEvenWithAPreviousState() {
        XCTAssertEqual(
            NodeGpsState.make(rawGpsMode: nil, ownPosition: nil, nowMs: now, previous: .off, rereading: false), .unknown)
        XCTAssertEqual(NodeGpsState.make(rawGpsMode: nil, ownPosition: nil, nowMs: now, previous: .off), .unknown)
    }

    func testRereadingUsesAFreshModeWhenTheSessionHasOne() {
        XCTAssertEqual(
            NodeGpsState.make(rawGpsMode: 1, ownPosition: nil, nowMs: now, previous: .off, rereading: true), .onNoFix)
    }

    func testBroadcastSecsHeldOnlyWhileRereadingASettledNode() {
        XCTAssertEqual(NodeGpsState.broadcastSecs(raw: nil, previous: 120, rereading: true, nodeUnsettled: false), 120)
        XCTAssertNil(NodeGpsState.broadcastSecs(raw: nil, previous: 120, rereading: false, nodeUnsettled: false))
        XCTAssertNil(NodeGpsState.broadcastSecs(raw: nil, previous: 120, rereading: true, nodeUnsettled: true))
        XCTAssertNil(NodeGpsState.broadcastSecs(raw: 90, previous: 120, rereading: true, nodeUnsettled: true))
        XCTAssertEqual(NodeGpsState.broadcastSecs(raw: 90, previous: 120, rereading: true, nodeUnsettled: false), 90)
        XCTAssertNil(NodeGpsState.broadcastSecs(raw: nil, previous: nil, rereading: true, nodeUnsettled: false))
    }

    func testGateWhileRereadingStaysVisibleDisabledWithoutALinkCaption() {
        let g = gate(link: false, busy: true, match: nil, rereading: true)
        XCTAssertTrue(g.visible)
        XCTAssertFalse(g.enabled)
        XCTAssertNil(g.caption)
        // Without the flag the same inputs say "Connect to the node first."
        XCTAssertEqual(gate(link: false, busy: true, match: nil).caption, FixGpsGate.notConnectedCaption)
        // The other captions still win.
        XCTAssertEqual(gate(crew: false, rereading: true).caption, FixGpsGate.noCrewCaption)
        XCTAssertEqual(gate(pin: false, rereading: true).caption, RestartButtonGate.savePinCaption)
        XCTAssertEqual(gate(marked: true, rereading: true).caption, FixGpsGate.markedCaption)
    }
}
