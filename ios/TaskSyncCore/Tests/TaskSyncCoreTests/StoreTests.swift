import XCTest
@testable import TaskSyncCore

@MainActor
final class StoreTests: XCTestCase {
    func testTwoDevicesThroughTransport() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        XCTAssertTrue(phone.writer.hasPrefix("iphone@"))
        let draft = TaskActions.create(title: "歯医者の予約", todo: "TODO", deadline: "2026-12-05", id: "t1")
        try phone.record([draft], now: OpTime.milliseconds("2026-11-30T23:59:59.000Z")!)
        XCTAssertEqual(phone.pendingOps.count, 1)
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
        let november = phone.writer + ".2026-11.jsonl"
        let novemberText = await remote.content(of: november)
        XCTAssertNotNil(novemberText)

        // Another device (e.g. Emacs on a Mac) appends to its own file.
        await remote.write("mac@aaaaaa.2099-01.jsonl",
            "{\"v\":2,\"op\":\"set\",\"id\":\"t1\",\"field\":\"todo\",\"value\":\"DONE\",\"ts\":\"2099-01-01T00:00:00.000Z\",\"dev\":\"mac@aaaaaa\",\"seq\":1}\n")
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.state.nodes["t1"]?.todo, "DONE")
        XCTAssertEqual(phone.writers.map(\.name), ["iphone", "mac"])

        // New ops come after everything seen (hybrid logical clock), so in a new month file.
        try phone.record(TaskActions.set(phone.state.nodes["t1"]!, .todo, .string("TODO")))
        XCTAssertEqual(phone.state.nodes["t1"]?.todo, "TODO")
        try await phone.sync(using: remote)
        let text = await remote.content(of: phone.writer + ".2099-01.jsonl")!
        XCTAssertEqual(text.split(separator: "\n").count, 1)
        XCTAssertTrue(text.hasSuffix("\n"))
        let novemberAfter = await remote.content(of: november)!
        XCTAssertEqual(novemberAfter.split(separator: "\n").count, 1)
    }

    func testReinstallWritesAsANewWriter() async throws {
        let remote = MemoryTransport()
        let first = TaskStore(directory: nil, device: "iphone")
        try first.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await first.sync(using: remote)

        // Fresh install with the same name, offline capture before the first sync.
        let second = TaskStore(directory: nil, device: "iphone")
        XCTAssertNotEqual(first.writer, second.writer)
        try second.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        try await second.sync(using: remote)
        try await first.sync(using: remote)
        XCTAssertEqual(Set(second.state.nodes.keys), ["a", "b"])
        XCTAssertEqual(first.state.nodes.keys.sorted(), second.state.nodes.keys.sorted())
        XCTAssertEqual(first.skipped.total, 0)
    }

    func testLostPutReplyIsRecovered() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await phone.sync(using: remote)
        // The server stores a newer version of our file than we know about.
        let name = try await remote.list().first!.name
        await remote.write(name, await remote.content(of: name)!)
        try phone.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
        let stored = await remote.content(of: name)!
        XCTAssertEqual(stored.split(separator: "\n").count, 2)
    }

    func testOwnFileWithForeignLinesIsNotOverwritten() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await phone.sync(using: remote)
        // Another install (a restored copy) wrote under the same writer id.
        let name = try await remote.list().first!.name
        let foreign = await remote.content(of: name)! + "{\"v\":2}\n"
        await remote.write(name, foreign)
        try phone.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        do {
            try await phone.sync(using: remote)
            XCTFail("expected writerInUse")
        } catch TransportError.writerInUse {}
        let after = await remote.content(of: name)
        XCTAssertEqual(after, foreign)
    }

    func testRecordFailsWhenItCannotBeSaved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let phone = TaskStore(directory: dir, device: "iphone")
        // A directory where the store file should be makes writing fail.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("store.json"),
                                                withIntermediateDirectories: true)
        XCTAssertThrowsError(try phone.record([TaskActions.create(title: "x", todo: "TODO", id: "a")]))
        XCTAssertNil(phone.state.nodes["a"])
        XCTAssertTrue(phone.pendingOps.isEmpty)
    }

    func testDestinationChangedDuringSync() async throws {
        let old = SlowPutTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        let running = Task { try await phone.sync(using: old) }
        try await Task.sleep(nanoseconds: 100_000_000)  // inside put() to the old destination
        phone.resetRemote()
        try await running.value
        // A PUT to the old destination that was not confirmed may have stored nothing.
        XCTAssertEqual(phone.pendingOps.count, 1)
    }

    /// A PUT to the old destination rejected after the destination changed
    /// leaves the lines kept for the new destination alone.
    func testPutRejectedAfterDestinationChange() async throws {
        let old = RejectingPut(delay: 300_000_000)
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        let running = Task { try await phone.sync(using: old) }
        try await Task.sleep(nanoseconds: 100_000_000)  // inside put() to the old destination
        phone.resetRemote()
        do { try await running.value } catch {}
        XCTAssertEqual(phone.pendingOps.map(\.dev), [phone.writer])
        try await phone.sync(using: MemoryTransport())
        XCTAssertTrue(phone.pendingOps.isEmpty)
    }

    /// A line in a PUT answered with 502 may not be stored anywhere, so a
    /// destination change keeps it for the new destination.
    func testUnconfirmedLineGoesToTheNewDestination() async throws {
        let old = RejectingPut(status: 502)
        let new = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        do { try await phone.sync(using: old) } catch {}
        phone.resetRemote()
        try await phone.sync(using: new)
        let files = try await new.list()
        XCTAssertEqual(files.map(\.writer), [phone.writer])
        XCTAssertNotNil(phone.state.nodes["a"])
    }

    /// While encryption is on without a valid key, lines are neither encoded
    /// as plaintext nor sent, also across a destination change.
    func testNoPlaintextWhileEncryptionIsRequiredWithoutAKey() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.encryptionRequired = true
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "秘密", todo: "TODO", id: "a")])
        phone.cipher = nil
        XCTAssertThrowsError(try phone.record([TaskActions.create(title: "秘密2", todo: "TODO", id: "b")]))
        phone.resetRemote()
        XCTAssertEqual(phone.pendingOps.count, 1)
        XCTAssertFalse(phone.ownLines.contains { $0.contains("秘密") })
        do {
            try await phone.sync(using: remote)
            XCTFail("expected invalidKey")
        } catch CipherError.invalidKey {}
        let sent = try await remote.list()
        XCTAssertTrue(sent.isEmpty)
        phone.cipher = KeyedCipher(key: 1)
        try await phone.sync(using: remote)
        let content = await remote.content(of: try await remote.list()[0].name)!
        XCTAssertTrue(content.hasPrefix("E1:"))
    }

    /// Lines left unencoded for want of a key are encoded once encryption is
    /// turned off.
    func testUnencodedLinesAreEncodedWhenEncryptionIsTurnedOff() async throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.encryptionRequired = true
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        phone.cipher = nil
        phone.resetRemote()
        phone.encryptionRequired = false
        let remote = MemoryTransport()
        try await phone.sync(using: remote)
        let content = await remote.content(of: try await remote.list()[0].name)!
        XCTAssertEqual(LineCodec.parse(content, writer: phone.writer, cipher: nil).ops.map(\.id), ["a"])
    }

    /// After a destination change, only the lines never sent go to the new
    /// destination, renumbered under a new writer id.
    func testDestinationChangeSendsOnlyUnsentLinesUnderANewWriter() async throws {
        let old = MemoryTransport()
        let new = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "送信済み", todo: "TODO", id: "a")])
        try await phone.sync(using: old)
        try phone.record([TaskActions.create(title: "未送信", body: "元", todo: "TODO", id: "b")])
        try phone.record(TaskActions.editBody(phone.state.nodes["b"]!, "後", seen: phone.state.nodes["b"]!.bodyKey))
        let oldWriter = phone.writer
        phone.resetRemote()
        XCTAssertNotEqual(phone.writer, oldWriter)
        XCTAssertEqual(Writer.deviceName(of: phone.writer), "iphone")
        try await phone.sync(using: new)
        let files = try await new.list()
        XCTAssertEqual(files.map(\.writer), [phone.writer])
        let text = await new.content(of: files[0].name)!
        XCTAssertFalse(text.contains("送信済み"))
        let ops = LineCodec.parse(text, writer: phone.writer, cipher: nil).ops
        XCTAssertEqual(ops.map(\.seq), [1, 2])
        XCTAssertEqual(ops[1].base, "\(phone.writer):1")
        XCTAssertEqual(phone.state.nodes["b"]?.body, "後")
        XCTAssertTrue(phone.state.nodes["b"]!.conflicts.isEmpty)
    }

    /// A push stops when the store cannot record that its lines are about to be
    /// sent: after a restart they would be encrypted again, and the retry would
    /// not match what GitHub holds.
    func testPushStopsWhenTheStoreCannotBeSaved() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let remote = MemoryTransport()
        let phone = TaskStore(directory: dir, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        let store = dir.appendingPathComponent("store.json")
        try FileManager.default.removeItem(at: store)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        do {
            try await phone.sync(using: remote)
            XCTFail("expected the save to fail")
        } catch {}
        let sent = try await remote.list()
        XCTAssertTrue(sent.isEmpty)
    }

    /// With a key that opens none of the other writers' encrypted lines, nothing
    /// is sent: lines once in a PUT keep their bytes, so correcting the key later
    /// could not make them readable.
    func testWrongKeyStopsThePush() async throws {
        let remote = MemoryTransport()
        let mac = TaskStore(directory: nil, device: "mac")
        mac.cipher = KeyedCipher(key: 1)
        try mac.record([TaskActions.create(title: "Mac", todo: "TODO", id: "m")])
        try await mac.sync(using: remote)
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 2)
        try phone.record([TaskActions.create(title: "iPhone", todo: "TODO", id: "p")])
        do {
            try await phone.sync(using: remote)
            XCTFail("expected wrongKey")
        } catch CipherError.wrongKey {}
        let files = try await remote.list()
        XCTAssertEqual(files.count, 1)
        phone.cipher = KeyedCipher(key: 1)
        try await phone.sync(using: remote)
        try await mac.sync(using: remote)
        XCTAssertEqual(mac.state.nodes["p"]?.title, "iPhone")
    }

    /// A store saved before decrypted lines were counted does not take a
    /// readable log for one the key cannot open.
    func testStoreWithoutDecryptedCountsStillPushes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let remote = MemoryTransport()
        for (device, key) in [("old", UInt8(1)), ("mac", UInt8(2))] {
            let other = TaskStore(directory: nil, device: device)
            other.cipher = KeyedCipher(key: key)
            try other.record([TaskActions.create(title: device, todo: "TODO", id: device)])
            let own = MemoryTransport()
            try await other.sync(using: own)
            for f in try await own.list() { await remote.write(f.name, await own.content(of: f.name)!) }
        }
        let before = TaskStore(directory: dir, device: "iphone")
        before.cipher = KeyedCipher(key: 2)
        try await before.sync(using: remote)
        let url = dir.appendingPathComponent("store.json")
        let saved = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(saved.contains(#""decrypted":"#))
        try saved.replacingOccurrences(of: #","decrypted":\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #""decrypted":\d+,"#, with: "", options: .regularExpression)
            .write(to: url, atomically: true, encoding: .utf8)
        let phone = TaskStore(directory: dir, device: "iphone")
        phone.cipher = KeyedCipher(key: 2)
        try phone.record([TaskActions.create(title: "iPhone", todo: "TODO", id: "p")])
        try await phone.sync(using: remote)
        XCTAssertTrue(phone.pendingOps.isEmpty)
    }

    /// A wrong key does not fail a sync with nothing to send.
    func testWrongKeyDoesNotFailASyncWithNothingToSend() async throws {
        let remote = MemoryTransport()
        let mac = TaskStore(directory: nil, device: "mac")
        mac.cipher = KeyedCipher(key: 1)
        try mac.record([TaskActions.create(title: "Mac", todo: "TODO", id: "m")])
        try await mac.sync(using: remote)
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 2)
        try await phone.sync(using: remote)
        XCTAssertNotNil(phone.lastSync)
    }

    /// Lines under an old key next to readable ones do not stop the push.
    func testOldKeyLinesNextToReadableOnesDoNotStopThePush() async throws {
        let remote = MemoryTransport()
        for (device, key) in [("old", UInt8(1)), ("mac", UInt8(2))] {
            let other = TaskStore(directory: nil, device: device)
            other.cipher = KeyedCipher(key: key)
            try other.record([TaskActions.create(title: device, todo: "TODO", id: device)])
            let own = MemoryTransport()
            try await other.sync(using: own)
            for f in try await own.list() { await remote.write(f.name, await own.content(of: f.name)!) }
        }
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 2)
        try phone.record([TaskActions.create(title: "iPhone", todo: "TODO", id: "p")])
        try await phone.sync(using: remote)
        XCTAssertTrue(phone.pendingOps.isEmpty)
        XCTAssertEqual(phone.skipped.undecryptable, 1)
    }

    func testDestinationChangedDuringListing() async throws {
        let old = SlowListTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        let running = Task { try await phone.sync(using: old) }
        try await Task.sleep(nanoseconds: 100_000_000)  // inside list() of the old destination
        phone.resetRemote()
        try phone.record([TaskActions.create(title: "新しい方へ", todo: "TODO", id: "a")])
        try await running.value
        let sent = try await old.inner.list()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(phone.pendingOps.count, 1)
    }

    /// A branch reset to a commit without this install's file gets it again.
    func testOwnFileGoneFromRemoteIsSentAgain() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await phone.sync(using: remote)
        let name = try await remote.list().first!.name
        await remote.remove(name)
        try await phone.sync(using: remote)
        let content = await remote.content(of: name)
        XCTAssertNotNil(content)
    }

    /// A sync asked for while one runs against the old destination runs against
    /// the new one.
    func testSyncRequestedDuringDestinationChangeUsesNewDestination() async throws {
        let old = SlowListTransport()
        let new = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        let running = Task { try await phone.sync(using: old) }
        try await Task.sleep(nanoseconds: 100_000_000)
        phone.resetRemote()
        try phone.record([TaskActions.create(title: "新しい方へ", todo: "TODO", id: "a")])
        try await phone.sync(using: new)  // returns at once: a sync is running
        try await running.value
        let sent = try await new.list()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// The clock does not go back when a log read before becomes shorter (§5.1).
    func testClockDoesNotGoBackAfterReset() async throws {
        let remote = MemoryTransport()
        let future = "2099-01-01T00:00:00.000Z"
        await remote.write("mac@aaaaaa.2099-01.jsonl",
                           #"{"v":2,"op":"create","id":"m","parent":null,"file":"inbox.org","fields":{"title":"x"},"ts":"\#(future)","dev":"mac@aaaaaa","seq":1}"# + "\n")
        let phone = TaskStore(directory: nil, device: "iphone")
        try await phone.sync(using: remote)
        phone.resetRemote()
        try phone.record([TaskActions.create(title: "後", todo: "TODO", id: "a")])
        XCTAssertGreaterThan(phone.pendingOps.last!.ts, future)
    }

    /// Lines recorded before encryption was turned on are encrypted before they
    /// are first sent.
    func testUnsentLinesAreEncryptedWhenEncryptionIsTurnedOn() async throws {
        struct Reversing: LineCipher {
            func seal(_ plaintext: Data) throws -> Data { Data(plaintext.reversed()) }
            func open(_ sealed: Data) throws -> Data { Data(sealed.reversed()) }
        }
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "秘密", todo: "TODO", id: "a")])
        phone.cipher = Reversing()
        try await phone.sync(using: remote)
        let name = try await remote.list().first!.name
        let content = await remote.content(of: name)!
        XCTAssertTrue(content.hasPrefix("E1:"))
        XCTAssertFalse(content.contains("秘密"))
    }

    /// Lines in a PUT that GitHub rejected were not stored, so they are still
    /// encrypted when encryption is turned on.
    func testLinesInARejectedPutAreEncryptedLater() async throws {
        struct Reversing: LineCipher {
            func seal(_ plaintext: Data) throws -> Data { Data(plaintext.reversed()) }
            func open(_ sealed: Data) throws -> Data { Data(sealed.reversed()) }
        }
        let remote = RejectingPut()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "秘密", todo: "TODO", id: "a")])
        do { try await phone.sync(using: remote) } catch {}
        phone.cipher = Reversing()
        try await phone.sync(using: remote)
        let name = try await remote.list().first!.name
        let content = await remote.inner.content(of: name)!
        XCTAssertTrue(content.hasPrefix("E1:"))
        XCTAssertFalse(content.contains("秘密"))
    }

    /// A 502 does not prove that GitHub stored nothing, so the lines of that PUT
    /// keep their bytes when encryption is turned on, and the retry matches what
    /// GitHub holds.
    func testLinesInAPutAnsweredWith502KeepTheirBytes() async throws {
        struct Reversing: LineCipher {
            func seal(_ plaintext: Data) throws -> Data { Data(plaintext.reversed()) }
            func open(_ sealed: Data) throws -> Data { Data(sealed.reversed()) }
        }
        let remote = RejectingPut(status: 502, stores: true)
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        do { try await phone.sync(using: remote) } catch {}
        phone.cipher = Reversing()
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// A key set while a PUT is in flight reaches its lines once GitHub rejects it.
    func testKeySetDuringARejectedPutEncryptsItsLines() async throws {
        struct Reversing: LineCipher {
            func seal(_ plaintext: Data) throws -> Data { Data(plaintext.reversed()) }
            func open(_ sealed: Data) throws -> Data { Data(sealed.reversed()) }
        }
        let remote = RejectingPut(delay: 300_000_000)
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "秘密", todo: "TODO", id: "a")])
        let first = Task { try await phone.sync(using: remote) }
        try await Task.sleep(nanoseconds: 100_000_000)  // the sync is inside put()
        phone.cipher = Reversing()
        do { try await first.value } catch {}
        try await phone.sync(using: remote)
        let name = try await remote.list().first!.name
        let content = await remote.inner.content(of: name)!
        XCTAssertTrue(content.hasPrefix("E1:"))
        XCTAssertFalse(content.contains("秘密"))
    }

    /// A log gone from the listing is dropped, as on Emacs after a pull.
    func testLogGoneFromListingIsDropped() async throws {
        let remote = MemoryTransport()
        let name = "mac@aaaaaa.2026-12.jsonl"
        await remote.write(name, #"{"v":2,"op":"create","id":"m","parent":null,"file":"inbox.org","fields":{"title":"x"},"ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":1}"# + "\n")
        let phone = TaskStore(directory: nil, device: "iphone")
        try await phone.sync(using: remote)
        XCTAssertNotNil(phone.state.nodes["m"])
        await remote.remove(name)
        try await phone.sync(using: remote)
        XCTAssertNil(phone.state.nodes["m"])
    }

    /// Unsent encrypted lines keep their bytes when the key becomes invalid: they
    /// are never turned into plaintext.
    func testUnsentEncryptedLinesAreNotDecrypted() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "秘密", todo: "TODO", id: "a")])
        let line = phone.ownLines.first!
        phone.cipher = nil
        XCTAssertEqual(phone.ownLines.first, line)
    }

    /// Unsent lines encrypted with a wrong key are encrypted again with the
    /// corrected key, so that other devices can read them.
    func testUnsentLinesFollowACorrectedKey() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "秘密", todo: "TODO", id: "a")])
        phone.cipher = KeyedCipher(key: 2)
        let line = phone.ownLines.first!
        XCTAssertEqual(LineCodec.decode(Substring(line), writer: phone.writer, cipher: KeyedCipher(key: 2)),
                       .op(phone.pendingOps[0]))
    }

    /// An encrypted line in a PUT whose reply was lost keeps its bytes when the
    /// key changes, so the retry matches what GitHub holds.
    func testEncryptedLineInAPutWithoutReplyKeepsItsBytes() async throws {
        let remote = LosingReply()
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        do { try await phone.sync(using: remote) } catch {}
        phone.cipher = KeyedCipher(key: 2)
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// Lines once sent keep their bytes when the key is set again after the
    /// store has forgotten what was sent, as AppModel.update does by setting the
    /// key and then resetting the remote side.
    func testSentLinesKeepTheirBytesAfterResetRemote() async throws {
        let remote = MemoryTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        try await phone.sync(using: remote)
        phone.resetRemote()
        phone.cipher = KeyedCipher(key: 1)
        try phone.record([TaskActions.create(title: "二", todo: "TODO", id: "b")])
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// A plaintext line in a PUT whose reply was lost stays plaintext when
    /// encryption is turned on, so the retry matches what GitHub holds.
    func testLineInAPutWithoutReplyIsNotEncryptedLater() async throws {
        struct Reversing: LineCipher {
            func seal(_ plaintext: Data) throws -> Data { Data(plaintext.reversed()) }
            func open(_ sealed: Data) throws -> Data { Data(sealed.reversed()) }
        }
        let remote = LosingReply()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        do { try await phone.sync(using: remote) } catch {}
        phone.cipher = Reversing()
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    func testPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = TaskStore(directory: dir, device: "iphone")
        try a.record([TaskActions.create(title: "保存される", todo: "TODO", id: "p")])
        let b = TaskStore(directory: dir, device: "ignored")
        XCTAssertEqual(b.device, "iphone")
        XCTAssertEqual(b.writer, a.writer)
        XCTAssertEqual(b.state.nodes["p"]?.title, "保存される")
        XCTAssertEqual(b.pendingOps.count, 1)
    }

    /// The body seen when editing started is the base, so an edit that arrived from
    /// another device while the editor was open is kept as a conflict.
    func testBodyEditedDuringSyncKeepsRemoteEditAsConflict() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "メモ", body: "元の本文", todo: "TODO", id: "t1")])
        let seen = phone.state.nodes["t1"]!.bodyKey  // the user starts editing the memo

        phone.addRemote([Op(op: .set, id: "t1", field: "body", value: .string("Mac 版"),
                            base: seen, ts: "2099-01-01T00:00:00.000Z",
                            dev: "mac@aaaaaa", seq: 1)], name: "mac@aaaaaa.2099-01.jsonl")

        try phone.record(TaskActions.editBody(phone.state.nodes["t1"]!, "iPhone 版", seen: seen))
        let node = phone.state.nodes["t1"]!
        XCTAssertEqual(node.body, "iPhone 版")
        XCTAssertEqual(node.conflicts.map(\.value), ["Mac 版"])
        XCTAssertEqual(node.conflicts.first?.device, "mac")
    }

    /// A conflict dealt with on one device is no longer open anywhere.
    func testConflictCanBeResolved() throws {
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "メモ", body: "元の本文", todo: "TODO", id: "t1")])
        let seen = phone.state.nodes["t1"]!.bodyKey
        phone.addRemote([Op(op: .set, id: "t1", field: "body", value: .string("Mac 版"),
                            base: seen, ts: "2099-01-01T00:00:00.000Z",
                            dev: "mac@aaaaaa", seq: 1)], name: "mac@aaaaaa.2099-01.jsonl")
        try phone.record(TaskActions.editBody(phone.state.nodes["t1"]!, "iPhone 版", seen: seen))
        let node = phone.state.nodes["t1"]!
        XCTAssertEqual(node.openConflicts.count, 1)
        try phone.record(TaskActions.resolve(node.openConflicts[0], of: node))
        XCTAssertTrue(phone.state.nodes["t1"]!.openConflicts.isEmpty)
        XCTAssertEqual(phone.state.nodes["t1"]!.conflicts.count, 1)
    }

    /// An operation recorded while a push is in flight is sent by the same sync.
    func testOpRecordedDuringPushIsSentBySameSync() async throws {
        let remote = SlowPutTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一つ目", todo: "TODO", id: "t1")])
        let first = Task { try await phone.sync(using: remote) }
        try await Task.sleep(nanoseconds: 100_000_000)  // the first sync is inside put()
        try phone.record([TaskActions.create(title: "二つ目", todo: "TODO", id: "t2")])
        try await phone.sync(using: remote)  // what AppModel.scheduleSync ends up calling
        try await first.value
        XCTAssertEqual(phone.pendingOps.count, 0)
    }

    /// A sync asked for while one runs is not lost when the running one fails,
    /// as when the app goes to the background, SwiftUI cancels the task that
    /// syncs, and the app comes back before that sync has ended.
    func testSyncRequestedDuringACancelledSyncStillRuns() async throws {
        /// Fails when its task is cancelled, as URLSession does.
        struct CancellableTransport: LogTransport {
            let inner = MemoryTransport()
            func list() async throws -> [RemoteFile] {
                try Task.checkCancellation()
                return try await inner.list()
            }
            func fetch(_ file: RemoteFile) async throws -> Data { try await inner.fetch(file) }
            func put(name: String, content: Data, sha: String?) async throws -> String {
                try Task.checkCancellation()
                return try await inner.put(name: name, content: content, sha: sha)
            }
        }
        let remote = CancellableTransport()
        let phone = TaskStore(directory: nil, device: "iphone")
        try phone.record([TaskActions.create(title: "一", todo: "TODO", id: "a")])
        let running = Task { try await phone.sync(using: SlowListTransport()) }
        try await Task.sleep(nanoseconds: 100_000_000)  // inside list()
        running.cancel()
        try await phone.sync(using: remote)  // returns at once: a sync is running
        try await running.value
        XCTAssertEqual(phone.pendingOps.count, 0)
        let sent = try await remote.inner.list()
        XCTAssertEqual(sent.count, 1)
    }

    /// The store stays busy while a failed sync hands over to the one requested
    /// meanwhile: a sync started in between would run alongside it.
    func testStoreStaysBusyWhileARequestedSyncTakesOver() async throws {
        actor FailingList: LogTransport {
            func list() async throws -> [RemoteFile] {
                try await Task.sleep(nanoseconds: 300_000_000)
                throw URLError(.timedOut)
            }
            func fetch(_ file: RemoteFile) async throws -> Data { Data() }
            func put(name: String, content: Data, sha: String?) async throws -> String { "" }
        }
        let phone = TaskStore(directory: nil, device: "iphone")
        let failedSyncReturned = Flag()
        let running = Task {
            try await phone.sync(using: FailingList())
            failedSyncReturned.value = true
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        try await phone.sync(using: MemoryTransport())  // returns at once: a sync is running
        // Runs between any two steps of the sync on the main actor.
        let watcher = Task { () -> Bool in
            while phone.isSyncing { await Task.yield() }
            return failedSyncReturned.value
        }
        try await running.value
        let returnedFirst = await watcher.value
        XCTAssertTrue(returnedFirst, "the store was idle while a sync was still running")
    }

    /// Unknown kinds and versions are reported apart from undecryptable lines.
    func testSkippedLinesAreClassified() async throws {
        let remote = MemoryTransport()
        await remote.write("mac@aaaaaa.2026-12.jsonl", """
            {"v":3,"op":"set","id":"a","field":"title","value":"x","ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":1}
            {"v":2,"op":"delete","id":"a","ts":"2026-12-01T00:00:00.000Z","dev":"mac@aaaaaa","seq":2}
            E1:AAAA
            {"v":2,"op":"set","id":"a","field":"title","value":"x","ts":"2026-12-01T00:00:00.000Z","dev":"linux@cccccc","seq":3}

            """)
        let phone = TaskStore(directory: nil, device: "iphone")
        try await phone.sync(using: remote)
        XCTAssertEqual(phone.skipped, TaskStore.Skipped(undecryptable: 1, unsupported: 2, invalid: 1))
    }

    /// Not a correctness check: prints how long one user action takes with a large log.
    func testRecordCostWithLargeLog() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in [2_000, 20_000] {
            let phone = TaskStore(directory: dir.appendingPathComponent("\(n)"), device: "iphone")
            var ops: [Op] = []
            for i in 0..<n {
                ops.append(Op(op: .set, id: "t\(i % 500)", field: "title", value: .string("title \(i)"),
                              ts: OpTime.string(milliseconds: 1_800_000_000_000 + Int64(i)),
                              dev: "mac@aaaaaa", seq: i + 1))
            }
            phone.addRemote(ops, name: "mac@aaaaaa.2027-01.jsonl")
            let start = Date()
            try phone.record([.set("t1", .title, .string("changed"))])
            print("PERF: record() with \(n) ops in the log: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }
}
