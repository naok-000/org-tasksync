import SwiftUI
import TaskSyncCore

/// Toggle + DatePicker for an optional org timestamp (keeps time, repeater and warning).
struct OptionalDateRow: View {
    let label: String
    @Binding var timestamp: OrgTimestamp?

    var body: some View {
        Toggle(label, isOn: Binding(
            get: { timestamp != nil },
            set: { on in timestamp = on ? (timestamp ?? OrgTimestamp(date: CivilDate(Date()))) : nil }
        ))
        if let ts = timestamp {
            DatePicker("\(label)日", selection: Binding(
                get: { ts.date.date() },
                set: { d in
                    var t = ts
                    t.date = CivilDate(d)
                    timestamp = t
                }
            ), displayedComponents: .date)
            .environment(\.locale, Locale(identifier: "ja_JP"))
        }
    }
}

extension Repeater.Unit {
    var title: String {
        switch self {
        case .hour: return "時間"
        case .day: return "日"
        case .week: return "週"
        case .month: return "か月"
        case .year: return "年"
        }
    }
}

extension Repeater.Kind {
    var title: String {
        switch self {
        case .cumulate: return "元の日付から（+）"
        case .catchUp: return "次の未来の日まで（++）"
        case .restart: return "完了した日から（.+）"
        }
    }
}

struct RepeatEditor: View {
    @Binding var repeater: Repeater?

    var body: some View {
        Picker("繰り返し", selection: Binding(
            get: { repeater?.unit },
            set: { unit in
                if let unit {
                    var r = repeater ?? Repeater(kind: .cumulate, value: 1, unit: unit)
                    r.unit = unit
                    repeater = r
                } else {
                    repeater = nil
                }
            }
        )) {
            Text("しない").tag(Repeater.Unit?.none)
            ForEach([Repeater.Unit.day, .week, .month, .year], id: \.self) { u in
                Text("\(u.title)ごと").tag(Repeater.Unit?.some(u))
            }
        }
        if let r = repeater {
            Stepper("\(r.value)\(r.unit.title)ごと", value: Binding(
                get: { r.value },
                set: { v in
                    var n = r
                    n.value = v
                    repeater = n
                }
            ), in: 1...99)
            Picker("次回の計算", selection: Binding(
                get: { r.kind },
                set: { k in
                    var n = r
                    n.kind = k
                    repeater = n
                }
            )) {
                ForEach(Repeater.Kind.allCases, id: \.self) { k in
                    Text(k.title).tag(k)
                }
            }
        }
    }
}

/// Choose a parent heading (or none).
struct ParentPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String?
    var excluding: Set<String> = []
    @State private var query = ""

    var body: some View {
        let candidates = model.state.visibleNodes
            .filter { !excluding.contains($0.id) }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
            .map { Candidate(node: $0, path: model.path(of: $0.id)) }
            .sorted { (model.state.effectiveFile(of: $0.node.id), $0.path)
                < (model.state.effectiveFile(of: $1.node.id), $1.path) }
        List {
            Button {
                selection = nil
                dismiss()
            } label: {
                row(title: "なし", subtitle: "\(TaskNode.defaultFile) に入ります", selected: selection == nil)
            }
            ForEach(candidates) { c in
                Button {
                    selection = c.node.id
                    dismiss()
                } label: {
                    row(title: c.node.title, subtitle: "\(model.state.effectiveFile(of: c.node.id)) — \(c.path)",
                        selected: selection == c.node.id)
                }
            }
        }
        .searchable(text: $query, prompt: "見出しを絞り込む")
        .navigationTitle("親タスク")
        .navigationBarTitleDisplayMode(.inline)
    }

    private struct Candidate: Identifiable {
        var node: TaskNode
        var path: String
        var id: String { node.id }
    }

    private func row(title: String, subtitle: String, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if selected {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}
