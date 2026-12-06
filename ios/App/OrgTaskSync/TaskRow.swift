import SwiftUI
import TaskSyncCore

/// The keyword in front of a title, coloured by what it means and always
/// spelled out, so colour is never the only cue.
struct KeywordBadge: View {
    let keyword: String

    var body: some View {
        Text(keyword)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
    }

    private var color: Color {
        switch keyword {
        case "TODO": return .red
        case "DONE": return .green
        default: return .secondary
        }
    }
}

/// One task in a list: keyword, title, then tags, priority and a note about
/// where it stands. `detail` is the agenda's date line.
struct TaskRow: View {
    let task: TaskItem
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let todo = task.todo {
                KeywordBadge(keyword: todo)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(.body)
                    .strikethrough(task.todo == "DONE" || task.todo == "CANCELLED")
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !task.tags.isEmpty || task.priority != nil {
                    HStack(spacing: 8) {
                        if let p = task.priority {
                            Text("Priority \(p.rawValue)")
                        }
                        if !task.tags.isEmpty {
                            Label(task.tags.joined(separator: ", "), systemImage: "tag")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if task.hasConflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Conflict")
            }
            if task.isUnsent {
                Image(systemName: "arrow.up.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Not sent yet")
            }
        }
    }
}
