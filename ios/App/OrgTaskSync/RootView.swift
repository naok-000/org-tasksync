import SwiftUI

/// The root of the app: the agenda, with the alert for a failed edit.
struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AgendaView()
            // The demo has nothing to fetch; the real store syncs when the
            // app opens, each time it comes back to the front, and as it
            // leaves with edits unsent.
            .onChange(of: scenePhase, initial: true) {
                switch scenePhase {
                case .active where !app.isDemo: Task { await app.sync(quiet: true) }
                case .background: app.syncBeforeSuspending()
                default: break
                }
            }
            .alert(
                "うまくいきませんでした",
                isPresented: Binding(
                    get: { app.errorMessage != nil }, set: { if !$0 { app.errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(app.errorMessage ?? "")
            }
    }
}
