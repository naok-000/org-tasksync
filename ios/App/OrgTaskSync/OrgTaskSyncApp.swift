import SwiftUI

@main
struct OrgTaskSyncApp: App {
    @State private var model = AppModel(demo: ProcessInfo.processInfo.arguments.contains("-demo"))

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}
