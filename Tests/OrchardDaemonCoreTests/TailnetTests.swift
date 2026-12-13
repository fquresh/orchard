import Foundation
import OrchCore
import OrchardDaemonCore
import OrchTransport
import Testing

// Each fixture is synthetic: invented node IDs, invented names, addresses of the documentation-free range 100.64.0.0/10.
// The shape follows `tailscale status --json` and `tailscale whois --json` of Tailscale 1.102.5.

enum TailnetFixture {
    static let ownNode = "nOWNxxxxxxCNTRL1"
    static let controller = "nCTRLxxxxxCNTRL2"
    static let stranger = "nSTRGxxxxxCNTRL3"
    static let ownUser: Int64 = 4_100_200_300_400
    static let otherUser: Int64 = 4_999_888_777_666
    static let ownIP = "100.70.10.1"

    /// `tailscale status --json` with the own node and two peers.
    static func status(
        backend: String = "Running", ips: [String] = [ownIP, "fd7a:115c:a1e0::1"], selfTags: [String]? = nil,
        peers: Bool = true
    ) -> String {
        let ipList = ips.map { "\"\($0)\"" }.joined(separator: ",")
        let tags = selfTags.map { ",\"Tags\":[" + $0.map { "\"\($0)\"" }.joined(separator: ",") + "]" } ?? ""
        let peerBlock =
            peers
            ? """
            {"nodekey:aa11":{"ID":"\(controller)","HostName":"Laptop","DNSName":"laptop.example-tail.ts.net.","UserID":\(ownUser),
              "TailscaleIPs":["100.70.10.2","fd7a:115c:a1e0::2"],"Online":true,"Relay":"fra","CurAddr":""},
             "nodekey:bb22":{"ID":"\(stranger)","HostName":"ci-box","DNSName":"ci-box.example-tail.ts.net.","UserID":\(otherUser),
              "TailscaleIPs":["100.70.10.3"],"Tags":["tag:ci"],"Online":false}}
            """
            : "null"
        return """
            {"Version":"1.102.5-test","TUN":true,"BackendState":"\(backend)","HaveNodeKey":true,"AuthURL":"",
             "TailscaleIPs":[\(ipList)],
             "Self":{"ID":"\(ownNode)","NodeID":7,"HostName":"worker","DNSName":"worker.example-tail.ts.net.","OS":"macOS",
               "UserID":\(ownUser),"TailscaleIPs":[\(ipList)]\(tags),"Online":true,"CapMap":{"https://example.test/cap":null}},
             "Health":[],"MagicDNSSuffix":"example-tail.ts.net","CurrentTailnet":{"Name":"example","MagicDNSEnabled":true},
             "Peer":\(peerBlock),"User":{"\(ownUser)":{"ID":\(ownUser),"LoginName":"dev@example.test"}}}
            """
    }

    /// `tailscale status --json` of a node that is logged out: no `Self`.
    static let loggedOut = """
        {"Version":"1.102.5-test","BackendState":"NeedsLogin","AuthURL":"https://login.example.test/a","TailscaleIPs":null,
         "Self":null,"Peer":null}
        """

    /// `tailscale whois --json` for a node.
    static func whois(node: String, user: Int64, tags: [String]? = nil) -> String {
        let tagText = tags.map { ",\"Tags\":[" + $0.map { "\"\($0)\"" }.joined(separator: ",") + "]" } ?? ""
        return """
            {"Node":{"ID":12,"StableID":"\(node)","Name":"laptop.example-tail.ts.net.","User":\(user),
              "Addresses":["100.70.10.2/32"]\(tagText),"Hostinfo":{"OS":"macOS"},"MachineAuthorized":true},
             "UserProfile":{"ID":\(user),"LoginName":"dev@example.test","DisplayName":"Dev"},"CapMap":null}
            """
    }

    /// A Tailscale CLI with a fake runner. `status` and `whois` give the answers of the closures.
    static func cli(
        runner: FakeProcessRunner, status: @escaping @Sendable () -> ProcessResult,
        whois: @escaping @Sendable (String) -> ProcessResult = { _ in .exited(code: 1, stdout: [], stderr: Array("peer not found\n".utf8)) }
    ) -> TailscaleCLI {
        runner.on { request in
            guard request.executable == "/fake/bin/tailscale" else { return nil }
            if request.arguments.first == "status" { return status() }
            if request.arguments.first == "whois", let address = request.arguments.last { return whois(address) }
            return nil
        }
        return TailscaleCLI(path: "/fake/bin/tailscale", runner: runner, environment: ["PATH": "/usr/bin:/bin", "HOME": "/home/dev"])
    }
}

@Suite("Tailscale CLI and parsers")
struct TailscaleParseTests {
    @Test("status: the own node, its IPv4 address, and the peers with tags and owners")
    func statusRunning() throws {
        let status = try TailscaleParse.status(Array(TailnetFixture.status().utf8)).get()
        #expect(status.isRunning)
        #expect(status.version == "1.102.5-test")
        let me = try #require(status.selfNode)
        #expect(me.id == TailnetFixture.ownNode)
        #expect(me.userID == TailnetFixture.ownUser)
        #expect(me.ipv4 == TailnetFixture.ownIP)
        #expect(!me.tagged)
        #expect(status.peers.map(\.id) == [TailnetFixture.controller, TailnetFixture.stranger])
        #expect(status.peers[0].dnsLabel == "laptop")
        #expect(status.peers[0].online)
        #expect(status.peers[1].tagged)
        #expect(status.peers[1].userID == TailnetFixture.otherUser)
    }

    @Test("status: logged out, tagged, and an address outside 100.64.0.0/10 is no address")
    func statusEdges() throws {
        let out = try TailscaleParse.status(Array(TailnetFixture.loggedOut.utf8)).get()
        #expect(!out.isRunning)
        #expect(out.selfNode == nil)
        let tagged = try TailscaleParse.status(Array(TailnetFixture.status(selfTags: ["tag:server"]).utf8)).get()
        #expect(tagged.selfNode?.tagged == true)
        let foreign = try TailscaleParse.status(Array(TailnetFixture.status(ips: ["192.168.1.4", "0.0.0.0", "100.128.0.1"]).utf8)).get()
        #expect(foreign.selfNode?.ipv4 == nil)
        let v6only = try TailscaleParse.status(Array(TailnetFixture.status(ips: ["fd7a:115c:a1e0::1"]).utf8)).get()
        #expect(v6only.selfNode?.ipv4 == nil)
    }

    @Test("status: bad output fails closed", arguments: [
        "", "not json", "[]", "{\"Version\":\"1\"}", "{\"BackendState\":7}",
        "{\"BackendState\":\"Running\",\"Self\":{\"ID\":\"bad id!\",\"UserID\":1}}",
    ])
    func statusBad(_ text: String) {
        guard case .failure = TailscaleParse.status(Array(text.utf8)) else {
            Issue.record("bad status must fail: \(text)")
            return
        }
    }

    @Test("whois: the node, the user and the tags")
    func whoisParse() throws {
        let plain = try TailscaleParse.whois(Array(TailnetFixture.whois(node: TailnetFixture.controller, user: 5).utf8)).get()
        #expect(plain == WhoisIdentity(nodeID: TailnetFixture.controller, userID: 5, tagged: false))
        let tagged = try TailscaleParse.whois(Array(TailnetFixture.whois(node: "nTAGx", user: 5, tags: ["tag:ci"]).utf8)).get()
        #expect(tagged.tagged)
        let emptyTags = try TailscaleParse.whois(Array(TailnetFixture.whois(node: "nEMPTY", user: 5, tags: []).utf8)).get()
        #expect(!emptyTags.tagged)
        // A Tags value of a strange type counts as a tag.
        let strange = try TailscaleParse.whois(Array(#"{"Node":{"StableID":"nX","Tags":"tag:ci"},"UserProfile":{"ID":5}}"#.utf8)).get()
        #expect(strange.tagged)
    }

    @Test("whois: missing or bad fields fail", arguments: [
        "peer not found", #"{"Node":{"StableID":"nX"}}"#, #"{"UserProfile":{"ID":5}}"#,
        #"{"Node":{"StableID":""},"UserProfile":{"ID":5}}"#, #"{"Node":{"StableID":"nX"},"UserProfile":{"ID":"5"}}"#,
        #"{"Node":{"StableID":"n/../x"},"UserProfile":{"ID":5}}"#,
    ])
    func whoisBad(_ text: String) {
        guard case .failure = TailscaleParse.whois(Array(text.utf8)) else {
            Issue.record("bad whois must fail: \(text)")
            return
        }
    }

    @Test("a node by ID, host name or MagicDNS label; a missing or shared name is an error")
    func nodeNamed() throws {
        var status = try TailscaleParse.status(Array(TailnetFixture.status().utf8)).get()
        #expect(try status.node(named: TailnetFixture.controller).get().id == TailnetFixture.controller)
        #expect(try status.node(named: "laptop").get().id == TailnetFixture.controller)
        #expect(try status.node(named: "CI-BOX").get().id == TailnetFixture.stranger)
        #expect(try status.node(named: "worker").get().id == TailnetFixture.ownNode)
        #expect(throws: TailscaleError.self) { try status.node(named: "nobody").get() }
        status.peers.append(TailscaleNode(id: "nTWIN", userID: 1, hostName: "laptop"))
        #expect(throws: TailscaleError.self) { try status.node(named: "laptop").get() }
    }

    @Test("IPv4 rules: only 100.64.0.0/10, no leading zero")
    func ipv4Rules() {
        for good in ["100.64.0.0", "100.127.255.255", "100.70.10.1"] { #expect(TailscaleParse.isTailnetIPv4(good), "\(good)") }
        for bad in ["100.63.255.255", "100.128.0.0", "100.070.1.1", "10.0.0.1", "0.0.0.0", "100.64.0", "100.64.0.1.2", "::1", ""] {
            #expect(!TailscaleParse.isTailnetIPv4(bad), "\(bad)")
        }
    }

    @Test("the CLI search order is PATH, then the fixed paths, and each call sets TAILSCALE_BE_CLI")
    func cliLocate() throws {
        let environment = ["PATH": "/custom/bin:relative/bin:/usr/local/bin", "HOME": "/home/dev"]
        #expect(TailscaleCLI.candidates(environment: environment) == [
            "/custom/bin/tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ])
        let runner = FakeProcessRunner()
        #expect(TailscaleCLI.locate(environment: environment, runner: runner) { _ in false } == nil)
        let app = try #require(
            TailscaleCLI.locate(environment: environment, runner: runner) { $0.hasPrefix("/Applications/") })
        #expect(app.path == "/Applications/Tailscale.app/Contents/MacOS/Tailscale")

        runner.on { _ in .ok(TailnetFixture.status(peers: false)) }
        _ = app.selfStatus()
        let request = try #require(runner.requests.last)
        #expect(request.arguments == ["status", "--json", "--peers=false"])
        #expect(request.environment["TAILSCALE_BE_CLI"] == "1")
        #expect(request.timeoutMs == 5_000)
    }

    @Test("a CLI fault is a value: exit 1, timeout, no start")
    func cliFaults() {
        let runner = FakeProcessRunner()
        let cli = TailscaleCLI(path: "/fake/bin/tailscale", runner: runner, environment: [:])
        runner.on { _ in .exited(code: 1, stdout: [], stderr: Array("peer not found\nmore\n".utf8)) }
        #expect(cli.whois(address: "100.70.10.9", port: 1) == .failure(.failed("peer not found")))
        runner.on { _ in .timedOut }
        #expect(cli.selfStatus() == .failure(.timedOut))
        runner.on { _ in .failedToStart("gone") }
        #expect(cli.status() == .failure(.failed("gone")))
    }
}

@Suite("tailnet authorizer")
struct TailnetAuthorizerTests {
    private static let policy = TailnetPolicy(ownUserID: TailnetFixture.ownUser, allowedNodes: [TailnetFixture.controller])
    private static let peer = LinkPeer.tcp(address: "100.70.10.2", port: 50_123)

    /// An authorizer whose whois answer comes from `answer`, through the real CLI wrapper and a fake runner.
    private func make(_ answer: Locked<ProcessResult>, clock: FakeClock = FakeClock()) -> (TailnetAuthorizer, FakeProcessRunner) {
        let runner = FakeProcessRunner()
        let cli = TailnetFixture.cli(runner: runner, status: { .ok(TailnetFixture.status()) }, whois: { _ in answer.value })
        let authorizer = TailnetAuthorizer(whois: { cli.whois(address: $0, port: $1) }, clock: clock)
        authorizer.update(policy: Self.policy)
        return (authorizer, runner)
    }

    @Test("allow: the own user, no tag, a node in allowed_nodes")
    func allow() async {
        let (authorizer, runner) = make(Locked(.ok(TailnetFixture.whois(node: TailnetFixture.controller, user: TailnetFixture.ownUser))))
        let result = await authorizer.authorize(Self.peer)
        #expect(result == Authorization(peer: PeerInfo(node: TailnetFixture.controller, via: .tailnet), verdict: .allow))
        #expect(runner.requests.last?.arguments == ["whois", "--json", "100.70.10.2:50123"])
    }

    @Test("deny: another user, a tagged node, a node not allowed, a whois error", arguments: [
        ("other user", ProcessResult.ok(TailnetFixture.whois(node: TailnetFixture.controller, user: TailnetFixture.otherUser)),
         TailnetFixture.controller, "the node belongs to another user"),
        ("tagged", .ok(TailnetFixture.whois(node: TailnetFixture.controller, user: TailnetFixture.ownUser, tags: ["tag:ci"])),
         TailnetFixture.controller, "the node has a tag, so it has no owner"),
        ("not allowed", .ok(TailnetFixture.whois(node: TailnetFixture.stranger, user: TailnetFixture.ownUser)),
         TailnetFixture.stranger, "the node is not in allowed_nodes"),
        ("whois error", .exited(code: 1, stdout: [], stderr: Array("peer not found\n".utf8)), "", "the daemon cannot verify the node"),
        ("whois timeout", .timedOut, "", "the daemon cannot verify the node"),
        ("whois garbage", .ok("{\"Node\":7}"), "", "the daemon cannot verify the node"),
    ])
    func deny(_ name: String, _ whois: ProcessResult, _ node: String, _ msg: String) async {
        let (authorizer, _) = make(Locked(whois))
        let result = await authorizer.authorize(Self.peer)
        #expect(result.verdict == .deny(node: node, msg: msg), "\(name)")
        #expect(result.peer.via == .tailnet)
    }

    @Test("no policy denies each TCP peer; the unix socket is always allowed")
    func noPolicy() async {
        let (authorizer, runner) = make(Locked(.ok(TailnetFixture.whois(node: TailnetFixture.controller, user: TailnetFixture.ownUser))))
        #expect(await authorizer.authorize(.unix) == Authorization(peer: .unix, verdict: .allow))
        authorizer.update(policy: nil)
        let result = await authorizer.authorize(Self.peer)
        #expect(result.verdict == .deny(node: "", msg: "the daemon has no tailnet identity now"))
        authorizer.update(policy: Self.policy)
        #expect(await authorizer.authorize(Self.peer).verdict == .allow)
        _ = runner
    }

    @Test("an identity stays cached for 60 s; an error is never cached; the verdict uses the policy of now")
    func cache() async {
        let clock = FakeClock()
        let answer = Locked(ProcessResult.ok(TailnetFixture.whois(node: TailnetFixture.controller, user: TailnetFixture.ownUser)))
        let (authorizer, runner) = make(answer, clock: clock)
        let whoisCount = { runner.requests.filter { $0.arguments.first == "whois" }.count }

        #expect(await authorizer.authorize(Self.peer).verdict == .allow)
        clock.advance(ms: 59_000)
        #expect(await authorizer.authorize(.tcp(address: "100.70.10.2", port: 50_200)).verdict == .allow)
        #expect(whoisCount() == 1)

        // A policy change takes effect at once, also for a cached identity.
        authorizer.update(policy: TailnetPolicy(ownUserID: TailnetFixture.ownUser, allowedNodes: []))
        #expect(await authorizer.authorize(Self.peer).verdict != .allow)
        #expect(whoisCount() == 1)
        authorizer.update(policy: Self.policy)

        // After 60 s the authorizer asks again. An error then denies, and the next call asks again.
        clock.advance(ms: 1_001)
        answer.value = .timedOut
        #expect(await authorizer.authorize(Self.peer).verdict == .deny(node: "", msg: "the daemon cannot verify the node"))
        #expect(await authorizer.authorize(Self.peer).verdict == .deny(node: "", msg: "the daemon cannot verify the node"))
        #expect(whoisCount() == 3)
    }
}

@Suite("tailnet listener")
struct TailnetListenerTests {
    /// A controller over a fake CLI. The bind maps the tailnet address to loopback port 0, and records each host.
    private final class Rig: @unchecked Sendable {
        let runner = FakeProcessRunner()
        let status = Locked(ProcessResult.ok(TailnetFixture.status(peers: false)))
        let config = Locked("{\"tailnet\":true,\"allowed_nodes\":[\"\(TailnetFixture.controller)\"]}")
        let bound = Locked<[String]>([])
        let served = Locked(0)
        let authorizer: TailnetAuthorizer
        let listener: TailnetListener

        init() {
            let cli = TailnetFixture.cli(runner: runner, status: { [status] in status.value })
            authorizer = TailnetAuthorizer(whois: { cli.whois(address: $0, port: $1) }, clock: FakeClock())
            listener = TailnetListener(
                port: 0, status: { cli.selfStatus() },
                settings: { [config] in DaemonConfig.parse(Array(config.value.utf8), userHome: "/home/dev") },
                authorizer: authorizer,
                bind: { [bound] host, _ throws(LinkError) in
                    bound.value.append(host)
                    return try await NIOListener.bind(.tcp(host: "127.0.0.1", port: 0))
                },
                serve: { [served] _ in served.value += 1 }, log: { _ in })
        }
    }

    @Test("no bind while the address is absent; a bind when it appears; a close when Tailscale stops")
    func bindLifecycle() async {
        let rig = Rig()
        rig.status.value = .ok(TailnetFixture.status(ips: ["fd7a:115c:a1e0::1"], peers: false))
        var report = await rig.listener.poll()
        #expect(await rig.listener.boundPort == nil)
        #expect(rig.bound.value.isEmpty)
        #expect(report.state == .running)
        #expect(report.health?.health == .down)
        #expect(report.health?.detail?.contains("no tailnet IPv4 address") == true)
        #expect(rig.authorizer.currentPolicy == nil)

        rig.status.value = .ok(TailnetFixture.status(peers: false))
        report = await rig.listener.poll()
        #expect(rig.bound.value == [TailnetFixture.ownIP])
        #expect(await rig.listener.boundPort != nil)
        #expect(rig.served.value == 1)
        #expect(report.health?.health == .ok)
        #expect(report.listening == "\(TailnetFixture.ownIP):0")
        #expect(rig.authorizer.currentPolicy?.allowedNodes == [TailnetFixture.controller])

        // The same address keeps the listener: no second bind.
        _ = await rig.listener.poll()
        #expect(rig.bound.value.count == 1)

        // A new address closes the old listener and binds the new one.
        rig.status.value = .ok(TailnetFixture.status(ips: ["100.70.10.9"], peers: false))
        _ = await rig.listener.poll()
        #expect(rig.bound.value == [TailnetFixture.ownIP, "100.70.10.9"])

        rig.status.value = .ok(TailnetFixture.status(backend: "Stopped", peers: false))
        report = await rig.listener.poll()
        #expect(await rig.listener.boundPort == nil)
        #expect(report.state == .stopped)
        #expect(report.health?.health == .down)
        #expect(rig.authorizer.currentPolicy == nil)
    }

    @Test("each other reason keeps the listener closed and says why", arguments: [
        ("no CLI", ProcessResult.failedToStart("gone"), TailnetState.absent, "the Tailscale CLI failed"),
        ("logged out", .ok(TailnetFixture.loggedOut), .needsLogin, "Tailscale is NeedsLogin"),
        ("tagged", .ok(TailnetFixture.status(selfTags: ["tag:server"], peers: false)), .running, "this node has a tag"),
        ("timeout", .timedOut, .absent, "did not answer in time"),
    ])
    func closedReasons(_ name: String, _ status: ProcessResult, _ state: TailnetState, _ reason: String) async {
        let rig = Rig()
        rig.status.value = status
        let report = await rig.listener.poll()
        #expect(await rig.listener.boundPort == nil, "\(name)")
        #expect(rig.bound.value.isEmpty, "\(name)")
        #expect(report.state == state, "\(name)")
        #expect(report.health?.detail?.contains(reason) == true, "\(name): \(String(describing: report.health?.detail))")
    }

    @Test("the config turns the listener off and on; a bad config closes it")
    func configSwitch() async {
        let rig = Rig()
        _ = await rig.listener.poll()
        #expect(await rig.listener.boundPort != nil)
        rig.config.value = "{\"tailnet\":false}"
        var report = await rig.listener.poll()
        #expect(await rig.listener.boundPort == nil)
        #expect(report == TailnetReport())
        rig.config.value = "{\"tailnet\":true}"
        report = await rig.listener.poll()
        #expect(report.health?.health == .degraded, "an empty allowed_nodes is a warning")
        rig.config.value = "{\"tailnet\":\"yes\"}"
        report = await rig.listener.poll()
        #expect(await rig.listener.boundPort == nil)
        #expect(report.health?.health == .down)
        await rig.listener.close()
    }
}

@Suite("tailnet config")
struct TailnetConfigTests {
    @Test("tailnet and allowed_nodes parse, with defaults off and empty")
    func parse() throws {
        let defaults = try DaemonConfig.parse(Array("{}".utf8), userHome: "/home/dev").get()
        #expect(!defaults.tailnet)
        #expect(defaults.allowedNodes.isEmpty)
        #expect(defaults.tailnetPort == 23947)
        #expect(try DaemonConfig.parse(Array(#"{"tailnet_port":40123}"#.utf8), userHome: "/h").get().tailnetPort == 40123)
        let set = try DaemonConfig.parse(Array(#"{"tailnet":true,"allowed_nodes":["nA1","nB2","nA1"]}"#.utf8), userHome: "/h").get()
        #expect(set.tailnet)
        #expect(set.allowedNodes == ["nA1", "nB2"])
        for bad in [#"{"tailnet":1}"#, #"{"allowed_nodes":"nA1"}"#, #"{"allowed_nodes":["n A"]}"#, #"{"allowed_nodes":[1]}"#, #"{"tailnet_port":80}"#, #"{"tailnet_port":70000}"#] {
            guard case .failure = DaemonConfig.parse(Array(bad.utf8), userHome: "/h") else {
                Issue.record("must fail: \(bad)")
                continue
            }
        }
    }

    @Test("ConfigFile keeps each other key, adds a node once, writes mode 0600, and refuses a bad file")
    func edit() throws {
        let dir = TempDir()
        let path = dir.write("config.json", #"{"log_level":"debug","future_key":{"a":1}}"#)
        _ = try ConfigFile.setTailnet(true, path: path, userHome: "/h").get()
        _ = try ConfigFile.allow(node: "nCTRL1", path: path, userHome: "/h").get()
        let config = try ConfigFile.allow(node: "nCTRL1", path: path, userHome: "/h").get()
        #expect(config.tailnet)
        #expect(config.allowedNodes == ["nCTRL1"])
        #expect(config.logLevel == .debug)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text.contains("\"future_key\":{\"a\":1}"))
        var info = stat()
        #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)

        let bad = dir.write("bad.json", "{not json")
        #expect(throws: ConfigError.self) { try ConfigFile.allow(node: "nCTRL1", path: bad, userHome: "/h").get() }
        #expect(try String(contentsOfFile: bad, encoding: .utf8) == "{not json")
        #expect(throws: ConfigError.self) { try ConfigFile.allow(node: "bad node", path: path, userHome: "/h").get() }
        #expect(try ConfigFile.allow(node: "nCTRL2", path: dir.sub("new.json"), userHome: "/h").get().allowedNodes == ["nCTRL2"])
    }

    @Test("the orchard verbs parse")
    func verbs() {
        #expect(OrchardCommand.parse(["doctor"]).map(\.verb) == .success(.doctor))
        #expect(OrchardCommand.parse(["allow", "laptop", "--home", "/h"]).map(\.verb) == .success(.allow("laptop")))
        #expect(OrchardCommand.parse(["tailnet", "on"]).map(\.verb) == .success(.tailnet(true)))
        #expect(OrchardCommand.parse(["tailnet", "off"]).map(\.verb) == .success(.tailnet(false)))
        #expect(OrchardCommand.parse(["resolve", "laptop"]).map(\.verb) == .success(.resolve("laptop")))
        #expect(OrchardCommand.parse(["run", "--foreground"]).map(\.verb) == .success(.run))
        for bad in [["allow"], ["tailnet", "maybe"], ["allow", "--home"], ["doctor", "allow", "x"]] {
            guard case .failure = OrchardCommand.parse(bad) else {
                Issue.record("must fail: \(bad)")
                continue
            }
        }
    }
}

@Suite("tailnet end to end on loopback")
struct TailnetEndToEndTests {
    @Test("a denied peer gets reject forbidden with its node; an allowed peer gets a full sync")
    func loopback() async throws {
        let fixture = ClaudeFixture()
        let short = ShortHome()
        let home = DaemonHome(path: short.path + "/h")
        try home.prepare()
        let configText = "{\"tailnet\":true,\"allowed_nodes\":[\"\(TailnetFixture.controller)\"]}"
        _ = TempDir.writeFile(home.configPath, configText)

        let tailscale = FakeProcessRunner()
        let whoisNode = Locked(TailnetFixture.stranger)
        let cli = TailnetFixture.cli(
            runner: tailscale, status: { .ok(TailnetFixture.status(peers: false)) },
            whois: { _ in .ok(TailnetFixture.whois(node: whoisNode.value, user: TailnetFixture.ownUser)) })
        var config = DaemonConfig.defaults(userHome: "/home/dev")
        config.claudeHome = fixture.home
        config.claudeAgentsCommand = false
        var options = RuntimeOptions(
            home: home, config: config, machine: DaemonEngine.MachineFacts(id: "machine-1", host: "worker", os: "macOS 26.0.0"),
            childEnvironment: ["HOME": "/home/dev"], timing: testTiming())
        options.tailnet.port = 0
        options.tailnet.cli = cli
        // The loop polls once at start; the test polls by hand, so the next loop poll is far away.
        options.tailnet.pollMs = 3_600_000
        options.tailnet.bindHost = { _ in "127.0.0.1" }
        let log = DaemonLog(path: home.logPath, maxBytes: 1_048_576, level: .info, echo: false, clock: fixture.clock)
        let runtime = try await DaemonRuntime.start(
            options: options, parts: DaemonParts(runner: fixture.runner, processTable: fixture.processes, clock: fixture.clock), log: log)

        let report = await runtime.pollTailnet()
        #expect(report.health?.health == .ok)
        let port = try #require(await runtime.tailnetPort())

        // 1. The whois answer names a node that is not allowed: reject forbidden with that node.
        let denied = DaemonClient(
            connector: NIOConnector(.tcp(host: "127.0.0.1", port: port)),
            client: ClientInfo(name: "tailnet-e2e", version: "0", instance: "denied-1"), timing: testTiming())
        let ends = await denied.statusUpdates()
        await denied.start()
        let rejection: Reject? = await withTaskGroup(of: Reject?.self) { group in
            group.addTask {
                for await status in ends { if case .rejected(let reject)? = status.lastEnd { return reject } }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        await denied.stop()
        #expect(rejection?.code == .forbidden)
        #expect(rejection?.node == TailnetFixture.stranger)

        // 2. The cached identity expires; the whois answer now names the allowed node: a full sync.
        whoisNode.value = TailnetFixture.controller
        fixture.clock.advance(ms: TailnetAuthorizer.cacheMs + 1)
        let allowed = DaemonClient(
            connector: NIOConnector(.tcp(host: "127.0.0.1", port: port)),
            client: ClientInfo(name: "tailnet-e2e", version: "0", instance: "allowed-1"), timing: testTiming())
        await allowed.start()
        let synced = await waitForReplica(allowed, withinMs: 5_000) { batch in
            !batch.replica.isSyncing && batch.replica.records(MachineRecord.self).first?.record.tailnet == .running
        }
        #expect(synced != nil, "no full sync over the tailnet listener")
        let machine = synced?.replica.records(MachineRecord.self).first?.record
        #expect(machine?.adapters.first { $0.name == "tailnet" }?.health == .ok)
        #expect(await allowed.status.state == .live)
        await allowed.stop()

        // One whois for each cache miss: the first client, then the second after the cache expired.
        // A miss runs whois off the actor, and the test timing has a handshake limit of 300 ms. Under the load of the
        // parallel pass a handshake can time out while its whois runs, and the next dial misses the cache too
        // (seen once: 3 calls). So the count is a lower bound.
        let whoisCalls = tailscale.requests.filter { $0.arguments.first == "whois" }
        #expect(whoisCalls.count >= 2)
        #expect(whoisCalls.allSatisfy { $0.arguments.last?.hasPrefix("127.0.0.1:") == true })
        await runtime.stop()
        #expect(await runtime.tailnetPort() == nil)
    }
}

extension TempDir {
    /// Writes a file at an absolute path with mode 0600.
    @discardableResult
    static func writeFile(_ path: String, _ text: String) -> Bool {
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
    }
}
