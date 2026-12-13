#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What the daemon knows about one file with no read of its content.
public struct FileStatus: Sendable, Equatable {
    /// The kind of a file system entry.
    public enum Kind: Sendable, Equatable {
        /// A regular file.
        case file
        /// A directory.
        case directory
        /// A unix socket.
        case socket
        /// Each other kind.
        case other
    }

    /// The kind of the entry. A symbolic link gives the kind of its target.
    public var kind: Kind
    /// The size in bytes.
    public var size: Int64
    /// The inode number. A new value at the same path means that another file took the place.
    public var inode: UInt64
    /// The time of the last change of the content, in nanoseconds since the Unix epoch.
    public var modifiedNs: Int64

    /// The time of the last change of the content, in milliseconds since the Unix epoch.
    public var modifiedMs: Int64 { modifiedNs / 1_000_000 }
}

/// The result of a bounded read of a whole file.
public enum FileRead: Sendable, Equatable {
    /// The whole content.
    case content([UInt8])
    /// No file exists at the path.
    case missing
    /// The file is larger than the limit. The daemon read nothing.
    case tooLarge(size: Int64)
    /// The read failed. The value is the `errno`.
    case failed(Int32)
}

/// Small POSIX file helpers. Each call has a size limit and returns a value for each fault.
///
/// The adapters read real files below an injected root folder, so a test gives a temporary folder.
public enum FileIO {
    /// The status of the entry at a path, or `nil` when no entry exists or the daemon cannot see it.
    public static func status(_ path: String) -> FileStatus? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return status(of: info)
    }

    static func status(of info: stat) -> FileStatus {
        let kind: FileStatus.Kind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFSOCK: kind = .socket
        default: kind = .other
        }
        #if canImport(Darwin)
        let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        #else
        let modified = Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
        #endif
        return FileStatus(kind: kind, size: Int64(info.st_size), inode: UInt64(info.st_ino), modifiedNs: modified)
    }

    /// Reads a whole regular file when it has `maxBytes` or fewer.
    public static func readFile(_ path: String, maxBytes: Int) -> FileRead {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .failed(errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failed(errno) }
        // A directory, a pipe or a socket at this path is not a file of the other program.
        guard info.st_mode & S_IFMT == S_IFREG else { return .failed(EINVAL) }
        guard info.st_size <= Int64(maxBytes) else { return .tooLarge(size: Int64(info.st_size)) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(info.st_size))
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = chunk.withUnsafeMutableBytes { Self.readRetry(fd, $0.baseAddress, $0.count) }
            if count < 0 { return .failed(errno) }
            if count == 0 { break }
            // The file can grow between `fstat` and the read. The limit still holds.
            guard bytes.count + count <= maxBytes else { return .tooLarge(size: Int64(bytes.count + count)) }
            bytes.append(contentsOf: chunk[0..<count])
        }
        return .content(bytes)
    }

    /// The names of the entries of a directory, without `.` and `..`, in no fixed order.
    /// Returns `nil` when the directory does not exist or the daemon cannot read it.
    /// It stops after `limit` names, so a folder with a very large count of entries cannot fill the memory.
    /// `truncated` is then `true`, so the caller can show that the list is not complete.
    public static func listDirectory(_ path: String, limit: Int) -> DirectoryListing? {
        guard let directory = opendir(path) else { return nil }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard names.count < limit else { return DirectoryListing(names: names, truncated: true) }
            names.append(name)
        }
        return DirectoryListing(names: names, truncated: false)
    }

    /// `read` that repeats after a signal.
    static func readRetry(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
        while true {
            let result = read(fd, buffer, count)
            if result < 0 && errno == EINTR { continue }
            return result
        }
    }

    /// `pread` that repeats after a signal.
    static func preadRetry(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ offset: Int64) -> Int {
        while true {
            let result = pread(fd, buffer, count, off_t(offset))
            if result < 0 && errno == EINTR { continue }
            return result
        }
    }
}

/// The entries of a directory, as `FileIO.listDirectory` read them.
public struct DirectoryListing: Sendable, Equatable {
    /// The names, without `.` and `..`, in no fixed order.
    public var names: [String]
    /// `true` when the directory has more entries than the limit. `names` then holds only the first entries.
    public var truncated: Bool

    /// Creates the value.
    public init(names: [String], truncated: Bool) {
        self.names = names
        self.truncated = truncated
    }
}
