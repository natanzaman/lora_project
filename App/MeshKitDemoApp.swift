import SwiftUI

@main
struct MeshKitDemoApp: App {
    @State private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            // `start()` lives here, not in `RootView`, so a SwiftUI preview never starts a runtime.
            RootView(model: model)
                .task { await model.start() }
        }
    }
}
