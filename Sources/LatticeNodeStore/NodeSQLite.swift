import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

package enum NodeSQLiteError: Error {
    case open(String)
    case prepare(String)
    case execute(String)
}

package enum NodeSQLiteValue {
    case text(String)
    case int(Int64)
    case blob(Data)
    case null

    package var textValue: String? {
        if case .text(let value) = self { return value }
        return nil
    }

    package var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    package var blobValue: Data? {
        if case .blob(let value) = self { return value }
        return nil
    }
}

/// The small SQLite surface needed by the immutable node store.
///
/// One statement runs at a time on a connection, from prepare to finalize
/// (`statementLock`): SQLite serializes only each call, and a statement begun
/// while another thread's is still stepping joins that one's read snapshot,
/// so it would not see a commit made since. A statement inside another's on
/// the same thread (a `forEach` body) is the caller's own, and joins it.
///
/// Each statement is prepared once and reused, as SQLite advises for one run
/// many times: it is reset when its run ends, so it holds no read snapshot
/// between runs. One with a variable list of parameters (more than
/// `keptParameters`) is finalized instead, so what is kept is one statement
/// per fixed SQL string.
package final class NodeSQLite: @unchecked Sendable {
    private let handle: OpaquePointer
    private let statementLock = NSRecursiveLock()
    /// The prepared statements not running, by their SQL (`statementLock`).
    private var statements: [String: OpaquePointer] = [:]
    private static let keptParameters: Int32 = 16

    /// `create`: created when there is none (otherwise opening one that is
    /// not there fails).
    package init(path: String, create: Bool = true) throws {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(
            path,
            &database,
            SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0) | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let database { sqlite3_close(database) }
            throw NodeSQLiteError.open(message)
        }
        handle = database
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(handle)
    }

    package func configureDurability() throws {
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
    }

    @discardableResult
    package func execute(_ sql: String, params: [NodeSQLiteValue] = []) throws -> Int {
        statementLock.lock()
        defer { statementLock.unlock() }
        let statement = try prepare(sql, params: params)
        defer { release(statement, sql) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw NodeSQLiteError.execute(String(cString: sqlite3_errmsg(handle)))
        }
        return Int(sqlite3_changes(handle))
    }

    package func query(
        _ sql: String,
        params: [NodeSQLiteValue] = []
    ) throws -> [[String: NodeSQLiteValue]] {
        statementLock.lock()
        defer { statementLock.unlock() }
        let statement = try prepare(sql, params: params)
        defer { release(statement, sql) }
        var rows: [[String: NodeSQLiteValue]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                var row: [String: NodeSQLiteValue] = [:]
                for index in 0..<sqlite3_column_count(statement) {
                    let name = String(cString: sqlite3_column_name(statement, index))
                    switch sqlite3_column_type(statement, index) {
                    case SQLITE_INTEGER:
                        row[name] = .int(sqlite3_column_int64(statement, index))
                    case SQLITE_TEXT:
                        row[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(statement, index))
                        if let bytes = sqlite3_column_blob(statement, index) {
                            row[name] = .blob(Data(bytes: bytes, count: count))
                        } else {
                            row[name] = .blob(Data())
                        }
                    default:
                        row[name] = .null
                    }
                }
                rows.append(row)
            case SQLITE_DONE:
                return rows
            default:
                throw NodeSQLiteError.execute(String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    /// Steps `sql`, handing each row to `body` as it is read: no row is
    /// collected, so a large result costs one row at a time.
    package func forEach(
        _ sql: String,
        params: [NodeSQLiteValue] = [],
        _ body: (NodeSQLiteStep) throws -> Void
    ) throws {
        statementLock.lock()
        defer { statementLock.unlock() }
        let statement = try prepare(sql, params: params)
        defer { release(statement, sql) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                try body(NodeSQLiteStep(statement: statement))
            case SQLITE_DONE:
                return
            default:
                throw NodeSQLiteError.execute(String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    /// `body`'s reads as one read transaction, the connection held for it:
    /// one snapshot and one begin and end for a batch of lookups, not one
    /// a statement. Inside a transaction already open, `body` joins it.
    package func reading<T>(_ body: () throws -> T) throws -> T {
        statementLock.lock()
        defer { statementLock.unlock() }
        guard sqlite3_get_autocommit(handle) != 0 else { return try body() }
        try execute("BEGIN")
        defer { _ = try? execute("COMMIT") }
        return try body()
    }

    package func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    /// The statement for `sql` with `params` bound: the kept one, out of
    /// `statements` while it runs (a nested run of the same SQL prepares its
    /// own), or a new one.
    private func prepare(
        _ sql: String,
        params: [NodeSQLiteValue]
    ) throws -> OpaquePointer {
        let statement: OpaquePointer
        if let kept = statements.removeValue(forKey: sql) {
            statement = kept
        } else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &prepared, nil) == SQLITE_OK,
                  let prepared else {
                sqlite3_finalize(prepared)
                throw NodeSQLiteError.prepare(String(cString: sqlite3_errmsg(handle)))
            }
            statement = prepared
        }
        do {
            for (offset, value) in params.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case .text(let text):
                    result = sqlite3_bind_text(
                        statement,
                        index,
                        text,
                        -1,
                        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                    )
                case .int(let integer):
                    result = sqlite3_bind_int64(statement, index, integer)
                case .blob(let data):
                    result = data.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(
                            statement,
                            index,
                            bytes.baseAddress,
                            Int32(data.count),
                            unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                        )
                    }
                case .null:
                    result = sqlite3_bind_null(statement, index)
                }
                guard result == SQLITE_OK else {
                    throw NodeSQLiteError.prepare(String(cString: sqlite3_errmsg(handle)))
                }
            }
            return statement
        } catch {
            release(statement, sql)
            throw error
        }
    }

    /// The end of `statement`'s run: reset, its bindings cleared, and kept
    /// for `sql` unless one is kept already or its parameters vary.
    private func release(_ statement: OpaquePointer, _ sql: String) {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        if statements[sql] == nil, sqlite3_bind_parameter_count(statement) <= Self.keptParameters {
            statements[sql] = statement
        } else {
            sqlite3_finalize(statement)
        }
    }
}

/// The row `NodeSQLite.forEach` is on, read by column index. Valid only
/// inside the `forEach` body.
package struct NodeSQLiteStep {
    fileprivate let statement: OpaquePointer

    /// The column's bytes, or nil when it is not a blob.
    package func blob(_ index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) == SQLITE_BLOB else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        guard let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    /// The column as it is stored.
    package func value(_ index: Int32) -> NodeSQLiteValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: .int(sqlite3_column_int64(statement, index))
        case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(statement, index)))
        case SQLITE_BLOB: .blob(blob(index) ?? Data())
        default: .null
        }
    }

    /// The column as an integer, or nil when it is not one.
    package func int(_ index: Int32) -> Int64? {
        guard sqlite3_column_type(statement, index) == SQLITE_INTEGER else { return nil }
        return sqlite3_column_int64(statement, index)
    }
}
