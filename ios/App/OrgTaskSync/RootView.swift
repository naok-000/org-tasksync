import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        TabView {
            AgendaView()
                .tabItem { Label("Agenda", systemImage: "calendar") }
            TasksView()
                .tabItem { Label("Tasks", systemImage: "list.bullet.indent") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gear") }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { app.errorMessage != nil }, set: { if !$0 { app.errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.errorMessage ?? "")
        }
    }
}
