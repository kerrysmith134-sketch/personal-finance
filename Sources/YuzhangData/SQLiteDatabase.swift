import Foundation
import SQLite3
import YuzhangShared

// 系统 SQLite3 最小封装（零外部依赖，保证构建可复现；GRDB 可后续替换，接口不变）。
// PRAGMA 冻结（docs/03 §1）：WAL + synchronous=FULL + foreign_keys=ON + busy_timeout=5000。
// 非 Sendable：仅限所属 actor（LedgerStore）内使用。

final class SQLiteDatabase: @unchecked Sendable {
    private var handle: OpaquePointer?
    /// 数据库文件路径（`:memory:` 表示内存库）；存储诊断与 WAL 维护需要。
    let path: String

    

    init(path: String) throws {
        self.path = path
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            defer { sqlite3_close(db) }
            throw DatabaseError.openFailed(path)
        }
        handle = db
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA busy_timeout=5000")
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    func execute(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errorMessage)
            throw DatabaseError.executionFailed(sql: sql, message: message)
        }
    }

    /// 出错路径上的回滚：原始错误由调用方继续抛出，这里只负责不留半截事务。
    /// ROLLBACK 自身失败**不能 try? 吞掉**（审计：回滚失败不得变成看似正常）——留痕；
    /// 连接若残留在事务里，后续写入会悄悄并入这个失败的事务。
    func rollbackLoggingFailure(context: String = #function) {
        do {
            try execute("ROLLBACK")
        } catch {
            YuzhangLog.warning("ROLLBACK 失败（\(context)）——连接可能残留未结束的事务：\(error)")
        }
    }

    /// 优化类语句（WAL checkpoint / VACUUM：防文件无限增长）：失败不影响正确性，但必须留痕。
    func executeLoggingFailure(_ sql: String, what: String, context: String = #function) {
        do {
            try execute(sql)
        } catch {
            YuzhangLog.warning("\(what)失败（\(context)）：\(error)")
        }
    }

    /// 返回查询结果的第一行（若有多列，按列名取值）。
    func queryRow(_ sql: String) throws -> [String: SQLiteValue]? {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        // **必须区分 DONE 与错误**：`step != ROW` 里既有"没有这一行"（SQLITE_DONE），
        // 也有"磁盘错误/IO 错误/句柄损坏"。两者都返回 nil 的话，
        // 底层故障会被上层读成"没有数据"——财务应用里那等于静默给出零余额。
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            break
        case SQLITE_DONE:
            return nil
        default:
            throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
        }
        var row: [String: SQLiteValue] = [:]
        let count = sqlite3_column_count(statement)
        for i in 0..<count {
            let name = String(cString: sqlite3_column_name(statement, i))
            switch sqlite3_column_type(statement, i) {
            case SQLITE_INTEGER:
                row[name] = .int(sqlite3_column_int64(statement, i))
            case SQLITE_FLOAT:
                row[name] = .real(sqlite3_column_double(statement, i))
            case SQLITE_TEXT:
                row[name] = .text(String(cString: sqlite3_column_text(statement, i)))
            case SQLITE_NULL:
                row[name] = .null
            default:
                row[name] = .null
            }
        }
        return row
    }

    func scalarInt(_ sql: String, column: String = "v") throws -> Int64? {
        try queryRow(sql)?[column].flatMap { if case let .int(i) = $0 { return i } else { return nil } }
    }

    /// 最近一条 `INSERT/UPDATE/DELETE` 实际影响的行数。
    ///
    /// 为什么必须有：`UPDATE ledger_metadata SET current_version = current_version + 1 WHERE id = 1`
    /// 在**影响 0 行时并不报错**——于是"版本没推进"会被当成成功提交，
    /// 缓存/快照/Widget 就会拿着旧版本当新版本用。版本推进必须校验 affected==1。
    var changes: Int {
        Int(sqlite3_changes(handle))
    }

    func run(_ sql: String, _ binds: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for (index, value) in binds.enumerated() {
            let i = Int32(index + 1)
            switch value {
            case let .int(v): sqlite3_bind_int64(statement, i, v)
            case let .real(v): sqlite3_bind_double(statement, i, v)
            case let .text(v): sqlite3_bind_text(statement, i, v, -1, SQLITE_TRANSIENT)
            case .null: sqlite3_bind_null(statement, i)
            }
        }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
        }
    }

    func rows(_ sql: String, _ binds: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for (index, value) in binds.enumerated() {
            let i = Int32(index + 1)
            switch value {
            case let .int(v): sqlite3_bind_int64(statement, i, v)
            case let .real(v): sqlite3_bind_double(statement, i, v)
            case let .text(v): sqlite3_bind_text(statement, i, v, -1, SQLITE_TRANSIENT)
            case .null: sqlite3_bind_null(statement, i)
            }
        }
        var result: [[String: SQLiteValue]] = []
        // 为什么保存末次返回码：`while step == ROW` 结束时可能是 DONE，也可能是错误。
        // 直接把已读到的行返回，会让调用方把**部分结果**当成完整结果
        // （余额/流水少了一截，但看起来完全正常）。
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            var row: [String: SQLiteValue] = [:]
            let count = sqlite3_column_count(statement)
            for i in 0..<count {
                let name = String(cString: sqlite3_column_name(statement, i))
                switch sqlite3_column_type(statement, i) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(statement, i))
                case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(statement, i))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, i)))
                default: row[name] = .null
                }
            }
            result.append(row)
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else {
            throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
        }
        return result
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
        }
        return statement!
    }

    private func lastErrorMessage() -> String {
        String(cString: sqlite3_errmsg(handle))
    }
}

enum DatabaseError: Error, Equatable {
    case openFailed(String)
    case executionFailed(sql: String, message: String)
}

// 用户可见文案：App 里 40+ 处失败提示用 `error.localizedDescription` 直接展示，
// 不实现 LocalizedError 时 Foundation 给的是桥接占位串
// 「The operation couldn't be completed. (YuzhangData.DatabaseError error 0.)」
// ——英文 + 模块名 + 类型名，全部漏给用户（项目明确教训：不许把枚举名漏给用户）。
// 技术细节（SQL / SQLite 消息）**不进文案**：用户只需要知道"哪一步失败"，细节进日志。
extension DatabaseError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .openFailed:
            return "账本打不开（数据库打开失败）"
        case .executionFailed:
            return "账本操作失败（数据库执行出错）"
        }
    }
}

enum SQLiteValue: Equatable {
    case int(Int64)
    case real(Double)
    case text(String)
    case null

    var text: String? {
        if case let .text(t) = self { return t }
        return nil
    }

    var int: Int64? {
        if case let .int(i) = self { return i }
        return nil
    }

    var real: Double? {
        if case let .real(d) = self { return d }
        if case let .int(i) = self { return Double(i) }
        return nil
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
