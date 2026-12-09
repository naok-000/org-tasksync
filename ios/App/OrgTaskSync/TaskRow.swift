import SwiftUI
import TaskSyncCore

/// A task in a list, with only what it takes to choose it: the done circle,
/// the time when the task has one (and the day, in the later list), and the
/// title. The one extra mark is ▲ on a task with a conflict, because that
/// needs action.
struct TaskRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    let task: TaskItem
    var time: OrgTimestamp.Time?
    /// The day, for a list that does not put the task under it: the tasks
    /// more than a week ahead.
    var date: String?

    private var when: String? {
        let parts = [date, time?.text].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var finished: Bool { app.isFinished(task) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button {
                app.toggleDone(task)
            } label: {
                Image(systemName: finished ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(finished ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(finished ? "未完了に戻す" : "完了にする")
            .accessibilityIdentifier("done.\(task.title)")

            NavigationLink(value: Route.task(task.id)) {
                content
            }
            .accessibilityIdentifier("row.\(task.title)")
        }
    }

    private var content: some View {
        let layout =
            typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            layout {
                if let when {
                    Text(when)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        // Beside the title, the title wraps, never the day
                        // and time. Above it, at accessibility sizes, they
                        // may wrap rather than run off the screen.
                        .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
                }
                Text(task.title)
                    .foregroundStyle(finished ? Color.secondary : Color.primary)
                    .strikethrough(finished)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if task.hasConflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("競合あり")
            }
        }
    }
}

/// Where a navigation push goes.
enum Route: Hashable {
    case task(TaskID)
    case files
    case archive
    case settings
}
