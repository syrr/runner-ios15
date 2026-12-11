import Foundation

/// Claim bookkeeping for the shared connection pool: the accordion
/// holds *main* claims (expanded / terminal node), the attention
/// monitor holds *follow* claims (badge tracking). A channel lives
/// while either side claims it.
///
/// `acquire` registers its claim immediately. This matters: callers
/// acquire the expanded node's channel before reconciling the other
/// side's claims, and a reconcile prunes unclaimed channels — if
/// acquiring didn't claim, the just-created main channel would be
/// pruned by the follow reconcile that follows it (0.4.3 bug:
/// session list stuck on 「连接中」 because the expanded node's
/// connection was disconnected and dropped from the pool).
public struct ConnectionClaims: Equatable {
    public private(set) var main: Set<String> = []
    public private(set) var follow: Set<String> = []

    public init() {}

    /// Register a claim for a channel being acquired. The exact
    /// claim sets are reconciled afterwards via setMain/setFollow.
    public mutating func acquire(_ id: String, main: Bool) {
        if main {
            self.main.insert(id)
        } else {
            follow.insert(id)
        }
    }

    public mutating func setMain(_ ids: Set<String>) { main = ids }
    public mutating func setFollow(_ ids: Set<String>) { follow = ids }

    public func isMain(_ id: String) -> Bool { main.contains(id) }

    /// Channels that must stay alive; anything else is pruned.
    public var keep: Set<String> { main.union(follow) }

    public mutating func removeAll() {
        main = []
        follow = []
    }
}
