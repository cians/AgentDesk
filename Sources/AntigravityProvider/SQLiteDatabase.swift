import Foundation
import SQLite3

/// Just enough of SQLite to read a client's database without ever writing to it.
final class SQLiteDatabase {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "无法读取会话数据库：\(message)" }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func string(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }

        func double(_ column: Int32) -> Double? {
            sqlite3_column_type(statement, column) == SQLITE_NULL
                ? nil : sqlite3_column_double(statement, column)
        }
    }

    private var handle: OpaquePointer?

    /// Fails when the file does not exist.
    init(readingFrom url: URL) throws {
        let status = sqlite3_open_v2(url.path(percentEncoded: false), &handle, SQLITE_OPEN_READONLY, nil)
        guard status == SQLITE_OK else {
            let failure = Failure(message: String(cString: sqlite3_errstr(status)))
            sqlite3_close(handle)
            throw failure
        }
        // The client writes while we read.
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit {
        sqlite3_close(handle)
    }

    func rows<Value>(
        _ sql: String, _ parameters: [String] = [], _ transform: (Row) -> Value
    ) throws -> [Value] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, parameter) in parameters.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), parameter, -1, transient) == SQLITE_OK else {
                throw failure()
            }
        }
        var values: [Value] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: values.append(transform(Row(statement: statement)))
            case SQLITE_DONE: return values
            default: throw failure()
            }
        }
    }

    private func failure() -> Failure {
        Failure(message: String(cString: sqlite3_errmsg(handle)))
    }
}
