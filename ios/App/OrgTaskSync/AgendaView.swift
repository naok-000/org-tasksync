import SwiftUI
import TaskSyncCore

struct AgendaView: View {
    @Environment(AppModel.self) private var app
    @State private var capturing = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct DayGroup: Identifiable {
        let id: String
        let title: String
        /// The date in words under a relative title, such as `Sunday, December 6`.
        let subtitle: String?
        var items: [AgendaItem]
    }

    /// Overdue, Today, Tomorrow, then one section for each later day, in the
    /// agenda's own order. Finished tasks are left out.
    private var sections: [DayGroup] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var out: [DayGroup] = []
        for item in app.model.agenda() where item.task.todo != "DONE" && item.task.todo != "CANCELLED" {
            let days = calendar.dateComponents([.day], from: today, to: item.date.dayStart).day ?? 0
            if out.last?.id == groupID(days: days) {
                out[out.count - 1].items.append(item)
            } else {
                out.append(group(days: days, date: item.date.dayStart, first: item))
            }
        }
        return out
    }

    private func groupID(days: Int) -> String { days < 0 ? "overdue" : "day-\(days)" }

    /// The heading of a day: relative words for the next two days, the weekday
    /// within the week, and the date after that.
    private func group(days: Int, date: Date, first: AgendaItem) -> DayGroup {
        let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        let longDate =
            sameYear
            ? date.formatted(.dateTime.month(.wide).day())
            : date.formatted(.dateTime.month(.wide).day().year())
        let weekday = date.formatted(.dateTime.weekday(.wide))
        let (title, subtitle): (String, String?) =
            switch days {
            case ..<0: ("Overdue", nil)
            case 0: ("Today", "\(weekday), \(longDate)")
            case 1: ("Tomorrow", "\(weekday), \(longDate)")
            case 2...6: (weekday, longDate)
            default: (longDate, weekday)
            }
        return DayGroup(id: groupID(days: days), title: title, subtitle: subtitle, items: [first])
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.items, id: \.task.id) { item in
                            AgendaRow(item: item, isOverdue: section.id == "overdue")
                        }
                    } header: {
                        let layout =
                            typeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                        layout {
                            Text(section.title)
                            if let subtitle = section.subtitle {
                                Text(subtitle)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .headerProminence(.increased)
            .overlay {
                if sections.isEmpty {
                    ContentUnavailableView(
                        "Nothing Scheduled", systemImage: "calendar",
                        description: Text("Tasks with a SCHEDULED or DEADLINE date show up here."))
                }
            }
            .refreshable { await app.sync() }
            .navigationTitle("Agenda")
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

private struct AgendaRow: View {
    @Environment(AppModel.self) private var app
    let item: AgendaItem
    let isOverdue: Bool

    /// `Due` for a deadline; on an overdue item also the date, and
    /// `Scheduled` for a scheduled one.
    private var note: String? {
        guard isOverdue else { return item.kind == .deadline ? "Due" : nil }
        let date = item.date.dayStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return "\(item.kind == .deadline ? "Due" : "Scheduled") \(date)"
    }

    /// The keyword after the task's own in the setting, or none after the last.
    private var nextKeyword: String? {
        let all = app.todoKeywords
        guard let current = item.task.todo, let i = all.firstIndex(of: current) else {
            return all.first
        }
        return i + 1 < all.count ? all[i + 1] : nil
    }

    var body: some View {
        NavigationLink(value: item.task.id) {
            TaskRow(task: item.task, time: item.date.timeText, note: note, isOverdue: isOverdue)
        }
        .swipeActions(edge: .leading) {
            Button(nextKeyword ?? "No keyword") {
                app.edit { try app.editor.setTodo(item.task.id, nextKeyword) }
            }
            .tint(.green)
        }
        .swipeActions(edge: .trailing) {
            Button("Archive", systemImage: "archivebox") {
                app.edit { try app.editor.archive(item.task.id) }
            }
            .tint(.indigo)
        }
    }
}
