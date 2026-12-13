import Foundation
import OrchardDaemonCore
import Testing

/// Runs `scripts/install-daemon.sh` and `scripts/uninstall-daemon.sh` in a temporary home.
/// A fake `launchctl` first on `PATH` records each call and keeps a "loaded" flag, so no LaunchAgent is ever loaded.
/// Fake `orchard`, `orchctl` and `orch-hook` record their calls. The config logic of the real `orchard` has its own tests (`ConfigFile`).
private final class InstallRig: @unchecked Sendable {
    static let label = "dev.orchard.service"
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path

    let dir = TempDir("install-test")
    var home: String { dir.sub("home") }
    var orchardHome: String { home + "/.orchard" }
    var agents: String { home + "/Library/LaunchAgents" }
    var plist: String { agents + "/\(Self.label).plist" }
    var from: String { dir.sub("from") }
    var callLog: String { dir.sub("calls.log") }

    init() {
        dir.makeDir("home")
        dir.makeDir("state")
        script("fakebin/launchctl", """
            #!/bin/bash
            echo "launchctl $*" >> "$FAKE_LOG"
            state="$FAKE_STATE/loaded"
            case "$1" in
                print)
                    if [ "$2" = "gui/$(id -u)" ]; then exit "${FAKE_NO_GUI:-0}"; fi
                    [ -e "$state" ] ;;
                bootstrap) touch "$state" ;;
                bootout) rm -f "$state" ;;
                kickstart) [ -e "$state" ] ;;
                *) exit 1 ;;
            esac
            """)
        script("from/orchard", """
            #!/bin/bash
            echo "orchard $*" >> "$FAKE_LOG"
            if [ "$1" = allow ] && [ "$2" = unknown-host ]; then exit 1; fi
            exit 0
            """)
        script("from/orchctl", "#!/bin/bash\nexit 0\n")
        script("from/orch-hook", "#!/bin/bash\nexit 0\n")
    }

    private func script(_ relative: String, _ text: String) {
        let path = dir.write(relative, text + "\n")
        chmod(path, 0o755)
    }

    /// Runs a script of the repo with the test environment. Returns the exit code and stdout.
    func run(_ name: String, _ arguments: [String], extra: [String: String] = [:]) -> (code: Int32, out: String) {
        var environment = [
            "HOME": home, "ORCHARD_HOME": orchardHome, "LAUNCH_AGENTS_DIR": agents, "PATH": dir.sub("fakebin") + ":/usr/bin:/bin",
            "FAKE_LOG": callLog, "FAKE_STATE": dir.sub("state"), "TMPDIR": dir.path,
        ]
        for (key, value) in extra { environment[key] = value }
        let result = SystemProcessRunner().run(
            ProcessRequest(
                executable: "/bin/bash", arguments: [Self.repo + "/scripts/" + name] + arguments, environment: environment,
                timeoutMs: 30_000, maxOutputBytes: 1_048_576))
        guard case .exited(let code, let stdout, let stderr) = result else {
            Issue.record("\(name) did not end: \(result)")
            return (-1, "")
        }
        return (code, String(decoding: stdout + stderr, as: UTF8.self))
    }

    /// The calls of the fakes so far, one line each.
    var calls: [String] {
        ((try? String(contentsOfFile: callLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }
}

@Suite("install and uninstall scripts")
struct InstallScriptTests {
    private let domain = "gui/\(getuid())"

    @Test("install writes and loads, a second install restarts, a changed plist reloads, uninstall reverses each step")
    func lifecycle() throws {
        let rig = InstallRig()
        let first = rig.run("install-daemon.sh", ["--allow", "laptop", "--from", rig.from])
        #expect(first.code == 0, "\(first.out)")
        for path in [rig.orchardHome + "/bin/orchard", rig.orchardHome + "/bin/orchctl", rig.orchardHome + "/bin/orch-hook", rig.orchardHome + "/config.json", rig.plist] {
            #expect(first.out.contains("wrote \(path)"), "no line for \(path): \(first.out)")
        }
        #expect(first.out.contains("loaded \(domain)/\(InstallRig.label)"))
        #expect(FileManager.default.isExecutableFile(atPath: rig.orchardHome + "/bin/orchard"))
        #expect(rig.calls.contains("orchard tailnet on --home \(rig.orchardHome)"))
        #expect(rig.calls.contains("orchard allow laptop --home \(rig.orchardHome)"))
        #expect(rig.calls.contains("launchctl bootstrap \(domain) \(rig.plist)"))

        let plist = try String(contentsOfFile: rig.plist, encoding: .utf8)
        for part in [
            "<string>\(InstallRig.label)</string>", "<string>\(rig.orchardHome)/bin/orchard</string>", "<string>--home</string>",
            "<key>RunAtLoad</key>\n  <true/>", "<key>KeepAlive</key>\n  <true/>", "<string>\(rig.orchardHome)/log/launchd.log</string>",
            "<key>TAILSCALE_BE_CLI</key>",
        ] {
            #expect(plist.contains(part), "the plist lacks \(part)")
        }
        let lint = SystemProcessRunner().run(
            ProcessRequest(executable: "/usr/bin/plutil", arguments: ["-lint", rig.plist], environment: [:], timeoutMs: 10_000, maxOutputBytes: 65_536))
        #expect(lint.successOutput != nil, "plutil -lint: \(lint)")

        // A second run changes nothing on disk and restarts the job with the new binary.
        let second = rig.run("install-daemon.sh", ["--allow", "laptop", "--from", rig.from])
        #expect(second.code == 0, "\(second.out)")
        #expect(second.out.contains("unchanged \(rig.plist)"))
        #expect(second.out.contains("restarted"))
        #expect(rig.calls.filter { $0.hasPrefix("launchctl bootstrap") }.count == 1)
        #expect(rig.calls.contains("launchctl kickstart -k \(domain)/\(InstallRig.label)"))

        // A plist with other content is replaced, and the job reloads.
        _ = TempDir.writeFile(rig.plist, "<plist>old</plist>")
        let third = rig.run("install-daemon.sh", ["--from", rig.from])
        #expect(third.code == 0, "\(third.out)")
        #expect(third.out.contains("reloaded"))
        #expect(rig.calls.contains("launchctl bootout \(domain)/\(InstallRig.label)"))
        #expect(rig.calls.filter { $0.hasPrefix("launchctl bootstrap") }.count == 2)

        // Uninstall: each path printed and gone; the machine id and the logs stay.
        _ = TempDir.writeFile(rig.orchardHome + "/config.json", "{\"tailnet\":true}")
        _ = TempDir.writeFile(rig.orchardHome + "/machine-id", "0a1b2c3d-1111-4222-8333-444455556666\n")
        let removed = rig.run("uninstall-daemon.sh", [])
        #expect(removed.code == 0, "\(removed.out)")
        for path in [rig.plist, rig.orchardHome + "/config.json", rig.orchardHome + "/bin/orchard", rig.orchardHome + "/bin/orchctl", rig.orchardHome + "/bin/orch-hook"] {
            #expect(removed.out.contains("remove \(path)"), "no line for \(path)")
            #expect(!rig.exists(path), "\(path) is still there")
        }
        #expect(removed.out.contains("unload \(domain)/\(InstallRig.label)"))
        #expect(rig.calls.filter { $0.hasPrefix("launchctl bootout") }.count == 2)
        #expect(rig.exists(rig.orchardHome + "/machine-id"))
        #expect(rig.exists(rig.orchardHome + "/log"))

        // A second uninstall finds nothing to do; a purge removes the home.
        #expect(rig.run("uninstall-daemon.sh", []).code == 0)
        let purge = rig.run("uninstall-daemon.sh", ["--purge"])
        #expect(purge.code == 0, "\(purge.out)")
        #expect(purge.out.contains("remove \(rig.orchardHome)"))
        #expect(!rig.exists(rig.orchardHome))
    }

    @Test("a node that orchard cannot allow stops the install before launchctl")
    func allowFails() {
        let rig = InstallRig()
        let result = rig.run("install-daemon.sh", ["--allow", "unknown-host", "--from", rig.from])
        #expect(result.code == 1)
        #expect(result.out.contains("cannot allow unknown-host"))
        #expect(!rig.calls.contains { $0.hasPrefix("launchctl") })
        #expect(!rig.exists(rig.plist))
    }

    @Test("with no GUI session the install writes the files and loads nothing")
    func noGUI() {
        let rig = InstallRig()
        let result = rig.run("install-daemon.sh", ["--from", rig.from], extra: ["FAKE_NO_GUI": "1"])
        #expect(result.code == 0, "\(result.out)")
        #expect(!rig.calls.contains { $0.contains("tailnet on") })
        #expect(result.out.contains("no GUI session"))
        #expect(rig.exists(rig.plist))
        #expect(!rig.calls.contains { $0.hasPrefix("launchctl bootstrap") })
    }

    @Test("bad arguments, absent binaries and a purge of the user home are refused")
    func refusals() {
        let rig = InstallRig()
        #expect(rig.run("install-daemon.sh", ["--bogus"]).code == 64)
        #expect(rig.run("install-daemon.sh", ["--from", rig.dir.sub("nothing")]).code == 1)
        #expect(rig.run("uninstall-daemon.sh", ["--bogus"]).code == 64)
        let purge = rig.run("uninstall-daemon.sh", ["--purge"], extra: ["ORCHARD_HOME": rig.home])
        #expect(purge.code == 1)
        #expect(rig.exists(rig.home))
    }
}
