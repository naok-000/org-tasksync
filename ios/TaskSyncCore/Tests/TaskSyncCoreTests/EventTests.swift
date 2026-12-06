import TaskSyncCore
import XCTest

final class EventTests: XCTestCase {
    static let allTests = [
        ("testEveryVectorEventRoundTrips", testEveryVectorEventRoundTrips),
        ("testCanonicalLinesRoundTripByteForByte", testCanonicalLinesRoundTripByteForByte),
        ("testWritesKeysInDesignOrder", testWritesKeysInDesignOrder),
        ("testEmptyValuesWriteTheirEmptyForm", testEmptyValuesWriteTheirEmptyForm),
        ("testUnknownKeysAreIgnored", testUnknownKeysAreIgnored),
        ("testEveryMissingKeyIsAnError", testEveryMissingKeyIsAnError),
        ("testBadLinesAreErrors", testBadLinesAreErrors),
        ("testMalformedAt", testMalformedAt),
        ("testValidAtEdgeCases", testValidAtEdgeCases),
        ("testStringsEscapeAndKeepUnicode", testStringsEscapeAndKeepUnicode),
    ]

    let good: [String: String] = [
        "id": "\"e1\"", "task": "\"t1\"", "field": "\"todo\"", "value": "\"DONE\"",
        "replaces": "[\"e0\"]", "at": "\"2026-12-06T01:15:00.123Z\"", "device": "\"mac\"",
    ]
    let order = ["id", "task", "field", "value", "replaces", "at", "device"]

    /// A line built from `good`, with `changes` applied; nil removes a key.
    func line(_ changes: [String: String?] = [:], extra: String = "") -> String {
        var m: [String: String?] = good.mapValues { $0 }
        for (k, v) in changes { m[k] = .some(v) }
        let parts = order.compactMap { k in m[k]!.map { "\"\(k)\":\($0)" } }
        return "{" + parts.joined(separator: ",") + extra + "}"
    }

    func assertBad(_ line: String, _ part: String, file: StaticString = #filePath, line n: UInt = #line) {
        XCTAssertThrowsError(try Event(line: line), line, file: file, line: n) { error in
            XCTAssertTrue("\(error)".contains(part), "\(error) should mention \(part)", file: file, line: n)
        }
    }

    func testEveryVectorEventRoundTrips() throws {
        for vector in try Vector.all() {
            for e in vector.events {
                let back = try Event(line: e.line)
                XCTAssertEqual(back, e, vector.name)
                XCTAssertEqual(back.line, e.line)
            }
        }
    }

    /// spec/lines/events.jsonl, which the Emacs writer made: Swift must read
    /// each line to the event its JSON says and write the same bytes back.
    func testCanonicalLinesRoundTripByteForByte() throws {
        let file = Vector.directory.deletingLastPathComponent().appendingPathComponent(
            "lines/events.jsonl")
        let bytes = try Data(contentsOf: file)
        let lines = try XCTUnwrap(String(data: bytes, encoding: .utf8))
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertGreaterThan(lines.count, 20)
        var written = Data()
        for line in lines {
            let e = try Event(line: line)
            guard case .object(let o) = try JSONValue(parsing: line) else {
                return XCTFail(line)
            }
            XCTAssertEqual(o["id"], .string(e.id), line)
            XCTAssertEqual(o["task"], .string(e.task), line)
            XCTAssertEqual(o["field"], .string(e.field.rawValue), line)
            XCTAssertEqual(o["value"], e.value.json, line)
            XCTAssertEqual(o["replaces"], .array(e.replaces.map(JSONValue.string)), line)
            XCTAssertEqual(o["at"], .string(e.at.text), line)
            XCTAssertEqual(o["device"], .string(e.device), line)
            // Compare bytes: Swift strings treat a letter with a combining
            // accent and the precomposed letter as equal.
            XCTAssertEqual(Data(e.line.utf8), Data(line.utf8), line)
            written.append(Data((e.line + "\n").utf8))
        }
        XCTAssertEqual(written, bytes)
    }

    func testWritesKeysInDesignOrder() throws {
        let text =
            #"{"id":"0f8e","task":"6c1e","field":"tags","value":["errand","home"],"replaces":["9b31","a"],"at":"2026-12-06T01:15:00.123Z","device":"mac"}"#
        XCTAssertEqual(try Event(line: text).line, text)
        // Keys in another order, and spaces, are read and written in order.
        let shuffled =
            #"{ "device":"mac", "at":"2026-12-06T01:15:00.123Z", "replaces":[], "value":false, "field":"archived", "task":"t", "id":"i" }"#
        XCTAssertEqual(
            try Event(line: shuffled).line,
            #"{"id":"i","task":"t","field":"archived","value":false,"replaces":[],"at":"2026-12-06T01:15:00.123Z","device":"mac"}"#)
    }

    func testEmptyValuesWriteTheirEmptyForm() throws {
        for f in Field.allCases {
            guard let v = f.value(from: f.emptyJSON) else { continue }
            let e = Event(
                id: "i", task: "t", value: v, replaces: [],
                at: EventTime("2026-12-06T01:15:00.123Z")!, device: "d")
            XCTAssertTrue(e.line.contains("\"value\":\(f.emptyJSON.text),"), e.line)
        }
    }

    func testUnknownKeysAreIgnored() throws {
        let e = try Event(line: line(extra: ",\"note\":{\"a\":[1]},\"v\":2"))
        XCTAssertEqual(e.id, "e1")
        XCTAssertEqual(e.value, .todo("DONE"))
        XCTAssertEqual(e.replaces, ["e0"])
        XCTAssertEqual(e.device, "mac")
    }

    func testEveryMissingKeyIsAnError() {
        for k in order { assertBad(line([k: nil]), "missing key `\(k)`") }
    }

    func testBadLinesAreErrors() {
        assertBad("", "not valid JSON")
        assertBad("{", "not valid JSON")
        assertBad("{\"id\":\"e1\"} trailing", "not valid JSON")
        assertBad("[]", "not a JSON object")
        assertBad("\"x\"", "not a JSON object")
        assertBad("null", "not a JSON object")
        assertBad(line(["field": "\"nope\""]), "unknown field `nope`")
        assertBad(line(["field": "3"]), "key `field` is not a string")
        assertBad(line(["id": "7"]), "key `id` is not a string")
        assertBad(line(["task": "null"]), "key `task` is not a string")
        assertBad(line(["device": "[]"]), "key `device` is not a string")
        assertBad(line(["at": "5"]), "key `at` is not a string")
        assertBad(line(["value": "5"]), "wrong type")
        assertBad(line(["value": "[]"]), "wrong type")
        assertBad(line(["field": "\"title\"", "value": "null"]), "wrong type")
        assertBad(line(["field": "\"title\"", "value": "[\"a\"]"]), "wrong type")
        assertBad(line(["field": "\"priority\"", "value": "\"D\""]), "wrong type")
        assertBad(line(["field": "\"tags\"", "value": "\"a\""]), "wrong type")
        assertBad(line(["field": "\"tags\"", "value": "[1]"]), "wrong type")
        assertBad(line(["field": "\"tags\"", "value": "null"]), "wrong type")
        assertBad(line(["field": "\"archived\"", "value": "null"]), "wrong type")
        assertBad(line(["field": "\"archived\"", "value": "1"]), "wrong type")
        assertBad(line(["replaces": "\"e0\""]), "`replaces`")
        assertBad(line(["replaces": "null"]), "`replaces`")
        assertBad(line(["replaces": "{}"]), "`replaces`")
        assertBad(line(["replaces": "[1]"]), "`replaces`")
        assertBad(line(["replaces": "[\"a\",null]"]), "`replaces`")
    }

    func testMalformedAt() {
        for at in [
            "", "2026-12-06", "2026-12-06T01:15:00Z", "2026-12-06T01:15:00.123", "2026-12-06 01:15:00.123Z",
            "2026-12-06T01:15:00.12Z", "2026-12-06T01:15:00.1234Z", "2026-13-06T01:15:00.123Z",
            "2026-00-06T01:15:00.123Z", "2026-12-00T01:15:00.123Z", "2026-12-32T01:15:00.123Z",
            "2026-04-31T01:15:00.123Z", "2026-02-29T01:15:00.123Z", "2026-12-06T24:15:00.123Z",
            "2026-12-06T01:60:00.123Z", "2026-12-06T01:15:60.123Z", "2026-12-06T01:15:00.123+09:00",
            "2026-12-06T01:15:00.12aZ", " 2026-12-06T01:15:00.123Z",
        ] {
            assertBad(line(["at": "\"\(at)\""]), "malformed `at`")
        }
    }

    func testValidAtEdgeCases() {
        for at in [
            "2028-02-29T23:59:59.999Z", "2000-02-29T00:00:00.000Z", "2026-12-31T00:00:00.000Z",
        ] {
            XCTAssertNotNil(EventTime(at), at)
        }
        XCTAssertNil(EventTime("1900-02-29T00:00:00.000Z"))
    }

    func testStringsEscapeAndKeepUnicode() throws {
        let value = "line1\nline2\t\"q\" \\ \u{01} 日本語 \u{1F600}"
        let e = Event(
            id: "i", task: "t", value: .body(value), replaces: [],
            at: EventTime("2026-12-06T01:15:00.123Z")!, device: "d")
        XCTAssertFalse(e.line.contains("\n"))
        XCTAssertTrue(e.line.contains("日本語"))
        XCTAssertEqual(try Event(line: e.line), e)
    }
}
