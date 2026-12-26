// Copyright 2026 erhusoft
// SPDX-License-Identifier: Apache-2.0

import Foundation
import CSQLite

public enum SQLValue: Equatable {
    case integer(Int64), real(Double), text(String), blob(Data), null

    var typeName: String {
        switch self {
        case .integer: "INTEGER"
        case .real: "REAL"
        case .text: "TEXT"
        case .blob: "BLOB"
        case .null: "BLOB"
        }
    }
}

enum SQLiteError: Error, CustomStringConvertible {
    case open(String), statement(String), step(String), unsupportedValue
    var description: String {
        switch self {
        case .open(let message), .statement(let message), .step(let message): message
        case .unsupportedValue: "Value cannot be stored in SQLite"
        }
    }
}

final class SQLiteDatabase {
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()

    init(path: String) throws {
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let handle { sqlite3_close(handle) }
            throw SQLiteError.open(message)
        }
        sqlite3_busy_timeout(handle, 5_000)
        let collationResult = sqlite3_create_collation(handle, "SWIFT_LOCALIZED", SQLITE_UTF8, nil, swiftLocalizedCompare)
        guard collationResult == SQLITE_OK else {
            throw SQLiteError.open(String(cString: sqlite3_errmsg(handle)))
        }
        try execute("PRAGMA foreign_keys = ON")
    }

    deinit { close() }

    func close() {
        lock.lock(); defer { lock.unlock() }
        if let h = handle {
            sqlite3_close(h)
            handle = nil
        }
    }

    var lastInsertRowID: Int64 { handle.map(sqlite3_last_insert_rowid) ?? 0 }
    /// Rows changed by the most recent INSERT, UPDATE or DELETE.
    var changes: Int { handle.map { Int(sqlite3_changes($0)) } ?? 0 }

    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        _ = try run(sql, values)
    }

    func run(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        lock.lock(); defer { lock.unlock() }
        guard let handle else { throw SQLiteError.open("Database is closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteError.statement(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() { try bind(value, to: Int32(offset + 1), statement: statement) }

        var rows: [[SQLValue]] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw SQLiteError.step(String(cString: sqlite3_errmsg(handle))) }
            rows.append((0..<sqlite3_column_count(statement)).map { column(statement, Int32($0)) })
        }
        return rows
    }

    func transaction(_ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do { try body(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func bind(_ value: SQLValue, to index: Int32, statement: OpaquePointer) throws {
        let result: Int32
        switch value {
        case .integer(let v): result = sqlite3_bind_int64(statement, index, v)
        case .real(let v): result = sqlite3_bind_double(statement, index, v)
        case .text(let v): result = v.withCString { sqlite3_bind_text(statement, index, $0, -1, sqliteTransient) }
        case .blob(let v):
            result = v.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), sqliteTransient)
            }
        case .null: result = sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else { throw SQLiteError.statement("SQLite bind failed (\(result))") }
    }

    private func column(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let text = sqlite3_column_text(statement, index) else { return .text("") }
            let count = Int(sqlite3_column_bytes(statement, index))
            return .text(String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private let swiftLocalizedCompare: @convention(c) (
    UnsafeMutableRawPointer?, Int32, UnsafeRawPointer?, Int32, UnsafeRawPointer?
) -> Int32 = { _, lhsLength, lhsBytes, rhsLength, rhsBytes in
    func string(_ bytes: UnsafeRawPointer?, _ length: Int32) -> String {
        guard length > 0, let bytes else { return "" }
        return String(decoding: UnsafeBufferPointer(
            start: bytes.assumingMemoryBound(to: UInt8.self), count: Int(length)
        ), as: UTF8.self)
    }
    switch string(lhsBytes, lhsLength).localizedStandardCompare(string(rhsBytes, rhsLength)) {
    case .orderedAscending: return -1
    case .orderedDescending: return 1
    case .orderedSame: return 0
    }
}

/// An identifier quoted for SQL.
func quoted(_ identifier: String) -> String {
    "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}
