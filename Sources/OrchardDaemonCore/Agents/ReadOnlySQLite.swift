import OrchCore
import SQLite3

/// One value of a SQLite row.
public enum SQLiteValue: Sendable, Equatable {
    case integer(Int64)
    case real(Double)
    case text(String)
    case null

    /// The value as text.
    public var text: String? {
        if case .text(let value) = self { return value }
        return nil
    }

    /// The value as an integer. A real with no fraction counts.
    public var integer: Int64? {
        switch self {
        case .integer(let value): return value
        case .real(let value) where value.rounded() == value && abs(value) < 9e18: return Int64(value)
        default: return nil
        }
    }

    /// The value as a number.
    public var real: Double? {
        switch self {
        case .integer(let value): return Double(value)
        case .real(let value): return value
        default: return nil
        }
    }
}

/// A read of the SQLite store of another program.
///
/// Guarantees:
/// - It opens the file with the URI `file:<path>?mode=ro` and the flag `SQLITE_OPEN_READONLY`, so it never writes
///   and never checkpoints. It never creates a file.
/// - The busy timeout is 100 ms: a writer that holds the lock longer makes the read fail, and the daemon tries later.
/// - Each query has a row limit and a byte limit. Text columns are cut at `maxTextBytes`.
/// - The connection closes at the end of `read`, so the daemon holds no lock between reads.
public enum ReadOnlySQLite {
    /// The busy timeout.
    public static let busyTimeoutMs: Int32 = 100
    /// The longest text value that a read keeps, in bytes.
    public static let maxTextBytes = 16_384
    /// The most bytes of all values of one query.
    public static let maxQueryBytes = 4 * 1_048_576

    /// Why a read failed.
    public enum Failure: Error, Sendable, Equatable {
        /// No file exists at the path.
        case missing
        /// SQLite could not open the file, for example a WAL store with no `-shm` file. The value is the result code.
        case cannotOpen(Int32)
        /// A query failed. The value is the result code; `SQLITE_BUSY` means a writer held the lock.
        case query(Int32)
    }

    /// One open read-only connection. It exists only inside `read`.
    public final class Connection {
        fileprivate let handle: OpaquePointer

        fileprivate init(handle: OpaquePointer) {
            self.handle = handle
        }

        /// The column names of a table, or an empty set when the table does not exist.
        /// A file that is not a SQLite store throws.
        public func columns(of table: String) throws(Failure) -> Set<String> {
            guard table.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return [] }
            let rows = try query("PRAGMA table_info(\(table))", maxRows: 512)
            return Set(rows.compactMap { $0.count > 1 ? $0[1].text : nil })
        }

        /// The rows of a query, with values bound to `?` in order. At most `maxRows` rows.
        public func query(_ sql: String, _ bindings: [SQLiteValue] = [], maxRows: Int) throws(Failure) -> [[SQLiteValue]] {
            var statement: OpaquePointer?
            let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            guard prepared == SQLITE_OK, let statement else { throw .query(prepared) }
            defer { sqlite3_finalize(statement) }
            for (index, value) in bindings.enumerated() {
                let position = Int32(index + 1)
                switch value {
                case .integer(let number): sqlite3_bind_int64(statement, position, number)
                case .real(let number): sqlite3_bind_double(statement, position, number)
                case .text(let text): sqlite3_bind_text(statement, position, text, -1, sqliteTransient)
                case .null: sqlite3_bind_null(statement, position)
                }
            }
            var rows: [[SQLiteValue]] = []
            var bytes = 0
            while rows.count < maxRows && bytes < ReadOnlySQLite.maxQueryBytes {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw .query(step) }
                var row: [SQLiteValue] = []
                for column in 0..<sqlite3_column_count(statement) {
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER:
                        row.append(.integer(sqlite3_column_int64(statement, column)))
                        bytes += 8
                    case SQLITE_FLOAT:
                        row.append(.real(sqlite3_column_double(statement, column)))
                        bytes += 8
                    case SQLITE_TEXT:
                        let count = Int(sqlite3_column_bytes(statement, column))
                        guard let pointer = sqlite3_column_text(statement, column) else {
                            row.append(.null)
                            continue
                        }
                        let kept = min(count, ReadOnlySQLite.maxTextBytes)
                        let buffer = UnsafeBufferPointer(start: pointer, count: kept)
                        row.append(.text(String(decoding: buffer, as: UTF8.self)))
                        bytes += kept
                    default:
                        row.append(.null)
                    }
                }
                rows.append(row)
            }
            return rows
        }
    }

    /// Opens a store read-only, runs `body`, and closes the store.
    public static func read<T>(_ path: String, _ body: (Connection) throws(Failure) -> T) -> Result<T, Failure> {
        guard FileIO.status(path)?.kind == .file else { return .failure(.missing) }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_PRIVATECACHE
        let result = sqlite3_open_v2(uri(path), &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return .failure(.cannotOpen(result))
        }
        defer { sqlite3_close_v2(handle) }
        sqlite3_busy_timeout(handle, busyTimeoutMs)
        do throws(Failure) {
            return .success(try body(Connection(handle: handle)))
        } catch {
            return .failure(error)
        }
    }

    /// The read-only URI of a path. The characters with a meaning in a URI are escaped.
    static func uri(_ path: String) -> String {
        var result = "file:"
        for byte in path.utf8 {
            switch byte {
            case UInt8(ascii: "%"), UInt8(ascii: "?"), UInt8(ascii: "#"), UInt8(ascii: " "), 0..<0x20, 0x7F...:
                result += "%" + String(byte, radix: 16, uppercase: true).leftPadded(to: 2)
            default:
                result.append(Character(Unicode.Scalar(byte)))
            }
        }
        return result + "?mode=ro"
    }
}

/// `SQLITE_TRANSIENT`: SQLite copies the bound text at once.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension String {
    fileprivate func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
