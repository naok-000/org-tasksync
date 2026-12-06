import SwiftUI
import TaskSyncCore

struct TasksView: View {
    @Environment(AppModel.self) private var app
    @State private var capturing = false
    @State private var collapsed: Set<TaskID> = []

    /// The active tasks' outline, one group for each file.
    private var files: [(name: String, roots: [OutlineNode])] {
        var out: [(name: String, roots: [OutlineNode])] = []
        for node in app.model.outline() {
            let name: String
            if case .file(let f) = node.task.parent { name = f } else { name = "Other" }
            if out.last?.name == name {
                out[out.count - 1].roots.append(node)
            } else {
                out.append((name, [node]))
            }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(files, id: \.name) { file in
                    Section {
                        OutlineRows(nodes: file.roots, collapsed: $collapsed)
                    } header: {
                        Label(file.name, systemImage: "doc.text")
                    }
                }
                Section {
                    NavigationLink {
                        ArchivedView()
                    } label: {
                        LabeledContent {
                            Text("\(app.model.archived().count)")
                        } label: {
                            Label("Archived", systemImage: "archivebox")
                        }
                    }
                }
            }
            .refreshable { await app.sync() }
            .navigationTitle("Tasks")
            .navigationDestination(for: TaskID.self) { TaskDetailView(id: $0) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Capture", systemImage: "plus") { capturing = true }
                }
            }
            .sheet(isPresented: $capturing) { CaptureView(parent: nil) }
        }
    }
}

private struct OutlineRows: View {
    let nodes: [OutlineNode]
    @Binding var collapsed: Set<TaskID>

    var body: some View {
        ForEach(nodes, id: \.task.id) { node in
            if node.children.isEmpty {
                row(node)
            } else {
                DisclosureGroup(
                    isExpanded: Binding(
                        get: { !collapsed.contains(node.task.id) },
                        set: { open in
                            if open { collapsed.remove(node.task.id) } else { collapsed.insert(node.task.id) }
                        })
                ) {
                    OutlineRows(nodes: node.children, collapsed: $collapsed)
                } label: {
                    row(node)
                }
            }
        }
    }

    private func row(_ node: OutlineNode) -> some View {
        NavigationLink(value: node.task.id) { TaskRow(task: node.task) }
    }
}

struct ArchivedView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            Section {
                ForEach(app.model.archived(), id: \.id) { task in
                    NavigationLink(value: task.id) { TaskRow(task: task) }
                        .swipeActions(edge: .trailing) {
                            Button("Unarchive", systemImage: "tray.and.arrow.up") {
                                app.edit { try app.editor.unarchive(task.id) }
                            }
                            .tint(.indigo)
                        }
                }
            } footer: {
                Text("Swipe a task to unarchive it.")
            }
        }
        .overlay {
            if app.model.archived().isEmpty {
                ContentUnavailableView(
                    "Nothing Archived", systemImage: "archivebox",
                    description: Text("Archived tasks show up here, to unarchive."))
            }
        }
        .navigationTitle("Archived")
        .navigationBarTitleDisplayMode(.inline)
    }
}
