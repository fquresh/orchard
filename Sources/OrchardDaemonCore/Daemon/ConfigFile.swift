import OrchCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Changes keys of `config.json` and keeps each other key.
///
/// Guarantees:
/// - The new file is valid for `DaemonConfig.parse`, else the call changes nothing and returns the error.
/// - The write goes through a temporary file and a rename, so a reader sees the old file or the new file, never a part.
/// - The file gets the mode `0600`.
public enum ConfigFile {
    /// Reads the file (an absent file is an empty object), applies `change`, checks the result, and writes it.
    public static func update(
        path: String, userHome: String, change: (inout [String: JSONValue]) -> Void
    ) -> Result<DaemonConfig, ConfigError> {
        var members: [String: JSONValue] = [:]
        switch FileIO.readFile(path, maxBytes: DaemonConfig.maxFileBytes) {
        case .missing:
            break
        case .content(let bytes):
            guard let value = try? JSONValue.parse(bytes, maxDepth: 8), case .object(let existing) = value else {
                return .failure(ConfigError("config.json is not a JSON object; fix it by hand first"))
            }
            members = existing
        case .tooLarge:
            return .failure(ConfigError("config.json is larger than 64 KiB"))
        case .failed(let code):
            return .failure(ConfigError("cannot read config.json: errno \(code)"))
        }
        change(&members)
        let bytes = JSONValue.object(members).encoded() + [0x0A]
        let config: DaemonConfig
        switch DaemonConfig.parse(bytes, userHome: userHome) {
        case .success(let value): config = value
        case .failure(let error): return .failure(error)
        }
        if let error = write(bytes, to: path) { return .failure(error) }
        return .success(config)
    }

    /// Adds a node to `allowed_nodes` if it is not there.
    public static func allow(node: String, path: String, userHome: String) -> Result<DaemonConfig, ConfigError> {
        update(path: path, userHome: userHome) { members in
            var list = members["allowed_nodes"]?.arrayValue ?? []
            if !list.contains(.string(node)) { list.append(.string(node)) }
            members["allowed_nodes"] = .array(list)
        }
    }

    /// Sets `tailnet`.
    public static func setTailnet(_ on: Bool, path: String, userHome: String) -> Result<DaemonConfig, ConfigError> {
        update(path: path, userHome: userHome) { $0["tailnet"] = .bool(on) }
    }

    private static func write(_ bytes: [UInt8], to path: String) -> ConfigError? {
        let temporary = path + ".tmp-\(getpid())"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return ConfigError("cannot write config.json: errno \(errno)") }
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                let code = errno
                close(fd)
                unlink(temporary)
                return ConfigError("cannot write config.json: errno \(code)")
            }
            offset += count
        }
        // The data must be on disk before the rename makes it the config.
        let synced = fsync(fd) == 0
        close(fd)
        guard synced, fchmodat(AT_FDCWD, temporary, 0o600, 0) == 0, rename(temporary, path) == 0 else {
            let code = errno
            unlink(temporary)
            return ConfigError("cannot write config.json: errno \(code)")
        }
        return nil
    }
}
