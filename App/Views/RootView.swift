import SwiftUI

/// The app's one screen: a ribbon in a simulated run, the banners, then the four tabs.
struct RootView: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection: Tab = .crew

    enum Tab: Hashable { case crew, map, texts, status }

    var body: some View {
        VStack(spacing: 0) {
            if let ribbon = model.modeBanner {
                Text(ribbon)
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(Color.orange)
                    .foregroundStyle(.black)
                    .accessibilityLabel("Simulated node. Nothing here is real.")
            }
            BannerStack(model: model)
            TabView(selection: $selection) {
                CrewTab(model: model)
                    .tabItem { Label("Crew", systemImage: "person.3") }
                    .tag(Tab.crew)
                MapTab(model: model)
                    .tabItem { Label("Map", systemImage: "map") }
                    .tag(Tab.map)
                TextsTab(model: model, selectedTab: selection)
                    .tabItem { Label("Texts", systemImage: "bubble.left.and.bubble.right") }
                    .tag(Tab.texts)
                StatusTab(model: model)
                    .tabItem { Label("Status", systemImage: "gauge.with.dots.needle.33percent") }
                    .tag(Tab.status)
            }
        }
        // A banner action ("Set up this node", "Join again") asks for the Crew tab; the tab clears the flag.
        .onChange(of: model.setupRequested) { _, wanted in if wanted { selection = .crew } }
        .onChange(of: model.joinRequested) { _, wanted in if wanted { selection = .crew } }
        .onChange(of: model.nodeCardRequested) { _, wanted in if wanted { selection = .crew } }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: model.sceneDidChange(.active)
            case .inactive: model.sceneDidChange(.inactive)
            case .background: model.sceneDidChange(.background)
            @unknown default: break
            }
            switch phase {
            case .active: Task { await model.appDidBecomeActive() }
            case .background: model.appDidEnterBackground()
            default: break
            }
        }
    }
}

#Preview("Crew set up") { RootView(model: .preview()) }
#Preview("Simulated, dark") {
    RootView(model: .preview(simulated: true)).preferredColorScheme(.dark)
}
