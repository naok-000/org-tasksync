/// DESIGN section 5: a store holds events that only grow and shares them
/// between devices.
public protocol Store {
    /// Every event the store has, each ID once, and the current version.
    func list() throws -> (events: [Event], version: String)
    /// Keeps the events, ignoring those the store has by ID, and returns a
    /// version that includes them. On failure nothing was kept.
    func add(_ events: [Event]) throws -> String
    /// The events the store had at `version`.
    func at(_ version: String) throws -> [Event]
}
