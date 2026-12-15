import Foundation
import SQLite3

/// 独立临时库验收：直接构造旧格式、未知格式与损坏行，不依赖业务模型。
enum SQLiteIntegrityVerification {
    /// 检查点仅包含固定标签，不包含合成正文或路径。
    private enum Failure: Error { case assertion(String), fixture }
    /// 旧格式只允许两个必需字段。
    private static let legacy = "CREATE TABLE records (key TEXT PRIMARY KEY NOT NULL, body BLOB NOT NULL);"

    /// 在给定临时目录执行迁移、回滚、边界与逐行损坏验收；成功返回空值。
    static func verify(in directory: URL) throws {
        // 独立文件避免与其他验收组的业务库相互影响。
        let migrated = directory.appendingPathComponent("integrity-legacy.sqlite")
        try sql(migrated, legacy + "INSERT INTO records VALUES ('scalar', X'3432'), ('text', X'227822'), ('null', X'6E756C6C'), ('boolean', X'74727565'), ('raw', X'20343220');")
        // 加密入口不得在验钥前改表；原始库留给宿主独立审核，通用格式迁移仍可显式执行。
        try rejects("plaintext vault") { _ = try SessionVault(migrated, key: SessionKey(sessionID: Verification.sessionID)) }
        try require(try integer(migrated, "PRAGMA user_version") == 0, "unauthenticated vault migrated legacy schema")
        do {
            // 首次打开应事务迁移，并保留标量 JSON。
            let database = try SQLiteDatabase(migrated)
            try require(try database.read(Int.self, key: "scalar") == 42, "legacy scalar")
            try require(try database.read(Bool.self, key: "boolean") == true, "legacy boolean")
            try require(try database.read(Int?.self, key: "null") != nil, "legacy null exists")
            try require(try database.read(Int.self, key: "raw") == 42, "legacy whitespace JSON")
        }
        try require(try integer(migrated, "PRAGMA user_version") == 1, "legacy version upgraded")
        try rejects("plaintext v1 vault") { _ = try SessionVault(migrated, key: SessionKey(sessionID: Verification.sessionID)) }
        try require(try integer(migrated, "SELECT count(*) FROM records") == 5, "plaintext vault modified")
        try require(try integer(migrated, "SELECT hex(body)='20343220' FROM records WHERE key='raw'") == 1,
                    "raw bytes preserved")
        do {
            // 重开版本一仍可解码，并支持旧 API 覆盖写。
            let database = try SQLiteDatabase(migrated)
            try require(try database.read(String.self, key: "text") == "x", "legacy reopen")
            try database.transaction { try database.write(43, key: "scalar") }
            try require(try database.read(Int.self, key: "scalar") == 43, "updated scalar")
        }
        // 空库初始化必须带格式版本。
        let empty = directory.appendingPathComponent("integrity-empty.sqlite")
        _ = try SQLiteDatabase(empty)
        try require(try integer(empty, "PRAGMA user_version") == 1, "empty version")

        // 未来版本与未知表均应拒绝，不得偷偷创建 records。
        let future = directory.appendingPathComponent("integrity-future.sqlite")
        try sql(future, "PRAGMA user_version=2;")
        try rejects("future version") { _ = try SQLiteDatabase(future) }
        try require(try integer(future, "PRAGMA user_version") == 2, "future preserved")
        try require(try integer(future, "SELECT count(*) FROM sqlite_master WHERE name='records'") == 0,
                    "future not rebuilt")
        // 各种看起来相近但不属于约定格式的数据库。
        let structures = [
            "CREATE TABLE unrelated(value BLOB);",
            "CREATE TABLE records(key TEXT PRIMARY KEY, body BLOB NOT NULL);",
            "CREATE TABLE records(key TEXT PRIMARY KEY NOT NULL, body TEXT NOT NULL);",
            "CREATE TABLE records(key TEXT PRIMARY KEY NOT NULL, bodyBLOB NOT NULL, digest BLOB NOT NULL); PRAGMA user_version=1;",
            legacy + "CREATE TRIGGER extra AFTER INSERT ON records BEGIN SELECT 1; END;",
            legacy + "PRAGMA user_version=1;",
            "CREATE TABLE records(\"k e y\" TEXT PRIMARY KEY NOT NULL,body BLOB NOT NULL,digest BLOB NOT NULL); PRAGMA user_version=1;",
            "CREATE TABLE records(key TEXT PRIMARY KEY NOT NULL COLLATE NOCASE,body BLOB NOT NULL);",
            legacy + "PRAGMA user_version=-1;"
        ]
        for (index, structure) in structures.enumerated() {
            // 每种错误结构拥有独立文件，失败不能污染后续检查。
            let file = directory.appendingPathComponent("integrity-structure-\(index).sqlite")
            try sql(file, structure)
            try rejects("invalid structure \(index)") { _ = try SQLiteDatabase(file) }
        }
        // 原生库文件损坏不允许被 SQLiteDatabase 当成空库重建。
        let broken = directory.appendingPathComponent("integrity-broken.sqlite")
        let garbage = Data(repeating: 0x61, count: 512)
        try garbage.write(to: broken)
        try rejects("invalid database header") { _ = try SQLiteDatabase(broken) }
        try require(try Data(contentsOf: broken) == garbage, "invalid file preserved")

        // 合法首行后遇到非法行也必须回滚表变更、摘要与 user_version。
        let invalidBodies = ["X'7B'", "'42'", "42", "zeroblob(16777217)", "X''"]
        for (index, body) in invalidBodies.enumerated() {
            // 故意使用非法 JSON、动态类型及超限/空正文。
            let file = directory.appendingPathComponent("integrity-rollback-\(index).sqlite")
            try sql(file, legacy + "INSERT INTO records VALUES ('a',X'3432'),('z',\(body));")
            try rejects("legacy invalid body \(index)") { _ = try SQLiteDatabase(file) }
            try require(try integer(file, "PRAGMA user_version") == 0, "rollback version")
            try require(try integer(file, "SELECT count(*) FROM pragma_table_info('records')") == 2,
                        "rollback schema")
            try require(try integer(file, "SELECT count(*) FROM records") == 2, "rollback rows")
        }
        // 即使表声明 TEXT，SQLite 仍允许 BLOB 动态类型键，迁移必须拒绝。
        let invalidKey = directory.appendingPathComponent("integrity-key-type.sqlite")
        try sql(invalidKey, legacy + "INSERT INTO records VALUES (X'6B6579',X'3432');")
        try rejects("legacy key type") { _ = try SQLiteDatabase(invalidKey) }
        try require(try integer(invalidKey, "PRAGMA user_version") == 0, "invalid key rollback")
        try verifyCorruption(in: directory)
    }

    /// 验证版本一的同长度替换、换键、类型、摘要与大小损坏；返回空值。
    private static func verifyCorruption(in directory: URL) throws {
        // 每条 SQL 只破坏 victim，healthy 用于证明打开时不扫描正文。
        let mutations = [
            "UPDATE records SET body=X'3433' WHERE key='victim'",
            "UPDATE records SET key='renamed' WHERE key='victim'",
            "UPDATE records SET body='42' WHERE key='victim'",
            "UPDATE records SET digest=zeroblob(32) WHERE key='victim'",
            "UPDATE records SET digest=X'00' WHERE key='victim'",
            "UPDATE records SET body=zeroblob(16777217) WHERE key='victim'",
            "UPDATE records SET body=X'' WHERE key='victim'",
            "UPDATE records SET key=CAST(key AS BLOB) WHERE key='victim'",
            "UPDATE records SET digest=CAST(digest AS TEXT) WHERE key='victim'",
            "UPDATE records SET body=X'7B' WHERE key='victim'",
            "UPDATE records SET body=X'20343220' WHERE key='victim'",
            "UPDATE records SET digest=(SELECT digest FROM records WHERE key='healthy') WHERE key='victim'"
        ]
        for (index, mutation) in mutations.enumerated() {
            // 先经正式写入路径生成摘要，再由旁路连接篡改。
            let file = directory.appendingPathComponent("integrity-corruption-\(index).sqlite")
            do {
                // 创建两个相互独立的行。
                let database = try SQLiteDatabase(file)
                try database.transaction {
                    try database.write(42, key: "victim")
                    try database.write(1, key: "healthy")
                }
            }
            try sql(file, mutation)
            // 重开仅验证格式，访问损坏行才失败。
            let database = try SQLiteDatabase(file)
            let key = index == 1 ? "renamed" : "victim"
            try require(try database.read(Int.self, key: "healthy") == 1, "lazy healthy row")
            try require(try database.read(Int.self, key: "missing") == nil, "missing row")
            try rejects("corrupt read \(index)") { _ = try database.read(Int.self, key: key) }
            try rejects("corrupt overwrite \(index)") {
                try database.transaction {
                    try database.write(2, key: "healthy")
                    try database.write(99, key: key)
                }
            }
            try require(try database.read(Int.self, key: "healthy") == 1, "corrupt write transaction rollback")
            try rejects("corruption preserved \(index)") { _ = try database.read(Int.self, key: key) }
        }
        // 达到 16 MiB 的合法 JSON 可迁移，超限写入必须回滚。
        let boundary = directory.appendingPathComponent("integrity-boundary.sqlite")
        try sql(boundary, legacy + "INSERT INTO records VALUES ('limit',CAST('\"' || hex(zeroblob(8388607)) || '\"' AS BLOB));")
        let database = try SQLiteDatabase(boundary)
        try require(try database.read(String.self, key: "limit")?.utf8.count == 16_777_214, "inclusive limit")
        try rejects("oversize write") {
            try database.transaction { try database.write(String(repeating: "a", count: 16_777_215), key: "large") }
        }
        try require(try database.read(String.self, key: "large") == nil, "oversize rollback")
    }

    /// 固定条件失败时抛出检查点；条件为真时返回空值。
    private static func require(_ condition: Bool, _ label: String) throws {
        guard condition else {
            print("FAIL: SQLite integrity \(label)")
            throw Failure.assertion(label)
        }
    }

    /// 运行预期失败闭包；未抛错时报告固定标签，避免吞掉自身断言。
    private static func rejects(_ label: String, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        print("FAIL: SQLite integrity \(label)")
        throw Failure.assertion(label)
    }

    /// 打开原生合成库并保证关闭，返回闭包结果。
    private static func raw<T>(_ file: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        // 即使打开失败，也释放 SQLite 可能分配的连接。
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.fixture
        }
        defer { sqlite3_close(handle) }
        return try body(handle)
    }

    /// 执行仅包含固定合成数据的 SQL；失败时返回夹具错误。
    private static func sql(_ file: URL, _ text: String) throws {
        try raw(file) { handle in
            guard sqlite3_exec(handle, text, nil, nil, nil) == SQLITE_OK else { throw Failure.fixture }
        }
    }

    /// 执行单列整型检查，返回首行值并释放语句。
    private static func integer(_ file: URL, _ text: String) throws -> Int {
        try raw(file) { handle in
            // 无论准备或执行是否失败，都释放已分配语句。
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            guard sqlite3_prepare_v2(handle, text, -1, &query, nil) == SQLITE_OK,
                  sqlite3_step(query) == SQLITE_ROW else { throw Failure.fixture }
            return Int(sqlite3_column_int64(query, 0))
        }
    }
}
