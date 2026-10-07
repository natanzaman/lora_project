import Foundation
import MeshProto
import SwiftProtobuf
import XCTest
@testable import MeshKit

/// Checks `spec/vectors/node_config.json` as spec section 10 describes: plans,
/// input errors, diffs (with a readback) and the two SOS operations.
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
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for c in cases {
            let name = try Self.string(c, "name")
            let plan = try NodeConfigPlan(crewKey: try Self.key(c), options: try Self.options(c))
            try Self.compare(plan.steps, try Self.array(c, "steps"), plan: plan, case: name)
        }
    }

    func testPlanErrors() throws {
        let cases = try Self.objects(try loadDoc(), "plan_errors")
        XCTAssertGreaterThanOrEqual(cases.count, 29)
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
        XCTAssertGreaterThanOrEqual(cases.count, 54)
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
            try Self.compare(diff.writes, try Self.array(c, "writes"), plan: plan, case: name)
            XCTAssertEqual(diff.differs.isEmpty, diff.writes.isEmpty, name)

            let after = diff.writes.reduce(state) { $1.applied(to: $0) }
            XCTAssertEqual(plan.diff(against: after), NodeConfigPlan.Diff(differs: [], writes: []), "\(name) readback")
        }
    }

    func testSOSOperations() throws {
        guard case .object(let sos)? = try loadDoc()["sos"] else { throw Failure("sos") }
        let plan = try NodeConfigPlan(crewKey: CrewKey(bytes: Data(count: 32)))
        try Self.compare([.setChannel(NodeConfigSOS.add)], [sos["add"] ?? .null], plan: plan, case: "sos add")
        try Self.compare([.disableChannel(1)], [sos["remove"] ?? .null], plan: plan, case: "sos remove")
    }

    // MARK: Operations

    static func compare(_ steps: [NodeConfigStep], _ expected: [J], plan: NodeConfigPlan, case name: String) throws {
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
        case .writeSection(let w):
            var out: [String: J] = ["op": .string(w.section.operation), "fields": .null]
            if w.section != .owner { out["section"] = .string(w.section.rawValue) }
            return out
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

    static func options(_ c: [String: J]) throws -> NodeConfigOptions {
        guard case .object(let o)? = c["options"] else { throw Failure("options") }
        var options = NodeConfigOptions()
        if let pin = o["ble_pin"] {
            guard case .int(let v) = pin else { throw Failure("ble_pin") }
            options.blePin = Int(v)
        }
        if case .string(let s)? = o["owner_long_name"] { options.ownerLongName = s }
        if case .string(let s)? = o["owner_short_name"] { options.ownerShortName = s }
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
