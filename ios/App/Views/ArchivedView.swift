import SwiftUI
import TaskSyncCore

/// Archived headings, newest first, with a way back.
struct ArchivedView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let nodes = model.state.archivedNodes
        List(nodes) { node in
            NavigationLink(value: node.id) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.title)
                    Text(model.path(of: node.id))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .swipeActions(edge: .trailing) {
                Button {
                    withAnimation { model.unarchive(node) }
                } label: {
                    Label("元に戻す", systemImage: "arrow.uturn.backward")
                }
                .tint(.blue)
            }
        }
        .overlay {
            if nodes.isEmpty {
                ContentUnavailableView("アーカイブしたタスクはありません", systemImage: "archivebox")
            }
        }
        .navigationTitle("アーカイブ済み")
        .navigationBarTitleDisplayMode(.inline)
    }
}
