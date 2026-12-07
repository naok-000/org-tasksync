import SwiftUI
import TaskSyncCore

/// ファイル別: the outline of active tasks by file, with disclosure for children.
struct FilesView: View {
    @Environment(AppModel.self) private var app
    @State private var collapsed: Set<TaskID> = []

    private var files: [(name: String, roots: [OutlineNode])] {
        var out: [(name: String, roots: [OutlineNode])] = []
        for node in app.model.outline() {
            let name: String
            if case .file(let f) = node.task.parent { name = f } else { name = "その他" }
            if out.last?.name == name {
                out[out.count - 1].roots.append(node)
            } else {
                out.append((name, [node]))
            }
        }
        return out
    }

    var body: some View {
        List {
            ForEach(files, id: \.name) { file in
                Section {
                    OutlineRows(nodes: file.roots, collapsed: $collapsed)
                } header: {
                    Label(file.name, systemImage: "doc.text")
                }
            }
        }
        .headerProminence(.increased)
        .navigationTitle("ファイル別")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct OutlineRows: View {
    let nodes: [OutlineNode]
    @Binding var collapsed: Set<TaskID>

    var body: some View {
        ForEach(nodes, id: \.task.id) { node in
            if node.children.isEmpty {
                TaskRow(task: node.task)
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
                    TaskRow(task: node.task)
                }
            }
        }
    }
}

struct ArchivedView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            Section {
                ForEach(app.model.archived(), id: \.id) { task in
                    NavigationLink(value: Route.task(task.id)) {
                        HStack(spacing: 8) {
                            Text(task.title).foregroundStyle(.secondary)
                            if task.hasConflict {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel("競合あり")
                            }
                        }
                    }
                    .accessibilityIdentifier("row.\(task.title)")
                    .swipeActions(edge: .trailing) {
                        Button("戻す", systemImage: "tray.and.arrow.up") {
                            app.edit { try app.editor.unarchive(task.id) }
                        }
                        .tint(.indigo)
                        .accessibilityIdentifier("unarchive")
                    }
                }
            } footer: {
                if !app.model.archived().isEmpty { Text("左にスワイプすると、アーカイブから戻せます。") }
            }
        }
        .overlay {
            if app.model.archived().isEmpty {
                ContentUnavailableView(
                    "アーカイブはありません", systemImage: "archivebox",
                    description: Text("アーカイブしたタスクがここに並びます。"))
            }
        }
        .navigationTitle("アーカイブ")
        .navigationBarTitleDisplayMode(.inline)
    }
}
