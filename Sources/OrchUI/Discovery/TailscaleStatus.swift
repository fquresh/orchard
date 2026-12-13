// The parser of `tailscale status --json`.
// Version note: the fields were read from Tailscale 1.102.5 (Homebrew) and the source of 1.106.4.
// The CLI warns that "this format has changed between releases", so the parser reads only the fields below,
// ignores each other field, and treats the whole output as untrusted.
import Foundation
import OrchCore

/// One node of the tailnet, as `tailscale status --json` gives it.
public nonisolated struct TailscaleNode: Sendable, Equatable {
    /// The stable node ID (`ID`). The key of the `Peer` map is not stable, so the app never uses it.
    public var id: String
    /// The owner (`UserID`). `nil` when the field is absent or not an integer.
    public var userID: Int64?
    /// The ACL tags (`Tags`). A tagged node has no user identity.
    public var tags: [String]
    /// `true` when the node is shared from another tailnet (`ShareeNode`).
    public var isSharee: Bool
    /// `true` when the node is connected to the control plane (`Online`). It is not proof of a data path.
    public var isOnline: Bool
    /// The host name (`HostName`). It is not unique.
    public var hostName: String
    /// The MagicDNS name (`DNSName`), with its trailing dot.
    public var dnsName: String
    /// The operating system (`OS`), for example `macOS` or `linux`.
    public var os: String
    /// The tailnet addresses (`TailscaleIPs`), in the order of the output.
    public var addresses: [String]

    /// Creates a node.
    public init(
        id: String, userID: Int64?, tags: [String] = [], isSharee: Bool = false, isOnline: Bool = false,
        hostName: String = "", dnsName: String = "", os: String = "", addresses: [String] = []
    ) {
        self.id = id
        self.userID = userID
        self.tags = tags
        self.isSharee = isSharee
        self.isOnline = isOnline
        self.hostName = hostName
        self.dnsName = dnsName
        self.os = os
        self.addresses = addresses
    }

    /// The IPv4 address that the app dials: the first entry that is a valid dotted quad, or `nil`.
    /// The daemon binds the tailnet IPv4 address only, so an IPv6 address is never a dial target.
    public var ipv4: String? {
        addresses.first(where: TailscaleNode.isIPv4)
    }

    /// The name for the UI: the host name, else the first label of the MagicDNS name, else the node ID.
    public var displayName: String {
        if let host = Format.displayIfAny(hostName) { return host }
        if let label = dnsName.split(separator: ".").first, let name = Format.displayIfAny(String(label)) { return name }
        return Format.display(id)
    }

    /// `true` when `text` is 4 decimal numbers from 0 to 255, joined by dots, with no leading zero and nothing else.
    public static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard (1...3).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
            if part.count > 1, part.first == "0" { return false }
            return Int(part).map { $0 <= 255 } ?? false
        }
    }
}

/// The parts of `tailscale status --json` that the app reads.
public nonisolated struct TailscaleStatus: Sendable, Equatable {
    /// The state of the Tailscale backend. Tailscale is usable only when it is `Running`.
    public var backendState: String
    /// This node. `nil` when the output has no usable `Self` object.
    public var selfNode: TailscaleNode?
    /// The peers, in the order of their node ID. A peer with no `ID` is left out.
    public var peers: [TailscaleNode]

    /// The value of `BackendState` when Tailscale is usable.
    public static let running = "Running"

    /// Creates a status value.
    public init(backendState: String, selfNode: TailscaleNode?, peers: [TailscaleNode]) {
        self.backendState = backendState
        self.selfNode = selfNode
        self.peers = peers
    }

    /// `true` when `BackendState` is `Running`.
    public var isRunning: Bool { backendState == TailscaleStatus.running }
}

/// Why the output of `tailscale status --json` was not usable.
public nonisolated enum TailscaleParseError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The output has more bytes than `TailscaleStatusParser.maxBytes`.
    case tooLarge(Int)
    /// The output is not one JSON text.
    case badJSON(String)
    /// The output is JSON, but not an object with a string `BackendState`.
    case missingField(String)

    public var description: String {
        switch self {
        case .tooLarge(let count): return "the output has \(count) bytes, above the limit"
        case .badJSON(let text): return "the output is not JSON: \(text)"
        case .missingField(let name): return "the output has no field \(name)"
        }
    }
}

/// Parses the output of `tailscale status --json` with limits.
///
/// Guarantees:
/// - It reads at most `maxBytes` bytes and at most `maxPeers` peers. Each text field has a length limit.
/// - A field with a wrong type counts as absent. A peer with no `ID` is left out. Nothing traps.
/// - `Tags` with a wrong type counts as tagged, so a peer that the parser cannot read is never a candidate.
public nonisolated enum TailscaleStatusParser {
    /// The largest output that the parser reads. Reason: about 2 KiB for each peer (probe on 1.102.5),
    /// so 8 MiB holds far more than `maxPeers` peers.
    public static let maxBytes = 8 * 1_024 * 1_024
    /// The largest count of peers that the parser keeps. Reason: a personal tailnet has a few nodes, and the
    /// app dials each candidate, so the bound also bounds the count of links.
    public static let maxPeers = 256
    /// The largest length of a text field in UTF-8 bytes. Reason: a DNS name has 253 bytes at most.
    public static let maxTextBytes = 256
    /// The largest count of addresses or tags that the parser keeps for one node. Reason: a node has 2 addresses.
    public static let maxListCount = 16

    /// Parses the output.
    public static func parse(_ bytes: [UInt8]) throws(TailscaleParseError) -> TailscaleStatus {
        guard bytes.count <= maxBytes else { throw .tooLarge(bytes.count) }
        let root: JSONValue
        do {
            root = try JSONValue.parse(bytes)
        } catch {
            throw .badJSON(error.description)
        }
        guard root.objectValue != nil else { throw .missingField("BackendState") }
        guard let backend = text(root["BackendState"]) else { throw .missingField("BackendState") }
        let selfNode = root["Self"].flatMap(node)
        var peers: [TailscaleNode] = []
        if let map = root["Peer"]?.objectValue {
            // The key of the map is the node key, which changes on a new login. The order of the IDs is stable.
            peers = map.values.compactMap(node).sorted { $0.id < $1.id }
            if peers.count > maxPeers { peers = Array(peers.prefix(maxPeers)) }
        }
        return TailscaleStatus(backendState: backend, selfNode: selfNode, peers: peers)
    }

    /// One node, or `nil` when the value is not an object with a string `ID`.
    static func node(_ value: JSONValue) -> TailscaleNode? {
        guard value.objectValue != nil, let id = text(value["ID"]), !id.isEmpty else { return nil }
        var tags: [String] = []
        if let raw = value["Tags"], !raw.isNull {
            if let list = raw.arrayValue {
                // An entry that is not a short string still counts as a tag.
                tags = list.prefix(maxListCount).map { text($0) ?? "?" }
            } else {
                // A wrong type: the parser cannot prove that the node has no tag.
                tags = ["?"]
            }
        }
        let addresses = value["TailscaleIPs"]?.arrayValue?.prefix(maxListCount).compactMap { text($0) } ?? []
        return TailscaleNode(
            id: id, userID: value["UserID"]?.intValue, tags: tags, isSharee: value["ShareeNode"]?.boolValue ?? false,
            isOnline: value["Online"]?.boolValue ?? false, hostName: text(value["HostName"]) ?? "",
            dnsName: text(value["DNSName"]) ?? "", os: text(value["OS"]) ?? "", addresses: addresses)
    }

    /// A string field with a length limit, or `nil`.
    private static func text(_ value: JSONValue?) -> String? {
        guard let string = value?.stringValue, string.utf8.count <= maxTextBytes else { return nil }
        return string
    }
}
