import SwiftUI
import TaskSyncCore

struct TaskDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: String

    @State private var title = ""
    @State private var bodyText = ""
    /// `bodyKey` of the body the editor started from: the base of the edit (protocol §5.3).
    @State private var bodySeen: String?
    @State private var tagsText = ""
    @State private var loaded = false
    /// Text the editors started from: a field is recorded only when the user changed it.
    @State private var loadedTitle = ""
    @State private var loadedBody = ""
    @State private var loadedTags = ""
    @State private var confirmArchive = false
    @FocusState private var focus: Field?

    enum Field: Hashable { case title, body, tags }

    var body: some View {
        if let node = model.node(id) {
            form(node)
        } else {
            ContentUnavailableView("タスクが見つかりません", systemImage: "questionmark.circle")
        }
    }

    private func form(_ node: TaskNode) -> some View {
        // A heading without a keyword is shown only as the context of the tasks below
        // it; Emacs syncs its title alone (protocol §3.4), so nothing else is edited here.
        let isTask = node.todo != nil
        return Form {
            Section {
                TextField("タイトル", text: $title)
                    .focused($focus, equals: .title)
                    .submitLabel(.done)
                    .onSubmit { commit(.title) }
                if isTask {
                    TextField("メモ", text: $bodyText, axis: .vertical)
                        .lineLimit(3...12)
                        .focused($focus, equals: .body)
                }
            }

            Section {
                Picker("状態", selection: Binding(
                    get: { node.todo },
                    set: { model.set(node, "todo", .optionalString($0)) }
                )) {
                    // Removing the keyword would turn the task into a note, which
                    // leaves the app; that is done in Emacs.
                    if !isTask { Text("なし").tag(String?.none) }
                    ForEach(stateChoices(node), id: \.self) { kw in
                        Text(kw).tag(String?.some(kw))
                    }
                }
                if isTask {
                    Picker("優先度", selection: Binding(
                        get: { node.priority },
                        set: { model.set(node, "priority", .optionalString($0)) }
                    )) {
                        Text("なし").tag(String?.none)
                        ForEach(priorityChoices(node), id: \.self) { p in
                            Text(p).tag(String?.some(p))
                        }
                    }
                }
            } footer: {
                if !isTask {
                    Text("下のタスクをまとめる見出しです。メモやタグは Emacs にだけあります。状態を選ぶとタスクになります。")
                }
            }

            if isTask {
                Section("日付") {
                    OptionalDateRow(label: "予定", timestamp: dateBinding(node, "scheduled"))
                    OptionalDateRow(label: "期限", timestamp: dateBinding(node, "deadline"))
                    if node.scheduled != nil || node.deadline != nil {
                        RepeatEditor(repeater: repeatBinding(node))
                    }
                }
            }

            Section {
                if isTask {
                    TextField("タグ（スペース区切り）", text: $tagsText)
                        .focused($focus, equals: .tags)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { commit(.tags) }
                }
                NavigationLink {
                    ParentPicker(selection: Binding(
                        get: { model.state.effectiveParent(of: node.id) },
                        set: { model.move(node, under: $0) }
                    ), excluding: model.state.subtree(of: node.id))
                } label: {
                    LabeledContent("親タスク",
                                   value: model.node(model.state.effectiveParent(of: node.id))?.title ?? "なし")
                }
                LabeledContent("ファイル", value: model.state.effectiveFile(of: node.id))
            }

            if !node.openConflicts.isEmpty {
                Section {
                    ForEach(node.openConflicts, id: \.stamp) { c in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(c.device) の版")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(c.value)
                                .textSelection(.enabled)
                        }
                        .swipeActions(edge: .trailing) {
                            Button("片付ける") { model.resolve(c, of: node) }
                                .tint(.blue)
                        }
                    }
                } header: {
                    Text("競合で退避された本文")
                } footer: {
                    Text("同時に編集され、採用されなかった本文です。必要な部分をメモに移したら、左にスワイプして片付けてください。すべての端末から消えます。")
                }
            }

            Section {
                if node.archived {
                    Button("アーカイブを解除") {
                        model.unarchive(node)
                    }
                } else {
                    Button("アーカイブ", role: .destructive) {
                        confirmArchive = true
                    }
                }
            }
        }
        .navigationTitle(node.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load(node) }
        .onChange(of: focus) { old, _ in
            if let old { commit(old) }
        }
        .onChange(of: node.title) { _, new in if focus != .title { title = new; loadedTitle = new } }
        .onChange(of: node.body) { _, new in
            // While the memo is being edited, keep the base it started from.
            if focus != .body {
                bodyText = new
                loadedBody = new
                bodySeen = model.node(id)?.bodyKey
            }
        }
        .onChange(of: node.tags) { _, new in
            if focus != .tags { tagsText = new.joined(separator: " "); loadedTags = tagsText }
        }
        .onDisappear {
            commit(.title)
            commit(.body)
            commit(.tags)
        }
        .confirmationDialog("このタスクをアーカイブしますか？", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("アーカイブ", role: .destructive) {
                model.archive(node)
                dismiss()
            }
        } message: {
            Text("子タスクもアーカイブされ、アジェンダに表示されなくなります。")
        }
    }

    private func load(_ node: TaskNode) {
        guard !loaded else { return }
        loaded = true
        loadedTitle = node.title
        loadedBody = node.body
        loadedTags = node.tags.joined(separator: " ")
        title = node.title
        bodyText = node.body
        bodySeen = node.bodyKey
        tagsText = node.tags.joined(separator: " ")
    }

    private func commit(_ field: Field) {
        guard loaded, let node = model.node(id) else { return }
        switch field {
        case .title:
            guard title != loadedTitle else { return }
            let t = TaskActions.sanitizeTitle(title)
            if !t.isEmpty { model.set(node, "title", .string(t)) }
            loadedTitle = title
        case .body:
            guard bodyText != loadedBody else { return }
            model.editBody(node, bodyText, seen: bodySeen)
            bodySeen = model.node(id)?.bodyKey
            loadedBody = bodyText
        case .tags:
            guard tagsText != loadedTags else { return }
            model.set(node, "tags", .strings(TaskActions.parseTags(tagsText)))
            loadedTags = tagsText
        }
    }

    private func stateChoices(_ node: TaskNode) -> [String] {
        var all = model.keywords.all
        if let t = node.todo, !all.contains(t) { all.append(t) }
        return all
    }

    private func priorityChoices(_ node: TaskNode) -> [String] {
        var all = ["A", "B", "C"]
        if let p = node.priority, !all.contains(p) { all.append(p) }
        return all
    }

    private func dateBinding(_ node: TaskNode, _ field: String) -> Binding<OrgTimestamp?> {
        Binding(
            get: { (field == "scheduled" ? node.scheduled : node.deadline).flatMap { OrgTimestamp($0) } },
            set: { model.set(node, field, .optionalString($0?.string)) }
        )
    }

    private func repeatBinding(_ node: TaskNode) -> Binding<Repeater?> {
        Binding(
            get: { node.scheduledTimestamp?.repeater ?? node.deadlineTimestamp?.repeater },
            set: { new in
                let s = node.scheduledTimestamp
                let d = node.deadlineTimestamp
                // Change the dates that already repeat; otherwise the shown date (scheduled first).
                var targets: [String] = []
                if s?.repeater != nil { targets.append("scheduled") }
                if d?.repeater != nil { targets.append("deadline") }
                if targets.isEmpty { targets = s != nil ? ["scheduled"] : ["deadline"] }
                var drafts: [OpDraft] = []
                for field in targets {
                    guard var ts = field == "scheduled" ? s : d else { continue }
                    ts.repeater = new
                    drafts += TaskActions.set(node, field, .string(ts.string))
                }
                model.perform(drafts)
            }
        )
    }
}
