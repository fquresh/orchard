// The discovery of the daemons: the parser of `tailscale status --json`, the peer rule, the CLI, the manual hosts
// and the plan of the remote links. Each fixture is synthetic: invented node IDs, names and addresses.
import Foundation
import OrchCore
import Testing

@testable import OrchUI

/// Builds a synthetic `tailscale status --json` text. The shape follows Tailscale 1.102.5.
enum TailscaleFixture {
    static let user: Int64 = 1_001

    static func node(
        id: String, user: Int64 = TailscaleFixture.user, host: String, online: Bool = true,
        ips: [String] = ["100.64.0.9", "fd7a:115c:a1e0::9"], tags: [String]? = nil, sharee: Bool? = nil, os: String = "macOS"
    ) -> String {
        var fields = [
            "\"ID\": \"\(id)\"", "\"UserID\": \(user)", "\"HostName\": \"\(host)\"", "\"DNSName\": \"\(host).example-tailnet.ts.net.\"",
            "\"OS\": \"\(os)\"", "\"Online\": \(online)",
            "\"TailscaleIPs\": [\(ips.map { "\"\($0)\"" }.joined(separator: ", "))]",
            "\"Relay\": \"fra\"", "\"CurAddr\": \"\"", "\"LastSeen\": \"0001-01-01T00:00:00Z\"",
        ]
        if let tags { fields.append("\"Tags\": [\(tags.map { "\"\($0)\"" }.joined(separator: ", "))]") }
        if let sharee { fields.append("\"ShareeNode\": \(sharee)") }
        return "{" + fields.joined(separator: ", ") + "}"
    }

    static func status(backend: String = "Running", me: String? = nil, peers: [String]) -> [UInt8] {
        let selfNode = me ?? node(id: "nSELF0000000001", host: "laptop", ips: ["100.64.0.1", "fd7a:115c:a1e0::1"])
        let map = peers.enumerated().map { "\"nodekey:\(String(format: "%04x", $0.offset))\": \($0.element)" }
        let text = """
            {"Version": "1.102.5", "BackendState": "\(backend)", "TailscaleIPs": ["100.64.0.1"],
             "Self": \(selfNode), "Peer": {\(map.joined(separator: ", "))},
             "CurrentTailnet": {"Name": "example-tailnet", "MagicDNSEnabled": true}, "Health": []}
            """
        return Array(text.utf8)
    }
}

@Suite("Tailscale status parser")
struct TailscaleStatusTests {
    @Test("an online peer of the same user with no tag is a candidate, with its IPv4 address")
    func online() throws {
        let status = try TailscaleStatusParser.parse(
            TailscaleFixture.status(peers: [TailscaleFixture.node(id: "nWORKER00000001", host: "worker")]))
        #expect(status.isRunning)
        #expect(status.selfNode?.id == "nSELF0000000001")
        #expect(status.selfNode?.userID == TailscaleFixture.user)
        let peer = try #require(status.peers.first)
        #expect(peer.id == "nWORKER00000001")
        #expect(peer.isOnline)
        #expect(peer.ipv4 == "100.64.0.9")
        #expect(peer.displayName == "worker")
        #expect(
            TailnetPeerRule.state(of: status)
                == .running([TailnetPeer(nodeID: "nWORKER00000001", name: "worker", address: "100.64.0.9", isOnline: true)]))
    }

    @Test("an offline peer is a candidate that is not online")
    func offline() throws {
        let status = try TailscaleStatusParser.parse(
            TailscaleFixture.status(peers: [TailscaleFixture.node(id: "nDESK0000000001", host: "desk", online: false)]))
        #expect(TailnetPeerRule.state(of: status).peers?.map(\.isOnline) == [false])
    }

    @Test("a peer of another user, a tagged peer, a shared peer and a peer with no IPv4 address are not candidates")
    func excluded() throws {
        let status = try TailscaleStatusParser.parse(
            TailscaleFixture.status(peers: [
                TailscaleFixture.node(id: "nOTHER000000001", user: 2_002, host: "friend"),
                TailscaleFixture.node(id: "nTAGGED00000001", host: "server", tags: ["tag:orch"]),
                TailscaleFixture.node(id: "nSHARED00000001", host: "shared", sharee: true),
                TailscaleFixture.node(id: "nV6ONLY00000001", host: "v6", ips: ["fd7a:115c:a1e0::7"]),
                TailscaleFixture.node(id: "nGOOD0000000001", host: "good"),
            ]))
        #expect(status.peers.count == 5)
        #expect(TailnetPeerRule.state(of: status).peers?.map(\.nodeID) == ["nGOOD0000000001"])
    }

    @Test("a tag list of a wrong type counts as tagged")
    func badTags() throws {
        var text = String(decoding: TailscaleFixture.status(peers: [TailscaleFixture.node(id: "nODD00000000001", host: "odd")]), as: UTF8.self)
        text = text.replacingOccurrences(of: "\"Online\": true", with: "\"Online\": true, \"Tags\": \"tag:x\"")
        let status = try TailscaleStatusParser.parse(Array(text.utf8))
        #expect(status.peers.first?.tags.isEmpty == false)
        #expect(TailnetPeerRule.state(of: status).peers == [])
    }

    @Test("a tagged node or a node with no user finds no peer: the same user has no meaning there")
    func taggedSelf() throws {
        let me = TailscaleFixture.node(id: "nSELF0000000001", host: "laptop", tags: ["tag:ci"])
        let status = try TailscaleStatusParser.parse(
            TailscaleFixture.status(me: me, peers: [TailscaleFixture.node(id: "nWORKER00000001", host: "worker")]))
        #expect(TailnetPeerRule.state(of: status) == .running([]))
        let noSelf = try TailscaleStatusParser.parse(Array("{\"BackendState\": \"Running\"}".utf8))
        #expect(TailnetPeerRule.state(of: noSelf) == .running([]))
    }

    @Test("a backend that does not run gives notRunning", arguments: ["Stopped", "NeedsLogin", "Starting", "NoState"])
    func notRunning(backend: String) throws {
        let status = try TailscaleStatusParser.parse(
            TailscaleFixture.status(backend: backend, peers: [TailscaleFixture.node(id: "nWORKER00000001", host: "worker")]))
        #expect(TailnetPeerRule.state(of: status) == .notRunning(backend))
    }

    @Test("the IPv4 choice takes the first valid dotted quad", arguments: [
        (["fd7a:115c:a1e0::9", "100.64.0.9"], "100.64.0.9"),
        (["100.64.0.9", "100.64.0.10"], "100.64.0.9"),
        (["bogus", "300.1.1.1", "100.01.2.3", "1.2.3", "1.2.3.4.5", " 100.64.0.5", "100.64.0.6"], "100.64.0.6"),
        (["fd7a:115c:a1e0::9"], nil),
        ([], nil),
    ] as [([String], String?)])
    func ipv4(addresses: [String], expected: String?) {
        #expect(TailscaleNode(id: "n", userID: 1, addresses: addresses).ipv4 == expected)
    }

    @Test("bad output gives an error and never traps")
    func badOutput() {
        #expect(throws: TailscaleParseError.self) { try TailscaleStatusParser.parse(Array("not json".utf8)) }
        #expect(throws: TailscaleParseError.missingField("BackendState")) { try TailscaleStatusParser.parse(Array("[1]".utf8)) }
        #expect(throws: TailscaleParseError.missingField("BackendState")) {
            try TailscaleStatusParser.parse(Array("{\"BackendState\": 3}".utf8))
        }
        let big = [UInt8](repeating: 0x20, count: TailscaleStatusParser.maxBytes + 1)
        #expect(throws: TailscaleParseError.tooLarge(big.count)) { try TailscaleStatusParser.parse(big) }
    }

    @Test("a peer with no ID is left out, a long field counts as absent, and the peer count has a bound")
    func limits() throws {
        let long = String(repeating: "x", count: TailscaleStatusParser.maxTextBytes + 1)
        var peers = [
            "{\"UserID\": 1001, \"Online\": true, \"TailscaleIPs\": [\"100.64.0.3\"]}",
            TailscaleFixture.node(id: "nLONGNAME000001", host: long),
        ]
        for index in 0..<(TailscaleStatusParser.maxPeers + 10) {
            peers.append(TailscaleFixture.node(id: String(format: "nMANY%010d", index), host: "m\(index)"))
        }
        let status = try TailscaleStatusParser.parse(TailscaleFixture.status(peers: peers))
        #expect(status.peers.count == TailscaleStatusParser.maxPeers)
        #expect(!status.peers.contains { $0.id.isEmpty })
        let named = try TailscaleStatusParser.parse(
            TailscaleFixture.status(peers: [TailscaleFixture.node(id: "nLONGNAME000001", host: long)]))
        #expect(named.peers.first?.hostName == "")
        #expect(named.peers.first?.dnsName == "")
        #expect(named.peers.first?.displayName == "nLONGNAME000001")
    }
}

@Suite("Tailscale CLI")
struct TailscaleCLITests {
    @Test("the CLI search order: PATH, /usr/local/bin, /opt/homebrew/bin, then the app binary")
    func order() {
        #expect(
            TailscaleCLI.candidates(path: "/usr/bin:relative/bin:/opt/homebrew/bin/:/bin")
                == [
                    "/usr/bin/tailscale", "/opt/homebrew/bin/tailscale", "/bin/tailscale", "/usr/local/bin/tailscale",
                    TailscaleCLI.appBinary,
                ])
        #expect(TailscaleCLI.candidates(path: nil) == TailscaleCLI.fixedPaths)
        #expect(TailscaleCLI.locate(path: "/usr/bin", isExecutable: { $0 == TailscaleCLI.appBinary }) == TailscaleCLI.appBinary)
        #expect(TailscaleCLI.locate(path: "/usr/bin", isExecutable: { _ in false }) == nil)
    }

    @Test("the CLI always runs with TAILSCALE_BE_CLI=1 and only the read-only status command")
    func environment() {
        let environment = TailscaleCLI.environment(from: ["HOME": "/tmp/x", "TAILSCALE_BE_CLI": "0"])
        #expect(environment["TAILSCALE_BE_CLI"] == "1")
        #expect(environment["HOME"] == "/tmp/x")
        #expect(TailscaleCLI.statusArguments == ["status", "--json"])
        #expect(TailscaleCLI.timeout == .seconds(5))
    }

    @Test("each failure of a run gives unavailable")
    func failures() {
        let good = TailscaleFixture.status(peers: [TailscaleFixture.node(id: "nWORKER00000001", host: "worker")])
        #expect(TailscaleCLI.state(from: .exited(code: 0, output: good)).peers?.count == 1)
        for outcome: ProcessCapture.Outcome in [
            .exited(code: 1, output: good), .exited(code: 0, output: Array("{".utf8)), .timedOut, .tooLarge,
            .failedToStart("no file"),
        ] {
            guard case .unavailable = TailscaleCLI.state(from: outcome) else {
                Issue.record("\(outcome) must give unavailable")
                continue
            }
        }
    }

    @Test("a process run captures the output, and a timeout or a size limit stops the process")
    func processCapture() async {
        let echo = await ProcessCapture.run(
            "/bin/sh", arguments: ["-c", "printf '{\"BackendState\":\"Stopped\"}'"], environment: [:], timeout: .seconds(30),
            killGrace: .seconds(1), maxBytes: 1_024)
        #expect(echo == .exited(code: 0, output: Array("{\"BackendState\":\"Stopped\"}".utf8)))
        let failing = await ProcessCapture.run(
            "/bin/sh", arguments: ["-c", "exit 3"], environment: [:], timeout: .seconds(30), killGrace: .seconds(1),
            maxBytes: 1_024)
        #expect(failing == .exited(code: 3, output: []))
        // A bound of 200 ms on a real process. The timer runs on a dispatch queue, not in the task pool.
        let slow = await ProcessCapture.run(
            "/bin/sleep", arguments: ["30"], environment: [:], timeout: .milliseconds(200), killGrace: .seconds(1),
            maxBytes: 1_024)
        #expect(slow == .timedOut)
        let flood = await ProcessCapture.run(
            "/usr/bin/yes", arguments: [], environment: [:], timeout: .seconds(30), killGrace: .seconds(1), maxBytes: 100_000)
        #expect(flood == .tooLarge)
        let missing = await ProcessCapture.run(
            "/nonexistent/tailscale", arguments: [], environment: [:], timeout: .seconds(1), killGrace: .seconds(1),
            maxBytes: 1_024)
        guard case .failedToStart = missing else {
            Issue.record("a missing binary must not start: \(missing)")
            return
        }
    }
}

@Suite("Manual hosts and the link plan")
struct RemoteLinkPlanTests {
    @Test("a manual host parses host:port, a host alone, and IPv6 in brackets", arguments: [
        ("worker:23947", "worker", 23947), ("worker", "worker", OrchProtocol.defaultPort), (" 100.64.0.9:40001 ", "100.64.0.9", 40001),
        ("[fd7a::9]:40002", "fd7a::9", 40002), ("[fd7a::9]", "fd7a::9", OrchProtocol.defaultPort),
        ("build-box.example.ts.net:1", "build-box.example.ts.net", 1),
    ] as [(String, String, Int)])
    func parse(text: String, host: String, port: Int) {
        #expect(ManualHost(parsing: text) == ManualHost(host: host, port: port))
    }

    @Test("a bad manual host does not parse", arguments: [
        "", ":23947", "worker:", "worker:0", "worker:65536", "worker:23a", "a:b:c", "work er", "worker;rm", "[fd7a::9",
        "[fd7a::9]x", "[worker]:1", "worker:123456", String(repeating: "a", count: 254),
    ])
    func bad(text: String) {
        #expect(ManualHost(parsing: text) == nil)
    }

    @Test("the text form of a host parses back to the same host")
    func roundTrip() {
        for host in [ManualHost(host: "worker", port: 1), ManualHost(host: "fd7a::9", port: 40002)] {
            #expect(ManualHost(parsing: host.description) == host)
        }
    }

    private let worker = TailnetPeer(nodeID: "nW", name: "worker", address: "100.64.0.9", isOnline: true)
    private let desk = TailnetPeer(nodeID: "nD", name: "desk", address: "100.64.0.8", isOnline: false)

    @Test("an online peer gets a link to its IPv4 address and port 23947; an offline peer gets none")
    func onlinePeers() {
        let plan = RemoteLinkPlan.make(tailnet: .running([worker, desk]), manual: [], current: [])
        #expect(plan.map(\.id) == [RemoteLinkPlan.id(nodeID: "nW")])
        #expect(plan.first?.endpoint == "100.64.0.9:23947")
        #expect(plan.first?.isOnline == true)
        #expect(plan.first?.source == .tailnet(nodeID: "nW"))
    }

    @Test("a peer with a link that goes offline keeps it, offline; a peer that leaves the candidates loses it")
    func keepOffline() {
        let first = RemoteLinkPlan.make(tailnet: .running([worker]), manual: [], current: [])
        var asleep = worker
        asleep.isOnline = false
        let second = RemoteLinkPlan.make(tailnet: .running([asleep]), manual: [], current: first)
        #expect(second.map(\.id) == first.map(\.id))
        #expect(second.first?.isOnline == false)
        #expect(RemoteLinkPlan.make(tailnet: .running([]), manual: [], current: second).isEmpty)
    }

    @Test("when Tailscale does not run, each tailnet link stays, offline, and no new link starts")
    func tailnetDown() {
        let first = RemoteLinkPlan.make(tailnet: .running([worker]), manual: [ManualHost(host: "box")], current: [])
        for state in [TailnetScan.notRunning("Stopped"), .unavailable("no Tailscale CLI")] {
            let plan = RemoteLinkPlan.make(tailnet: state, manual: [ManualHost(host: "box")], current: first)
            #expect(plan.map(\.id) == first.map(\.id))
            #expect(plan.map(\.isOnline) == [false, true])
        }
        #expect(RemoteLinkPlan.make(tailnet: nil, manual: [], current: []).isEmpty)
    }

    @Test("a manual host gets a link, except when a tailnet link dials the same address; a host occurs once")
    func manualHosts() {
        let plan = RemoteLinkPlan.make(
            tailnet: .running([worker]),
            manual: [ManualHost(host: "100.64.0.9"), ManualHost(host: "box", port: 40001), ManualHost(host: "box", port: 40001)],
            current: [])
        #expect(plan.map(\.id) == [RemoteLinkPlan.id(nodeID: "nW"), DaemonID("host:box:40001")])
        #expect(plan.last?.source == .manual)
        #expect(plan.last?.name == "box")
    }

    @Test("a new address of a peer needs a new link")
    func newAddress() {
        let first = RemoteLinkPlan.make(tailnet: .running([worker]), manual: [], current: [])
        var moved = worker
        moved.address = "100.64.0.19"
        let second = RemoteLinkPlan.make(tailnet: .running([moved]), manual: [], current: first)
        #expect(first[0].needsNewLink(for: second[0]))
        #expect(!first[0].needsNewLink(for: first[0]))
    }
}
