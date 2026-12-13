import OrchCore

// Version note: the fields below match `tailscale status --json` and `tailscale whois --json` of
// Tailscale 1.102.5 (open-source `tailscaled`) and the `ipnstate` source of 1.106.4.
// The CLI warns that the `status` format "has changed between releases". The parser reads few fields,
// ignores each other field, and fails closed when a needed field is absent or has a wrong type.

/// One node of `tailscale status --json`: the own node (`Self`) or a peer.
public struct TailscaleNode: Sendable, Equatable {
    /// The stable node ID (`ID`). It survives a restart of Tailscale.
    public var id: String
    /// The owner (`UserID`).
    public var userID: Int64?
    /// The host name (`HostName`). It is not unique.
    public var hostName: String
    /// The first label of the MagicDNS name (`DNSName`), or `""`.
    public var dnsLabel: String
    /// The first IPv4 address of `TailscaleIPs` in `100.64.0.0/10`, or `nil`.
    public var ipv4: String?
    /// `true` when `Tags` is present and not an empty list. A tagged node has no user identity.
    public var tagged: Bool
    /// `true` when the node is shared in from another tailnet (`ShareeNode`).
    public var sharee: Bool
    /// `Online`: the node is connected to the control plane. It is not proof of a data path.
    public var online: Bool

    /// Creates the value.
    public init(
        id: String, userID: Int64?, hostName: String = "", dnsLabel: String = "", ipv4: String? = nil, tagged: Bool = false,
        sharee: Bool = false, online: Bool = false
    ) {
        self.id = id
        self.userID = userID
        self.hostName = hostName
        self.dnsLabel = dnsLabel
        self.ipv4 = ipv4
        self.tagged = tagged
        self.sharee = sharee
        self.online = online
    }
}

/// The parsed answer of `tailscale status --json`.
public struct TailscaleStatus: Sendable, Equatable {
    /// `BackendState`. Tailscale is usable only when it is `Running`.
    public var backendState: String
    /// `Version`, or `""`.
    public var version: String
    /// The own node, or `nil` when the answer has no `Self` (for example when Tailscale is logged out).
    public var selfNode: TailscaleNode?
    /// The peers, in the order of their stable IDs. Empty for `--peers=false`.
    public var peers: [TailscaleNode]

    /// `true` when `BackendState` is `Running`.
    public var isRunning: Bool { backendState == "Running" }

    /// Creates the value.
    public init(backendState: String, version: String = "", selfNode: TailscaleNode?, peers: [TailscaleNode] = []) {
        self.backendState = backendState
        self.version = version
        self.selfNode = selfNode
        self.peers = peers
    }

    /// The node that `text` names: a stable ID first, then a host name, then a MagicDNS label, each without case.
    /// The own node counts. Two nodes with the same name give an error, so a name never picks a node by chance.
    public func node(named text: String) -> Result<TailscaleNode, TailscaleError> {
        let nodes = (selfNode.map { [$0] } ?? []) + peers
        if let exact = nodes.first(where: { $0.id == text }) { return .success(exact) }
        let wanted = text.lowercased()
        for rule in [\TailscaleNode.hostName, \TailscaleNode.dnsLabel] {
            let matches = nodes.filter { !$0[keyPath: rule].isEmpty && $0[keyPath: rule].lowercased() == wanted }
            if matches.count == 1, let match = matches.first { return .success(match) }
            if matches.count > 1 {
                return .failure(.lookup("\(matches.count) nodes have the name \(TextRules.singleLine(text, maxLength: 64)); give a node ID"))
            }
        }
        return .failure(.lookup("no node of this tailnet has the name or ID \(TextRules.singleLine(text, maxLength: 64))"))
    }
}

/// The identity of a tailnet peer from `tailscale whois --json`.
public struct WhoisIdentity: Sendable, Equatable {
    /// `Node.StableID`.
    public var nodeID: String
    /// `UserProfile.ID`.
    public var userID: Int64
    /// `true` when `Node.Tags` is present and not an empty list.
    public var tagged: Bool

    /// Creates the value.
    public init(nodeID: String, userID: Int64, tagged: Bool) {
        self.nodeID = nodeID
        self.userID = userID
        self.tagged = tagged
    }
}

/// The parsers of the Tailscale CLI output. The output is untrusted: each read has a limit, and a fault is a value.
public enum TailscaleParse {
    /// The deepest nesting that the parser accepts. Reason: `status --json` nests about 6 levels (`Peer`, a node, `CapMap`).
    public static let maxDepth = 24
    /// The most peers that the parser reads. Reason: a personal tailnet has a few nodes; the CLI output cap allows about 2,000.
    public static let maxPeers = 2_048
    /// The longest node ID. Reason: stable IDs have 17 characters in the probes.
    public static let maxNodeIDLength = 64

    /// `true` when the text has the form of a stable node ID: 1 to 64 ASCII letters and digits.
    public static func isNodeID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maxNodeIDLength
            && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) }
    }

    /// `true` when the text is a dotted IPv4 address in `100.64.0.0/10`, the address range of Tailscale.
    /// Reason: the daemon binds this address, so any other value (a wildcard, a LAN address) must never pass.
    public static func isTailnetIPv4(_ text: String) -> Bool {
        guard let octets = ipv4Octets(text) else { return false }
        return octets[0] == 100 && octets[1] & 0xC0 == 64
    }

    /// The 4 octets of a dotted IPv4 address with no leading zero, or `nil`.
    public static func ipv4Octets(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                part == "0" || !part.hasPrefix("0"), let value = UInt8(part)
            else { return nil }
            octets.append(value)
        }
        return octets
    }

    /// Parses `tailscale status --json`. `BackendState` is required. `Self` is optional, because a logged-out node has none.
    public static func status(_ bytes: [UInt8]) -> Result<TailscaleStatus, TailscaleError> {
        guard let root = object(bytes) else { return .failure(.badOutput("status is not a JSON object")) }
        guard let state = root.text("BackendState", maxLength: 64) else { return .failure(.badOutput("status has no BackendState")) }
        var result = TailscaleStatus(backendState: state, version: root.text("Version", maxLength: 64) ?? "", selfNode: nil)
        if let me = root.object("Self") {
            guard let node = node(me) else { return .failure(.badOutput("Self has no valid ID")) }
            result.selfNode = node
        }
        if case .object(let peers)? = root.members["Peer"] {
            guard peers.count <= maxPeers else { return .failure(.badOutput("status has more than \(maxPeers) peers")) }
            // A peer with no valid ID cannot be named or allowed, so the parser skips it.
            result.peers = peers.values.compactMap { UntrustedObject($0).flatMap(node) }.sorted { $0.id < $1.id }
        }
        return .success(result)
    }

    /// Parses `tailscale whois --json`. `Node.StableID` and `UserProfile.ID` are required.
    public static func whois(_ bytes: [UInt8]) -> Result<WhoisIdentity, TailscaleError> {
        guard let root = object(bytes) else { return .failure(.badOutput("whois is not a JSON object")) }
        guard let node = root.object("Node") else { return .failure(.badOutput("whois has no Node")) }
        guard let id = node.text("StableID", maxLength: maxNodeIDLength + 1), isNodeID(id) else {
            return .failure(.badOutput("whois has no valid Node.StableID"))
        }
        guard let user = root.object("UserProfile")?.integer("ID", in: 0...Int64.max) else {
            return .failure(.badOutput("whois has no valid UserProfile.ID"))
        }
        return .success(WhoisIdentity(nodeID: id, userID: user, tagged: tagged(node)))
    }

    private static func object(_ bytes: [UInt8]) -> UntrustedObject? {
        guard let value = try? JSONValue.parse(bytes, maxDepth: maxDepth) else { return nil }
        return UntrustedObject(value)
    }

    private static func node(_ object: UntrustedObject) -> TailscaleNode? {
        guard let id = object.text("ID", maxLength: maxNodeIDLength + 1), isNodeID(id) else { return nil }
        let ips = object.array("TailscaleIPs")?.prefix(16).compactMap(\.stringValue) ?? []
        let dnsName = object.text("DNSName", maxLength: 255) ?? ""
        return TailscaleNode(
            id: id, userID: object.integer("UserID", in: 0...Int64.max), hostName: object.text("HostName", maxLength: 255) ?? "",
            dnsLabel: dnsName.split(separator: ".").first.map(String.init) ?? "", ipv4: ips.first(where: isTailnetIPv4),
            tagged: tagged(object), sharee: object.bool("ShareeNode") ?? false, online: object.bool("Online") ?? false)
    }

    /// `Tags` absent, `null` or an empty list: no tag. Each other value counts as a tag, so a strange value fails closed.
    private static func tagged(_ object: UntrustedObject) -> Bool {
        guard let tags = object.members["Tags"], !tags.isNull else { return false }
        return tags.arrayValue?.isEmpty != true
    }
}
