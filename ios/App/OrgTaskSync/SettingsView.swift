import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("storeURL") private var storeURL = ""
    @AppStorage("deviceName") private var deviceName = "iphone"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Store address", text: $storeURL, prompt: Text("https://…"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Device name", text: $deviceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Store")
                } footer: {
                    Text(
                        app.isDemo
                            ? "Demo mode: tasks live in memory and nothing leaves this device."
                            : "The access token and the real store come with libgit2.")
                }
                Section("Sync") {
                    LabeledContent("Edits not sent", value: "\(app.unsentCount)")
                    LabeledContent("Last sync") {
                        if let t = app.lastSync {
                            Text(t, format: .dateTime.month().day().hour().minute())
                        } else {
                            Text("Never")
                        }
                    }
                    Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await app.sync() }
                    }
                }
            }
            .navigationTitle("Settings")
        }
    }
}
