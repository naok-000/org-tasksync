import SwiftUI
import TaskSyncCore

/// The search tab: every task whose title, tags or notes contain the text,
/// active ones first.
struct SearchView: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""

    private var results: (active: [TaskItem], archived: [TaskItem]) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return ([], []) }
        let found = app.model.tasks.values
            .filter {
                $0.title.localizedStandardContains(q) || $0.body.localizedStandardContains(q)
                    || $0.tags.contains { $0.localizedStandardContains(q) }
            }
            .sorted { ($0.title, $0.id) < ($1.title, $1.id) }
        return (found.filter { !$0.archived }, found.filter(\.archived))
    }

    var body: some View {
        NavigationStack {
            let results = results
            List {
                if !results.active.isEmpty {
                    Section("Tasks") {
                        ForEach(results.active, id: \.id) { task in
                            NavigationLink(value: task.id) { TaskRow(task: task) }
                        }
                    }
                }
                if !results.archived.isEmpty {
                    Section("Archived") {
                        ForEach(results.archived, id: \.id) { task in
                            NavigationLink(value: task.id) { TaskRow(task: task) }
                        }
                    }
                }
            }
            .overlay {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ContentUnavailableView(
                        "Search Tasks", systemImage: "magnifyingglass",
                        description: Text("Find a task by its title, a tag, or its notes."))
                } else if results.active.isEmpty && results.archived.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search")
            .navigationDestination(for: TaskID.self) { TaskDetailView(id: $0) }
            .searchable(text: $query, prompt: "Titles, tags and notes")
        }
    }
}
