import SwiftUI
import TaskSyncCore

struct AgendaView: View {
    @Environment(AppModel.self) private var app
    @State private var capturing = false

    private struct DayGroup: Identifiable {
        let id: String
        let title: String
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
            let (id, title) = heading(days: days, date: item.date.dayStart)
            if out.last?.id == id {
                out[out.count - 1].items.append(item)
            } else {
                out.append(DayGroup(id: id, title: title, items: [item]))
            }
        }
        return out
    }

    private func heading(days: Int, date: Date) -> (id: String, title: String) {
        switch days {
        case ..<0: return ("overdue", "Overdue")
        case 0: return ("today", "Today")
        case 1: return ("tomorrow", "Tomorrow")
        default: return ("day-\(days)", date.formatted(.dateTime.weekday(.wide).month().day()))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.items, id: \.task.id) { item in
                            AgendaRow(item: item, showsDate: section.id == "overdue")
                        }
                    } header: {
                        Text(section.title)
                    }
                }
            }
            .overlay {
                if sections.isEmpty {
                    ContentUnavailableView(
                        "Nothing scheduled", systemImage: "calendar",
                        description: Text("Tasks with a SCHEDULED or DEADLINE date show here."))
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
    let showsDate: Bool

    private var detail: String {
        var parts = [item.kind == .deadline ? "Deadline" : "Scheduled"]
        if showsDate { parts.append(item.date.dayStart.formatted(.dateTime.month(.abbreviated).day())) }
        if let t = item.date.timeText { parts.append(t) }
        return parts.joined(separator: " · ")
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
            TaskRow(task: item.task, detail: detail)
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
