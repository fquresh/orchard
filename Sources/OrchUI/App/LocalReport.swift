import Foundation
import OrchCore

/// Only the dashboard writes this file. Consumers never need a connection to the monitor.
enum LocalReport {
    static let key = "orchard.shareLocalReport"
    nonisolated static func fileURL(
        environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()
    ) -> URL {
        let override = environment["ORCHARD_HOME"] ?? ""
        return URL(fileURLWithPath: override.isEmpty ? home + "/.orchard" : override, isDirectory: true)
            .appending(path: "fleet.json")
    }

    nonisolated static var file: URL { fileURL() }
    private static let writer = DispatchQueue(label: "dev.orchard.report", qos: .utility)

    static func publish(_ report: JSONValue?, to destination: URL = file) {
        writer.async {
            do {
                if let report {
                    try save(report, to: destination)
                } else {
                    _ = unlink(destination.path)
                }
            } catch {
                _ = unlink(destination.path)
                NSLog("Orchard could not save the local agent report.")
            }
        }
    }

    static func removeSync(at destination: URL = file) {
        // Drain queued publishes before removing the final snapshot.
        writer.sync { _ = unlink(destination.path) }
    }

    nonisolated static func save(_ report: JSONValue, to destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        guard chmod(directory.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let temp = directory.appending(path: ".fleet.json.\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { _ = unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data(report.encoded()))
        try handle.close()
        guard rename(temp.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

extension FleetStore {
    func localReport() -> JSONValue {
        var fields = fleetReport(includeNames: false).objectValue ?? [:]
        let grouped = Dictionary(grouping: agents, by: { $0.daemon.id })
        var deviceNumbers: [DaemonID: Int] = [:]
        var machines: [String: DaemonID] = [:]
        var projects: [DaemonID: [String: Int64]] = [:]
        let rows = fields["devices"]?.arrayValue ?? []
        for (index, pair) in zip(fleetDevices, rows).enumerated() {
            let (device, deviceRow) = pair
            deviceNumbers[device.id] = index + 1
            machines[device.machineID ?? "link:\(device.id.rawValue)"] = device.id
            // fleetReport preserves per-daemon agent order. Reuse its exact project assignments.
            guard let snapshot = deviceRow["snapshot"]?["agents"]?.arrayValue else { continue }
            for (model, row) in zip(grouped[device.id, default: []], snapshot) {
                projects[device.id, default: [:]][model.key.id] = row["project"]?.intValue
            }
        }

        var events = changeHistory.events
        if events.isEmpty && !recentChanges.isEmpty {
            events = recentChanges.suffix(100).map { change in
                ChangeEvent(kind: .stateTransition, machine: change.key.machine, agentID: change.key.id,
                            provider: agent(change.key)?.record.harness ?? "other", before: change.before,
                            after: change.after, atMs: change.time)
            }
        }
        func label(_ state: AgentState) -> JSONValue {
            .string(state.isRecognized ? state.wireValue : "unknown")
        }
        fields["changes"] = .array(events.suffix(100).map { event in
            let knownProvider = HarnessStyle.known[event.provider] != nil || event.provider == "process"
            var row: [String: JSONValue] = [
                "kind": .string(event.kind.rawValue), "after": label(event.after),
                "at_ms": .int(event.atMs), "provider": .string(knownProvider ? event.provider : "other"),
            ]
            if let before = event.before { row["before"] = label(before) }
            if let id = machines[event.machine], let number = deviceNumbers[id] {
                row["device"] = .int(Int64(number))
                if let project = projects[id]?[event.agentID] { row["project"] = .int(project) }
            }
            if let pressure = event.pressure, pressure == .high || pressure == .critical {
                row["pressure"] = .string(pressure.rawValue)
            }
            return .object(row)
        })
        return .object(fields)
    }
}
