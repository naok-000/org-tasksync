import Foundation

/// The phone's syncs with the store its settings name (IOS.md, The real
/// store). One sync runs at a time, and the requests made while one runs are
/// served by one more sync after it, so an edit made during a sync goes in
/// the next. A change of setup waits for the syncs asked for before it, so a
/// sync never brings one store's tasks in under another's settings. The
/// store is built inside a sync, off the main thread, since a clone goes over
/// the network, and kept while the setup stays the same.
@MainActor
public final class StoreSync {
    /// What a sync needs: the settings, and the HTTPS token if there is one.
    public struct Setup: Equatable, Sendable {
        public var settings: StoreSettings
        public var token: String?

        public init(settings: StoreSettings, token: String? = nil) {
            self.settings = settings
            self.token = token
        }

        /// The setup at launch: the token saved for the settings' HTTPS host,
        /// if any. `saved` looks a token up by its lowercased host.
        public init(settings: StoreSettings, saved: (_ host: String) -> String?) {
            self.init(settings: settings, token: settings.httpsHost.flatMap(saved))
        }

        /// The setup for new settings. A token typed for them wins. With
        /// none, an HTTPS URL on the same host keeps the token in use, and
        /// another host gets the token saved for it, if any. libgit2 gives
        /// the token to whichever host asks for one, so a token belongs to
        /// one host, and a new host or a typo must not get another's.
        public func changed(
            to settings: StoreSettings, typedToken: String?, saved: (_ host: String) -> String?
        ) -> Setup {
            if let typedToken { return Setup(settings: settings, token: typedToken) }
            guard let host = settings.httpsHost else { return Setup(settings: settings) }
            let kept = self.settings.httpsHost == host ? token : nil
            return Setup(settings: settings, token: kept ?? saved(host))
        }
    }

    public private(set) var setup: Setup
    /// Called as each sync starts.
    public var willSync: () -> Void = {}
    /// Called as each sync ends, with its error, or nil when it worked.
    public var didSync: (Error?) -> Void = { _ in }

    private let local: LocalState
    private let make: @Sendable (Setup) throws -> Store
    /// One value, so the store and the setup it was built for change together.
    private var built: (setup: Setup, store: Store)?
    /// The last sync or change asked for; the next one starts after it.
    private var last: Task<Void, Error>?
    /// The sync asked for that has not started yet; a request joins it.
    private var next: (id: Int, task: Task<Void, Error>)?
    private var ids = 0

    public init(local: LocalState, setup: Setup, make: @escaping @Sendable (Setup) throws -> Store) {
        self.local = local
        self.setup = setup
        self.make = make
    }

    /// Asks for a sync, and returns the sync that serves the request: the
    /// next one to start.
    @discardableResult
    public func request() -> Task<Void, Error> {
        if let next { return next.task }
        ids += 1
        let id = ids
        let task = enqueue {
            if self.next?.id == id { self.next = nil }
            try await self.run()
        }
        next = (id, task)
        return task
    }

    /// Changes the setup once the syncs asked for before have finished, then
    /// asks for a sync and returns it. Another URL empties the cache. Unsent
    /// edits stay pending, keep the device they were made with, and go to the
    /// store in force at the next sync.
    @discardableResult
    public func change(to new: Setup) async throws -> Task<Void, Error> {
        // A request from now on is served after the change.
        next = nil
        try await enqueue { try self.apply(new) }.value
        return request()
    }

    private func enqueue(_ body: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let previous = last
        let task = Task {
            _ = try? await previous?.value
            try await body()
        }
        last = task
        return task
    }

    private func apply(_ new: Setup) throws {
        if new.settings.url != setup.settings.url {
            try local.replaceCache(events: [], version: "")
        }
        setup = new
    }

    private func run() async throws {
        willSync()
        do {
            let setup = setup, local = local, make = make
            let store: Store
            if let built, built.setup == setup {
                store = built.store
            } else {
                store = try await Task.detached { try make(setup) }.value
                built = (setup, store)
            }
            try await Task.detached { try SyncEngine(store: store, local: local).sync() }.value
            didSync(nil)
        } catch {
            didSync(error)
            throw error
        }
    }
}
