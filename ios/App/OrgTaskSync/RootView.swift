import SwiftUI

/// The root of the app: the agenda, with the alert for a failed edit.
struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        AgendaView()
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
