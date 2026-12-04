import Foundation

/// Which of a writer's own ops compaction removes or replaces by stubs (§9).
public enum Compaction {
    public enum Action: Sendable, Equatable {
        case drop, stub
    }

    struct Field: Hashable {
        var id: String
        var field: String?
    }

    /// Actions by op key for the ops of `writer`, given all known `ops`. The Emacs
    /// package applies the same rules (testdata/compact.json).
    public static func plan<S: Sequence>(_ ops: S, writer: String) -> [String: Action]
    where S.Element == Op {
        let all = Array(ops)
        let (ordered, _) = Reducer.unique(all)
        // Writers number their next op after their last one.
        let lastSeq = all.filter { $0.dev == writer }.map(\.seq).max() ?? 0
        var lastSet: [Field: String] = [:]    // key of the last set of each field
        var lastMove: [String: String] = [:]  // id -> key of its last move
        var textMatters: Set<String> = []
        var state = TaskState()
        for op in ordered {
            switch op.op {
            case .set: lastSet[Field(id: op.id, field: op.field)] = op.key
            case .move: lastMove[op.id] = op.key
            case .create: break
            }
            if op.dev == writer, op.op == .set, op.field == "body", !op.isStub,
               let node = state.nodes[op.id],
               node.displaces(base: op.base, value: op.value?.stringValue ?? "")
                != node.displaces(base: op.base, value: nil) {
                textMatters.insert(op.key)
            }
            Reducer.apply(op, to: &state)
        }
        var plan: [String: Action] = [:]
        for op in ordered where op.dev == writer && op.seq < lastSeq {
            switch op.op {
            case .create: break
            case .move:
                if lastMove[op.id] != op.key { plan[op.key] = .drop }
            case .set:
                if op.field != "body" {
                    if lastSet[Field(id: op.id, field: op.field)] != op.key { plan[op.key] = .drop }
                } else if let node = state.nodes[op.id], !op.isStub,
                          node.stamps["body"]?.key != op.key,
                          // The edit after the stub has not arrived: the text shown
                          // now is that of an earlier edit, maybe this one.
                          !node.bodyStampIsStub,
                          !textMatters.contains(op.key),
                          !node.conflicts.contains(where: { $0.stamp.key == op.key }) {
                    plan[op.key] = .stub
                }
            }
        }
        return plan
    }
}
