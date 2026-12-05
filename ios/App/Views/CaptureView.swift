import SwiftUI
import TaskSyncCore

struct CaptureView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    enum QuickDate: Hashable, CaseIterable {
        case none, today, tomorrow, nextWeek, pick
        var title: String {
            switch self {
            case .none: return "なし"
            case .today: return "今日"
            case .tomorrow: return "明日"
            case .nextWeek: return "来週"
            case .pick: return "日付を選ぶ"
            }
        }
    }

    @State private var title = ""
    @State private var memo = ""
    @State private var tagsText = ""
    @State private var dateKind: DateKind = .scheduled
    @State private var quick: QuickDate = .none
    @State private var picked = Date()
    @State private var parentID: String?
    @FocusState private var titleFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                // The sheet stays open after a failed save; the alert of the
                // agenda would wait behind it
                if let error = model.actionError {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    TextField("タイトル", text: $title)
                        .focused($titleFocused)
                        .submitLabel(.done)
                        .onSubmit(add)
                    TextField("メモ", text: $memo, axis: .vertical)
                        .lineLimit(2...8)
                }
                Section("日付") {
                    Picker("日付", selection: $quick) {
                        ForEach(QuickDate.allCases, id: \.self) { q in
                            Text(q.title).tag(q)
                        }
                    }
                    if quick == .pick {
                        DatePicker("日付", selection: $picked, displayedComponents: .date)
                            .environment(\.locale, Locale(identifier: "ja_JP"))
                    }
                    if quick != .none {
                        Picker("種類", selection: $dateKind) {
                            Text("予定").tag(DateKind.scheduled)
                            Text("期限").tag(DateKind.deadline)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section {
                    TextField("タグ（スペース区切り）", text: $tagsText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    NavigationLink {
                        ParentPicker(selection: $parentID)
                    } label: {
                        LabeledContent("親タスク", value: model.node(parentID)?.title ?? "なし")
                    }
                } footer: {
                    Text(parentID == nil
                         ? "\(TaskNode.inboxFile) に追加します。オフラインでも追加でき、つながったときに送られます。"
                         : "選んだ見出しの子として追加します。")
                }
            }
            .navigationTitle("新規タスク")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("追加", action: add)
                        .disabled(TaskActions.sanitizeTitle(title).isEmpty)
                }
            }
            .onAppear { titleFocused = true }
        }
    }

    private var date: CivilDate? {
        let today = CivilDate(Date())
        switch quick {
        case .none: return nil
        case .today: return today
        case .tomorrow: return today.adding(days: 1)
        case .nextWeek:
            // Monday of next week.
            let daysToMonday = (8 - today.weekday) % 7
            return today.adding(days: daysToMonday == 0 ? 7 : daysToMonday)
        case .pick: return CivilDate(picked)
        }
    }

    private func add() {
        guard !TaskActions.sanitizeTitle(title).isEmpty else { return }
        let ts = date.map { OrgTimestamp(date: $0) }
        // A failed save keeps the sheet open with what was typed
        if model.create(title: title, body: memo,
                        scheduled: dateKind == .scheduled ? ts : nil,
                        deadline: dateKind == .deadline ? ts : nil,
                        tags: TaskActions.parseTags(tagsText),
                        parentID: parentID) {
            dismiss()
        }
    }
}
