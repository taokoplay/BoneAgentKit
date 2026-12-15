import BoneAgentKit
import CryptoKit
import Darwin
import Foundation

/// 宿主在库外保管的信任域及活动密钥。每个合成库只允许一个 Session；不能用行内标识选择密钥。
struct SessionKey: Sendable {
    /// 由宿主指定，不从未认证的数据库记录获取。
    let sessionID: String
    let storeID: UUID
    /// 每次轮换都要更换标识和 256 位密钥材料。
    let id: UUID
    let material: SymmetricKey

    /// 创建独立的临时密钥；重开时必须传入相同的域、标识和材料。
    init(sessionID: String, storeID: UUID = UUID(), id: UUID = UUID(), material: SymmetricKey = .init(size: .bits256)) {
        self.sessionID = sessionID
        self.storeID = storeID
        self.id = id
        self.material = material
    }

    /// 固定版本和 UUID，使用 NUL 分隔不含 NUL 的会话与行键，避免不同用途的密文相互替换。
    fileprivate func authenticatedData(for row: String) -> Data {
        Data("SQLiteWorkflowHost.AES256GCM.v1\0\(storeID.uuidString)\0\(id.uuidString)\0\(sessionID)\0\(row)".utf8)
    }
}

/// 仅保护独立 Session 库。连接固定使用一把密钥，轮换成功后调用方用新钥重开。
final class SessionVault {
    /// 不在错误中暴露密钥、行名、私有状态或底层密码学错误。
    enum Failure: Error { case authentication, invalidKey, busy }

    /// 外层仍为 SQLiteSchema 的 JSON，密文含随机 nonce 和认证标签。
    struct Envelope: Codable, Equatable {
        /// 只接收当前格式和宿主指定的密钥标识。
        var version: Int
        var keyID: UUID
        /// 私有载荷只进行一次 Base64 包装。
        var combined: Data
    }

    /// 非业务键；空载荷的认证标签用来阻止失效连接继续写入或初始化旧库。
    private static let marker = "vault"
    /// 密钥和连接不跨 actor 共享。
    private let key: SessionKey
    private let database: SQLiteDatabase

    /// 仅空库可初始化。缺少标记的历史明文库保留原样，必须经宿主独立审核迁移。
    init(_ file: URL, key: SessionKey) throws {
        guard key.material.bitCount == 256, !key.sessionID.isEmpty, !key.sessionID.utf8.contains(0) else {
            throw Failure.invalidKey
        }
        self.key = key
        database = try SQLiteDatabase(file, allowLegacyMigration: false)
        try database.transaction {
            if try database.nextKey() == nil {
                try database.write(Self.seal(Data(), row: Self.marker, using: key), key: Self.marker, insertOnly: true)
            } else {
                try verifyMarker()
            }
        }
    }

    /// 每次写事务取得锁后重新核对活动密钥，防止旧连接在轮换后继续发起执行或提交结果。
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try database.transaction {
            try verifyMarker()
            return try body()
        }
    }

    /// 读取密文、校验用途后才按调用方的类型解码；不存在与认证失败分开报告。
    func read<T: Decodable>(_ type: T.Type, key row: String) throws -> T? {
        guard let data = try open(row) else { return nil }
        return try PropertyListDecoder().decode(type, from: data)
    }

    /// 写入事务内先验证被替换的旧记录。二进制 plist 保留原始 Data，不让 8 MiB 快照重复 Base64 膨胀。
    func write<T: Encodable>(_ value: T, key row: String, insertOnly: Bool = false) throws {
        guard row != Self.marker else { throw Failure.authentication }
        if !insertOnly { _ = try open(row) }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        try database.write(Self.seal(data, row: row, using: key), key: row, insertOnly: insertOnly)
    }

    /// 统计合成库快照数，供退出点检查和轮换前核对。
    func snapshotCount() throws -> Int { try database.snapshotCount() }

    /// 统计已登记的用户输入，包括未完成的输入。
    func turnCount() throws -> Int { try database.turnCount() }

    /// 逐行认证并重封，所有行和活动标记同时提交。旧连接不自动获得新钥，也不跨推理持有写锁。
    func rotate(to replacement: SessionKey, exitPoint: ExitPoint?) throws {
        guard replacement.sessionID == key.sessionID, replacement.storeID == key.storeID,
              replacement.id != key.id, replacement.material.bitCount == 256,
              replacement.material != key.material else { throw Failure.invalidKey }
        try transaction {
            // running 与请求登记同事务发布。待对账的输入即使已离开 running 也不能被轮换跳过。
            guard let session = try read(BoneAgentExecutionSession.self, key: "session:\(key.sessionID)"),
                  session.sessionID == key.sessionID, session.state != .running,
                  let reference = session.snapshotReference,
                  try turnCount() == reference.conversationRevision else { throw Failure.busy }
            guard try snapshotCount() == reference.checkpointRevision,
                  let step = try read(BoneWorkflowAgentStepCheckpoint.self, key: "step:\(key.sessionID)") else {
                throw Failure.authentication
            }
            try BoneAgentExecutionSessionBindingValidator.validate(session: session, checkpoint: step)
            // 复用认证后的二进制字节，不重编业务对象，不更新业务版本或回执。
            var previous: String?
            while let row = try database.nextKey(after: previous) {
                try Task.checkCancellation()
                guard let data = try open(row) else { throw Failure.authentication }
                try database.write(Self.seal(data, row: row, using: replacement), key: row)
                // 首条快照已重写但活动标记还未切换；子进程直接退出，不走正常回滚逻辑。
                if exitPoint == .duringRotation, row.hasPrefix("snapshot:") { Darwin._exit(ExitPoint.duringRotation.code) }
                previous = row
            }
        }
        if exitPoint == .afterRotation { Darwin._exit(ExitPoint.afterRotation.code) }
    }

    /// 只有使用当前信任域解出的空载荷才是有效标记。
    private func verifyMarker() throws {
        guard try open(Self.marker) == Data() else { throw Failure.authentication }
    }

    /// 使用系统随机 nonce 密封一条记录，返回可存入通用 SQLite 表的版本化信封。
    private static func seal(_ data: Data, row: String, using key: SessionKey) throws -> Envelope {
        let box = try AES.GCM.seal(data, using: key.material, authenticating: key.authenticatedData(for: row))
        guard let combined = box.combined else { throw Failure.authentication }
        return Envelope(version: 1, keyID: key.id, combined: combined)
    }

    /// 在信任任何业务字段前认证完整载荷和实际行键。拒绝未知格式、明文、错误密钥和损坏标签。
    private func open(_ row: String) throws -> Data? {
        do {
            guard let envelope = try database.read(Envelope.self, key: row) else { return nil }
            guard envelope.version == 1, envelope.keyID == key.id else { throw Failure.authentication }
            let box = try AES.GCM.SealedBox(combined: envelope.combined)
            return try AES.GCM.open(box, using: key.material, authenticating: key.authenticatedData(for: row))
        } catch let error as SQLiteDatabase.Failure {
            throw error
        } catch { throw Failure.authentication }
    }
}
