import SwiftUI

/// The store address and the device name this phone writes events under.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("storeURL") private var storeURL = ""
    @AppStorage("deviceName") private var deviceName = "iphone"

    var body: some View {
        Form {
            Section {
                LabeledContent("ストアの場所") {
                    TextField("https://…", text: $storeURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("端末名") {
                    TextField("iphone", text: $deviceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                }
            } footer: {
                Text(
                    app.isDemo
                        ? "デモ用です。タスクはメモリ上にあり、この端末の外には出ません。"
                        : "アクセストークンと本物のストアは、libgit2 に合わせて対応します。")
            }
        }
        .navigationTitle("設定")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The sync sheet: where sync stands, the last time, and sync now.
struct SyncSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage("storeURL") private var storeURL = ""
    @AppStorage("deviceName") private var deviceName = "iphone"
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: symbol)
                            .font(.largeTitle)
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(tint)
                            .accessibilityHidden(true)
                        Text(status)
                            .font(.headline)
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    LabeledContent("最終同期") {
                        if let t = app.lastSync {
                            Text(t, format: .dateTime.month().day().hour().minute())
                        } else {
                            Text("まだありません")
                        }
                    }
                    Button("今すぐ同期", systemImage: "arrow.triangle.2.circlepath") {
                        busy = true
                        Task {
                            await app.sync()
                            busy = false
                        }
                    }
                    .disabled(busy)
                }
                Section {
                    LabeledContent("ストアの場所", value: address)
                    LabeledContent("端末名", value: deviceName)
                }
            }
            .navigationTitle("同期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる", role: .close) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var status: LocalizedStringKey {
        if !app.isDemo { return "ストア未設定" }
        return app.unsentCount == 0 ? "同期済み" : "\(app.unsentCount)件が未送信"
    }

    private var address: String {
        if app.isDemo { return "デモ（メモリ上）" }
        return storeURL.isEmpty ? "未設定" : storeURL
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
