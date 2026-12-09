import Foundation
import XCTest

@testable import TaskSyncCore

final class EditorTests: AppTestCase {
    static let allTests = [
        ("testSetTodoReplacesTheCandidateAndShowsAtOnce", testSetTodoReplacesTheCandidateAndShowsAtOnce),
        ("testSetTodoOnlyOffersTheKeywords", testSetTodoOnlyOffersTheKeywords),
        ("testSettingTheShownValueAgainMakesNoEvent", testSettingTheShownValueAgainMakesNoEvent),
        ("testEditingAConflictedFieldReplacesEveryCandidate", testEditingAConflictedFieldReplacesEveryCandidate),
        ("testSettingAConflictedFieldToItsShownValueSettlesTheConflict", testSettingAConflictedFieldToItsShownValueSettlesTheConflict),
        ("testScheduledAndDeadlineCanBeSetAndCleared", testScheduledAndDeadlineCanBeSetAndCleared),
        ("testTitleBodyPriorityAndTags", testTitleBodyPriorityAndTags),
        ("testAFieldWithNoEventReplacesNothing", testAFieldWithNoEventReplacesNothing),
        ("testCaptureMakesOneEventPerFieldUnderANewID", testCaptureMakesOneEventPerFieldUnderANewID),
        ("testCaptureAsAChild", testCaptureAsAChild),
        ("testArchiveCoversTheWholeSubtree", testArchiveCoversTheWholeSubtree),
        ("testUnarchiveIsTheTaskAlone", testUnarchiveIsTheTaskAlone),
        ("testMoveToATaskAndToAFile", testMoveToATaskAndToAFile),
        ("testMoveRefusesADescendantAndItself", testMoveRefusesADescendantAndItself),
        ("testResolveByChoosingACandidate", testResolveByChoosingACandidate),
        ("testResolveByChoosingTheShownValue", testResolveByChoosingTheShownValue),
        ("testUnknownTasksAreRefused", testUnknownTasksAreRefused),
        ("testDeviceAndKeywordsAreParameters", testDeviceAndKeywordsAreParameters),
    ]

    /// A local state whose cache holds `events`, and an editor over it.
    func setup(_ events: [Event]) throws -> (LocalState, TaskEditor) {
        let local = try makeLocal()
        try local.replaceCache(events: events, version: "v1")
        return (local, makeEditor(local))
    }

    func testSetTodoReplacesTheCandidateAndShowsAtOnce() throws {
        let (local, editor) = try setup(seed("a", "A", todo: "TODO"))
        let made = try editor.setTodo(tid("a"), "DONE")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].value, .todo("DONE"))
        XCTAssertEqual(made[0].replaces, ["a-todo"])
        XCTAssertEqual(made[0].task, "a")
        XCTAssertEqual(made[0].device, "iphone")
        XCTAssertEqual(try local.pending(), made)
        let task = try local.model().tasks[tid("a")]
        XCTAssertEqual(task?.todo, "DONE")
        XCTAssertEqual(task?.isUnsent, true)
        try editor.setTodo(tid("a"), nil)
        XCTAssertNil(try local.model().tasks[tid("a")]?.todo)
    }

    func testSetTodoOnlyOffersTheKeywords() throws {
        let (local, editor) = try setup(seed("a", "A"))
        XCTAssertThrowsError(try editor.setTodo(tid("a"), "WAITING")) {
            XCTAssertEqual($0 as? EditError, .unknownKeyword("WAITING"))
        }
        XCTAssertEqual(try local.pending(), [])
    }

    func testSettingTheShownValueAgainMakesNoEvent() throws {
        let (local, editor) = try setup(seed("a", "A", todo: "TODO"))
        XCTAssertEqual(try editor.setTodo(tid("a"), "TODO"), [])
        XCTAssertEqual(try editor.setTitle(tid("a"), "A"), [])
        XCTAssertEqual(try editor.setTags(tid("a"), []), [])
        XCTAssertEqual(try local.pending(), [])
    }

    func testEditingAConflictedFieldReplacesEveryCandidate() throws {
        let events = seed("a", "A")
            + [
                ev("t1", "a", .title("one"), "10:00:00", replaces: ["a-title"]),
                ev("t2", "a", .title("two"), "10:01:00", replaces: ["a-title"]),
                ev("t3", "a", .title("three"), "10:02:00", replaces: ["a-title"]),
            ]
        let (local, editor) = try setup(events)
        let made = try editor.setTitle(tid("a"), "all of them")
        XCTAssertEqual(Set(made[0].replaces), ["t1", "t2", "t3"])
        XCTAssertEqual(made[0].replaces.count, 3)
        let model = try local.model()
        XCTAssertEqual(model.tasks[tid("a")]?.title, "all of them")
        XCTAssertEqual(model.conflictList(), [])
    }

    func testSettingAConflictedFieldToItsShownValueSettlesTheConflict() throws {
        let events = seed("a", "A")
            + [
                ev("t1", "a", .title("oat"), "10:00:00", replaces: ["a-title"]),
                ev("t2", "a", .title("soy"), "10:05:00", replaces: ["a-title"]),
            ]
        let (local, editor) = try setup(events)
        XCTAssertEqual(try local.model().tasks[tid("a")]?.title, "soy")
        let made = try editor.setTitle(tid("a"), "soy")
        XCTAssertEqual(made.count, 1, "the other candidate is still there to replace")
        XCTAssertEqual(Set(made[0].replaces), ["t1", "t2"])
        let model = try local.model()
        XCTAssertEqual(model.tasks[tid("a")]?.title, "soy")
        XCTAssertEqual(model.conflictList(), [])
    }

    func testScheduledAndDeadlineCanBeSetAndCleared() throws {
        let (local, editor) = try setup(seed("a", "A", scheduled: "<2026-12-07 Mon>"))
        let set = try editor.setScheduled(tid("a"), stamp("<2026-12-08 Tue 09:00 +1w>"))
        XCTAssertEqual(set[0].value, .scheduled("<2026-12-08 Tue 09:00 +1w>"))
        XCTAssertEqual(set[0].replaces, ["a-scheduled"])
        let cleared = try editor.setScheduled(tid("a"), nil)
        XCTAssertEqual(cleared[0].value, .scheduled(nil))
        XCTAssertEqual(cleared[0].replaces, [set[0].id])
        let deadline = try editor.setDeadline(tid("a"), stamp("<2026-12-20 Sun>"))
        XCTAssertEqual(deadline[0].value, .deadline("<2026-12-20 Sun>"))
        XCTAssertEqual(deadline[0].replaces, ["a-deadline"])
        let task = try local.model().tasks[tid("a")]
        XCTAssertNil(task?.scheduled)
        XCTAssertEqual(task?.deadline, stamp("<2026-12-20 Sun>"))
        try editor.setDeadline(tid("a"), nil)
        XCTAssertNil(try local.model().tasks[tid("a")]?.deadline)
    }

    func testTitleBodyPriorityAndTags() throws {
        let (local, editor) = try setup(seed("a", "A"))
        XCTAssertEqual(try editor.setTitle(tid("a"), "New").first?.replaces, ["a-title"])
        XCTAssertEqual(try editor.setBody(tid("a"), "Two bottles\n").first?.value, .body("Two bottles\n"))
        XCTAssertEqual(try editor.setPriority(tid("a"), .a).first?.replaces, ["a-priority"])
        let tags = try editor.setTags(tid("a"), ["home", "errand", "home"])
        XCTAssertEqual(tags[0].value, .tags(["errand", "home"]))
        XCTAssertEqual(tags[0].replaces, ["a-tags"])
        for bad in ["", "two words", "a:b", "tab\t"] {
            XCTAssertThrowsError(try editor.setTags(tid("a"), [bad])) {
                XCTAssertEqual($0 as? EditError, .invalidTag(bad))
            }
        }
        let task = try local.model().tasks[tid("a")]
        XCTAssertEqual(task?.title, "New")
        XCTAssertEqual(task?.body, "Two bottles\n")
        XCTAssertEqual(task?.priority, .a)
        XCTAssertEqual(task?.tags, ["errand", "home"])
    }

    func testAFieldWithNoEventReplacesNothing() throws {
        let events = seed("a", "A").filter { $0.field != .scheduled }
        let (_, editor) = try setup(events)
        XCTAssertEqual(try editor.setScheduled(tid("a"), stamp("<2026-12-08 Tue>"))[0].replaces, [])
    }

    func testCaptureMakesOneEventPerFieldUnderANewID() throws {
        let (local, editor) = try setup([])
        let id = try editor.capture(
            title: "Buy milk", in: .file("inbox.org"), body: "2 bottles\n", todo: "TODO",
            priority: .c, tags: ["b", "a"], scheduled: stamp("<2026-12-07 Mon>"),
            deadline: stamp("<2026-12-09 Wed>"))
        let events = try local.pending()
        XCTAssertEqual(Set(events.map(\.field)), Set(Field.allCases))
        XCTAssertEqual(events.count, 9)
        XCTAssertEqual(Set(events.map(\.task)), [id.rawValue])
        XCTAssertTrue(events.allSatisfy { $0.replaces.isEmpty })
        let byField = Dictionary(uniqueKeysWithValues: events.map { ($0.field, $0.value) })
        XCTAssertEqual(
            byField,
            [
                .title: .title("Buy milk"), .body: .body("2 bottles\n"), .todo: .todo("TODO"),
                .priority: .priority(.c), .tags: .tags(["a", "b"]),
                .scheduled: .scheduled("<2026-12-07 Mon>"), .deadline: .deadline("<2026-12-09 Wed>"),
                .parent: .parent("file:inbox.org"), .archived: .archived(false),
            ])
        XCTAssertEqual(Set(events.map(\.id)).count, 9)
        XCTAssertNotEqual(try editor.capture(title: "Other", in: .file("inbox.org")), id)
        XCTAssertEqual(try local.model().tasks[id]?.title, "Buy milk")
    }

    func testCaptureAsAChild() throws {
        let (local, editor) = try setup(seed("p", "Parent"))
        let id = try editor.capture(title: "Child", in: .task(tid("p")))
        let task = try local.model().tasks[id]
        XCTAssertEqual(task?.parent, .task(tid("p")))
        XCTAssertNil(task?.todo)
        XCTAssertThrowsError(try editor.capture(title: "x", in: .task(tid("ghost")))) {
            XCTAssertEqual($0 as? EditError, .unknownTask(tid("ghost")))
        }
        XCTAssertThrowsError(try editor.capture(title: "x", in: .file("a.org"), todo: "WAITING"))
        XCTAssertEqual(try local.pending().count, 9, "a refused capture leaves nothing behind")
    }

    func testArchiveCoversTheWholeSubtree() throws {
        let events = seed("a", "A") + seed("b", "B", parent: "a") + seed("c", "C", parent: "b")
            + seed("d", "D", parent: "a", archived: true) + seed("z", "Z")
        let (local, editor) = try setup(events)
        let made = try editor.archive(tid("a"))
        XCTAssertEqual(Set(made.map(\.task)), ["a", "b", "c"], "d is archived already")
        XCTAssertTrue(made.allSatisfy { $0.value == .archived(true) })
        XCTAssertEqual(made.first { $0.task == "b" }?.replaces, ["b-archived"])
        let model = try local.model()
        XCTAssertEqual(model.archived().map(\.title), ["A", "B", "C", "D"])
        XCTAssertEqual(model.outline().map(\.task.title), ["Z"])
    }

    func testUnarchiveIsTheTaskAlone() throws {
        let events = seed("a", "A", archived: true) + seed("b", "B", parent: "a", archived: true)
        let (local, editor) = try setup(events)
        let made = try editor.unarchive(tid("a"))
        XCTAssertEqual(made.map(\.task), ["a"])
        XCTAssertEqual(made[0].value, .archived(false))
        XCTAssertEqual(made[0].replaces, ["a-archived"])
        XCTAssertEqual(try local.model().archived().map(\.title), ["B"])
    }

    func testMoveToATaskAndToAFile() throws {
        let (local, editor) = try setup(seed("a", "A") + seed("b", "B"))
        let under = try editor.move(tid("a"), to: .task(tid("b")))
        XCTAssertEqual(under[0].value, .parent("b"))
        XCTAssertEqual(under[0].replaces, ["a-parent"])
        XCTAssertEqual(try local.model().tasks[tid("a")]?.parent, .task(tid("b")))
        let top = try editor.move(tid("a"), to: .file("b.org"))
        XCTAssertEqual(top[0].value, .parent("file:b.org"))
        XCTAssertEqual(top[0].replaces, [under[0].id])
    }

    func testMoveRefusesADescendantAndItself() throws {
        let (local, editor) = try setup(
            seed("a", "A") + seed("b", "B", parent: "a") + seed("c", "C", parent: "b"))
        for target in ["a", "b", "c"] {
            XCTAssertThrowsError(try editor.move(tid("a"), to: .task(tid(target)))) {
                XCTAssertEqual($0 as? EditError, .moveIntoDescendant(task: tid("a"), parent: tid(target)))
            }
        }
        XCTAssertThrowsError(try editor.move(tid("c"), to: .task(tid("ghost"))))
        XCTAssertEqual(try local.pending(), [])
        XCTAssertEqual(try editor.move(tid("c"), to: .task(tid("a"))).count, 1, "a sibling of its ancestor is fine")
    }

    func testResolveByChoosingACandidate() throws {
        let events = seed("a", "A")
            + [
                ev("t1", "a", .title("oat"), "10:00:00", replaces: ["a-title"], device: "mac"),
                ev("t2", "a", .title("soy"), "10:05:00", replaces: ["a-title"], device: "linux"),
            ]
        let (local, editor) = try setup(events)
        XCTAssertEqual(try local.model().tasks[tid("a")]?.title, "soy")
        let made = try editor.resolve(tid("a"), .title, choosing: "t1")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made[0].value, .title("oat"))
        XCTAssertEqual(Set(made[0].replaces), ["t1", "t2"])
        let model = try local.model()
        XCTAssertEqual(model.tasks[tid("a")]?.title, "oat")
        XCTAssertEqual(model.conflictList(), [])
    }

    func testResolveByChoosingTheShownValue() throws {
        let events = seed("a", "A")
            + [
                ev("t1", "a", .title("oat"), "10:00:00", replaces: ["a-title"]),
                ev("t2", "a", .title("soy"), "10:05:00", replaces: ["a-title"]),
            ]
        let (local, editor) = try setup(events)
        let made = try editor.resolve(tid("a"), .title, choosing: "t2")
        XCTAssertEqual(made[0].value, .title("soy"))
        XCTAssertEqual(try local.model().conflictList(), [])
        XCTAssertThrowsError(try editor.resolve(tid("a"), .title, choosing: "a-title")) {
            XCTAssertEqual($0 as? EditError, .notACandidate("a-title"))
        }
        XCTAssertThrowsError(try editor.resolve(tid("a"), .body, choosing: "t1"))
    }

    func testUnknownTasksAreRefused() throws {
        let (local, editor) = try setup(seed("a", "A"))
        let ghost = tid("ghost")
        XCTAssertThrowsError(try editor.setTitle(ghost, "x")) {
            XCTAssertEqual($0 as? EditError, .unknownTask(ghost))
        }
        XCTAssertThrowsError(try editor.archive(ghost))
        XCTAssertThrowsError(try editor.unarchive(ghost))
        XCTAssertThrowsError(try editor.move(ghost, to: .file("a.org")))
        XCTAssertThrowsError(try editor.resolve(ghost, .title, choosing: "x"))
        XCTAssertEqual(try local.pending(), [])
    }

    func testDeviceAndKeywordsAreParameters() throws {
        let local = try makeLocal()
        let defaults = TaskEditor(local: local)
        XCTAssertEqual(defaults.device, "iphone")
        XCTAssertEqual(defaults.todoKeywords, ["TODO", "DONE", "CANCELLED"])
        let editor = makeEditor(local, device: "ipad", keywords: ["NEXT", "WAIT"])
        let id = try editor.capture(title: "x", in: .file("a.org"), todo: "NEXT")
        XCTAssertEqual(try local.pending().map(\.device), Array(repeating: "ipad", count: 9))
        XCTAssertThrowsError(try editor.setTodo(id, "TODO"))
        XCTAssertEqual(try editor.setTodo(id, "WAIT").count, 1)
    }
}

final class DraftTests: AppTestCase {
    static let allTests = [
        ("testSavingWritesOneEventPerChangedFieldAndNoneForTheRest", testSavingWritesOneEventPerChangedFieldAndNoneForTheRest),
        ("testAFieldChangedAndChangedBackWritesNothing", testAFieldChangedAndChangedBackWritesNothing),
        ("testABadTagOrKeywordOrTitleWritesNothingAtAll", testABadTagOrKeywordOrTitleWritesNothingAtAll),
        ("testAMoveIntoADescendantIsRefusedAndWritesNothing", testAMoveIntoADescendantIsRefusedAndWritesNothing),
        ("testAValueThatArrivedAfterTheFirstChangeBecomesAConflict", testAValueThatArrivedAfterTheFirstChangeBecomesAConflict),
        ("testUntouchedFieldsFollowTheModelAndDroppedFieldsAreForgotten", testUntouchedFieldsFollowTheModelAndDroppedFieldsAreForgotten),
    ]

    func setup(_ events: [Event]) throws -> (LocalState, TaskEditor, TaskModel) {
        let local = try makeLocal()
        try local.replaceCache(events: events, version: "v1")
        return (local, makeEditor(local), try local.model())
    }

    func testSavingWritesOneEventPerChangedFieldAndNoneForTheRest() throws {
        let (local, editor, model) = try setup(seed("a", "A", todo: "TODO"))
        var draft = TaskDraft(task: tid("a"))
        draft.setTitle("B", in: model)
        draft.setTodo("DONE", in: model)
        draft.setTags(["y", "x"], in: model)
        draft.setDeadline(stamp("<2026-12-08 Tue>"), in: model)
        draft.setParent(.file("b.org"), in: model)
        XCTAssertTrue(draft.hasChanges)
        let made = try editor.save(draft)
        XCTAssertEqual(
            made.map(\.value),
            [
                .title("B"), .todo("DONE"), .tags(["x", "y"]), .deadline("<2026-12-08 Tue>"),
                .parent("file:b.org"),
            ])
        XCTAssertEqual(made.map(\.replaces), [["a-title"], ["a-todo"], ["a-tags"], ["a-deadline"], ["a-parent"]])
        XCTAssertEqual(try local.pending(), made)
        let task = try local.model().tasks[tid("a")]
        XCTAssertEqual(task?.title, "B")
        XCTAssertEqual(task?.todo, "DONE")
        XCTAssertEqual(task?.parent, .file("b.org"))
    }

    func testAFieldChangedAndChangedBackWritesNothing() throws {
        let (local, editor, model) = try setup(seed("a", "A"))
        var draft = TaskDraft(task: tid("a"))
        draft.setTitle("B", in: model)
        draft.setTitle("A", in: model)
        draft.setTags(["x"], in: model)
        draft.setTags([], in: model)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(try editor.save(draft), [])
        XCTAssertEqual(try local.pending(), [])
    }

    func testABadTagOrKeywordOrTitleWritesNothingAtAll() throws {
        let (local, editor, model) = try setup(seed("a", "A"))
        let bad: [(inout TaskDraft) -> Void] = [
            { $0.setTags(["a:b"], in: model) },
            { $0.setTodo("WAITING", in: model) },
            { $0.setTitle("  ", in: model) },
        ]
        for change in bad {
            var draft = TaskDraft(task: tid("a"))
            draft.setBody("valid", in: model)
            draft.setPriority(.a, in: model)
            change(&draft)
            XCTAssertThrowsError(try editor.save(draft))
            XCTAssertEqual(try local.pending(), [], "the valid fields are not written either")
        }
        var blank = TaskDraft(task: tid("a"))
        blank.setTitle(" ", in: model)
        XCTAssertTrue(blank.hasBlankTitle)
        XCTAssertThrowsError(try editor.save(blank)) { XCTAssertEqual($0 as? EditError, .blankTitle) }
        var unknown = TaskDraft(task: tid("ghost"))
        unknown.setBody("x", in: model)
        XCTAssertThrowsError(try editor.save(unknown)) {
            XCTAssertEqual($0 as? EditError, .unknownTask(tid("ghost")))
        }
    }

    func testAMoveIntoADescendantIsRefusedAndWritesNothing() throws {
        let (local, editor, model) = try setup(seed("a", "A") + seed("b", "B", parent: "a"))
        var draft = TaskDraft(task: tid("a"))
        draft.setBody("valid", in: model)
        draft.setParent(.task(tid("b")), in: model)
        XCTAssertThrowsError(try editor.save(draft)) {
            XCTAssertEqual($0 as? EditError, .moveIntoDescendant(task: tid("a"), parent: tid("b")))
        }
        XCTAssertEqual(try local.pending(), [])
    }

    func testAValueThatArrivedAfterTheFirstChangeBecomesAConflict() throws {
        let local = try makeLocal()
        let editor = makeEditor(local)
        let base = seed("a", "A")
        try local.replaceCache(events: base, version: "v1")
        var draft = TaskDraft(task: tid("a"))
        draft.setTitle("mine", in: try local.model())
        // Another device retitled the task, and a sync brought it in while the
        // screen was open. The user never saw this title.
        let theirs = ev("t1", "a", .title("theirs"), "09:30:00", replaces: ["a-title"], device: "mac")
        try local.replaceCache(events: base + [theirs], version: "v2")
        XCTAssertEqual(try local.model().tasks[tid("a")]?.title, "theirs")
        try editor.save(draft)
        let model = try local.model()
        let conflict = model.conflictList().first?.fields.first
        XCTAssertEqual(conflict?.field, .title)
        let values = conflict?.candidates.map(\.value) ?? []
        XCTAssertEqual(values.count, 2)
        XCTAssertTrue(values.contains(.title("mine")) && values.contains(.title("theirs")))
    }

    func testUntouchedFieldsFollowTheModelAndDroppedFieldsAreForgotten() throws {
        let local = try makeLocal()
        let base = seed("a", "A", todo: "TODO")
        try local.replaceCache(events: base, version: "v1")
        var draft = TaskDraft(task: tid("a"))
        draft.setTitle("mine", in: try local.model())
        draft.setBody("note", in: try local.model())
        try local.replaceCache(
            events: base + [ev("t1", "a", .todo("DONE"), replaces: ["a-todo"])], version: "v2")
        let shown = draft.applied(to: try local.model().tasks[tid("a")]!)
        XCTAssertEqual(shown.title, "mine")
        XCTAssertEqual(shown.todo, "DONE", "a sync still updates the field the user did not touch")
        draft.drop(.title)
        draft.drop(.body)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(draft.applied(to: shown), shown)
    }
}
