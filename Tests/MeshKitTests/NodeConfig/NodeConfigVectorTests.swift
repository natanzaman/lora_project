import Foundation
import MeshProto
import SwiftProtobuf
import XCTest
@testable import MeshKit

/// Checks `spec/vectors/node_config.json` as spec section 10 describes: plans,
/// input errors, diffs (with a readback), the connect cleanup, the transaction abort
/// and the two SOS operations. `connect` and `transaction_abort` run twice: on the
/// pure plan, and through `NodeConfigExecutor` against `MockFirmware`.
final class NodeConfigVectorTests: XCTestCase {
    typealias J = VectorJSON
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    private func loadDoc() throws -> [String: J] {
        let url = VectorTests.vectorDirectory.appendingPathComponent("node_config.json")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("vectors not generated yet") }
        guard case .object(let doc) = try JSONDecoder().decode(J.self, from: Data(contentsOf: url)) else {
            throw Failure("top level is not an object")
        }
        guard case .int(1)? = doc["format"] else { throw Failure("format != 1") }
        guard case .string("crew-only")? = doc["layout"] else { throw Failure("layout") }
        return doc
    }

    func testPlans() throws {
        let cases = try Self.objects(try loadDoc(), "plan")
        XCTAssertGreaterThanOrEqual(cases.count, 23)
        for c in cases {
            let name = try Self.string(c, "name")
            let plan = try NodeConfigPlan(crewKey: try Self.key(c), options: try Self.options(c))
            try Self.compare(plan.steps, try Self.array(c, "steps"), case: name)
        }
    }

    func testPlanErrors() throws {
        let cases = try Self.objects(try loadDoc(), "plan_errors")
        XCTAssertGreaterThanOrEqual(cases.count, 44)
        for c in cases {
            let name = try Self.string(c, "name")
            let expected = try Self.string(c, "expect_error")
            do {
                _ = try NodeConfigPlan(crewKey: try Self.key(c), options: try Self.options(c))
                XCTFail("\(name): built a plan, expected \(expected)")
            } catch let error as NodeConfigError {
                XCTAssertEqual("\(error)", expected, name)
            }
        }
    }

    func testDiffsAndReadback() throws {
        let cases = try Self.objects(try loadDoc(), "diff")
        XCTAssertGreaterThanOrEqual(cases.count, 60)
        for c in cases {
            let name = try Self.string(c, "name")
            let plan = try NodeConfigPlan(crewKey: try Self.key(c), options: try Self.options(c))
            guard case .object(let node)? = c["node"] else { throw Failure("\(name): node") }
            let state = try Self.state(node, case: name)
            let diff = plan.diff(against: state)
            let differs = try Self.array(c, "differs").map { item -> String in
                guard case .string(let s) = item else { throw Failure("\(name): differs entry") }
                return s
            }
            XCTAssertEqual(diff.differs, differs, name)
            try Self.compare(diff.writes, try Self.array(c, "writes"), case: name)
            XCTAssertEqual(diff.differs.isEmpty, diff.writes.isEmpty, name)

            let after = diff.writes.reduce(state) { $1.applied(to: $0) }
            XCTAssertEqual(plan.diff(against: after), NodeConfigPlan.Diff(differs: [], writes: []), "\(name) readback")
        }
    }

    func testConnect() throws {
        let cases = try Self.objects(try loadDoc(), "connect")
        XCTAssertGreaterThanOrEqual(cases.count, 27)
        for c in cases {
            let name = try Self.string(c, "name")
            let key = try Self.key(c)
            let state = try Self.state(try Self.object(c, "node"), case: name)
            let match = try Self.bool(c, "crew_match")
            XCTAssertEqual(state.matchesCrew(key), match, name)
            let writes = state.connectRemovals(crewKey: key)
            XCTAssertEqual(writes != nil, match, name)
            try Self.compare(writes ?? [], try Self.array(c, "writes"), case: name)
        }
    }

    /// Spec 13.5: the send gate, then the direct-packet rule, on the pure function.
    func testSendGate() throws {
        let cases = try Self.objects(try loadDoc(), "send_gate")
        XCTAssertGreaterThanOrEqual(cases.count, 100)
        // Draft 6 (N16): an envelope on channel 1 of a crew node is a crew-channel refusal.
        let ch1 = try XCTUnwrap(cases.first { (try? Self.string($0, "name")) == "crew_node__envelope_broadcast_ch1" })
        XCTAssertTrue(Self.same(ch1["refusal"] ?? .null, .string("notCrewChannel")), "the vectors predate spec Draft 6")
        var restarting = 0
        for c in cases {
            let name = try Self.string(c, "name")
            let (state, packet, expected) = try Self.sendGateCase(c)
            if packet.nodeRestarting { restarting += 1 }
            let refusal = state.sendRefusal(
                gate: ResolvedSendGate(try Self.gateIdentity(c)), portNum: packet.portNum, target: packet.target,
                channel: packet.channel, nodeRestarting: packet.nodeRestarting)
            XCTAssertEqual(refusal.map { "\($0)" }, expected, name)
            // A client with no key is not gated: only the direct-packet rule (and a restarting node) can refuse.
            let ungated = state.sendRefusal(
                gate: .none, portNum: packet.portNum, target: packet.target, channel: packet.channel,
                nodeRestarting: packet.nodeRestarting)
            let direct = packet.target == .other && state.mayHaveExtraChannels
            XCTAssertEqual(
                ungated.map { "\($0)" }, direct ? "extraChannelEnabled" : packet.nodeRestarting ? "nodeRestarting" : nil, name)
        }
        XCTAssertGreaterThan(restarting, 0, "the vectors predate spec Draft 7 (node_restarting)")
        XCTAssertGreaterThan(cases.filter { $0["crew_key"].map { Self.same($0, .null) } ?? false }.count, 0,
                             "the vectors predate spec Draft 10 (crew_key null)")
    }

    /// The same cases through a real `Session` over `MockNode`: a refused packet never
    /// reaches the transport, an allowed one does. Cases with a missing slot are skipped
    /// (the firmware model always serves all 8).
    func testSendGateThroughTheSession() async throws {
        let cases = try Self.objects(try loadDoc(), "send_gate")
        var run = 0
        for c in cases {
            let name = try Self.string(c, "name")
            let (state, packet, expected) = try Self.sendGateCase(c)
            guard state.missingChannels.isEmpty else { continue }
            run += 1
            let rig = await SessionRig.make()
            rig.node.emulatesAdmin = true
            rig.node.firmware = MockFirmware(state: state)
            await rig.session.requireGate(try Self.gateIdentity(c))
            await rig.startAndWaitReady()
            if packet.nodeRestarting { await rig.session.holdSends(node: Fixtures.ownNodeNum) }
            let to: UInt32
            switch packet.target {
            case .broadcast: to = MeshKit.broadcastNode
            case .own: to = Fixtures.ownNodeNum
            case .other: to = Fixtures.friendNodeNum
            }
            let error = await sessionThrownError {
                try await rig.session.send(OutgoingPacket(
                    portNum: packet.portNum, payload: Data(), to: to, channel: packet.channel, wantAck: false))
            }
            XCTAssertEqual(error.map { "\($0)" }, expected, name)
            XCTAssertEqual(rig.node.packetsReceived.count, expected == nil ? 1 : 0, "\(name): what reached the node")
            await rig.stop()
        }
        XCTAssertGreaterThanOrEqual(run, 56)
    }

    private static func sendGateCase(
        _ c: [String: J]
    ) throws -> (NodeConfigState, (portNum: Int, target: SendGateTarget, channel: UInt32, nodeRestarting: Bool), String?) {
        let name = try string(c, "name")
        let state = try Self.state(try object(c, "node"), case: name)
        let p = try object(c, "packet")
        let target: SendGateTarget
        switch try string(p, "to") {
        case "broadcast": target = .broadcast
        case "own": target = .own
        case "other": target = .other
        case let other: throw Failure("\(name): to \(other)")
        }
        let expected: String?
        switch c["refusal"] {
        case .null?: expected = nil
        case .string(let s)?: expected = s
        default: throw Failure("\(name): refusal")
        }
        let restarting: Bool
        switch c["node_restarting"] {
        case nil: restarting = false
        case .bool(let value)?: restarting = value
        default: throw Failure("\(name): node_restarting")
        }
        return (state, (try int(p, "portnum"), target, UInt32(try int(p, "channel")), restarting), expected)
    }

    func testConnectThroughTheExecutor() async throws {
        let cases = try Self.objects(try loadDoc(), "connect")
        for c in cases {
            let name = try Self.string(c, "name")
            let key = try Self.key(c)
            let state = try Self.state(try Self.object(c, "node"), case: name)
            let rig = await SessionRig.make()
            rig.node.emulatesAdmin = true
            rig.node.firmware = MockFirmware(state: state)
            await rig.startAndWaitReady()
            let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
            let result: Result<NodeConfigReport, Error>
            do {
                result = .success(try await nodeConfigDriving(rig) { try await executor.removeExtraChannels(crewKey: key) })
            } catch {
                result = .failure(error)
            }
            if try Self.bool(c, "crew_match") {
                let report = try result.get()
                XCTAssertEqual(report.remaining, [], name)
                XCTAssertEqual(report.written.count, try Self.array(c, "writes").count, name)
            } else {
                XCTAssertThrowsError(try result.get(), name) { XCTAssertEqual($0 as? NodeConfigError, .notConfiguredForCrew, name) }
            }
            try Self.compareAdmin(rig.node.adminReceived, try Self.array(c, "writes"), case: name)
            await rig.stop()
        }
    }

    func testTransactionAbort() throws {
        let cases = try Self.objects(try loadDoc(), "transaction_abort")
        XCTAssertGreaterThanOrEqual(cases.count, 21)
        var unknown = 0
        for c in cases {
            let name = try Self.string(c, "name")
            let plan = try NodeConfigPlan(crewKey: try Self.key(c), options: try Self.options(c))
            let diff = plan.diff(against: try Self.state(try Self.object(c, "node"), case: name))
            let failAt = try Self.int(c, "fail_at")
            XCTAssertLessThan(failAt, diff.writes.count, name)
            try Self.compare(diff.sent(failingAt: failAt), try Self.array(c, "sent"), case: name)
            if try Self.isUnknownOutcome(c) {
                unknown += 1
                XCTAssertEqual(diff.writes[failAt], .commitEditSettings, "\(name): only the commit can be unknown")
            }
        }
        XCTAssertGreaterThan(unknown, 0, "the vectors predate spec Draft 7 (outcome unknown)")
    }

    /// `"outcome":"unknown"` (the only value) on a `transaction_abort` case: the commit was handed over
    /// and no answer came in time (spec 10).
    private static func isUnknownOutcome(_ c: [String: J]) throws -> Bool {
        switch c["outcome"] {
        case nil: return false
        case .string("unknown")?: return true
        default: throw Failure("outcome")
        }
    }

    /// Spec 13.4 "The commit": the verdict from the answer and the link loss, on the pure function.
    func testCommitOutcome() throws {
        let cases = try Self.objects(try loadDoc(), "commit_outcome")
        XCTAssertGreaterThanOrEqual(cases.count, 30)
        var seen = Set<String>()
        for c in cases {
            let name = try Self.string(c, "name")
            var answer: (atMs: Int64, res: Int32)?
            switch c["answer"] {
            case .null?: answer = nil
            case .object(let a)?: answer = (Int64(try Self.int(a, "at_ms")), Int32(try Self.int(a, "res")))
            default: throw Failure("\(name): answer")
            }
            let lost: Int64?
            switch c["link_lost_at_ms"] {
            case .null?: lost = nil
            case .int(let v)?: lost = v
            default: throw Failure("\(name): link_lost_at_ms")
            }
            let expected = try Self.string(c, "outcome")
            seen.insert(expected)
            XCTAssertEqual(NodeConfigExecutor.commitOutcome(answer: answer, linkLostAtMs: lost).rawValue, expected, name)
        }
        XCTAssertEqual(seen, ["delivered", "failed", "unknown"])
    }

    /// The executor sends exactly `sent`, never commits a partial transaction, and the
    /// discard reboot leaves the node as it was before `begin_edit_settings`.
    func testTransactionAbortThroughTheExecutor() async throws {
        let cases = try Self.objects(try loadDoc(), "transaction_abort")
        for c in cases {
            let name = try Self.string(c, "name")
            let key = try Self.key(c)
            let options = try Self.options(c)
            let state = try Self.state(try Self.object(c, "node"), case: name)
            let failAt = try Self.int(c, "fail_at")
            let failed = try NodeConfigPlan(crewKey: key, options: options).diff(against: state).writes[failAt]

            let rig = await SessionRig.make()
            rig.node.emulatesAdmin = true
            // Restarts 2 s after the reboot, with the link dropping: that confirms it, so `sent`
            // ends with the first reboot (spec 10: repeats are behaviour, not vector content).
            rig.node.adminReboot = .dropLink
            rig.node.adminRebootDelayMs = 2000
            rig.node.firmware = MockFirmware(state: state)
            // An unknown commit: handed over, no answer (the node never got it).
            let unknown = try Self.isUnknownOutcome(c)
            let faults = MockAdminFaults(node: rig.node, failAt: failAt, fault: unknown ? .silent : .reject(3))
            faults.install(on: rig.transport)
            await rig.startAndWaitReady()
            let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
            var report: NodeConfigReport?
            let error = await sessionThrownError {
                report = try await nodeConfigDriving(rig) { try await executor.apply(crewKey: key, options: options) }
            }
            try Self.compareAdmin(faults.sent, try Self.array(c, "sent"), case: name)
            if unknown {
                // A confirmed reboot after an unknown commit: the readback decides, evidence is the restart.
                XCTAssertNil(error, name)
                XCTAssertEqual(report?.commitEvidence, .verifiedByRestart, name)
                XCTAssertEqual(rig.node.firmware, faults.firmwareBeforeBegin, "\(name): the transaction was not discarded")
            } else if failed.isChannelWrite {
                XCTAssertEqual(error as? NodeConfigError, .writeRejected(step: failed.label, code: 3), name)
            } else {
                XCTAssertEqual(
                    error as? NodeConfigError,
                    .transactionDiscarded(step: failed.label, reason: "refused by the node (3)", reboot: .confirmed), name)
                XCTAssertEqual(rig.node.firmware, faults.firmwareBeforeBegin, "\(name): the transaction was not discarded")
            }
            XCTAssertFalse(rig.node.adminReceived.contains { $0.commitEditSettings }, "\(name): committed")
            await rig.stop()
        }
    }

    /// Spec 13.6 step 1 (N18), the pure function and then `sendSOS` against a node serving the
    /// same channels: `ok` runs the SOS and removes its channel, anything else is refused before
    /// any write. The crew match does not change the result.
    func testSOSPrecondition() throws {
        let cases = try Self.objects(try loadDoc(), "sos_precondition")
        XCTAssertGreaterThanOrEqual(cases.count, 60)
        var oks = 0
        for c in cases {
            let name = try Self.string(c, "name")
            let state = try Self.state(try Self.object(c, "node"), case: name)
            XCTAssertTrue(state.missingChannels.isEmpty, "\(name): a precondition case lists all 8 slots")
            let expected = try Self.string(c, "precondition")
            XCTAssertTrue(["ok", "extraChannelsPresent"].contains(expected), name)
            oks += expected == "ok" ? 1 : 0
            XCTAssertEqual(NodeConfigSOS.preconditionHolds(state.channels) ? "ok" : "extraChannelsPresent", expected, name)
        }
        XCTAssertGreaterThan(oks, 0)
        XCTAssertLessThan(oks, cases.count)
    }

    func testSOSPreconditionThroughTheExecutor() async throws {
        let cases = try Self.objects(try loadDoc(), "sos_precondition")
        for c in cases {
            let name = try Self.string(c, "name")
            let state = try Self.state(try Self.object(c, "node"), case: name)
            let rig = await SessionRig.make()
            rig.node.emulatesAdmin = true
            rig.node.firmware = MockFirmware(state: state)
            await rig.startAndWaitReady()
            rig.node.resetObservations()
            let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
            let result: Result<NodeConfigSOSReport, Error>
            do {
                result = .success(try await nodeConfigDriving(rig) { try await executor.sendSOS("help") })
            } catch {
                result = .failure(error)
            }
            if try Self.string(c, "precondition") == "ok" {
                let report = try result.get()
                XCTAssertTrue(report.sent && report.channelRemoved && report.failures.isEmpty, "\(name): \(report)")
                XCTAssertEqual(rig.node.packetsReceived.count, 3, name)
            } else {
                XCTAssertThrowsError(try result.get(), name) { XCTAssertEqual($0 as? NodeConfigError, .extraChannelsPresent, name) }
                XCTAssertTrue(rig.node.packetsReceived.isEmpty, "\(name): written before the refusal")
            }
            await rig.stop()
        }
    }

    func testSOSOperations() throws {
        guard case .object(let sos)? = try loadDoc()["sos"] else { throw Failure("sos") }
        try Self.compare([.setChannel(NodeConfigSOS.add)], [sos["add"] ?? .null], case: "sos add")
        try Self.compare([.disableChannel(1)], [sos["remove"] ?? .null], case: "sos remove")
    }

    // MARK: Operations

    static func compare(_ steps: [NodeConfigStep], _ expected: [J], case name: String) throws {
        XCTAssertEqual(steps.count, expected.count, "\(name): number of operations")
        for (i, (step, exp)) in zip(steps, expected).enumerated() {
            let label = "\(name) op \(i)"
            guard case .object(let e) = exp else { throw Failure("\(label): not an object") }
            let actual = try opObject(step)
            XCTAssertEqual(Set(actual.keys), Set(e.keys), "\(label): keys")
            for (key, value) in actual where key != "fields" {
                XCTAssertTrue(same(value, e[key] ?? .null), "\(label).\(key): \(value) vs \(String(describing: e[key]))")
            }
            if case .writeSection(let w) = step {
                guard case .object(let fields)? = e["fields"] else { throw Failure("\(label): fields") }
                XCTAssertEqual(Set(fields.keys), Set(w.settings.map(\.field.fieldName)), "\(label): field names")
                XCTAssertEqual(try sectionState(w.section, fields), sectionState(w), "\(label): field values")
            }
        }
    }

    /// The planned fields applied to an empty state.
    static func sectionState(_ w: NodeConfigSectionWrite) -> NodeConfigState {
        var s = NodeConfigState()
        for setting in w.settings { setting.field.write(setting.value, into: &s) }
        return s
    }

    /// The vector's fields decoded (proto JSON accepts proto field names and enum names).
    static func sectionState(_ section: NodeConfigSection, _ fields: [String: J]) throws -> NodeConfigState {
        var s = NodeConfigState()
        let text = jsonText(.object(fields))
        switch section {
        case .device: s.device = try .init(jsonString: text)
        case .lora: s.lora = try .init(jsonString: text)
        case .position: s.position = try .init(jsonString: text)
        case .bluetooth: s.bluetooth = try .init(jsonString: text)
        case .telemetry: s.telemetry = try .init(jsonString: text)
        case .owner: s.owner = try .init(jsonString: text)
        }
        return s
    }

    /// The section 10 JSON form of one of our steps.
    static func opObject(_ step: NodeConfigStep) throws -> [String: J] {
        switch step {
        case .setChannel(let w):
            return [
                "op": .string("set_channel"), "index": .int(Int64(w.index)),
                "role": .string(SessionProtoNames.channelRole(w.role)), "name": .string(w.name),
                "psk": .string(w.psk.map { String(format: "%02x", $0) }.joined()),
                "position_precision": .int(Int64(w.positionPrecision)),
                "uplink_enabled": .bool(w.uplinkEnabled), "downlink_enabled": .bool(w.downlinkEnabled),
            ]
        case .disableChannel(let i):
            return ["op": .string("set_channel"), "index": .int(Int64(i)), "role": .string("DISABLED")]
        case .removeChannelsAbove(let i):
            return ["op": .string("remove_channels_above"), "index": .int(Int64(i))]
        case .beginEditSettings:
            return ["op": .string("begin_edit_settings")]
        case .commitEditSettings:
            return ["op": .string("commit_edit_settings")]
        case .reboot(let seconds):
            return ["op": .string("reboot"), "seconds": .int(Int64(seconds))]
        case .writeSection(let w):
            var out: [String: J] = ["op": .string(w.section.operation), "fields": .null]
            if w.section != .owner { out["section"] = .string(w.section.rawValue) }
            return out
        }
    }

    /// What the node was sent, against vector operations: the op, index or section,
    /// and every listed value (a full write also carries the node's other values).
    static func compareAdmin(_ sent: [AdminMessage], _ expected: [J], case name: String) throws {
        XCTAssertEqual(sent.count, expected.count, "\(name): number of writes \(nodeConfigAdminNames(sent))")
        for (i, (admin, exp)) in zip(sent, expected).enumerated() {
            let label = "\(name) write \(i)"
            guard case .object(let e) = exp, case .string(let op)? = e["op"] else { throw Failure("\(label): op") }
            switch (op, admin.payloadVariant) {
            case ("set_channel", .setChannel(let c)?):
                XCTAssertTrue(same(.int(Int64(c.index)), e["index"] ?? .null), "\(label): index")
                XCTAssertTrue(same(.string(SessionProtoNames.channelRole(c.role)), e["role"] ?? .null), "\(label): role")
                if e.count == 3 {
                    XCTAssertFalse(c.hasSettings, "\(label): a removal carries no settings")
                    continue
                }
                let s = c.settings
                XCTAssertTrue(same(.string(s.name), e["name"] ?? .null), "\(label): name")
                XCTAssertTrue(same(.string(s.psk.map { String(format: "%02x", $0) }.joined()), e["psk"] ?? .null), "\(label): psk")
                XCTAssertTrue(s.hasModuleSettings, "\(label): module_settings")
                XCTAssertTrue(same(.int(Int64(s.moduleSettings.positionPrecision)), e["position_precision"] ?? .null), label)
                XCTAssertTrue(same(.bool(s.uplinkEnabled), e["uplink_enabled"] ?? .null), "\(label): uplink")
                XCTAssertTrue(same(.bool(s.downlinkEnabled), e["downlink_enabled"] ?? .null), "\(label): downlink")
            case ("begin_edit_settings", .beginEditSettings(true)?), ("commit_edit_settings", .commitEditSettings(true)?):
                XCTAssertEqual(e.count, 1, label)
            case ("reboot", .rebootSeconds(let s)?):
                XCTAssertTrue(same(.int(Int64(s)), e["seconds"] ?? .null), "\(label): seconds")
            case ("set_config", .setConfig(let config)?):
                var actual = NodeConfigState()
                let section: NodeConfigSection
                switch config.payloadVariant {
                case .device(let v)?: section = .device; actual.device = v
                case .lora(let v)?: section = .lora; actual.lora = v
                case .position(let v)?: section = .position; actual.position = v
                case .bluetooth(let v)?: section = .bluetooth; actual.bluetooth = v
                default: XCTFail("\(label): config section"); continue
                }
                XCTAssertTrue(same(.string(section.rawValue), e["section"] ?? .null), "\(label): section")
                try compareFields(section, actual, e, label)
            case ("set_module_config", .setModuleConfig(let module)?):
                guard case .telemetry(let t)? = module.payloadVariant else { XCTFail("\(label): module"); continue }
                var actual = NodeConfigState()
                actual.telemetry = t
                XCTAssertTrue(same(.string("telemetry"), e["section"] ?? .null), "\(label): section")
                try compareFields(.telemetry, actual, e, label)
            case ("set_owner", .setOwner(let user)?):
                var actual = NodeConfigState()
                actual.owner = user
                try compareFields(.owner, actual, e, label)
            default:
                XCTFail("\(label): sent \(nodeConfigAdminNames([admin])), expected \(op)")
            }
        }
    }

    private static func compareFields(
        _ section: NodeConfigSection, _ actual: NodeConfigState, _ e: [String: J], _ label: String
    ) throws {
        guard case .object(let fields)? = e["fields"] else { throw Failure("\(label): fields") }
        let wanted = try sectionState(section, fields)
        for key in fields.keys {
            guard let field = NodeConfigField.allCases.first(where: { $0.section == section && $0.fieldName == key }) else {
                XCTFail("\(label): unplanned field \(key)")
                continue
            }
            XCTAssertEqual(field.read(actual), field.read(wanted), "\(label): \(field.rawValue)")
        }
    }

    static func same(_ a: J, _ b: J) -> Bool {
        switch (a, b) {
        case (.bool(let x), .bool(let y)): return x == y
        case (.int(let x), .int(let y)): return x == y
        case (.string(let x), .string(let y)): return Array(x.utf8) == Array(y.utf8)
        case (.null, .null): return true
        case (.array(let x), .array(let y)): return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        case (.object(let x), .object(let y)):
            return Set(x.keys) == Set(y.keys) && x.allSatisfy { same($0.value, y[$0.key] ?? .null) }
        default: return false
        }
    }

    // MARK: Inputs

    static func key(_ c: [String: J]) throws -> CrewKey {
        try CrewKey(bytes: hex(try string(c, "crew_key")))
    }

    /// The send gate's key: `crew_key` null is a client that holds crew keys but no personal key of its own.
    static func gateIdentity(_ c: [String: J]) throws -> SendGateIdentity {
        if case .null? = c["crew_key"] { return .crewKeysOnly }
        return .ownPersonal(try key(c))
    }

    static func options(_ c: [String: J]) throws -> NodeConfigOptions {
        guard case .object(let o)? = c["options"] else { throw Failure("options") }
        var options = NodeConfigOptions()
        if let pin = o["ble_pin"] {
            guard case .int(let v) = pin else { throw Failure("ble_pin") }
            options.blePin = Int(v)
        }
        if case .string(let s)? = o["owner_long_name"] { options.ownerLongName = s }
        if case .string(let s)? = o["owner_short_name"] { options.ownerShortName = s }
        if let keep = o["development_keep_node_pin"] {
            guard case .bool(true) = keep else { throw Failure("development_keep_node_pin is only ever true") }
            options.developmentKeepNodePin = true
        }
        let known: Set = ["ble_pin", "owner_long_name", "owner_short_name", "development_keep_node_pin"]
        guard Set(o.keys).isSubset(of: known) else { throw Failure("unknown option in \(o.keys.sorted())") }
        return options
    }

    /// Spec 10: absent keys, sections and channels take their protobuf defaults.
    static func state(_ node: [String: J], case name: String) throws -> NodeConfigState {
        var s = NodeConfigState()
        if case .array(let channels)? = node["channels"] {
            for item in channels {
                guard case .object(let c) = item, case .int(let index)? = c["index"] else {
                    throw Failure("\(name): channel")
                }
                var ch = Channel()
                ch.index = Int32(index)
                if case .string(let role)? = c["role"] {
                    ch.role = ["DISABLED": .disabled, "PRIMARY": .primary, "SECONDARY": .secondary][role] ?? .disabled
                }
                if case .string(let n)? = c["name"] { ch.settings.name = n }
                if case .string(let p)? = c["psk"] { ch.settings.psk = try hex(p) }
                if case .bool(true)? = c["has_module_settings"] {
                    ch.settings.moduleSettings = ModuleSettings()
                    if case .int(let p)? = c["position_precision"] { ch.settings.moduleSettings.positionPrecision = UInt32(p) }
                }
                if case .bool(let v)? = c["uplink_enabled"] { ch.settings.uplinkEnabled = v }
                if case .bool(let v)? = c["downlink_enabled"] { ch.settings.downlinkEnabled = v }
                s.channels[Int(index)] = ch
            }
        }
        var decode = JSONDecodingOptions()
        decode.ignoreUnknownFields = false
        if case .object(let config)? = node["config"] {
            if let d = config["device"] { s.device = try .init(jsonString: jsonText(d), options: decode) }
            if let d = config["lora"] { s.lora = try .init(jsonString: jsonText(d), options: decode) }
            if let d = config["position"] { s.position = try .init(jsonString: jsonText(d), options: decode) }
            if let d = config["bluetooth"] { s.bluetooth = try .init(jsonString: jsonText(d), options: decode) }
        }
        if case .object(let module)? = node["module_config"], let t = module["telemetry"] {
            s.telemetry = try .init(jsonString: jsonText(t), options: decode)
        }
        if case .object(let owner)? = node["owner"] {
            if case .string(let v)? = owner["long_name"] { s.owner.longName = v }
            if case .string(let v)? = owner["short_name"] { s.owner.shortName = v }
        }
        return s
    }

    static func jsonText(_ j: J) -> String {
        switch j {
        case .bool(let v): return v ? "true" : "false"
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        case .string(let v):
            let data = try! JSONEncoder().encode(v)
            return String(decoding: data, as: UTF8.self)
        case .array(let v): return "[" + v.map(jsonText).joined(separator: ",") + "]"
        case .object(let v):
            return "{" + v.map { jsonText(.string($0.key)) + ":" + jsonText($0.value) }.joined(separator: ",") + "}"
        case .null: return "null"
        }
    }

    // MARK: Accessors

    static func objects(_ o: [String: J], _ k: String) throws -> [[String: J]] {
        try array(o, k).map { item in
            guard case .object(let obj) = item else { throw Failure("\(k): entry is not an object") }
            return obj
        }
    }

    static func array(_ o: [String: J], _ k: String) throws -> [J] {
        guard case .array(let a)? = o[k] else { throw Failure("missing array \(k)") }
        return a
    }

    static func string(_ o: [String: J], _ k: String) throws -> String {
        guard case .string(let s)? = o[k] else { throw Failure("missing string \(k)") }
        return s
    }

    static func object(_ o: [String: J], _ k: String) throws -> [String: J] {
        guard case .object(let v)? = o[k] else { throw Failure("missing object \(k)") }
        return v
    }

    static func bool(_ o: [String: J], _ k: String) throws -> Bool {
        guard case .bool(let v)? = o[k] else { throw Failure("missing bool \(k)") }
        return v
    }

    static func int(_ o: [String: J], _ k: String) throws -> Int {
        guard case .int(let v)? = o[k] else { throw Failure("missing int \(k)") }
        return Int(v)
    }

    static func hex(_ s: String) throws -> Data {
        guard s.count % 2 == 0 else { throw Failure("odd hex") }
        var out = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { throw Failure("bad hex") }
            out.append(b)
            i = j
        }
        return out
    }
}
