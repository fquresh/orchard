import Foundation
import OrchCore
import OrchardDaemonCore
import Testing

func sampleRecord(
    action: String = "agent.approve", status: String = "ok", atMs: Int64 = 1_796_904_000_000, request: String? = "hr-1",
    tool: String? = "Bash", digest: String? = "sha256:00"
) -> AuditRecord {
    AuditRecord(
        atMs: atMs, who: .init(client: "orch-app", instance: "inst-1", peer: "tailnet:node-9"), target: "cc:s1", action: action,
        request: request, tool: tool, inputDigest: digest, path: "hook", status: status)
}

private func mode(_ path: String) -> mode_t? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

private func lines(_ path: String) throws -> [JSONValue] {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    return try text.split(separator: "\n").map { try JSONValue.parse(String($0)) }
}

@Suite("audit log")
struct AuditLogTests {
    @Test("a record is one JSON line with who, when, agent, action, tool, digest and result")
    func recordFields() throws {
        let dir = TempDir("audit")
        let log = AuditLog(path: dir.sub("audit.jsonl"))
        #expect(log.record(sampleRecord()))
        let entries = try lines(dir.sub("audit.jsonl"))
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry["ts"]?.stringValue == "2026-12-10T12:00:00.000Z")
        #expect(entry["ts_ms"]?.intValue == 1_796_904_000_000)
        #expect(entry["who"]?["client"]?.stringValue == "orch-app")
        #expect(entry["who"]?["instance"]?.stringValue == "inst-1")
        #expect(entry["who"]?["peer"]?.stringValue == "tailnet:node-9")
        #expect(entry["agent"]?.stringValue == "cc:s1")
        #expect(entry["action"]?.stringValue == "agent.approve")
        #expect(entry["tool"]?.stringValue == "Bash")
        #expect(entry["input_digest"]?.stringValue == "sha256:00")
        #expect(entry["request"]?.stringValue == "hr-1")
        #expect(entry["path"]?.stringValue == "hook")
        #expect(entry["status"]?.stringValue == "ok")
    }

    @Test("the file has the mode 0600, also when it existed with a wider mode")
    func fileMode() throws {
        let dir = TempDir("audit")
        let path = dir.write("audit.jsonl", "")
        chmod(path, 0o644)
        let log = AuditLog(path: path)
        log.record(sampleRecord())
        #expect(mode(path) == 0o600)
        let fresh = AuditLog(path: dir.sub("new.jsonl"))
        fresh.record(sampleRecord())
        #expect(mode(dir.sub("new.jsonl")) == 0o600)
    }

    @Test("the log appends to an old file after a restart")
    func appendsAfterReopen() throws {
        let dir = TempDir("audit")
        AuditLog(path: dir.sub("a.jsonl")).record(sampleRecord(request: "hr-1"))
        AuditLog(path: dir.sub("a.jsonl")).record(sampleRecord(request: "hr-2"))
        #expect(try lines(dir.sub("a.jsonl")).map { $0["request"]?.stringValue } == ["hr-1", "hr-2"])
    }

    @Test("the file rotates at the cap and keeps the older files in order, and drops the oldest")
    func rotation() throws {
        let dir = TempDir("audit")
        let path = dir.sub("audit.jsonl")
        let one = sampleRecord().json.encoded().count + 1
        // The cap holds exactly 2 lines, so the third line starts a new file.
        let log = AuditLog(path: path, maxBytes: Int64(one * 2), keep: 2)
        for number in 1...7 { log.record(sampleRecord(request: "hr-\(number)")) }
        #expect(try lines(path).map { $0["request"]?.stringValue } == ["hr-7"])
        #expect(try lines(path + ".1").map { $0["request"]?.stringValue } == ["hr-5", "hr-6"])
        #expect(try lines(path + ".2").map { $0["request"]?.stringValue } == ["hr-3", "hr-4"])
        #expect(!FileManager.default.fileExists(atPath: path + ".3"), "only 2 old files stay")
        #expect(mode(path) == 0o600)
        #expect(mode(path + ".1") == 0o600)
    }

    @Test("the cap is 10 MB and the log keeps 4 old files by default")
    func defaults() {
        #expect(AuditLog.defaultMaxBytes == 10 * 1_048_576)
        #expect(AuditLog.defaultKeep == 4)
    }

    @Test("a write fault gives false and never crashes")
    func writeFault() {
        let log = AuditLog(path: "/nonexistent-folder-for-test/audit.jsonl")
        #expect(!log.record(sampleRecord()))
    }

    @Test("the digest names the input and does not hold it")
    func digest() {
        let value: JSONValue = ["command": "rm -rf /tmp/x"]
        let first = AuditRecord.digest(of: value)
        #expect(first.hasPrefix("sha256:"))
        #expect(first.count == 7 + 64)
        #expect(first == AuditRecord.digest(of: ["command": "rm -rf /tmp/x"]))
        #expect(first != AuditRecord.digest(of: ["command": "rm -rf /tmp/y"]))
        #expect(!first.contains("rm"))
        // The digest of the empty text is a known SHA-256 value.
        #expect(AuditRecord.digest(of: "") == "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }
}
