import SwiftUI
import TaskSyncCore

/// The repeat choices a task offers, as Org writes them.
enum RepeatChoice: CaseIterable, Hashable {
    case none, daily, weekly, monthly, yearly

    var label: LocalizedStringKey {
        switch self {
        case .none: "なし"
        case .daily: "毎日"
        case .weekly: "毎週"
        case .monthly: "毎月"
        case .yearly: "毎年"
        }
    }

    var repeater: OrgTimestamp.Repeater? {
        let unit: OrgTimestamp.Repeater.Unit
        switch self {
        case .none: return nil
        case .daily: unit = .day
        case .weekly: unit = .week
        case .monthly: unit = .month
        case .yearly: unit = .year
        }
        return OrgTimestamp.Repeater(kind: .cumulate, value: 1, unit: unit)
    }

    init(_ repeater: OrgTimestamp.Repeater?) {
        self = RepeatChoice.allCases.first { $0.repeater == repeater } ?? .none
    }
}

/// Where a new task's date comes from. The default is none: a new task never
/// gets a date the user did not choose.
private enum DueChoice: Hashable {
    case none, today, tomorrow, pick
}

/// The sheet that makes a new task: the title, then the date, then the rest
/// one step away.
struct CaptureView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var due = DueChoice.none
    @State private var picked = Date()
    @State private var isDeadline = true
    @State private var options: CaptureOptions
    @FocusState private var titleFocused: Bool

    /// `parent` is where the task goes, or nil for the inbox.
    init(parent: Parent?, title: String = "") {
        _title = State(initialValue: title)
        _options = State(initialValue: CaptureOptions(place: parent ?? .file("inbox.org")))
    }

    private var trimmed: String { title.trimmingCharacters(in: .whitespaces) }

    private var day: CivilDate? {
        switch due {
        case .none: return nil
        case .today: return app.today
        case .tomorrow: return app.today.adding(days: 1)
        case .pick: return CivilDate(picked)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("何をしますか？", text: $title)
                        .focused($titleFocused)
                        .submitLabel(.done)
                        .accessibilityIdentifier("capture-title")
                }
                Section("期限") {
                    Picker("期限", selection: $due) {
                        Text("なし").tag(DueChoice.none)
                        Text("今日").tag(DueChoice.today)
                        Text("明日").tag(DueChoice.tomorrow)
                        Text("日付を選ぶ").tag(DueChoice.pick)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if due == .pick {
                        DatePicker("日付", selection: $picked, displayedComponents: .date)
                    }
                    if due != .none {
                        Picker("種類", selection: $isDeadline) {
                            Text("期限").tag(true)
                            Text("予定").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section {
                    NavigationLink {
                        CaptureOptionsView(options: $options, hasDate: due != .none)
                    } label: {
                        Text("その他")
                    }
                    .accessibilityIdentifier("capture-more")
                }
            }
            .navigationTitle("新規タスク")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("追加", role: .confirm, action: add)
                        .disabled(trimmed.isEmpty)
                        .accessibilityIdentifier("capture-add")
                }
            }
            .onAppear { titleFocused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func add() {
        var stamp = day?.stamp
        if due != .none { stamp = stamp?.with(repeater: options.repeatChoice.repeater) }
        app.edit {
            _ = try app.editor.capture(
                title: trimmed, in: options.place, todo: "TODO", priority: options.priority,
                tags: options.tags, scheduled: isDeadline ? nil : stamp,
                deadline: isDeadline ? stamp : nil)
        }
        dismiss()
        if let day {
            app.show("「\(trimmed)」を \(day.month)/\(day.day) の\(isDeadline ? "期限" : "予定")で追加")
        } else {
            app.show("「\(trimmed)」を日付なしで追加")
        }
    }
}

/// What the その他 row of the capture sheet sets.
struct CaptureOptions {
    var place: Parent
    var tagsText = ""
    var priority: Priority?
    var repeatChoice = RepeatChoice.none

    var tags: [String] {
        tagsText.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "　" }).map(String.init)
    }
}

private struct CaptureOptionsView: View {
    @Environment(AppModel.self) private var app
    @Binding var options: CaptureOptions
    let hasDate: Bool

    var body: some View {
        Form {
            Section {
                Picker("場所", selection: $options.place) {
                    Section("ファイル") {
                        ForEach(app.files, id: \.self) { Text($0).tag(Parent.file($0)) }
                    }
                    Section("タスクの下") {
                        ForEach(app.activeTasks, id: \.id) { Text($0.title).tag(Parent.task($0.id)) }
                    }
                }
                TextField("タグ（空白で区切る）", text: $options.tagsText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("優先度", selection: $options.priority) {
                    Text("なし").tag(Priority?.none)
                    ForEach(Priority.allCases, id: \.self) { Text($0.rawValue).tag(Priority?.some($0)) }
                }
                Picker("繰り返し", selection: $options.repeatChoice) {
                    ForEach(RepeatChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .disabled(!hasDate)
            } footer: {
                if !hasDate { Text("繰り返しは、期限か予定を選ぶと使えます。") }
            }
        }
        .navigationTitle("その他")
        .navigationBarTitleDisplayMode(.inline)
    }
}
