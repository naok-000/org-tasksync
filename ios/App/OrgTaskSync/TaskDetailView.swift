import SwiftUI
import TaskSyncCore

struct TaskDetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: TaskID
    @State private var addingChild = false

    var body: some View {
        if let task = app.model.tasks[id] {
            content(task)
        } else {
            ContentUnavailableView("Task not found", systemImage: "questionmark.folder")
        }
    }

    private func content(_ task: TaskItem) -> some View {
        let conflicts = app.model.conflictList().first { $0.task.id == id }?.fields ?? []
        return List {
            ForEach(conflicts, id: \.field) { ConflictSection(taskID: id, conflict: $0) }

            Section("Title") {
                CommitTextField("Title", value: task.title) { text in
                    if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        app.edit { try app.editor.setTitle(id, text) }
                    }
                }
            }

            Section {
                Picker(
                    "Keyword",
                    selection: Binding(
                        get: { task.todo },
                        set: { k in app.edit { try app.editor.setTodo(id, k) } })
                ) {
                    Text("None").tag(String?.none)
                    ForEach(app.todoKeywords, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                Picker(
                    "Priority",
                    selection: Binding(
                        get: { task.priority },
                        set: { p in app.edit { try app.editor.setPriority(id, p) } })
                ) {
                    Text("None").tag(Priority?.none)
                    ForEach(Priority.allCases, id: \.self) { Text($0.rawValue).tag(Priority?.some($0)) }
                }
                LabeledContent("Tags") {
                    CommitTextField("None", value: task.tags.joined(separator: " ")) { text in
                        let tags = text.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
                        app.edit { try app.editor.setTags(id, tags) }
                    }
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                }
            }

            Section("Dates") {
                DateRow(title: "Scheduled", stamp: task.scheduled) { stamp in
                    app.edit { try app.editor.setScheduled(id, stamp) }
                }
                DateRow(title: "Deadline", stamp: task.deadline) { stamp in
                    app.edit { try app.editor.setDeadline(id, stamp) }
                }
            }

            Section("Notes") {
                CommitTextField("Notes", value: task.body, multiline: true) { text in
                    app.edit { try app.editor.setBody(id, text) }
                }
            }

            Section {
                NavigationLink("Move") { MoveView(id: id) }
                Button("Add child", systemImage: "plus") { addingChild = true }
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
                VStack(alignment: .leading, spacing: 4) {
                    Text(describe(candidate.value))
                        .font(.body)
                    Text("\(candidate.device) · \(candidate.at.display)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Keep this") {
                        app.edit {
                            try app.editor.resolve(taskID, conflict.field, choosing: candidate.eventID)
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 2)
                }
                .padding(.vertical, 2)
                .listRowBackground(Color.orange.opacity(0.15))
            }
        } header: {
            Label("Conflict in \(conflict.field.rawValue.capitalized)", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
                .textCase(nil)
        } footer: {
            Text("Edits made on different devices disagree. Keep the value you want.")
        }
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
    let stamp: OrgTimestamp?
    let set: (OrgTimestamp?) -> Void

    var body: some View {
        if let stamp {
            HStack {
                DatePicker(
                    title,
                    selection: Binding(
                        get: { stamp.dayStart },
                        set: { set(OrgTimestamp(date: $0, keepingTimeOf: stamp)) }),
                    displayedComponents: .date)
                if let t = stamp.timeText {
                    Text(t).foregroundStyle(.secondary)
                }
                Button("Clear \(title)", systemImage: "xmark.circle.fill") { set(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        } else {
            Button("Set \(title)", systemImage: "calendar.badge.plus") {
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
