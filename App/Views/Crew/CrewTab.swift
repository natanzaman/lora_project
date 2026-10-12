import MeshKit
import SwiftUI

/// Pairing, the crew, and the node setup. Banner actions ask for the setup or join step through
/// `setupRequested` / `joinRequested` / `nodeCardRequested`; this tab scrolls to it and clears the flag.
struct CrewTab: View {
    let model: AppModel
    @State private var confirmRestart = false

    /// One card per mark, shown as soon as a mark exists. A check that found an unconfirmed node
    /// shows it too, in case its mark is not listed yet.
    private var unsavedCard: StatusCard? {
        if let card = model.unsavedTransactionWarning { return card }
        if case .needsRestart = model.setup { return StatusCards.thisNodeUnsaved }
        return nil
    }

    private var restartGate: (enabled: Bool, caption: String?) {
        RestartButtonGate.evaluate(linkReady: model.link == .ready, pinSaved: model.pinSaved, busy: model.setupBusy)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let card = unsavedCard {
                        Section {
                            StatusCardView(card: card, buttonDisabled: !restartGate.enabled, onButton: {
                                // Never acts at once: the dialog below is the only way to the restart.
                                confirmRestart = true
                            })
                            .confirmationDialog(
                                "Restart \(model.pairedNodeName ?? "the node") and set it up?",
                                isPresented: $confirmRestart, titleVisibility: .visible
                            ) {
                                Button("Restart and set up") { Task { await model.applyUnconfirmedNode() } }
                            } message: {
                                Text("The node restarts, which takes about a minute. Keep the phone close.")
                            }
                            if card.buttonTitle != nil, let caption = restartGate.caption {
                                Text(caption).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    NodeSection(model: model).id("node")
                    CrewSection(model: model).id("crew")
                    SetupSection(model: model).id("setup")
                }
                .onAppear { consumeRequests(proxy) }
                .onChange(of: model.setupRequested) { _, _ in consumeRequests(proxy) }
                .onChange(of: model.joinRequested) { _, _ in consumeRequests(proxy) }
                .onChange(of: model.nodeCardRequested) { _, _ in consumeRequests(proxy) }
            }
            .navigationTitle("Crew")
        }
    }

    private func consumeRequests(_ proxy: ScrollViewProxy) {
        if model.setupRequested {
            model.setupRequested = false
            withAnimation { proxy.scrollTo("setup", anchor: .top) }
        }
        if model.nodeCardRequested {
            model.nodeCardRequested = false
            withAnimation { proxy.scrollTo("node", anchor: .top) }
        }
        if model.joinRequested {
            model.joinRequested = false
            withAnimation { proxy.scrollTo("crew", anchor: .top) }
        }
    }
}

#Preview("Paired") { CrewTab(model: .preview()) }
#Preview("Not paired") { CrewTab(model: .preview(link: .notPaired, withCrew: false)) }
