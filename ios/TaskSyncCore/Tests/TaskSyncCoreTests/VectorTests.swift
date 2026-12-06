import TaskSyncCore
import XCTest

/// A shuffle that depends only on the seed (the same generator as the
/// Emacs test, so both sides try comparable orders).
func shuffled<T>(_ list: [T], seed: Int) -> [T] {
    var v = list
    var state = seed
    var i = v.count - 1
    while i >= 1 {
        state = (state * 1103515245 + 12345) % 2147483648
        v.swapAt(i, (state >> 8) % (i + 1))
        i -= 1
    }
    return v
}

final class VectorTests: XCTestCase {
    static let allTests = [
        ("testEveryVectorMatchesInEveryArrivalOrder", testEveryVectorMatchesInEveryArrivalOrder),
        ("testDuplicateEventsCountOnce", testDuplicateEventsCountOnce),
    ]

    /// What the core says for each field, in the vector's own form.
    func results(_ events: [Event]) -> [Vector.Expected] {
        candidates(events).map { key, cands in
            let top = shown(cands)
            return Vector.Expected(
                task: key.task, field: key.field.rawValue, shown: top.value.json,
                conflict: isConflict(cands),
                others: cands.filter { $0.id != top.id }.map(\.value.json))
        }.sorted { ($0.task, $0.field) < ($1.task, $1.field) }
    }

    func testEveryVectorMatchesInEveryArrivalOrder() throws {
        let vectors = try Vector.all()
        XCTAssertGreaterThanOrEqual(vectors.count, 9)
        for vector in vectors {
            let want = vector.expected.sorted { ($0.task, $0.field) < ($1.task, $1.field) }
            let orders =
                [vector.events, vector.events.reversed()]
                + (1...8).map { shuffled(vector.events, seed: $0) }
            for order in orders {
                XCTAssertEqual(results(order), want, vector.name)
            }
        }
    }

    func testDuplicateEventsCountOnce() throws {
        let v = try Vector.named("one-edit.json")
        XCTAssertEqual(results(v.events + v.events), v.expected)
    }
}
