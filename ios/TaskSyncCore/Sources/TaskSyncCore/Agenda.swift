/// One file and one tag the agenda is narrowed to, as org-agenda narrows by
/// category and tag. Both set means both must match.
public struct AgendaFilter: Equatable {
    public var file: String?
    public var tag: String?

    public init(file: String? = nil, tag: String? = nil) {
        self.file = file
        self.tag = tag
    }

    public var isEmpty: Bool { file == nil && tag == nil }
}

public enum AgendaSectionKind: Hashable {
    /// Dated tasks before today.
    case overdue
    /// A day from today (`offset` 0) to a week from today (7).
    case day(offset: Int, date: CivilDate)
    /// Dated tasks more than seven days ahead.
    case later
    /// Active TODO tasks with no SCHEDULED or DEADLINE date.
    case undated
}

public struct AgendaEntry: Equatable {
    public let task: TaskItem
    /// The date it is listed under (the earlier of SCHEDULED and DEADLINE);
    /// nil for an undated task.
    public let date: OrgTimestamp?
    /// The clock time, only when the stamp has one.
    public var time: OrgTimestamp.Time? { date?.time }
}

public struct AgendaSection: Equatable {
    public let kind: AgendaSectionKind
    public let entries: [AgendaEntry]
}

public struct FileCount: Equatable {
    public let name: String
    public let count: Int
}

public struct TagCount: Equatable {
    public let name: String
    public let count: Int
}

/// What the filter menu offers: the files, and the tags in use, most used
/// first, each with the number of agenda tasks it holds.
public struct FilterChoices: Equatable {
    public let files: [FileCount]
    public let tags: [TagCount]
}

extension TaskModel {
    /// The file a task sits in: its own, or that of the nearest ancestor that
    /// has one. Nil for a task that hangs under an unknown task.
    public func file(of task: TaskID) -> String? {
        var seen: Set<TaskID> = []
        var current = task
        while let t = tasks[current], seen.insert(current).inserted {
            switch t.parent {
            case .file(let f): return f
            case .task(let p): current = p
            }
        }
        return nil
    }

    private struct Placed {
        let kind: AgendaSectionKind
        let entry: AgendaEntry
    }

    /// Every task the agenda can show, unfiltered, with its section.
    private func placed(today: CivilDate, finished: Set<String>) -> [Placed] {
        var out: [Placed] = []
        for item in agenda() where !isFinished(item.task, finished) {
            let days = today.days(to: item.date.date)
            let kind: AgendaSectionKind
            switch days {
            case ..<0: kind = .overdue
            case 0...7: kind = .day(offset: days, date: item.date.date)
            default: kind = .later
            }
            out.append(Placed(kind: kind, entry: AgendaEntry(task: item.task, date: item.date)))
        }
        for t in tasks.values
        where !t.archived && t.scheduled == nil && t.deadline == nil && t.todo != nil
            && !isFinished(t, finished)
        {
            out.append(Placed(kind: .undated, entry: AgendaEntry(task: t, date: nil)))
        }
        return out
    }

    private func isFinished(_ t: TaskItem, _ finished: Set<String>) -> Bool {
        t.todo.map(finished.contains) ?? false
    }

    private func rank(_ p: Priority?) -> Int {
        switch p {
        case .a?: return 0
        case .b?: return 1
        case .c?: return 2
        case nil: return 3
        }
    }

    /// Within a section: by day, then timed tasks by time before untimed
    /// ones, then priority A, B, C, none, then title, then ID.
    private func agendaOrder(_ a: AgendaEntry, _ b: AgendaEntry) -> Bool {
        let (da, db) = (a.date?.date.epochDay ?? 0, b.date?.date.epochDay ?? 0)
        if da != db { return da < db }
        switch (a.time, b.time) {
        case (let x?, let y?):
            let (mx, my) = (x.hour * 60 + x.minute, y.hour * 60 + y.minute)
            if mx != my { return mx < my }
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): break
        }
        let (ra, rb) = (rank(a.task.priority), rank(b.task.priority))
        if ra != rb { return ra < rb }
        if a.task.title != b.task.title { return bytesLess(a.task.title, b.task.title) }
        return a.task.id < b.task.id
    }

    /// The home screen: 期限切れ when it has tasks, 今日 always, each of the
    /// next seven days that has tasks, then それ以降 (dated tasks further
    /// ahead) and 日付なし when they have tasks.
    /// DONE and CANCELLED (`finished`) tasks and archived ones are left out.
    public func agendaSections(
        today: CivilDate, filter: AgendaFilter = AgendaFilter(),
        finished: Set<String> = ["DONE", "CANCELLED"]
    ) -> [AgendaSection] {
        let all = placed(today: today, finished: finished).filter { p in
            (filter.file.map { file(of: p.entry.task.id) == $0 } ?? true)
                && (filter.tag.map { p.entry.task.tags.contains($0) } ?? true)
        }
        func entries(_ kind: AgendaSectionKind) -> [AgendaEntry] {
            all.filter { $0.kind == kind }.map(\.entry).sorted(by: agendaOrder)
        }
        var out: [AgendaSection] = []
        let overdue = entries(.overdue)
        if !overdue.isEmpty { out.append(AgendaSection(kind: .overdue, entries: overdue)) }
        for offset in 0...7 {
            let kind = AgendaSectionKind.day(offset: offset, date: today.adding(days: offset))
            let list = entries(kind)
            if offset == 0 || !list.isEmpty { out.append(AgendaSection(kind: kind, entries: list)) }
        }
        let later = entries(.later)
        if !later.isEmpty { out.append(AgendaSection(kind: .later, entries: later)) }
        let undated = entries(.undated)
        if !undated.isEmpty { out.append(AgendaSection(kind: .undated, entries: undated)) }
        return out
    }

    /// The files and tags to filter by, counted over the tasks the agenda can
    /// show, whatever the current filter is.
    public func filterChoices(
        today: CivilDate, finished: Set<String> = ["DONE", "CANCELLED"]
    ) -> FilterChoices {
        var files: [String: Int] = [:]
        var tags: [String: Int] = [:]
        for p in placed(today: today, finished: finished) {
            if let f = file(of: p.entry.task.id) { files[f, default: 0] += 1 }
            for t in p.entry.task.tags { tags[t, default: 0] += 1 }
        }
        return FilterChoices(
            files: files.map { FileCount(name: $0.key, count: $0.value) }
                .sorted { bytesLess($0.name, $1.name) },
            tags: tags.map { TagCount(name: $0.key, count: $0.value) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : bytesLess($0.name, $1.name) })
    }
}
