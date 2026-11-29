import SwiftUI
import TaskSyncCore

struct TaskRow: View {
    let item: AgendaItem
    var onComplete: () -> Void

    private var node: TaskNode { item.node }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onComplete) {
                Image(systemName: "circle")
                    .font(.title3)
                    .foregroundStyle(node.priority == "A" ? Color.red : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("完了にする")

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if node.priority == "A" {
                        Text("A")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .background(Capsule().fill(.red))
                            .accessibilityLabel("優先度 A")
                    }
                    Text(node.title.isEmpty ? "（タイトルなし）" : node.title)
                        .lineLimit(2)
                    if let p = node.priority, p != "A" {
                        Text(p)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("優先度 \(p)")
                    }
                }
                meta
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var meta: some View {
        let tags = node.tags
        if item.dateLabel != nil || node.isRepeating || !tags.isEmpty {
            HStack(spacing: 8) {
                if let label = item.dateLabel {
                    Text(label)
                        .foregroundStyle(item.isOverdue ? Color.red : Color.secondary)
                }
                if node.isRepeating {
                    Image(systemName: "repeat")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("繰り返し")
                }
                ForEach(tags.prefix(2), id: \.self) { tag in
                    Text("#\(tag)")
                        .foregroundStyle(.secondary)
                }
                if tags.count > 2 {
                    Text("+\(tags.count - 2)")
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.caption)
            .lineLimit(1)
        }
    }
}
