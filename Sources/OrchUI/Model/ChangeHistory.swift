import Darwin
import Foundation
import OrchCore

public nonisolated enum ChangeEventKind: String, Codable, Sendable, Equatable, CaseIterable {
    case stateTransition = "state_transition"
    case sessionArrived = "session_arrived"
    case sessionEnded = "session_ended"
    case checkPassed = "check_passed"
    case checkFailed = "check_failed"
    case contextPressure = "context_pressure"
}

public nonisolated struct ChangeEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var kind: ChangeEventKind
    public var machine: String
    public var agentID: String
    public var provider: String
    public var before: AgentState?
    public var after: AgentState
    public var pressure: ContextPressure?
    public var atMs: Int64
    public var agentKey: AgentKey { AgentKey(machine: machine, id: agentID) }

    public init(id: UUID = UUID(), kind: ChangeEventKind, machine: String, agentID: String,
                provider: String, before: AgentState? = nil, after: AgentState,
                pressure: ContextPressure? = nil, atMs: Int64) {
        self.id = id
        self.kind = kind
        self.machine = machine
        self.agentID = agentID
        self.provider = Self.allowed(provider)
        self.before = before
        self.after = after
        self.pressure = pressure
        self.atMs = atMs
    }

    private static func allowed(_ provider: String) -> String {
        HarnessStyle.known[provider] != nil || provider == "process" ? provider : "other"
    }

    // Open wire enums may contain arbitrary peer text. Persist only known state strings.
    private nonisolated struct Fields: Codable {
        let id: UUID
        let kind: ChangeEventKind
        let machine: String
        let agentID: String
        let provider: String
        let before: String?
        let after: String
        let pressure: ContextPressure?
        let atMs: Int64
    }

    fileprivate var hasSafeKeys: Bool {
        [machine, agentID].allSatisfy { key in
            !key.isEmpty && key.utf8.count <= 512 && !key.contains("/") && !key.contains("\\")
                && key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        guard hasSafeKeys else { throw CocoaError(.fileWriteInvalidFileName) }
        func state(_ value: AgentState) -> String { value.isRecognized ? value.wireValue : "unknown" }
        try Fields(id: id, kind: kind, machine: machine, agentID: agentID, provider: Self.allowed(provider),
                   before: before.map(state), after: state(after), pressure: pressure, atMs: atMs).encode(to: encoder)
    }

    public init(from decoder: Decoder) throws {
        let fields = try Fields(from: decoder)
        self.init(id: fields.id, kind: fields.kind, machine: fields.machine, agentID: fields.agentID,
                  provider: fields.provider, before: fields.before.map { AgentState(wireValue: $0) },
                  after: AgentState(wireValue: fields.after), pressure: fields.pressure, atMs: fields.atMs)
        guard hasSafeKeys, after.isRecognized, before?.isRecognized != false else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

public nonisolated struct ChangeHistorySnapshot: Codable, Sendable, Equatable {
    public static let currentSchema = "orchard.history.v1"
    public var schema: String
    public var reviewedAtMs: Int64?
    public var events: [ChangeEvent]

    public init(schema: String = Self.currentSchema, reviewedAtMs: Int64? = nil, events: [ChangeEvent] = []) {
        self.schema = schema
        self.reviewedAtMs = reviewedAtMs
        self.events = events
    }
}

public nonisolated struct ChangeHistoryBuffer: Sendable, Equatable {
    public static let maxEvents = 200
    public static let flapDebounceMs: Int64 = 5_000
    public private(set) var events: [ChangeEvent] = []
    public private(set) var reviewedAtMs: Int64?

    public init(snapshot: ChangeHistorySnapshot = .init()) {
        events = Array(snapshot.events.suffix(Self.maxEvents))
        reviewedAtMs = snapshot.reviewedAtMs
    }

    var snapshot: ChangeHistorySnapshot { .init(reviewedAtMs: reviewedAtMs, events: events) }

    public mutating func record(_ event: ChangeEvent) {
        if let index = events.lastIndex(where: { $0.kind == event.kind && $0.agentKey == event.agentKey }),
           events[index].after == event.after,
           (0...Self.flapDebounceMs).contains(event.atMs &- events[index].atMs) {
            events[index].atMs = event.atMs
            events[index].pressure = event.pressure
            return
        }
        events.append(event)
        if events.count > Self.maxEvents { events.removeFirst() }
    }

    public mutating func markReviewed(atMs: Int64) {
        reviewedAtMs = atMs
        events.removeAll()
    }

    public func events(sinceMs: Int64?) -> [ChangeEvent] {
        guard let sinceMs else { return events }
        return events.filter { $0.atMs >= sinceMs }
    }
}

public nonisolated enum ChangeHistoryPersistence {
    public static func fileURL(environment: [String: String], home: String) -> URL {
        let override = environment["ORCHARD_HOME"] ?? ""
        return URL(fileURLWithPath: override.isEmpty ? home + "/.orchard" : override, isDirectory: true)
            .appending(path: "history.json")
    }

    public static func load(from url: URL) -> ChangeHistorySnapshot? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              (0...1_048_576).contains(info.st_size) else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? file.read(upToCount: 1_048_577), data.count == info.st_size,
              var snapshot = try? JSONDecoder().decode(ChangeHistorySnapshot.self, from: data),
              snapshot.schema == ChangeHistorySnapshot.currentSchema else { return nil }
        snapshot.events = Array(snapshot.events.suffix(ChangeHistoryBuffer.maxEvents))
        return snapshot
    }

    public static func save(_ snapshot: ChangeHistorySnapshot, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard chmod(directory.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let temp = directory.appending(path: ".history.json.\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { _ = unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let safe = ChangeHistorySnapshot(reviewedAtMs: snapshot.reviewedAtMs,
            events: Array(snapshot.events.filter(\.hasSafeKeys).suffix(ChangeHistoryBuffer.maxEvents)))
        try handle.write(contentsOf: JSONEncoder().encode(safe))
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
