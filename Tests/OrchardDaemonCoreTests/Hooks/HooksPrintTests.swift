import Foundation
import OrchCore
import Testing

/// Runs the real `orchctl` binary. HOME points to a temporary folder, so the test never reads or writes a real `~/.claude`.
@Suite("orchctl hooks print")
struct HooksPrintTests {
    private struct Output {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    private func orchctl(_ arguments: [String], home: String) throws -> Output {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = root.appendingPathComponent(".build/debug/orchctl")
        process.arguments = arguments
        process.environment = ["HOME": home]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: String(decoding: stdout, as: UTF8.self), stderr: String(decoding: stderr, as: UTF8.self))
    }

    private func hooks(_ output: Output) throws -> [String: JSONValue] {
        let value = try JSONValue.parse(output.stdout)
        return try #require(value["hooks"]?.objectValue)
    }

    private func command(_ hooks: [String: JSONValue], _ event: String) -> JSONValue? {
        hooks[event]?[0]?["hooks"]?[0]
    }

    @Test("the block is valid JSON: a telemetry hook is async with a 5 s timeout, PermissionRequest waits, SessionEnd is short")
    func blockShape() throws {
        let home = TempDir("hooks-home")
        let output = try orchctl(["hooks", "print", "--orch-hook", "/opt/orch/bin/orch-hook"], home: home.path)
        #expect(output.status == 0)
        let hooks = try hooks(output)
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Notification", "Interrupt"] {
            let entry = try #require(command(hooks, event), "no hook for \(event)")
            #expect(entry["type"]?.stringValue == "command")
            #expect(entry["async"]?.boolValue == true, "\(event) must be async")
            #expect(entry["timeout"]?.intValue == 5)
            #expect(entry["command"]?.stringValue == "\"/opt/orch/bin/orch-hook\"")
        }
        let permission = try #require(command(hooks, "PermissionRequest"))
        #expect(permission["async"] == nil, "PermissionRequest must be synchronous")
        #expect(permission["command"]?.stringValue == "\"/opt/orch/bin/orch-hook\" --hold")
        #expect(permission["timeout"]?.intValue == 630)
        let end = try #require(command(hooks, "SessionEnd"))
        #expect(end["async"] == nil)
        #expect(end["timeout"]?.intValue == 2)
        #expect(hooks.count == 17)
        // A WorktreeCreate hook replaces the git worktree step of Claude Code, so the block must not name it.
        #expect(hooks["WorktreeCreate"] == nil)
        #expect(hooks["WorktreeRemove"] == nil)
    }

    @Test("it writes no file: the home folder stays empty, and the note says that the owner merges the block")
    func writesNothing() throws {
        let home = TempDir("hooks-home")
        let output = try orchctl(["hooks", "print", "--orch-hook", "/opt/orch/bin/orch-hook"], home: home.path)
        #expect(output.status == 0)
        #expect((try FileManager.default.contentsOfDirectory(atPath: home.path)).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.sub(".claude")))
        #expect(output.stderr.contains("never writes that file"))
        #expect(!output.stdout.contains("never writes"), "the note goes to stderr, so stdout stays valid JSON")
    }

    @Test("a path with a space, a quote or a dollar sign stays one shell word")
    func quoting() throws {
        let home = TempDir("hooks-home")
        let output = try orchctl(["hooks", "print", "--orch-hook", "/Apps/My Tools/or\"ch$hook"], home: home.path)
        let hooks = try hooks(output)
        #expect(command(hooks, "Stop")?["command"]?.stringValue == #""/Apps/My Tools/or\"ch\$hook""#)
    }

    @Test("without the flag the block names the orch-hook next to orchctl, or the bare name when it is missing")
    func defaultPath() throws {
        let home = TempDir("hooks-home")
        let output = try orchctl(["hooks", "print"], home: home.path)
        #expect(output.status == 0)
        let text = try #require(command(try hooks(output), "Stop")?["command"]?.stringValue)
        #expect(text.hasSuffix("orch-hook\""))
    }

    @Test("a wrong word, a relative path and an unknown flag end with exit code 64 and print no block")
    func badArguments() throws {
        let home = TempDir("hooks-home")
        for arguments in [["hooks"], ["hooks", "install"], ["hooks", "print", "--orch-hook", "relative/orch-hook"], ["hooks", "print", "--write"]] {
            let output = try orchctl(arguments, home: home.path)
            #expect(output.status == 64, "\(arguments)")
            #expect(output.stdout.isEmpty)
        }
    }
}
