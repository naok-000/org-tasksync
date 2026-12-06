import SwiftUI
import TaskSyncCore

struct TaskDetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: TaskID
    @State private var addingChild = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let task = app.model.tasks[id] {
            content(task)
        } else {
            ContentUnavailableView("Task not found", systemImage: "questionmark.folder")
        }
    }

    /// Where the task sits, one level up: its file or its parent's title.
    private func place(_ task: TaskItem) -> String? {
        switch task.parent {
        case .file(let f): return "In \(f)"
        case .task(let p): return app.model.tasks[p].map { "Under \($0.title)" }
        }
    }

    private func content(_ task: TaskItem) -> some View {
        let conflicts = app.model.conflictList().first { $0.task.id == id }?.fields ?? []
        return Form {
            ForEach(conflicts, id: \.field) { ConflictSection(taskID: id, conflict: $0) }

            Section {
                CommitTextField("Title", value: task.title) { text in
                    if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        app.edit { try app.editor.setTitle(id, text) }
                    }
                }
                .font(.title3.weight(.semibold))
            } footer: {
                if let text = place(task) { Text(text) }
            }

            Section {
                Picker(
                    selection: Binding(
                        get: { task.todo },
                        set: { k in app.edit { try app.editor.setTodo(id, k) } })
                ) {
                    Text("None").tag(String?.none)
                    ForEach(app.todoKeywords, id: \.self) { Text($0).tag(String?.some($0)) }
                } label: {
                    Label("Keyword", systemImage: "checklist")
                }
                Picker(
                    selection: Binding(
                        get: { task.priority },
                        set: { p in app.edit { try app.editor.setPriority(id, p) } })
                ) {
                    Text("None").tag(Priority?.none)
                    ForEach(Priority.allCases, id: \.self) { Text($0.rawValue).tag(Priority?.some($0)) }
                } label: {
                    Label("Priority", systemImage: "exclamationmark.circle")
                }
                LabeledContent {
                    CommitTextField("None", value: task.tags.joined(separator: " ")) { text in
                        let tags = text.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
                        app.edit { try app.editor.setTags(id, tags) }
                    }
                    .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                    .textInputAutocapitalization(.never)
                } label: {
                    Label("Tags", systemImage: "tag")
                }
            }

            Section {
                DateRow(title: "Scheduled", symbol: "calendar", stamp: task.scheduled) { stamp in
                    app.edit { try app.editor.setScheduled(id, stamp) }
                }
                DateRow(title: "Deadline", symbol: "flag", stamp: task.deadline) { stamp in
                    app.edit { try app.editor.setDeadline(id, stamp) }
                }
            }

            Section("Notes") {
                CommitTextField("Notes", value: task.body, multiline: true) { text in
                    app.edit { try app.editor.setBody(id, text) }
                }
            }

            Section {
                NavigationLink { MoveView(id: id) } label: { Label("Move", systemImage: "folder") }
                Button("Add Child", systemImage: "plus") { addingChild = true }
                if task.archived {
                    Button("Unarchive", systemImage: "tray.and.arrow.up") {
                        app.edit { try app.editor.unarchive(id) }
                    }
                } else {
                    Button("Archive", systemImage: "archivebox", role: .destructive) {
                        app.edit { try app.editor.archive(id) }
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle("Task")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $addingChild) { CaptureView(parent: .task(id)) }
    }
}

/// A field whose candidates disagree: every value with the device and time
/// that made it, and a button to keep each.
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
                    Button("Keep this") {
                        app.edit {
                            try app.editor.resolve(taskID, conflict.field, choosing: candidate.eventID)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        } header: {
            Label {
                Text("Conflict in \(conflict.field.rawValue.capitalized)")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } footer: {
            Text("This field was changed on more than one device. Keep the value you want.")
        }
        .headerProminence(.increased)
    }

    private func origin(_ candidate: ConflictCandidate) -> String {
        let parts = (candidate.isShown ? ["Shown"] : []) + [candidate.device, candidate.at.display]
        return parts.joined(separator: " · ")
    }

    private func describe(_ value: FieldValue) -> String {
        switch value {
        case .title(let s), .body(let s), .parent(let s): return s
        case .todo(let s), .scheduled(let s), .deadline(let s): return s ?? "None"
        case .priority(let p): return p?.rawValue ?? "None"
        case .tags(let t): return t.isEmpty ? "None" : t.joined(separator: " ")
        case .archived(let a): return a ? "Archived" : "Not archived"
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

/// SCHEDULED or DEADLINE: a date picker with a clear button, or a button to set one.
private struct DateRow: View {
    let title: String
    let symbol: String
    let stamp: OrgTimestamp?
    let set: (OrgTimestamp?) -> Void

    var body: some View {
        if let stamp {
            HStack {
                DatePicker(
                    selection: Binding(
                        get: { stamp.dayStart },
                        set: { set(OrgTimestamp(date: $0, keepingTimeOf: stamp)) }),
                    displayedComponents: .date
                ) {
                    Label {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(title)
                            if let t = stamp.timeText {
                                Text(t)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: symbol)
                    }
                }
                Button("Clear \(title)", systemImage: "xmark.circle.fill") { set(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        } else {
            Button("Set \(title)", systemImage: symbol) {
                set(OrgTimestamp(date: Date(), keepingTimeOf: nil))
            }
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
            Section("Top level of") {
                ForEach(app.files, id: \.self) { file in
                    Button(file) { move(.file(file)) }
                }
            }
            Section("Under") {
                ForEach(app.activeTasks.filter { $0.id != id && !below.contains($0.id) }, id: \.id) { t in
                    Button(t.title) { move(.task(t.id)) }
                }
            }
        }
        .navigationTitle("Move")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func move(_ parent: Parent) {
        app.edit { try app.editor.move(id, to: parent) }
        dismiss()
    }
}
