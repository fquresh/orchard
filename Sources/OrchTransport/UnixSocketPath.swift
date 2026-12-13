import Darwin
import OrchCore

/// The file rules of the unix socket of the daemon.
enum UnixSocketPath {
    /// The mode of the socket file: only the user reads and writes it.
    static let fileMode: mode_t = 0o600
    /// The mode of the directory of the socket: only the user enters it.
    static let directoryMode: mode_t = 0o700
    /// The longest path in bytes. `sockaddr_un.sun_path` of macOS has 104 bytes with the end mark.
    static let maxPathBytes = 103

    /// What is at a path.
    enum Existing: Equatable {
        case nothing
        case socket
        case other
    }

    /// The device and the inode of a file. They name one file, also after a rename.
    struct Identity: Equatable, Sendable {
        var device: dev_t
        var inode: ino_t
    }

    /// Checks the length of the path and returns its directory.
    static func directory(of path: String) throws(LinkError) -> String {
        guard path.utf8.count <= maxPathBytes else {
            throw .io("the socket path has \(path.utf8.count) bytes; the limit is \(maxPathBytes)")
        }
        guard let slash = path.lastIndex(of: "/"), path.index(after: slash) != path.endIndex else {
            throw .io("the socket path must name a file in a directory: \(path)")
        }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    /// Makes the directory of the socket ready: it exists, the user owns it, and its mode is `0700`.
    ///
    /// A new directory gets the mode `0700`. A directory of the user with another mode gets `0700`.
    /// A directory of another user is a fault: its owner could replace the socket.
    static func prepareDirectory(_ directory: String) throws(LinkError) {
        var info = stat()
        if stat(directory, &info) != 0 {
            guard errno == ENOENT else { throw fault("stat \(directory)") }
            try createDirectories(directory)
            guard stat(directory, &info) == 0 else { throw fault("stat \(directory)") }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw .io("\(directory) is not a directory") }
        guard info.st_uid == getuid() else { throw .io("the directory \(directory) belongs to another user") }
        if info.st_mode & 0o7777 != directoryMode {
            guard chmod(directory, directoryMode) == 0 else { throw fault("chmod \(directory)") }
        }
    }

    private static func createDirectories(_ directory: String) throws(LinkError) {
        var current = directory.hasPrefix("/") ? "/" : ""
        for part in directory.split(separator: "/") {
            current += current.isEmpty || current.hasSuffix("/") ? String(part) : "/" + part
            if mkdir(current, directoryMode) != 0, errno != EEXIST { throw fault("mkdir \(current)") }
        }
    }

    /// Says what is at the path. It does not follow a symbolic link.
    static func existing(at path: String) throws(LinkError) -> Existing {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return .nothing }
            throw fault("lstat \(path)")
        }
        return info.st_mode & S_IFMT == S_IFSOCK ? .socket : .other
    }

    /// The identity of the file at the path, or `nil` when no file is there.
    static func identity(of path: String) -> Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }

    /// Sets the mode `0600` on the socket file.
    static func protect(_ path: String) throws(LinkError) {
        guard chmod(path, fileMode) == 0 else { throw fault("chmod \(path)") }
    }

    /// Removes the socket file. With an identity, it removes the file only when it is still that file.
    static func remove(_ path: String, onlyIf identity: Identity? = nil) {
        if let identity, self.identity(of: path) != identity { return }
        guard (try? existing(at: path)) == .socket else { return }
        unlink(path)
    }

    private static func fault(_ step: String) -> LinkError {
        .io("\(step): \(String(cString: strerror(errno)))")
    }
}
