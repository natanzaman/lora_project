#if DEBUG
import MeshKit
import SwiftUI

/// Buttons for the simulated node's hooks. Only drawn in a simulated run of a Debug build.
struct DebugPanel: View {
    let model: AppModel

    var body: some View {
        Section {
            Button("Friend sends a text") { model.simFriendText() }
            Button("Friend sends a held text (6 min old)") { model.simHeldFriendText() }
            Toggle("Busy mesh", isOn: Binding(get: { busy }, set: { on in busy = on; model.simBusyMesh(on: on) }))
            Toggle("Auto receipts", isOn: Binding(get: { receipts }, set: { on in receipts = on; model.simAutoReceipts(on: on) }))
            Button("Drop the link") { model.simDropLink() }
            Button("Restart the node") { model.simRestartNode() }
            Button("Friend with a new key (F4)") { Task { await model.simRekeyedFriend() } }
            // An error-level event opens a snapshot, so the Logs section has one to show.
            Button("Record a test error") {
                model.diagnosticLog?.record(.error(area: .app, code: DiagnosticCode("debug.test_error")))
            }
        } header: {
            Text("Debug (simulated)")
        } footer: {
            Text("These talk to the simulated node only.")
        }
        Section("Status cards") {
            StatusCardView(card: StatusCards.thisNodeUnsaved, onButton: {})
            StatusCardView(card: StatusCards.cantReachNode)
            StatusCardView(card: StatusCards.nodeRestarting)
            if let card = StatusCards.savedPinDiffers(differences: [StatusCards.pinSettingId]) {
                StatusCardView(card: card)
            }
            StatusCardView(card: CrewCards.keyLost)
            StatusCardView(card: StatusCards.card(
                for: Explanation(
                    title: "Could not use the invite", detail: "The invite link is not valid.",
                    advice: ["Ask for a new invite"]),
                tone: .error, symbol: "xmark.octagon.fill"))
            StatusCardView(card: StatusCards.card(
                for: Explanation(
                    title: "Cannot scan for nodes", detail: "Bluetooth is not available.",
                    advice: ["Turn on Bluetooth in Settings"]),
                tone: .error, symbol: "xmark.octagon.fill"))
            if let problem = FailureExplainer.bluetoothProblem(.poweredOff) {
                StatusCardView(card: StatusCards.bluetoothProblem(problem, isClosable: true), onClose: {})
                StatusCardView(card: StatusCards.card(for: problem, tone: .error, symbol: "xmark.octagon.fill"))
            }
        }
    }

    @State private var busy = false
    @State private var receipts = true
}
#endif
