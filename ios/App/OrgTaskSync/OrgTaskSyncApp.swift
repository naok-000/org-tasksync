import SwiftUI

@main
struct OrgTaskSyncApp: App {
    @State private var model = AppModel(demo: ProcessInfo.processInfo.arguments.contains("-demo"))

    /// `-appearance light|dark` pins the colour scheme; the UI tests use it so
    /// each screenshot is in a known appearance.
    private static var forcedScheme: ColorScheme? {
        switch UserDefaults.standard.string(forKey: "appearance") {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(Self.forcedScheme)
        }
    }
}
