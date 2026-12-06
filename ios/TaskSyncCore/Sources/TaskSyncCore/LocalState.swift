import Foundation

/// What the last successful `list` returned.
public struct Cache: Equatable {
    public let events: [Event]
    public let version: String
}

/// The app's own storage (DESIGN section 6.2), in a directory the caller owns:
/// `pending.jsonl`, the events made here that the store has not accepted, and
/// `cache.jsonl` with `cache-version`, the events and version of the last
/// `list`. The cache can be deleted at any time; pending events cannot be lost.
///
/// Every file is replaced by writing a temporary file and renaming it over the
/// old one, so a crash leaves the old content or the new, never a part.
public final class LocalState {
    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private var pendingURL: URL { directory.appendingPathComponent("pending.jsonl") }
    private var cacheURL: URL { directory.appendingPathComponent("cache.jsonl") }
    private var versionURL: URL { directory.appendingPathComponent("cache-version") }

    // MARK: Pending

    /// The events not yet accepted by the store, oldest first. A line that is
    /// not an event throws: dropping it would lose an edit.
    public func pending() throws -> [Event] {
        try locked { try readEvents(pendingURL) ?? [] }
    }

    /// Keeps `events` as pending. Those already pending, by ID, are ignored.
    public func addPending(_ events: [Event]) throws {
        try locked {
            let old = try readEvents(pendingURL) ?? []
            var seen = Set(old.map(\.id))
            let new = events.filter { seen.insert($0.id).inserted }
            guard !new.isEmpty else { return }
            try write(pendingURL, (old + new).map(\.line))
        }
    }

    /// Removes the pending events with these IDs, and nothing else, so an edit
    /// made while a sync was running stays.
    public func removePending(ids: Set<String>) throws {
        try locked {
            let old = try readEvents(pendingURL) ?? []
            let kept = old.filter { !ids.contains($0.id) }
            guard kept.count != old.count else { return }
            try write(pendingURL, kept.map(\.line))
        }
    }

    // MARK: Cache

    /// The cache, or nil when it is missing or unreadable: it is only ever
    /// rebuilt, never repaired.
    public func cache() -> Cache? {
        locked { readCache() }
    }

    public func replaceCache(events: [Event], version: String) throws {
        try locked { try writeCache(events, version) }
    }

    /// Adds events the store has just accepted to the cache, so they stay
    /// shown until the next `list` brings them back.
    public func addToCache(_ events: [Event]) throws {
        try locked {
            let old = readCache()
            var seen = Set(old?.events.map(\.id) ?? [])
            let new = events.filter { seen.insert($0.id).inserted }
            try writeCache((old?.events ?? []) + new, old?.version ?? "")
        }
    }

    public func deleteCache() throws {
        try locked {
            for url in [cacheURL, versionURL] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Picked state

    /// The cache's events and the pending ones: what the app shows.
    public func events() throws -> [Event] {
        try locked {
            let pending = try readEvents(pendingURL) ?? []
            return (readCache()?.events ?? []) + pending
        }
    }

    /// The tasks as the app shows them, with the edits not yet sent marked.
    public func model() throws -> TaskModel {
        try locked {
            let pending = try readEvents(pendingURL) ?? []
            return TaskModel(
                events: (readCache()?.events ?? []) + pending, pendingIDs: Set(pending.map(\.id)))
        }
    }

    // MARK: Files

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The events of a file, or nil if it does not exist.
    private func readEvents(_ url: URL) throws -> [Event]? {
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return try String(decoding: data, as: UTF8.self).split(separator: "\n").map {
            try Event(line: String($0))
        }
    }

    private func readCache() -> Cache? {
        guard let events = try? readEvents(cacheURL),
            let data = FileManager.default.contents(atPath: versionURL.path)
        else { return nil }
        return Cache(events: events, version: String(decoding: data, as: UTF8.self))
    }

    /// The events first: a crash between the two files leaves a cache with an
    /// older version, which the next `list` replaces.
    private func writeCache(_ events: [Event], _ version: String) throws {
        try write(cacheURL, events.map(\.line))
        try writeText(versionURL, version)
    }

    private func write(_ url: URL, _ lines: [String]) throws {
        try writeText(url, lines.map { $0 + "\n" }.joined())
    }

    private func writeText(_ url: URL, _ text: String) throws {
        let temporary = url.appendingPathExtension("tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

extension EventTime {
    /// The time `date` as DESIGN section 2 writes it: UTC, milliseconds.
    public static func at(_ date: Date) -> EventTime {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return EventTime(formatter.string(from: date))!
    }
}
