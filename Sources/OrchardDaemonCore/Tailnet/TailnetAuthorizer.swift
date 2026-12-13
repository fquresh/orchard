import Foundation
import OrchCore
import OrchTransport

/// The rule set that decides on a tailnet peer: the own identity and the allowed nodes.
public struct TailnetPolicy: Sendable, Equatable {
    /// `Self.UserID` of the own node.
    public var ownUserID: Int64
    /// The stable node IDs of `allowed_nodes`.
    public var allowedNodes: Set<String>

    /// Creates the value.
    public init(ownUserID: Int64, allowedNodes: Set<String>) {
        self.ownUserID = ownUserID
        self.allowedNodes = allowedNodes
    }
}

/// Decides for each new peer of the daemon.
///
/// Guarantees:
/// - A unix socket peer is allowed: the file mode `0600` already limits it to the user.
/// - A TCP peer is allowed only when `whois` gives a node with no tag, the user of the own node, and a node ID
///   in `allowed_nodes`. Each other case denies: no policy (Tailscale is down), a whois error, bad output.
/// - A whois identity stays in the cache for `cacheMs` at most. A whois error is never cached.
///   The verdict always uses the policy of now, so a change of `allowed_nodes` takes effect at once.
/// - Each decision for a TCP peer writes one audit line to the log.
public final class TailnetAuthorizer: @unchecked Sendable {
    /// The longest life of a cached identity. Reason: a client that reconnects in a loop
    /// costs one `whois` call each minute, and a changed node identity shows within one minute.
    public static let cacheMs: Int64 = 60_000
    /// The most cached identities. Reason: a personal tailnet has a few nodes; the cap bounds the memory.
    public static let maxCacheEntries = 64

    /// Gives the identity behind a tailnet address and port. The call can block its thread.
    public typealias Whois = @Sendable (_ address: String, _ port: Int) -> Result<WhoisIdentity, TailscaleError>

    private let whois: Whois
    private let clock: any DaemonClock
    private let log: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var policy: TailnetPolicy?
    private var cache: [String: (identity: WhoisIdentity, expires: Instant)] = [:]

    /// Creates the authorizer with no policy: each TCP peer is denied until `update(policy:)`.
    public init(whois: @escaping Whois, clock: any DaemonClock, log: (@Sendable (String) -> Void)? = nil) {
        self.whois = whois
        self.clock = clock
        self.log = log
    }

    /// Sets the policy. `nil` denies each TCP peer, for example while Tailscale is down.
    public func update(policy: TailnetPolicy?) {
        lock.withLock { self.policy = policy }
    }

    /// The policy now.
    public var currentPolicy: TailnetPolicy? {
        lock.withLock { policy }
    }

    /// The authorizer for `DaemonServer.Handlers.authorize`.
    public func authorize(_ peer: LinkPeer) async -> Authorization {
        guard case .tcp(let address, let port) = peer else { return Authorization(peer: .unix, verdict: .allow) }
        let identity: Result<WhoisIdentity, TailscaleError>
        if let cached = cached(address) {
            identity = .success(cached)
        } else {
            let whois = self.whois
            identity = await offloaded { whois(address, port) }
            if case .success(let value) = identity { store(value, for: address) }
        }
        let authorization = Self.decide(identity, policy: currentPolicy)
        let node = authorization.peer.node.isEmpty ? "-" : authorization.peer.node
        switch authorization.verdict {
        case .allow: log?("tailnet: allow node \(node) from \(address)")
        case .deny(_, let msg), .notReady(let msg): log?("tailnet: deny node \(node) from \(address): \(msg)")
        }
        return authorization
    }

    /// The pure rule: the verdict for a whois answer under a policy.
    public static func decide(_ identity: Result<WhoisIdentity, TailscaleError>, policy: TailnetPolicy?) -> Authorization {
        let unknown = PeerInfo(node: "", via: .tailnet)
        guard let policy else {
            return Authorization(peer: unknown, verdict: .deny(node: "", msg: "the daemon has no tailnet identity now"))
        }
        let who: WhoisIdentity
        switch identity {
        case .success(let value): who = value
        case .failure: return Authorization(peer: unknown, verdict: .deny(node: "", msg: "the daemon cannot verify the node"))
        }
        let peer = PeerInfo(node: who.nodeID, via: .tailnet)
        if who.tagged {
            return Authorization(peer: peer, verdict: .deny(node: who.nodeID, msg: "the node has a tag, so it has no owner"))
        }
        if who.userID != policy.ownUserID {
            return Authorization(peer: peer, verdict: .deny(node: who.nodeID, msg: "the node belongs to another user"))
        }
        if !policy.allowedNodes.contains(who.nodeID) {
            return Authorization(peer: peer, verdict: .deny(node: who.nodeID, msg: "the node is not in allowed_nodes"))
        }
        return Authorization(peer: peer, verdict: .allow)
    }

    private func cached(_ address: String) -> WhoisIdentity? {
        let now = clock.now()
        return lock.withLock {
            guard let entry = cache[address] else { return nil }
            guard now < entry.expires else {
                cache[address] = nil
                return nil
            }
            return entry.identity
        }
    }

    private func store(_ identity: WhoisIdentity, for address: String) {
        let now = clock.now()
        lock.withLock {
            cache = cache.filter { now < $0.value.expires }
            if cache.count >= Self.maxCacheEntries, let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
                cache[oldest.key] = nil
            }
            cache[address] = (identity, now + Self.cacheMs)
        }
    }
}
