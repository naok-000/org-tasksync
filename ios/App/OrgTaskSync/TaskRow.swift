import SwiftUI
import TaskSyncCore

/// The TODO keyword as a small capsule, tinted by what it means and always
/// spelled out, so colour is never the only cue.
struct KeywordBadge: View {
    let keyword: String

    var body: some View {
        Text(keyword)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.15), in: .capsule)
    }

    private var tint: Color {
        switch keyword {
        case "TODO": return .blue
        case "DONE": return .green
        default: return .gray
        }
    }
}

/// The org priority as one to three exclamation marks, as Reminders shows it.
struct PriorityMark: View {
    let priority: Priority

    var body: some View {
        Image(systemName: symbol)
            .fontWeight(.semibold)
            .accessibilityLabel("Priority \(priority.rawValue)")
    }

    private var symbol: String {
        switch priority {
        case .a: return "exclamationmark.3"
        case .b: return "exclamationmark.2"
        case .c: return "exclamationmark"
        }
    }
}

/// One task in a list: the title, with the agenda's time at its trailing
/// end, then a quieter line with the keyword, priority, the agenda's note and
/// the tags. At accessibility text sizes the time moves under the title and
/// the note and tags under the keyword.
struct TaskRow: View {
    let task: TaskItem
    /// The agenda's time of day.
    var time: String?
    /// The agenda's note about the date, such as `Due`.
    var note: String?
    /// The note is about a date that has passed.
    var isOverdue = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isFinished: Bool { task.todo == "DONE" || task.todo == "CANCELLED" }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                titleLine
                metaLine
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

    private var titleLine: some View {
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            Text(task.title)
                .font(.body)
                .foregroundStyle(isFinished ? Color.secondary : Color.primary)
                .strikethrough(isFinished)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let time {
                Text(time)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var detail: Text? {
        var parts: [Text] = []
        if let note {
            parts.append(Text(note).foregroundStyle(isOverdue ? Color.red : Color.secondary))
        }
        if !task.tags.isEmpty {
            parts.append(Text(task.tags.map { "#\($0)" }.joined(separator: " ")))
        }
        guard let first = parts.first else { return nil }
        return parts.dropFirst().reduce(first) { $0 + Text(" · ") + $1 }
    }

    @ViewBuilder private var metaLine: some View {
        if task.todo != nil || task.priority != nil || detail != nil {
            let layout =
                typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
            layout {
                if task.todo != nil || task.priority != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let todo = task.todo {
                            KeywordBadge(keyword: todo)
                        }
                        if let priority = task.priority {
                            PriorityMark(priority: priority)
                        }
                    }
                }
                if let detail {
                    detail
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }
}
