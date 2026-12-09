import SwiftUI
import TaskSyncCore

/// The store address, the device name this phone writes events under, and for
/// an HTTPS store the user name and the access token. The token goes to the
/// Keychain and is never shown back.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var draft = StoreSettings()
    @State private var token = ""
    @State private var message: String?
    /// Saving waits for a sync under way, which may take a while.
    @State private var saving = false
    /// Asking before unsent edits go to another store.
    @State private var confirming = false

    var body: some View {
        Form {
            Section {
                LabeledContent("ストアの場所") {
                    TextField("https://…", text: $draft.url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("settings.url")
                }
                LabeledContent("端末名") {
                    TextField("iphone", text: $draft.device)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("settings.device")
                }
                LabeledContent("ユーザー名") {
                    TextField("HTTPS のみ", text: $draft.user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("settings.user")
                }
                LabeledContent("アクセストークン") {
                    let saved = app.hasToken(for: draft)
                    SecureField(saved ? "保存済み" : "HTTPS のみ", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .multilineTextAlignment(.trailing)
                        // Tells a test whether a token is saved for the
                        // host typed above: the placeholder may change.
                        .accessibilityIdentifier(saved ? "settings.token.saved" : "settings.token")
                }
            } footer: {
                Text(
                    app.isDemo
                        ? "デモ用です。タスクはメモリ上にあり、この端末の外には出ません。"
                        : "file:// か https:// の git リポジトリを指定します。トークンは URL に含めず、アクセストークン欄に入れてください。この端末のキーチェーンにだけ保存し、画面には表示しません。トークンはホストごとに保存し、そのホストにだけ送ります。別のホストに変えても削除せず、元のホストに戻せばまた使います。端末名には英数字と . _ - が使えます。未送信の編集は、保存した後のストアに送ります。ストアの場所を変えるときは、その前に確認します。")
            }
            Section {
                Button("保存") {
                    // Unsent edits go to the store in force at the next sync,
                    // so another URL takes them along: ask first.
                    if draft.url != app.settings.url, app.unsentCount > 0, (try? draft.validate()) != nil {
                        confirming = true
                    } else {
                        Task { await save() }
                    }
                }
                .disabled(app.isDemo || saving)
                .accessibilityIdentifier("settings.save")
                .confirmationDialog(
                    "未送信の編集を新しいストアに送ります", isPresented: $confirming, titleVisibility: .visible
                ) {
                    Button("保存") { Task { await save() } }
                        .accessibilityIdentifier("settings.confirm")
                    Button("キャンセル", role: .cancel) {}
                } message: {
                    Text("未送信の\(app.unsentCount)件は、元のストアではなく新しいストアに送られます。")
                }
                if let message {
                    Text(message)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("settings.message")
                }
            }
        }
        .navigationTitle("設定")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { draft = app.settings }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            try await app.save(draft, token: token)
            token = ""
            message = nil
        } catch StoreSettings.Invalid.device {
            message = "端末名は英数字と . _ - で 64 文字まで、先頭に . は使えません。"
        } catch StoreSettings.Invalid.url {
            message = "ストアの場所は file:// か https:// で始まる URL にしてください。"
        } catch StoreSettings.Invalid.userInURL {
            message = "URL にユーザー名やトークンを含めないでください。トークンはアクセストークン欄に入れます。"
        } catch let e as Keychain.Failure {
            message = "トークンをキーチェーンに保存できませんでした（\(e.status)）。"
        } catch {
            message = "\(error)"
        }
    }
}

/// The sync sheet: where sync stands, the last time, and sync now.
struct SyncSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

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
                        Text(headline)
                            .font(.headline)
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("sync-status")
                    .accessibilityValue(kind)
                    if app.unsentCount > 0 {
                        Text("\(app.unsentCount)件が未送信")
                            .accessibilityIdentifier("unsent")
                    }
                    if case .failed(let why) = app.status {
                        Text(why)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("最終同期") {
                        if let t = app.lastSuccess {
                            Text(t, format: .dateTime.month().day().hour().minute())
                        } else {
                            Text("まだありません")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    // Not read aloud: it tells a test whether a time is shown.
                    .accessibilityIdentifier(app.lastSuccess == nil ? "last-sync.never" : "last-sync")
                    Button("今すぐ同期", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await app.sync() }
                    }
                    .disabled(app.status == .syncing)
                }
                Section {
                    LabeledContent("ストアの場所", value: address)
                    LabeledContent("端末名", value: app.settings.device)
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

    /// The status as a word for a test to read: the screen's text may change.
    private var kind: String {
        switch app.status {
        case .notConfigured: return "notConfigured"
        case .syncing: return "syncing"
        case .synced: return "synced"
        case .failed: return "failed"
        }
    }

    private var headline: LocalizedStringKey {
        switch app.status {
        case .notConfigured: return "ストア未設定"
        case .syncing: return "同期中"
        case .synced: return "同期済み"
        case .failed: return "同期できませんでした"
        }
    }

    private var address: String {
        if app.isDemo { return "デモ（メモリ上）" }
        return app.settings.isConfigured ? app.settings.url : "未設定"
    }

    private var symbol: String {
        switch app.status {
        case .notConfigured: return "externaldrive.badge.xmark"
        case .syncing: return "arrow.triangle.2.circlepath.circle.fill"
        case .synced: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch app.status {
        case .notConfigured: return .gray
        case .syncing: return .blue
        case .synced: return .green
        case .failed: return .red
        }
    }
}
