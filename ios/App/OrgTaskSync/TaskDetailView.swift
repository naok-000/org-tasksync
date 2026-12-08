import SwiftUI
import TaskSyncCore

/// A task as a form; each change is saved as it is made.
struct TaskDetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: TaskID
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let task = app.model.tasks[id] {
            content(task)
        } else {
            ContentUnavailableView("タスクが見つかりません", systemImage: "questionmark.folder")
        }
    }

    private func content(_ task: TaskItem) -> some View {
        let conflicts = app.model.conflictList().first { $0.task.id == id }?.fields ?? []
        return Form {
            ForEach(conflicts, id: \.field) { ConflictSection(taskID: id, conflict: $0) }

            Section("タイトル") {
                CommitTextField("タイトル", value: task.title) { text in
                    if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        app.edit { try app.editor.setTitle(id, text) }
                    }
                }
                .accessibilityIdentifier("detail-title")
            }

            Section {
                Picker(
                    "状態",
                    selection: Binding(
                        get: { task.todo },
                        set: { k in app.edit { try app.editor.setTodo(id, k) } })
                ) {
                    Text("なし").tag(String?.none)
                    ForEach(app.todoKeywords, id: \.self) { Text($0).tag(String?.some($0)) }
                }
            }

            Section("日付") {
                DateRow(title: "期限", id: "deadline", stamp: task.deadline) { stamp in
                    app.edit { try app.editor.setDeadline(id, stamp) }
                }
                DateRow(title: "予定", id: "scheduled", stamp: task.scheduled) { stamp in
                    app.edit { try app.editor.setScheduled(id, stamp) }
                }
            }

            Section {
                Picker(
                    "優先度",
                    selection: Binding(
                        get: { task.priority },
                        set: { p in app.edit { try app.editor.setPriority(id, p) } })
                ) {
                    Text("なし").tag(Priority?.none)
                    ForEach(Priority.allCases, id: \.self) { Text($0.rawValue).tag(Priority?.some($0)) }
                }
                LabeledContent("タグ") {
                    CommitTextField("なし", value: task.tags.joined(separator: " ")) { text in
                        let tags = text.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
                        app.edit { try app.editor.setTags(id, tags) }
                    }
                    .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    .textInputAutocapitalization(.never)
                }
                NavigationLink {
                    MoveView(id: id)
                } label: {
                    LabeledContent("場所", value: placeText(task))
                }
            }

            Section("メモ") {
                CommitTextField("メモ", value: task.body, multiline: true) { text in
                    app.edit { try app.editor.setBody(id, text) }
                }
            }

            Section {
                if task.archived {
                    Button("アーカイブから戻す", systemImage: "tray.and.arrow.up") {
                        app.edit { try app.editor.unarchive(id) }
                    }
                } else {
                    Button("アーカイブ", systemImage: "archivebox", role: .destructive) {
                        app.archive(task)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle("タスク")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Its file, or the title of the task above it.
    private func placeText(_ task: TaskItem) -> String {
        switch task.parent {
        case .file(let f): return f
        case .task(let p): return app.model.tasks[p]?.title ?? ""
        }
    }
}

private func fieldName(_ field: Field) -> LocalizedStringKey {
    switch field {
    case .title: "タイトル"
    case .body: "メモ"
    case .todo: "状態"
    case .priority: "優先度"
    case .tags: "タグ"
    case .scheduled: "予定"
    case .deadline: "期限"
    case .parent: "場所"
    case .archived: "アーカイブ"
    }
}

/// A field whose candidates disagree: every value with the device and time
/// that made it, the shown one marked, and a button to keep each.
private struct ConflictSection: View {
    @Environment(AppModel.self) private var app
    let taskID: TaskID
    let conflict: FieldConflict

    var body: some View {
        Section {
            ForEach(conflict.candidates, id: \.eventID) { candidate in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(describe(candidate.value))
                        Text(origin(candidate))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("これにする") {
                        app.edit {
                            try app.editor.resolve(taskID, conflict.field, choosing: candidate.eventID)
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("choose.\(describe(candidate.value))")
                    .accessibilityValue(candidate.device)
                }
            }
        } header: {
            Label {
                Text("\(Text(fieldName(conflict.field)))が端末ごとに違います")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .textCase(nil)
        } footer: {
            Text("残したい値を選んでください。")
        }
    }

    private func origin(_ candidate: ConflictCandidate) -> String {
        let parts = (candidate.isShown ? ["表示中"] : []) + [candidate.device, candidate.at.display]
        return parts.joined(separator: " · ")
    }

    private func describe(_ value: FieldValue) -> String {
        switch value {
        case .title(let s), .body(let s), .parent(let s): return s
        case .todo(let s), .scheduled(let s), .deadline(let s): return s ?? "なし"
        case .priority(let p): return p?.rawValue ?? "なし"
        case .tags(let t): return t.isEmpty ? "なし" : t.joined(separator: " ")
        case .archived(let a): return a ? "アーカイブ済み" : "アーカイブしていない"
        }
    }
}

/// A text field that sends its text when the user finishes, by return or by
/// leaving the field.
struct CommitTextField: View {
    let prompt: String
    let value: String
    var multiline = false
    let commit: (String) -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(
        _ prompt: String, value: String, multiline: Bool = false,
        commit: @escaping (String) -> Void
    ) {
        self.prompt = prompt
        self.value = value
        self.multiline = multiline
        self.commit = commit
        _draft = State(initialValue: value)
    }

    var body: some View {
        field
            .focused($focused)
            .onChange(of: value) { _, new in draft = new }
            .onChange(of: focused) { _, now in
                if !now && draft != value { commit(draft) }
            }
    }

    @ViewBuilder private var field: some View {
        if multiline {
            TextEditor(text: $draft)
                .frame(minHeight: 100)
        } else {
            TextField(prompt, text: $draft, axis: .vertical)
                .onSubmit { commit(draft) }
        }
    }
}

/// 期限 or 予定: the date, an optional time and a repeat; or a button to add one.
private struct DateRow: View {
    @Environment(AppModel.self) private var app
    let title: LocalizedStringKey
    let id: String
    let stamp: OrgTimestamp?
    let set: (OrgTimestamp?) -> Void

    var body: some View {
        if let stamp {
            HStack {
                DatePicker(
                    title,
                    selection: Binding(
                        get: { stamp.date.start },
                        set: { set(stamp.moved(to: CivilDate($0))) }),
                    displayedComponents: .date)
                Button("\(Text(title))を消す", systemImage: "xmark.circle.fill") { set(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
            Toggle(
                "時刻",
                isOn: Binding(
                    get: { stamp.time != nil },
                    set: { on in
                        set(stamp.with(time: on ? OrgTimestamp.Time(hour: 9, minute: 0) : nil))
                    }))
            if let time = stamp.time {
                DatePicker(
                    "開始",
                    selection: Binding(
                        get: { time.on(stamp.date.start) },
                        set: { d in
                            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                            set(stamp.with(time: OrgTimestamp.Time(hour: c.hour!, minute: c.minute!)))
                        }),
                    displayedComponents: .hourAndMinute)
            }
            Picker(
                "繰り返し",
                selection: Binding(
                    get: { RepeatChoice(stamp.repeater) },
                    set: { set(stamp.with(repeater: $0.repeater)) })
            ) {
                ForEach(RepeatChoice.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if let other = stamp.repeater, RepeatChoice(other) == .none {
                LabeledContent("繰り返し（Org）", value: other.cookie)
            }
        } else {
            Button("\(Text(title))を追加", systemImage: "plus.circle") {
                set(app.today.stamp)
            }
            .accessibilityIdentifier("add-date.\(id)")
        }
    }
}

/// Where a task can go: the top of a file, or under a task that is not itself
/// or below it.
private struct MoveView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: TaskID

    var body: some View {
        let below = Set(app.model.descendants(of: id))
        List {
            Section("ファイルの先頭") {
                ForEach(app.files, id: \.self) { file in
                    Button(file) { move(.file(file)) }
                }
            }
            Section("タスクの下") {
                ForEach(app.activeTasks.filter { $0.id != id && !below.contains($0.id) }, id: \.id) { t in
                    Button(t.title) { move(.task(t.id)) }
                }
            }
        }
        .navigationTitle("場所")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func move(_ parent: Parent) {
        app.edit { try app.editor.move(id, to: parent) }
        dismiss()
    }
}
