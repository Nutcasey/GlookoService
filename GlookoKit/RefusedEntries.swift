import Foundation

/// Records Glooko refused on their own. Each waits, then goes behind everything not yet refused, so refused
/// records never keep other records waiting. Not saved: a restart finds them again.
public struct RefusedEntries: Sendable {
    public static let wait: TimeInterval = 60 * 60
    /// Refusals of one kind in a row, with nothing of that kind accepted, that set the kind aside until the next send.
    public static let giveUpAfter = 3
    private var retryAt: [String: Date] = [:]
    public init() {}

    public func contains(_ id: String) -> Bool { retryAt[id] != nil }
    public var count: Int { retryAt.count }
    /// `first` shortens the wait after a first refusal, for records whose failure may well be passing.
    public mutating func hold(_ id: String, first: TimeInterval = RefusedEntries.wait, now: Date = Date()) {
        retryAt[id] = now.addingTimeInterval(contains(id) ? Self.wait : first)
    }
    public mutating func release(_ id: String) { retryAt[id] = nil }
    /// "Send now": ready at once, still behind the records not yet refused.
    public mutating func retryNow() { for id in retryAt.keys { retryAt[id] = .distantPast } }
    public func isReady(_ id: String, now: Date = Date()) -> Bool { (retryAt[id] ?? .distantPast) <= now }

    /// How long until one of these is ready. Nil if one is ready now.
    public func wait(for ids: [String], now: Date = Date()) -> TimeInterval? {
        guard !ids.isEmpty, !ids.contains(where: { isReady($0, now: now) }) else { return nil }
        return ids.compactMap { retryAt[$0] }.min()?.timeIntervalSince(now)
    }

    /// The next records to send together, all of one kind. `due` is oldest first.
    public func nextBatch<Record, Kind: Equatable>(_ due: [Record], limit: Int, now: Date = Date(),
                                                   id: (Record) -> String, kind: (Record) -> Kind) -> [Record] {
        let ready = due.filter { isReady(id($0), now: now) }
        let fresh = ready.filter { !contains(id($0)) }
        let pool = fresh.isEmpty ? ready.enumerated().sorted {
            (retryAt[id($0.element)]!, $0.offset) < (retryAt[id($1.element)]!, $1.offset)
        }.map(\.element) : fresh
        guard let first = pool.first else { return [] }
        let wanted = kind(first)
        return Array(pool.filter { kind($0) == wanted }.prefix(limit))
    }
}
