import XCTest
@testable import TaskSyncCore

final class FormatTests: XCTestCase {
    /// testdata/format.json: text rules and line parsing, shared with the Emacs tests.
    func testFormatVectors() throws {
        let data = try testdata("format.json")
        func pairs(_ key: String) -> [(String, JSONValue)] {
            data[key]!.arrayValue!.map { p in (p.arrayValue![0].stringValue!, p.arrayValue![1]) }
        }
        for (input, out) in pairs("sanitize_title") { XCTAssertEqual(TaskActions.sanitizeTitle(input), out.stringValue) }
        for (input, out) in pairs("sanitize_body") { XCTAssertEqual(TaskActions.sanitizeBody(input), out.stringValue) }
        for (input, out) in pairs("timestamps") { XCTAssertEqual(OrgTimestamp.normalize(input), out.stringValue) }
        for (input, out) in pairs("file_names") { XCTAssertEqual(Writer.writer(ofFile: input), out.stringValue, input) }
        let crlf = data["crlf_log"]!.objectValue!
        XCTAssertEqual(LineCodec.parse(crlf["text"]!.stringValue!, writer: crlf["writer"]!.stringValue!,
                                       cipher: nil).ops.count, crlf["ops"]!.integral)
        for c in data["lines"]!.arrayValue! {
            let o = c.objectValue!
            let line = o["line"]!.stringValue!
            let result: String
            switch LineCodec.decode(Substring(line), writer: o["writer"]!.stringValue!, cipher: nil) {
            case .op: result = "op"
            case .unsupported: result = "unsupported"
            case .invalid: result = "invalid"
            case .undecryptable: result = "undecryptable"
            }
            XCTAssertEqual(result, o["result"]!.stringValue!, line)
        }
    }
}

final class CodecTests: XCTestCase {
    /// `field` is a string or null on every kind of op, as on Emacs.
    func testFieldIsCheckedOnEveryOp() throws {
        let line = #"{"v":2,"op":"create","id":"t1","field":5,"ts":"2026-12-01T00:00:00.000Z","dev":"iphone@bbbbbb","seq":1,"parent":null,"file":"inbox.org","fields":{"title":"x"}}"#
        let obj = try JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8))
        XCTAssertFalse(Op.isValid(obj))
    }

    func testRoundTripAndPartialLine() throws {
        let op = Op(op: .set, id: "a", field: "body", value: .string("日本語\n二行目"),
                    base: nil, ts: "2026-11-28T10:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)
        let line = try LineCodec.encode(op, cipher: nil)
        XCTAssertTrue(line.contains("\"base\":null"))
        XCTAssertTrue(line.contains("\"v\":2"))
        XCTAssertFalse(line.contains("\n"))
        let parsed = LineCodec.parse(line + "\n" + "{\"v\":2,\"op\":\"set\"", writer: "iphone@bbbbbb", cipher: nil)
        XCTAssertEqual(parsed.ops, [op])
        XCTAssertEqual(parsed.undecryptable + parsed.unsupported + parsed.invalid, 0)
        let broken = LineCodec.parse("garbage\n" + line + "\n", writer: "iphone@bbbbbb", cipher: nil)
        XCTAssertEqual(broken.ops.count, 1)
        XCTAssertEqual(broken.invalid, 1)
        // A line under another writer's file name is not used.
        XCTAssertEqual(LineCodec.parse(line + "\n", writer: "mac@aaaaaa", cipher: nil).invalid, 1)
    }

    func testCreateEncodesNullParent() throws {
        let d = TaskActions.create(title: "x", todo: "TODO", id: "id1")
        let line = try LineCodec.encode(d.numbered(ts: "2026-11-28T10:00:00.000Z", dev: "iphone@bbbbbb", seq: 1), cipher: nil)
        XCTAssertTrue(line.contains("\"parent\":null"))
        XCTAssertTrue(line.contains("\"file\":\"inbox.org\""))
    }

    #if canImport(CryptoKit)
    func testCryptoVectorsFromOtherImplementations() throws {
        let data = try testdata("crypto.json")
        let cipher = try ChaChaPolyCipher(base64Key: data["key"]!.stringValue!)
        for c in data["cases"]!.arrayValue! {
            let o = c.objectValue!
            let line = o["line"]!.stringValue!
            let sealed = Data(base64Encoded: String(line.dropFirst(3)))!
            let plain = try cipher.open(sealed)
            XCTAssertEqual(String(decoding: plain, as: UTF8.self), o["plaintext"]!.stringValue!)
        }
        let op = Op(op: .set, id: "a", field: "title", value: .string("秘密"),
                    ts: "2026-11-28T10:00:00.000Z", dev: "iphone@bbbbbb", seq: 1)
        let line = try LineCodec.encode(op, cipher: cipher)
        XCTAssertTrue(line.hasPrefix("E1:"))
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: op.dev, cipher: cipher), .op(op))
        let other = try ChaChaPolyCipher(base64Key: ChaChaPolyCipher.generateKey())
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: op.dev, cipher: other), .undecryptable)
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: op.dev, cipher: nil), .undecryptable)
    }
    #endif

    /// Same lines as the Emacs test org-tasksync-test-duplicate-key-content.
    func testDuplicateKeyContent() throws {
        let data = try testdata("format.json")
        for c in data["duplicate_lines"]!.arrayValue! {
            let o = c.objectValue!
            let text = o["lines"]!.arrayValue!.compactMap(\.stringValue).joined(separator: "\n") + "\n"
            let ops = LineCodec.parse(text, writer: "iphone@bbbbbb", cipher: nil).ops
            XCTAssertEqual(Reducer.reduce(ops).duplicateKeyOps, o["dropped"]!.integral, o["name"]!.stringValue!)
        }
    }

    /// Constants shared with the Emacs package (testdata/constants.json).
    func testConstants() throws {
        let c = try testdata("constants.json")
        XCTAssertEqual(c["fields"]!.arrayValue!.compactMap(\.stringValue), Field.allCases.map(\.rawValue))
        XCTAssertEqual(c["inbox_file"]!.stringValue, TaskNode.inboxFile)
        XCTAssertEqual(c["config_prefix"]!.stringValue, TaskState.configPrefix)
        XCTAssertEqual(c["resolved"]!.stringValue, TaskNode.resolved)
        XCTAssertEqual(c["encrypted_prefix"]!.stringValue, LineCodec.encryptedPrefix)
        XCTAssertEqual(Int64(c["config_lifetime_days"]!.integral!) * 24 * 3600 * 1000, TaskState.configLifetime)
        let install = Writer.make(device: "iphone").split(separator: "@")[1]
        XCTAssertEqual(install.count, c["install_id_length"]!.integral)
    }
}
