#if DEBUG
import SwiftUI

/// Buttons for the simulated node's hooks. Only drawn in a simulated run of a Debug build.
struct DebugPanel: View {
    let model: AppModel

    var body: some View {
        Section {
            Button("Friend sends a text") { model.simFriendText() }
            Toggle("Busy mesh", isOn: Binding(get: { busy }, set: { on in busy = on; model.simBusyMesh(on: on) }))
            Toggle("Auto receipts", isOn: Binding(get: { receipts }, set: { on in receipts = on; model.simAutoReceipts(on: on) }))
            Button("Drop the link") { model.simDropLink() }
            Button("Restart the node") { model.simRestartNode() }
            Button("Friend with a new key (F4)") { Task { await model.simRekeyedFriend() } }
        } header: {
            Text("Debug (simulated)")
        } footer: {
            Text("These talk to the simulated node only.")
        }
    }

    @State private var busy = false
    @State private var receipts = true
}
#endif
