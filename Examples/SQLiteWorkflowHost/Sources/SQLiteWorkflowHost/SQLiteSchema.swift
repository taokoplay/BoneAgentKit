import CryptoKit
import Foundation
import SQLite3

/// 宿主私有格式契约：迁移只在首次打开旧库时扫描，版本一正文按行校验。
enum SQLiteSchema {
    /// 单行 JSON 原始字节上限；先检查长度再复制到 Swift。
    static let limit = 16 * 1_048_576
    /// 原版格式只有两个字段，不接受额外约束或触发器。
    private static let legacy = "CREATE TABLE records (key TEXT PRIMARY KEY NOT NULL, body BLOB NOT NULL)"
    /// 版本一摘要以固定长度 BLOB 存储，绑定键和未经重编码的正文。
    private static let current = "CREATE TABLE records (key TEXT PRIMARY KEY NOT NULL, body BLOB NOT NULL, digest BLOB NOT NULL)"

    /// 校验或原子初始化指定连接；仅允许迁移的调用方可以改写已有 v0 表。
    static func prepare(_ handle: OpaquePointer, allowLegacyMigration: Bool) throws {
        try execute(handle, "BEGIN IMMEDIATE")
        do {
            // 持有写锁后读取版本，避免并发首次打开时重复迁移。
            let version = try query(handle, "PRAGMA user_version") { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else { throw SQLiteDatabase.Failure.statement }
                return sqlite3_column_int(statement, 0)
            }
            guard version == 0 || version == 1 else { throw SQLiteDatabase.Failure.invalidRow }
            // 排除业务未知表、视图、触发器及自定义索引，禁止静默修复。
            let definition = try definition(handle)
            if version == 1 {
                guard definition.map(normalize) == normalize(current) else { throw SQLiteDatabase.Failure.invalidRow }
            } else if let definition {
                guard allowLegacyMigration, normalize(definition) == normalize(legacy) else { throw SQLiteDatabase.Failure.invalidRow }
                try execute(handle, "ALTER TABLE records RENAME TO records_legacy")
                try execute(handle, current)
                try migrate(handle)
                try execute(handle, "DROP TABLE records_legacy")
                try execute(handle, "PRAGMA user_version=1")
            } else {
                try execute(handle, current)
                try execute(handle, "PRAGMA user_version=1")
            }
            try execute(handle, "COMMIT")
        } catch {
            // 回滚失败亦向外报错，不能误报数据库已恢复可用。
            if sqlite3_get_autocommit(handle) == 0 { try execute(handle, "ROLLBACK") }
            throw error
        }
    }

    /// 返回唯一 records 表定义；空库返回 nil，任何其他对象或额外索引均抛错。
    private static func definition(_ handle: OpaquePointer) throws -> String? {
        try query(handle, "SELECT type,name,tbl_name,sql FROM sqlite_master") { statement in
            // 唯一表及主键自动索引必须配对，避免伪造近似结构。
            var table: String?
            var primaryIndex = false
            while true {
                // 每次推进都区分 EOF 与 I/O/格式错误。
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw SQLiteDatabase.Failure.statement }
                let type = try text(statement, column: 0)
                let name = try text(statement, column: 1)
                let owner = try text(statement, column: 2)
                if type == "table", name == "records", owner == "records", table == nil {
                    table = try text(statement, column: 3)
                } else if type == "index", name == "sqlite_autoindex_records_1", owner == "records",
                          sqlite3_column_type(statement, 3) == SQLITE_NULL, !primaryIndex {
                    primaryIndex = true
                } else { throw SQLiteDatabase.Failure.invalidRow }
            }
            guard (table != nil) == primaryIndex else { throw SQLiteDatabase.Failure.invalidRow }
            return table
        }
    }

    /// 只接受固定建表语句；允许逗号和括号周围有空白，保留列名与类型的分界。
    private static func normalize(_ sql: String) -> String {
        sql.lowercased().replacingOccurrences(of: "(", with: " ( ")
            .replacingOccurrences(of: ")", with: " ) ").replacingOccurrences(of: ",", with: " , ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// 在迁移事务内逐行检查旧键和 JSON，并向新表写入原字节及摘要；返回空值。
    private static func migrate(_ handle: OpaquePointer) throws {
        try query(handle, "SELECT key,body FROM records_legacy") { source in
            try query(handle, "INSERT INTO records(key,body,digest) VALUES (?1,?2,?3)") { destination in
                while true {
                    try Task.checkCancellation()
                    // 逐行流转保持内存受单行预算约束。
                    let result = sqlite3_step(source)
                    if result == SQLITE_DONE { return }
                    guard result == SQLITE_ROW else { throw SQLiteDatabase.Failure.statement }
                    let key = try text(source, column: 0)
                    let body = try blob(source, column: 1)
                    // 只有历史行没有摘要，迁移前先检查 JSON；新格式由目标类型解码一次即可。
                    do { _ = try JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) }
                    catch { throw SQLiteDatabase.Failure.invalidRow }
                    try bindRow(destination, key: key, body: body)
                    guard sqlite3_step(destination) == SQLITE_DONE else { throw SQLiteDatabase.Failure.statement }
                    guard sqlite3_reset(destination) == SQLITE_OK else { throw SQLiteDatabase.Failure.statement }
                    sqlite3_clear_bindings(destination)
                }
            }
        }
    }

    /// 读取严格 UTF-8 TEXT；拒绝 NUL、非法编码与过大键，返回无损字符串。
    static func text(_ statement: OpaquePointer, column: Int32) throws -> String {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT else { throw SQLiteDatabase.Failure.invalidRow }
        // 使用显式字节数，禁止 C 字符串截断让坏键伪装成其他键。
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count <= limit, let bytes = sqlite3_column_text(statement, column) else {
            throw SQLiteDatabase.Failure.invalidRow
        }
        let data = Data(bytes: bytes, count: count)
        guard !data.contains(0), let value = String(data: data, encoding: .utf8) else {
            throw SQLiteDatabase.Failure.invalidRow
        }
        return value
    }

    /// 验证 SQLite BLOB 类型及单行预算，返回原始字节。
    private static func blob(_ statement: OpaquePointer, column: Int32) throws -> Data {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB else { throw SQLiteDatabase.Failure.invalidRow }
        // 在构造 Data 或 JSON 对象前拒绝空值与超限字节。
        let count = Int(sqlite3_column_bytes(statement, column))
        guard (1...limit).contains(count), let bytes = sqlite3_column_blob(statement, column) else {
            throw SQLiteDatabase.Failure.invalidRow
        }
        return Data(bytes: bytes, count: count)
    }

    /// 以域前缀、键字节长度、UTF-8 键和正文计算 SHA-256，返回固定 32 字节摘要。
    static func digest(key: String, body: Data) -> Data {
        // 明确边界，避免不同键/正文的简单拼接歧义。
        var hash = SHA256()
        var length = UInt64(key.utf8.count).bigEndian
        hash.update(data: Data("SQLiteWorkflowHost.records.v1\u{0}".utf8))
        withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
        hash.update(data: Data(key.utf8))
        hash.update(data: body)
        return Data(hash.finalize())
    }

    /// 验证 SELECT body,digest 的目标行；损坏抛错，成功返回原始正文。
    static func verified(_ statement: OpaquePointer, key: String) throws -> Data {
        // 摘要类型与长度应先验证，避免无意义地解析损坏正文。
        guard sqlite3_column_type(statement, 1) == SQLITE_BLOB,
              sqlite3_column_bytes(statement, 1) == 32,
              let bytes = sqlite3_column_blob(statement, 1) else { throw SQLiteDatabase.Failure.invalidRow }
        let expected = Data(bytes: bytes, count: 32)
        let body = try blob(statement, column: 0)
        guard digest(key: key, body: body) == expected else { throw SQLiteDatabase.Failure.invalidRow }
        return body
    }

    /// 绑定键、正文、摘要并复制到 SQLite；无借用缓冲区逃逸，成功返回空值。
    static func bindRow(_ statement: OpaquePointer, key: String, body: Data) throws {
        // SQLite 在 bind 返回前复制字节，循环复用与异常释放均不会悬垂。
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let checksum = digest(key: key, body: body)
        guard !key.utf8.contains(0), key.utf8.count <= limit else { throw SQLiteDatabase.Failure.invalidRow }
        guard key.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK,
              body.withUnsafeBytes({ sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK,
              checksum.withUnsafeBytes({ sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), transient) }) == SQLITE_OK
        else { throw SQLiteDatabase.Failure.statement }
    }

    /// 无参数 SQL 控制连接状态；执行失败时抛错，成功返回空值。
    static func execute(_ handle: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteDatabase.Failure.transaction }
    }

    /// 准备固定 SQL 并释放所有成功或部分准备的语句，返回闭包结果。
    static func query<T>(_ handle: OpaquePointer, _ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        // 准备失败也可能留下需要 finalize 的语句。
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteDatabase.Failure.statement
        }
        return try body(statement)
    }
}
