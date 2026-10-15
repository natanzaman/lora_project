#if DEBUG
import Foundation
import MeshKit

/// The Debug panel's hooks (simulated runs only) and `-SimQuickJoin 1`. All of them talk to the
/// simulated node; in a real run they do nothing.
extension AppModel {
    private var driver: SimulationDriver? { isSimulated ? runtime?.services.driver : nil }

    func simFriendText() { driver?.simFriendText() }
    func simHeldFriendText() { driver?.simHeldFriendText() }
    func simBusyMesh(on: Bool) { driver?.simBusyMesh(on: on) }
    func simDropLink() { driver?.simDropLink() }
    func simRestartNode() { driver?.simRestartNode() }
    func simAutoReceipts(on: Bool) { driver?.simAutoReceipts(on: on) }

    /// A friend's node was reset and has a new key (decisions F4): direct packets to it come back as
    /// `NO_CHANNEL` two seconds later. A position request is not tracked by the session, so this
    /// sends one small direct packet that asks for an ack and shows the explanation banner.
    func simRekeyedFriend() async {
        guard let driver, let runtime, let friend = driver.armRekeyedFriend() else { return }
        await runtime.sendDirectProbe(to: friend)
    }

    /// Creates a throwaway crew, pairs the first simulated node, generates a PIN and configures
    /// it, so screenshots reach the main screens quickly. Simulated runs only.
    func runQuickJoin() async {
        guard isSimulated else { return }
        if crew == nil {
            guard case .done = await createCrew(name: "Demo crew", confirmLeaving: true) else { return }
        }
        if case .notPaired = link {
            startScan()
            guard await waitFor(seconds: 15, { scanList.contains { $0.name.hasPrefix("FSTA") } }),
                  let listing = scanList.first(where: { $0.name.hasPrefix("FSTA") })
            else { return }
            await pair(listing)
        }
        guard await waitFor(seconds: 60, { link == .ready && pairedNodeNum != nil }) else { return }
        if !pinSaved { _ = await generatePIN() }
        await checkNode()
        if case .differences(let ids) = setup {
            await applyNode(confirming: ids)
        }
    }

    private func waitFor(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return condition()
    }
}

extension MeshRuntime {
    /// One small direct packet that wants an ack, to exercise the NAK explanation path.
    func sendDirectProbe(to node: UInt32) async {
        guard let ctx = context, case .ready = ctx.sessionState else { return }
        let packet = OutgoingPacket(portNum: 1, payload: Data("ping".utf8), to: node, wantAck: true)
        if let refusal = await ctx.session.sendRefusal(for: packet) {
            model.report(refusal, id: "packet.\(node)", kind: .warning, persistent: false)
            return
        }
        if let id = try? await ctx.session.send(packet) { watch(packetId: id, node: node, ctx) }
    }
}
#endif
