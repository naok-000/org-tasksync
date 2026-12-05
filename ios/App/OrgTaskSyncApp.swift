import SwiftUI

@main
struct OrgTaskSyncApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AgendaView()
                .environment(model)
                .alert("記録できませんでした", isPresented: Binding(
                    get: { model.actionError != nil },
                    set: { if !$0 { model.actionError = nil } }
                )) {
                    Button("OK") {}
                } message: {
                    Text(model.actionError ?? "")
                }
                .task(id: scenePhase) {
                    // Sync when the app comes to the foreground, then every few minutes.
                    guard scenePhase == .active else { return }
                    while !Task.isCancelled {
                        await model.sync()
                        try? await Task.sleep(for: .seconds(180))
                    }
                }
        }
    }
}
