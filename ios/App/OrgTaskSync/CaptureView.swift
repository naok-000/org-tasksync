import SwiftUI
import TaskSyncCore

extension AppModel {
    /// The files tasks sit in, and the inbox a new task goes to by default.
    var files: [String] {
        var names: Set<String> = ["inbox.org"]
        for t in model.tasks.values { if case .file(let f) = t.parent { names.insert(f) } }
        return names.sorted()
    }

    var activeTasks: [TaskItem] {
        model.tasks.values.filter { !$0.archived }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }
}

/// The sheet that makes a new task, at the top of a file or under a task.
struct CaptureView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var place: Parent
    @State private var todo: String? = "TODO"
    @State private var scheduled: Date?
    @State private var deadline: Date?
    @FocusState private var titleFocused: Bool

    /// `parent` is where the task goes, or nil for the inbox.
    init(parent: Parent?) {
        _place = State(initialValue: parent ?? .file("inbox.org"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                        .focused($titleFocused)
                        .submitLabel(.done)
                }
                Section {
                    Picker(selection: $place) {
                        Section("Files") {
                            ForEach(app.files, id: \.self) { Text($0).tag(Parent.file($0)) }
                        }
                        Section("Under task") {
                            ForEach(app.activeTasks, id: \.id) { Text($0.title).tag(Parent.task($0.id)) }
                        }
                    } label: {
                        Label("Place", systemImage: "folder")
                    }
                    Picker(selection: $todo) {
                        Text("None").tag(String?.none)
                        ForEach(app.todoKeywords, id: \.self) { Text($0).tag(String?.some($0)) }
                    } label: {
                        Label("Keyword", systemImage: "checklist")
                    }
                }
                Section {
                    OptionalDate(title: "Scheduled", symbol: "calendar", date: $scheduled)
                    OptionalDate(title: "Deadline", symbol: "flag", date: $deadline)
                }
            }
            .navigationTitle("New Task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", systemImage: "checkmark", role: .confirm) {
                        app.edit {
                            _ = try app.editor.capture(
                                title: title.trimmingCharacters(in: .whitespaces), in: place,
                                todo: todo, scheduled: scheduled.flatMap { OrgTimestamp(date: $0, keepingTimeOf: nil) },
                                deadline: deadline.flatMap { OrgTimestamp(date: $0, keepingTimeOf: nil) })
                        }
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { titleFocused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

/// A toggle that reveals a date picker.
private struct OptionalDate: View {
    let title: String
    let symbol: String
    @Binding var date: Date?

    var body: some View {
        Toggle(isOn: Binding(get: { date != nil }, set: { date = $0 ? Date() : nil })) {
            Label(title, systemImage: symbol)
        }
        if let current = date {
            DatePicker(
                "\(title) date",
                selection: Binding(get: { current }, set: { date = $0 }),
                displayedComponents: .date)
        }
    }
}
