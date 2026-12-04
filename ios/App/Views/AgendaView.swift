import SwiftUI
import TaskSyncCore

struct AgendaView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("agendaRange") private var range: AgendaRange = .week
    @State private var showCapture = false
    @State private var showSync = false
    @State private var showArchived = false
    @State private var path: [String] = []

    var body: some View {
        let sections = model.agenda(range)
        NavigationStack(path: $path) {
            List {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.items) { item in
                            NavigationLink(value: item.id) {
                                TaskRow(item: item) { complete(item.node) }
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    complete(item.node)
                                } label: {
                                    Label("完了", systemImage: "checkmark")
                                }
                                .tint(.green)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if model.keywords.cancelKeyword != nil {
                                    Button {
                                        withAnimation { model.cancel(item.node) }
                                    } label: {
                                        Label("キャンセル", systemImage: "xmark")
                                    }
                                    .tint(.gray)
                                }
                                Button {
                                    withAnimation { model.postpone(item.node) }
                                } label: {
                                    Label("+1日", systemImage: "calendar.badge.plus")
                                }
                                .tint(.orange)
                            }
                        }
                    }
                }
            }
            .overlay {
                if sections.isEmpty {
                    ContentUnavailableView("予定はありません", systemImage: "calendar",
                                           description: Text(range == .all ? "" : "表示範囲を「すべて」にすると、先の予定や日付のないタスクも表示します"))
                }
            }
            .navigationTitle("アジェンダ")
            .navigationDestination(for: String.self) { id in
                TaskDetailView(id: id)
            }
            .navigationDestination(isPresented: $showArchived) {
                ArchivedView()
            }
            .refreshable {
                await model.sync()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    SyncIndicator { showSync = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("表示範囲", selection: $range) {
                            ForEach(AgendaRange.allCases) { r in
                                Text(r.title).tag(r)
                            }
                        }
                        Button {
                            showArchived = true
                        } label: {
                            Label("アーカイブ済み", systemImage: "archivebox")
                        }
                    } label: {
                        Label("表示範囲：\(range.title)", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showCapture = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle.fill")
                            Text("新規タスク")
                        }
                        .fontWeight(.semibold)
                    }
                    .accessibilityLabel("新規タスク")
                }
            }
            .sheet(isPresented: $showCapture) {
                CaptureView()
            }
            .sheet(isPresented: $showSync) {
                SyncStatusView()
            }
            .onAppear(perform: openDemoScreen)
        }
    }

    private func openDemoScreen() {
        switch Demo.screen {
        case "detail": path = ["d1"]
        case "capture": showCapture = true
        case "sync": showSync = true
        case "all": range = .all
        default: break
        }
    }

    private func complete(_ node: TaskNode) {
        withAnimation { model.complete(node) }
    }
}

/// Shows the sync state in the toolbar.
struct SyncIndicator: View {
    @Environment(AppModel.self) private var model
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            if model.phase == .syncing {
                ProgressView()
            } else {
                Image(systemName: model.phase.systemImage)
                    .foregroundStyle(color)
                    .overlay(alignment: .topTrailing) {
                        if !model.pending.isEmpty {
                            Text("\(model.pending.count)")
                                .font(.caption2.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .background(Capsule().fill(.orange))
                                .offset(x: 8, y: -6)
                        }
                    }
            }
        }
        .accessibilityLabel("同期状態：\(model.phase.title)")
    }

    private var color: Color {
        switch model.phase {
        case .error: return .red
        case .offline, .notConfigured: return .secondary
        default: return .accentColor
        }
    }
}
