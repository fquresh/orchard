import OrchCore

extension FleetStore {
    /// An explicit, one-time copy of the entire fleet, independent of sidebar filters.
    /// Offline machines keep a separate last-known snapshot, never a live working count.
    func fleetReport(includeNames: Bool) -> JSONValue {
        let now = clock.nowMs
        let grouped = Dictionary(grouping: agents, by: { $0.daemon.id })
        let devices: [JSONValue] = fleetDevices.enumerated().map { index, device in
            var row: [String: JSONValue] = [
                "device": .int(Int64(index + 1)), "local": .bool(!device.isRemote),
                "live": .bool(device.link.isLive), "unreadable_entities": .int(Int64(device.undecodableCount)),
            ]
            let records = grouped[device.id, default: []].map { ($0.record, $0.worktree) }
            if device.link.isLive {
                row["snapshot"] = FleetSummary.snapshot(records: records, nowMs: now, includeNames: includeNames)
            } else if let asOf = device.dataAsOfMs {
                row["last_known"] = FleetSummary.snapshot(records: records, nowMs: asOf, includeNames: includeNames)
            }
            return .object(row)
        }
        return .object(["schema": "orchard.fleet.v1", "captured_ms": .int(now), "devices": .array(devices)])
    }
}
