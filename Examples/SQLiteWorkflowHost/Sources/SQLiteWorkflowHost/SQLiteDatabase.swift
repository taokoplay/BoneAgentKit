import Foundation
import SQLite3

/// 单个测试连接由一个 actor 持有；数据库事务内没有挂起点。
final class SQLiteDatabase {
    /// 只保留故障类别，不在日志中包含文件名、SQL 或参数。
    enum Failure: Error { case open, statement, invalidRow, transaction }

    /// 原生连接与此实例同寿命，不跨隔离域共享指针。
    private let handle: OpaquePointer
    /// 给 8 MiB 私有状态的 JSON / Base64 包装留出余量，读取前也检查大小。
    private let limit = SQLiteSchema.limit

    /// 打开指定临时库；受保护的会话连接禁用通用明文迁移，避免验钥失败后仍改动旧表。
    init(_ file: URL, allowLegacyMigration: Bool = true) throws {
        // 打开失败时 SQLite 仍可能分配需要释放的连接。
        var connection: OpaquePointer?
        guard sqlite3_open_v2(file.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let connection else {
            sqlite3_close(connection)
            throw Failure.open
        }
        do {
            guard sqlite3_busy_timeout(connection, 3_000) == SQLITE_OK else { throw Failure.open }
            // 同步策略是连接设置，首次迁移也使用完整同步。
            try SQLiteSchema.execute(connection, "PRAGMA synchronous=FULL")
            // 格式验证先于 WAL 持久配置，拒绝未知库时不改变其 journal_mode。
            try SQLiteSchema.prepare(connection, allowLegacyMigration: allowLegacyMigration)
            try SQLiteSchema.execute(connection, "PRAGMA journal_mode=WAL")
            try SQLiteSchema.execute(connection, "PRAGMA synchronous=FULL")
        } catch {
            sqlite3_close(connection)
            throw error
        }
        handle = connection
    }

    deinit { sqlite3_close(handle) }

    /// 先取得写锁再读取旧版本；闭包成功且 COMMIT 已返回时才交付结果。
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try Task.checkCancellation()
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try Task.checkCancellation()
            try execute("COMMIT")
            return result
        } catch {
            // COMMIT 失败时 SQLite 可能已自行结束事务，不据此推断业务成功与否。
            if sqlite3_get_autocommit(handle) == 0 { try execute("ROLLBACK") }
            throw error
        }
    }

    /// 按唯一键解码目标类型；仅确实没有行时返回 nil，损坏或 I/O 失败均向外抛出。
    func read<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        guard let data = try verifiedData(key: key) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    /// 惰性验证目标行，只有 SQLite 明确返回 EOF 才表示不存在；返回原始 JSON 字节。
    private func verifiedData(key: String) throws -> Data? {
        // 双索引查找同时捕获被改成相同原始字节 BLOB 的键，不扫描其他正文。
        try statement("SELECT body,digest,key FROM records WHERE key = ?1 OR key = CAST(?1 AS BLOB)", key: key) { query in
            switch sqlite3_step(query) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard try SQLiteSchema.text(query, column: 2) == key else { throw Failure.invalidRow }
                // 如果同一字节存在 TEXT/BLOB 两行，不能把其中一行当成唯一合法值。
                let data = try SQLiteSchema.verified(query, key: key)
                guard sqlite3_step(query) == SQLITE_DONE else { throw Failure.invalidRow }
                return data
            default: throw Failure.statement
            }
        }
    }

    /// 在已有事务内写一行；不可重复的请求身份与快照使用纯 INSERT。
    func write<T: Encodable>(_ value: T, key: String, insertOnly: Bool = false) throws {
        guard sqlite3_get_autocommit(handle) == 0 else { throw Failure.transaction }
        // 先验证旧行，禁止以 UPSERT 掩盖损坏；调用方事务已持有写锁。
        _ = try verifiedData(key: key)
        let data = try JSONEncoder().encode(value)
        guard data.count <= limit else { throw Failure.invalidRow }
        let update = insertOnly ? "" : " ON CONFLICT(key) DO UPDATE SET body=excluded.body,digest=excluded.digest"
        try statement("INSERT INTO records(key, body, digest) VALUES (?1, ?2, ?3)" + update, key: key) { query in
            try SQLiteSchema.bindRow(query, key: key, body: data)
            guard sqlite3_step(query) == SQLITE_DONE else { throw Failure.statement }
        }
    }

    /// 验收专用：统计实际快照行，防止事务失败时留下没有引用的私有正文。
    func snapshotCount() throws -> Int {
        try count(matching: "snapshot:*")
    }

    /// 本验收只允许唯一首轮的归档调和；任何额外请求都需要其他证据。
    func turnCount() throws -> Int {
        try count(matching: "turn:*")
    }

    /// 按主键分页，每次只取一个合法键；先释放游标再重封该行，避免在遍历中的语句上写表。
    func nextKey(after previous: String? = nil) throws -> String? {
        // 首次包含空键，以便明确拒绝它；后续严格从上一个键之后开始。
        let comparison = previous == nil ? ">=" : ">"
        return try statement("SELECT key FROM records WHERE key \(comparison) ?1 ORDER BY key LIMIT 1", key: previous ?? "") { query in
            switch sqlite3_step(query) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                let key = try SQLiteSchema.text(query, column: 0)
                guard !key.isEmpty else { throw Failure.invalidRow }
                return key
            default: throw Failure.statement
            }
        }
    }

    /// 统计匹配指定宿主键模式的行数，供独立测试库核实完整性。
    private func count(matching pattern: String) throws -> Int {
        try statement("SELECT COUNT(*) FROM records WHERE key GLOB ?1", key: pattern) { query in
            guard sqlite3_step(query) == SQLITE_ROW else { throw Failure.statement }
            return Int(sqlite3_column_int64(query, 0))
        }
    }

    /// 固定语句由宿主提供，记录标识只经参数传递；闭包返回前完成语句清理。
    private func statement<T>(_ sql: String, key: String, body: (OpaquePointer) throws -> T) throws -> T {
        try key.withCString { text in
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            guard !key.utf8.contains(0), key.utf8.count <= limit,
                  sqlite3_prepare_v2(handle, sql, -1, &query, nil) == SQLITE_OK,
                  let query else { throw Failure.statement }
            guard sqlite3_bind_text(query, 1, text, -1, nil) == SQLITE_OK else { throw Failure.statement }
            return try body(query)
        }
    }

    /// 仅执行无外部参数的建表、配置和事务控制语句。
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.transaction }
    }
}
