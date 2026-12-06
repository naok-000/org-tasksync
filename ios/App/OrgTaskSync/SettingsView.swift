import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("storeURL") private var storeURL = ""
    @AppStorage("deviceName") private var deviceName = "iphone"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SyncStatus()
                    LabeledContent("Edits not sent", value: "\(app.unsentCount)")
                    LabeledContent("Last sync") {
                        if let t = app.lastSync {
                            Text(t, format: .dateTime.month().day().hour().minute())
                        } else {
                            Text("Never")
                        }
                    }
                    Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await app.sync() }
                    }
                } header: {
                    Text("Sync")
                }
                Section {
                    LabeledContent("Address") {
                        TextField("https://…", text: $storeURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Device") {
                        TextField("iphone", text: $deviceName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("Store")
                } footer: {
                    Text(
                        app.isDemo
                            ? "Demo mode: tasks live in memory and nothing leaves this device."
                            : "The access token and the real store come with libgit2.")
                }
            }
            .navigationTitle("Settings")
        }
    }
}

/// Where sync stands at a glance: no store yet (outside demo mode, until the
/// real store comes), edits waiting, or up to date.
private struct SyncStatus: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        if !app.isDemo { return "No Store Yet" }
        switch app.unsentCount {
        case 0: return "Up to Date"
        case 1: return "1 Edit Waiting"
        case let n: return "\(n) Edits Waiting"
        }
    }

    private var subtitle: String {
        guard let t = app.lastSync else { return "Never synced" }
        return "Synced \(t.formatted(.relative(presentation: .named)))"
    }

    private var symbol: String {
        if !app.isDemo { return "externaldrive.badge.xmark" }
        return app.unsentCount == 0 ? "checkmark.circle.fill" : "arrow.up.circle.fill"
    }

    private var tint: Color {
        if !app.isDemo { return .gray }
        return app.unsentCount == 0 ? .green : .blue
    }
}
