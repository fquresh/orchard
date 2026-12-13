import Foundation
import OrchCore

/// Only the dashboard writes this file. Consumers never need a connection to the monitor.
enum LocalReport {
    static let key = "orchard.shareLocalReport"
    nonisolated static let file = URL.homeDirectory.appending(path: ".orchard/fleet.json")
    private static let writer = DispatchQueue(label: "dev.orchard.report", qos: .utility)

    static func publish(_ report: JSONValue?) {
        writer.async {
            do {
                if let report {
                    try save(report, to: file)
                } else {
                    _ = unlink(file.path)
                }
            } catch {
                _ = unlink(file.path)
                NSLog("Orchard could not save the local agent report.")
            }
        }
    }

    nonisolated static func save(_ report: JSONValue, to destination: URL) throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let temp = directory.appending(path: UUID().uuidString)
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
        fields["changes"] = .array(recentChanges.map { change in
            func label(_ state: AgentState) -> JSONValue {
                .string(state.isRecognized ? state.wireValue : "unknown")
            }
            return .object(["before": label(change.before), "after": label(change.after), "at_ms": .int(change.time)])
        })
        return .object(fields)
    }
}
