/// One sync (IOS.md, Sync): the edits made here go to the store, and what the
/// store has comes back as the cache.
public struct SyncEngine {
    public let store: Store
    public let local: LocalState

    public init(store: Store, local: LocalState) {
        self.store = store
        self.local = local
    }

    /// Adds the pending events to the store, removes exactly those from
    /// pending once it accepted them, then replaces the cache with the store's
    /// events. Any failure throws and leaves what is pending as it was, or
    /// smaller by events the store has accepted. Pending events keep their
    /// IDs, so repeating an `add` after a crash adds nothing twice.
    public func sync() throws {
        let sent = try local.pending()
        if !sent.isEmpty {
            _ = try store.add(sent)
            // The store has them now. Keep them shown from the cache before
            // they leave pending, so a failing `list` below never hides them.
            try local.addToCache(sent)
            try local.removePending(ids: Set(sent.map(\.id)))
        }
        let (events, version) = try store.list()
        try local.replaceCache(events: events, version: version)
    }
}
