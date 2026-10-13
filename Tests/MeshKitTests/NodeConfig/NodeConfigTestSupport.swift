import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Runs `body` while advancing the rig's manual clock in small steps (reconnect
/// backoff and timeouts sleep on it), until it finishes.
func nodeConfigDriving<T: Sendable>(
    _ rig: SessionRig, stepMs: Int64 = 250, maxSteps: Int = 2000, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let task = Task { try await body() }
    let done = NodeConfigDoneFlag()
    let driver = Task {
        for _ in 0..<maxSteps {
            if done.value { return }
            await rig.clock.advance(byMs: stepMs)
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }
    defer { driver.cancel() }
    let result = await task.result
    done.value = true
    return try result.get()
}

final class NodeConfigDoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); defer { lock.unlock() }; flag = newValue }
    }
}

extension MockFirmware {
    /// A node serving exactly `state` (all 8 slots; absent ones DISABLED and empty).
    init(state: NodeConfigState) {
        self.init(channels: (0..<8).map { state.channel($0) })
        device = state.device
        lora = state.lora
        position = state.position
        bluetooth = state.bluetooth
        telemetry = state.telemetry
        owner = state.owner
    }
}

/// A short name per admin message, for asserting write sequences.
func nodeConfigAdminNames(_ messages: [AdminMessage]) -> [String] {
    messages.map { admin in
        switch admin.payloadVariant {
        case .setChannel(let c)?: return "set_channel \(c.index) \(SessionProtoNames.channelRole(c.role))"
        case .beginEditSettings?: return "begin"
        case .commitEditSettings?: return "commit"
        case .rebootSeconds(let s)?: return "reboot \(s)"
        case .setConfig(let c)?:
            switch c.payloadVariant {
            case .device?: return "config device"
            case .lora?: return "config lora"
            case .position?: return "config position"
            case .bluetooth?: return "config bluetooth"
            default: return "config other"
            }
        case .setModuleConfig?: return "module telemetry"
        case .setOwner?: return "owner"
        default: return "other"
        }
    }
}

extension MockNode {
    /// The node's current config dump as a scripted handshake that lost channel slot `slot`
    /// (one dropped BLE frame). Set it as `scriptedHandshake`; clear it to serve a complete dump.
    func dumpLosingChannel(_ slot: Int) -> [FromRadio] {
        let fw = firmware
        var frames = [Fixtures.myInfo(nodeNum: Fixtures.ownNodeNum), fw.ownNodeInfo(num: Fixtures.ownNodeNum)]
        frames.append(Fixtures.metadata())
        frames += fw.channelDump.filter { frame in
            if case .channel(let c)? = frame.payloadVariant { return Int(c.index) != slot }
            return true
        }
        frames += fw.configDump + fw.moduleConfigDump
        frames += Fixtures.nodeInfoList(count: 3)
        frames.append(Fixtures.configComplete(nonce: 0))
        return frames
    }
}
