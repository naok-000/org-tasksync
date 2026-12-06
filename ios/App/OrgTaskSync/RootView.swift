import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        TabView {
            Tab("Agenda", systemImage: "calendar") { AgendaView() }
            Tab("Tasks", systemImage: "list.bullet.indent") { TasksView() }
            Tab("Settings", systemImage: "gearshape") { SettingsView() }
            Tab(role: .search) { SearchView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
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
