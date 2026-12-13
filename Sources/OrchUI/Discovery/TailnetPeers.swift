// Which peers of the tailnet the app dials, and the plan of the remote links.
// Pure functions: no process, no clock, no link. The session gives them the inputs.
import Foundation
import OrchCore

/// One peer that can run a daemon of this user.
public nonisolated struct TailnetPeer: Sendable, Equatable {
    /// The stable node ID. The app keys the link by it.
    public var nodeID: String
    /// The name for the UI.
    public var name: String
    /// The IPv4 address that the app dials.
    public var address: String
    /// `true` when the peer is connected to the control plane.
    public var isOnline: Bool

    /// Creates a peer.
    public init(nodeID: String, name: String, address: String, isOnline: Bool) {
        self.nodeID = nodeID
        self.name = name
        self.address = address
        self.isOnline = isOnline
    }
}

/// What the last run of `tailscale status --json` found.
public nonisolated enum TailnetScan: Sendable, Equatable {
    /// Tailscale runs. The list holds each candidate peer, online or not.
    case running([TailnetPeer])
    /// Tailscale is installed, but its backend is not `Running`, for example `Stopped` or `NeedsLogin`.
    case notRunning(String)
    /// The app could not read the state: no CLI, a timeout, an exit code that is not 0, or bad output.
    case unavailable(String)

    /// The candidate peers, or `nil` when Tailscale does not run.
    public var peers: [TailnetPeer]? {
        if case .running(let peers) = self { return peers }
        return nil
    }

    /// The state for the UI, in one sentence.
    public var summary: String {
        switch self {
        case .running(let peers):
            let online = peers.filter(\.isOnline).count
            return "Tailscale runs. \(online) of \(peers.count) \(peers.count == 1 ? "device" : "devices") of this user online."
        case .notRunning(let state): return "Tailscale does not run on this Mac (\(Format.display(state)))."
        case .unavailable(let reason): return "The app cannot read the Tailscale state: \(Format.display(reason))."
        }
    }
}

/// The rule that selects the peers to dial.
public nonisolated enum TailnetPeerRule {
    /// The candidate peers of a status.
    ///
    /// A peer is a candidate when each of these holds:
    /// - the backend state is `Running`, and this node has a user and no tag,
    /// - the peer has the same `UserID` as this node, no tag, and is not shared from another tailnet,
    /// - the peer has an IPv4 address, and is not this node.
    /// Online and offline candidates are in the result. The plan dials only the online ones.
    public static func state(of status: TailscaleStatus) -> TailnetScan {
        guard status.isRunning else { return .notRunning(status.backendState) }
        // A tagged node has no user identity, so "the same user" has no meaning.
        guard let me = status.selfNode, me.tags.isEmpty, let user = me.userID else { return .running([]) }
        let peers = status.peers.compactMap { node -> TailnetPeer? in
            guard node.id != me.id, node.userID == user, node.tags.isEmpty, !node.isSharee, let address = node.ipv4 else {
                return nil
            }
            return TailnetPeer(nodeID: node.id, name: node.displayName, address: address, isOnline: node.isOnline)
        }
        return .running(peers)
    }
}

/// A host that the user adds in the settings: `host:port`, or `host` with the default port.
public nonisolated struct ManualHost: Sendable, Hashable, CustomStringConvertible {
    /// The host name or the IP address. An IPv6 address has no brackets here.
    public var host: String
    /// The TCP port.
    public var port: Int

    /// The largest length of a host in UTF-8 bytes. Reason: a DNS name has 253 bytes at most.
    public static let maxHostBytes = 253

    /// Creates a host.
    public init(host: String, port: Int = OrchProtocol.defaultPort) {
        self.host = host
        self.port = port
    }

    /// Parses `host:port`, `host`, `[ipv6]:port` or `[ipv6]`. White space around the text is ignored.
    /// Returns `nil` for an empty host, a host with a character that a DNS name or an address cannot have,
    /// or a port that is not 1 to 65535.
    public init?(parsing raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var host: Substring
        var portText: Substring?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.first == ":" else { return nil }
                portText = rest.dropFirst()
            }
            guard host.contains(":") else { return nil }
        } else {
            let colons = text.filter { $0 == ":" }.count
            guard colons <= 1 else { return nil }
            if let colon = text.firstIndex(of: ":") {
                host = text[..<colon]
                portText = text[text.index(after: colon)...]
            } else {
                host = Substring(text)
            }
        }
        guard !host.isEmpty, host.utf8.count <= ManualHost.maxHostBytes else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:")
        guard host.allSatisfy({ allowed.contains($0) }) else { return nil }
        var port = OrchProtocol.defaultPort
        if let portText {
            guard (1...5).contains(portText.count), portText.allSatisfy({ $0.isASCII && $0.isNumber }),
                let value = Int(portText), (1...65_535).contains(value)
            else { return nil }
            port = value
        }
        self.host = String(host)
        self.port = port
    }

    /// The text form: `host:port`, or `[ipv6]:port`.
    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// What one remote link must be.
public nonisolated struct RemoteLinkSpec: Sendable, Equatable {
    /// Where the link comes from.
    public enum Source: Sendable, Equatable {
        /// A peer of `tailscale status`, by its node ID.
        case tailnet(nodeID: String)
        /// A host of the settings.
        case manual
    }

    /// The local name of the link.
    public var id: DaemonID
    /// The host or the address that the link dials.
    public var host: String
    /// The port that the link dials.
    public var port: Int
    /// The name of the device before its `machine` entity arrives.
    public var name: String
    /// `false` when the peer is offline. The client then dials with the slow cadence.
    public var isOnline: Bool
    /// Where the link comes from.
    public var source: Source

    /// Creates a spec.
    public init(id: DaemonID, host: String, port: Int, name: String, isOnline: Bool, source: Source) {
        self.id = id
        self.host = host
        self.port = port
        self.name = name
        self.isOnline = isOnline
        self.source = source
    }

    /// The address as text, for the UI: `host:port`.
    public var endpoint: String { ManualHost(host: host, port: port).description }

    /// `true` when a change from `self` to `other` needs a new link: the address changed.
    public func needsNewLink(for other: RemoteLinkSpec) -> Bool {
        host != other.host || port != other.port
    }
}

/// The plan of the remote links from the tailnet state and the manual hosts.
public nonisolated enum RemoteLinkPlan {
    /// The `DaemonID` of the link to a tailnet peer.
    public static func id(nodeID: String) -> DaemonID { DaemonID("tailnet:\(nodeID)") }
    /// The `DaemonID` of the link to a manual host.
    public static func id(manual: ManualHost) -> DaemonID { DaemonID("host:\(manual.description)") }

    /// The remote links that must exist, in a stable order: the tailnet peers by name, then the manual hosts.
    ///
    /// Rules:
    /// - Each online candidate peer gets a link to `<IPv4>:23947`.
    /// - An offline candidate keeps its link when it has one (`current`), with `isOnline == false`. It gets no new link.
    /// - When Tailscale does not run or its state is unknown, each tailnet link of `current` stays, offline.
    ///   The data of such a device then shows as old, and nothing is lost.
    /// - A peer that is no longer a candidate (another user, a tag, removed) loses its link.
    /// - A manual host gets a link, except when a tailnet link dials the same address and port.
    ///
    /// - Parameters:
    ///   - tailnet: the last tailnet state, or `nil` before the first run.
    ///   - manual: the hosts of the settings.
    ///   - current: the remote links that exist now.
    ///   - port: the port of each daemon on the tailnet.
    public static func make(
        tailnet: TailnetScan?, manual: [ManualHost], current: [RemoteLinkSpec], port: Int = OrchProtocol.defaultPort
    ) -> [RemoteLinkSpec] {
        let existing = Set(current.map(\.id))
        var tailnetLinks: [RemoteLinkSpec] = []
        if let peers = tailnet?.peers {
            for peer in peers {
                let id = id(nodeID: peer.nodeID)
                guard peer.isOnline || existing.contains(id) else { continue }
                tailnetLinks.append(
                    RemoteLinkSpec(
                        id: id, host: peer.address, port: port, name: peer.name, isOnline: peer.isOnline,
                        source: .tailnet(nodeID: peer.nodeID)))
            }
        } else {
            for spec in current where spec.source != .manual {
                var kept = spec
                kept.isOnline = false
                tailnetLinks.append(kept)
            }
        }
        tailnetLinks.sort { ($0.name, $0.id.rawValue) < ($1.name, $1.id.rawValue) }
        let dialed = Set(tailnetLinks.map { ManualHost(host: $0.host, port: $0.port) })
        var seen = Set<ManualHost>()
        var manualLinks: [RemoteLinkSpec] = []
        for host in manual where !dialed.contains(host) && seen.insert(host).inserted {
            manualLinks.append(
                RemoteLinkSpec(
                    id: id(manual: host), host: host.host, port: host.port, name: host.host, isOnline: true, source: .manual))
        }
        return tailnetLinks + manualLinks
    }
}
