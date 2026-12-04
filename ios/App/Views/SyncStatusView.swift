import SwiftUI
import UIKit
import TaskSyncCore

struct SyncStatusView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var draft = SyncSettings()
    @State private var token = ""
    @State private var key = ""
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            Form {
                statusSection
                pendingSection
                writersSection
                transportSection
                encryptionSection
            }
            .navigationTitle("同期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") {
                        save()
                        dismiss()
                    }
                }
            }
            .onAppear(perform: load)
            .onDisappear(perform: save)
        }
    }

    // MARK: Sections

    private var statusSection: some View {
        Section {
            HStack {
                Text("状態")
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: model.phase.systemImage)
                    Text(model.phase.title)
                }
                .foregroundStyle(statusColor)
            }
            if case .error(let message) = model.phase {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            LabeledContent("最終同期", value: model.lastSync.map(Self.format) ?? "まだありません")
            Button {
                save()
                Task { await model.sync() }
            } label: {
                if model.phase == .syncing {
                    HStack {
                        ProgressView()
                        Text("同期中…")
                    }
                } else {
                    Text("今すぐ同期")
                }
            }
            .disabled(model.phase == .syncing)
        }
    }

    private var pendingSection: some View {
        Section {
            if model.pending.isEmpty {
                Text("送信待ちの変更はありません")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.pending, id: \.key) { op in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.describe(op))
                        if let d = OpTime.date(op.ts) {
                            Text(Self.format(d))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("送信待ちの変更（\(model.pending.count)件）")
        }
    }

    private var writersSection: some View {
        Section {
            if model.writers.isEmpty {
                Text("まだ受信していません")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.writers) { d in
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("seq \(d.lastSeq)")
                            .monospacedDigit()
                        if let date = d.lastDate {
                            Text(Self.format(date))
                                .font(.caption)
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.isThisDevice ? "\(d.name)（この端末）" : d.name)
                        Text(d.writer)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("端末")
        } footer: {
            Text("各端末の最後の操作の時刻と、受信済みの位置（seq）です。")
        }
    }

    private var transportSection: some View {
        Section {
            Picker("転送方法", selection: $draft.transport) {
                ForEach(SyncSettings.Transport.allCases) { t in
                    Text(t.title).tag(t)
                }
            }
            if draft.transport == .github {
                TextField("オーナー（例：naok-000）", text: $draft.owner)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("リポジトリ名", text: $draft.repo)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("ブランチ", text: $draft.branch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("ログのフォルダ", text: $draft.directory)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("アクセストークン", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if model.canRenameDevice {
                TextField("この端末の名前", text: $draft.deviceName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } else {
                LabeledContent("この端末の名前", value: draft.deviceName)
            }
        } header: {
            Text("転送")
        } footer: {
            Text("GitHub のプライベートリポジトリを置き場として使います。トークンは、そのリポジトリの Contents を読み書きできる fine-grained token を作ってください。端末の名前は英数字と - _ で付け、最初の操作を記録するまでのみ変更できます。")
        }
    }

    private var encryptionSection: some View {
        Section {
            Toggle("暗号化", isOn: $draft.encryption)
            if draft.encryption {
                SecureField("鍵（Base64）", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("新しい鍵を作る") {
                    key = ChaChaPolyCipher.generateKey()
                }
                Button("鍵をコピー") {
                    UIPasteboard.general.string = key
                }
                .disabled(key.isEmpty)
                if !key.isEmpty && (try? ChaChaPolyCipher(base64Key: key)) == nil {
                    Text("鍵の形式が正しくありません（32 バイトを Base64 で表したもの）")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        } header: {
            Text("暗号化")
        } footer: {
            Text("オンにすると、これから書く操作を ChaCha20-Poly1305 で暗号化します。すべての端末に同じ鍵を設定してください（Emacs では org-tasksync-encryption-key）。")
        }
    }

    // MARK: Helpers

    private var statusColor: Color {
        switch model.phase {
        case .error: return .red
        case .synced: return .green
        default: return .secondary
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        draft = model.settings
        token = model.token
        key = model.encryptionKey
    }

    private func save() {
        guard loaded else { return }
        if draft != model.settings || token != model.token || key != model.encryptionKey {
            model.update(settings: draft, token: token, encryptionKey: key)
            draft = model.settings
        }
    }

    static func format(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "ja_JP")))
    }
}
