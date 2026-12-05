import Foundation

/// Human readable descriptions of pending operations.
public enum OpDescriber {
    public static func describe(_ op: Op, state: TaskState) -> String {
        let title = state.nodes[op.id]?.title ?? op.fields?["title"]?.stringValue ?? "（不明なタスク）"
        let q = "『\(title)』"
        switch op.op {
        case .create:
            return "\(q)を追加"
        case .move:
            if let p = op.parent, let pt = state.nodes[p]?.title { return "\(q)を『\(pt)』の下へ移動" }
            return "\(q)を移動"
        case .set:
            let v = op.value ?? .null
            guard let field = op.field.flatMap(Field.init(rawValue:)) else {
                switch op.field ?? "" {
                case "keywords": return "TODO キーワードの設定を更新"
                case let f where TaskNode.isConflictField(f): return "\(q)の競合で退避された本文を片付け"
                default: return "\(q)の \(op.field ?? "?") を変更"
                }
            }
            switch field {
            case .todo:
                if let kw = v.stringValue { return "\(q)を \(kw) に変更" }
                return "\(q)の状態を解除"
            case .title: return "タイトルを\(q)に変更"
            case .body: return "\(q)のメモを編集"
            case .priority:
                if let p = v.stringValue { return "\(q)の優先度を \(p) に変更" }
                return "\(q)の優先度を解除"
            case .tags:
                let tags = (v.arrayValue ?? []).compactMap { $0.stringValue }
                return tags.isEmpty ? "\(q)のタグを削除" : "\(q)のタグを \(tags.joined(separator: " ")) に変更"
            case .scheduled, .deadline:
                let label = (field == .deadline ? DateKind.deadline : .scheduled).label
                if let s = v.stringValue, let ts = OrgTimestamp(s) {
                    return "\(q)の\(label)を \(ts.date.month)/\(ts.date.day) に設定"
                }
                return "\(q)の\(label)を解除"
            case .archived:
                return v.boolValue == true ? "\(q)をアーカイブ" : "\(q)のアーカイブを解除"
            case .properties: return "\(q)のプロパティを変更"
            }
        }
    }
}
