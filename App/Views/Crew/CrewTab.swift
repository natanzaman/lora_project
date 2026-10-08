import SwiftUI

/// Pairing, the crew, and the node setup. Banner actions ask for the setup or join step through
/// `setupRequested` / `joinRequested`; this tab scrolls to it and clears the flag.
struct CrewTab: View {
    let model: AppModel

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let warning = model.unsavedTransactionWarning {
                        Section {
                            WarningCard(systemImage: "bolt.trianglebadge.exclamationmark.fill", tint: .red) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("This node may hold an unsaved change: power-cycle it")
                                        .font(.headline)
                                    Text(warning).font(.subheadline)
                                }
                            }
                        }
                    }
                    NodeSection(model: model)
                    CrewSection(model: model).id("crew")
                    SetupSection(model: model).id("setup")
                }
                .onAppear { consumeRequests(proxy) }
                .onChange(of: model.setupRequested) { _, _ in consumeRequests(proxy) }
                .onChange(of: model.joinRequested) { _, _ in consumeRequests(proxy) }
            }
            .navigationTitle("Crew")
        }
    }

    private func consumeRequests(_ proxy: ScrollViewProxy) {
        if model.setupRequested {
            model.setupRequested = false
            withAnimation { proxy.scrollTo("setup", anchor: .top) }
        }
        if model.joinRequested {
            model.joinRequested = false
            withAnimation { proxy.scrollTo("crew", anchor: .top) }
        }
    }
}

#Preview("Paired") { CrewTab(model: .preview()) }
#Preview("Not paired") { CrewTab(model: .preview(link: .notPaired, withCrew: false)) }
