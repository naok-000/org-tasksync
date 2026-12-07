import SwiftUI
import TaskSyncCore

struct AgendaView: View {
    @Environment(AppModel.self) private var app
    @State private var path: [Route] = []
    @State private var capturing = false
    @State private var syncing = false
    @State private var quickTitle = ""
    @State private var captureTitle = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !app.filter.isEmpty {
                    FilterCapsules()
                }
                ForEach(app.sections, id: \.kind) { section in
                    Section {
                        if section.entries.isEmpty {
                            Text("今日の予定はありません")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(section.entries, id: \.task.id) { entry in
                            TaskRow(task: entry.task, time: entry.time)
                                .swipeActions(edge: .trailing) {
                                    Button("アーカイブ", systemImage: "archivebox") {
                                        app.archive(entry.task)
                                    }
                                    .tint(.indigo)
                                }
                        }
                    } header: {
                        SectionTitle(kind: section.kind, today: app.today)
                    }
                }
            }
            .headerProminence(.increased)
            .overlay {
                if app.sections.allSatisfy({ $0.entries.isEmpty }) && app.filter.isEmpty {
                    ContentUnavailableView(
                        "予定はありません", systemImage: "calendar",
                        description: Text("下の欄からタスクを追加できます。"))
                }
            }
            .refreshable { await app.sync() }
            .navigationTitle("アジェンダ")
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .task(let id): TaskDetailView(id: id)
                case .files: FilesView()
                case .archive: ArchivedView()
                case .settings: SettingsView()
                }
            }
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) { bottom }
            .sheet(isPresented: $capturing) { CaptureView(parent: nil, title: captureTitle) }
            .sheet(isPresented: $syncing) { SyncSheet() }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                syncing = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    if app.unsentCount > 0 {
                        Text("\(app.unsentCount)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.red)
                    }
                }
            }
            .accessibilityLabel(
                app.unsentCount > 0 ? "同期の状態、\(app.unsentCount)件が未送信" : "同期の状態")
            .accessibilityIdentifier("sync")
        }
        ToolbarItem(placement: .topBarTrailing) {
            FilterMenu()
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("ファイル別", systemImage: "folder") { path.append(.files) }
                Button("アーカイブ", systemImage: "archivebox") { path.append(.archive) }
                Button("設定", systemImage: "gearshape") { path.append(.settings) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("その他")
            .accessibilityIdentifier("more")
        }
    }

    /// The toast above the glass quick-add bar.
    private var bottom: some View {
        VStack(spacing: 10) {
            if let toast = app.toast {
                ToastView(toast: toast)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 8) {
                TextField("タスクを追加", text: $quickTitle)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .accessibilityIdentifier("quick-title")
                Button("追加", systemImage: "arrow.up.circle.fill", action: send)
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .disabled(quickTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("quick-send")
                Button("詳しく追加", systemImage: "ellipsis.circle") {
                    captureTitle = quickTitle
                    quickTitle = ""
                    capturing = true
                }
                .labelStyle(.iconOnly)
                .font(.title2)
                .accessibilityIdentifier("capture")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .animation(.default, value: app.toast?.id)
    }

    private func send() {
        app.quickAdd(quickTitle)
        quickTitle = ""
    }
}

/// A section's heading: 期限切れ in red, 今日 and 明日 with the date, the
/// later days by date.
private struct SectionTitle: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let kind: AgendaSectionKind
    let today: CivilDate

    var body: some View {
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            switch kind {
            case .overdue:
                Text("期限切れ").foregroundStyle(.red)
            case .undated:
                Text("日付なし")
            case .day(let offset, let date):
                if offset <= 1 {
                    Text(offset == 0 ? "今日" : "明日")
                    secondary(date.text(today: today))
                } else {
                    Text(date.text(today: today))
                }
            }
        }
        .textCase(nil)
    }

    private func secondary(_ text: String) -> some View {
        Text(text).font(.subheadline).fontWeight(.regular).foregroundStyle(.secondary)
    }
}

private struct ToastView: View {
    @Environment(AppModel.self) private var app
    let toast: Toast

    /// `-toastSeconds N` sets how long a toast stays, 4 s by default; the UI
    /// tests make it long so a slow runner still finds 元に戻す.
    private static var lifetime: Double {
        let seconds = UserDefaults.standard.double(forKey: "toastSeconds")
        return seconds > 0 ? seconds : 4
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(toast.message)
                .font(.subheadline)
                .lineLimit(2)
            if let undo = toast.undo {
                Button("元に戻す") {
                    undo()
                    app.toast = nil
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .task(id: toast.id) {
            try? await Task.sleep(for: .seconds(Self.lifetime))
            if app.toast?.id == toast.id { app.toast = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toast")
    }
}

/// The active filter under the large title, as capsules that clear it.
private struct FilterCapsules: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let file = app.filter.file {
                    capsule(file, id: "filter-chip.file") { app.filter.file = nil }
                }
                if let tag = app.filter.tag {
                    capsule("#\(tag)", id: "filter-chip.tag") { app.filter.tag = nil }
                }
            }
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }

    private func capsule(_ text: String, id: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "xmark").font(.caption.weight(.bold))
            }
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .accessibilityLabel("\(text)の絞り込みを解除")
        .accessibilityIdentifier(id)
    }
}

/// The filter menu: the files with their task counts, the tags in use by
/// frequency, and すべて表示 when something is chosen.
private struct FilterMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let choices = app.choices
        Menu {
            Section("ファイル") {
                ForEach(choices.files, id: \.name) { f in
                    item(
                        f.name, count: f.count, selected: app.filter.file == f.name,
                        id: "filter.file.\(f.name)"
                    ) {
                        app.filter.file = app.filter.file == f.name ? nil : f.name
                    }
                }
            }
            Section("タグ") {
                ForEach(choices.tags, id: \.name) { t in
                    item(
                        "#\(t.name)", count: t.count, selected: app.filter.tag == t.name,
                        id: "filter.tag.\(t.name)"
                    ) {
                        app.filter.tag = app.filter.tag == t.name ? nil : t.name
                    }
                }
            }
            if !app.filter.isEmpty {
                Section {
                    Button("すべて表示") { app.filter = AgendaFilter() }
                        .accessibilityIdentifier("filter.clear")
                }
            }
        } label: {
            Image(
                systemName: app.filter.isEmpty
                    ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("絞り込み")
        .accessibilityIdentifier("filter")
    }

    private func item(
        _ name: String, count: Int, selected: Bool, id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            if selected {
                Label("\(name)　\(count)", systemImage: "checkmark")
            } else {
                Text("\(name)　\(count)")
            }
        }
        .accessibilityIdentifier(id)
    }
}
