import BoneAgentKit
import Foundation

/// 用独立 SQLite 文件模拟可查询的外部系统。仅保存合成调用标识和摘要，不参与控制库事务。
struct EffectBusinessLedger {
    /// 与计数一起落盘的写入事实；完整 Intent 包含原执行代次及 Session、Tool Call 与参数摘要。
    struct Write: Codable {
        let intent: BoneEffectIntent
        let resultDigest: String
        /// 记录真实调用次数，重复执行不会被幂等测试桩掩盖。
        let count: Int
    }

    /// 与控制连接隔离，单个实例仅由所属 actor 或同步验收代码使用。
    private let database: SQLiteDatabase

    /// 按当前场景的控制库 URL 定位同目录下独立的合成业务库。
    init(_ controlFile: URL) throws {
        database = try SQLiteDatabase(controlFile.appendingPathExtension("business"))
    }

    /// 每次调用都增加一次计数；接受执行时实际携带的 Intent，不从控制库反向拼装查询结果。
    func increment(for intent: BoneEffectIntent) throws {
        try database.transaction {
            // 单个场景只允许一笔业务；用独立计数发现换 ID 重放。
            let count = try database.read(Int.self, key: "counter") ?? 0
            guard count < Int.max else { throw EffectVerification.Failure.invalidState }
            let write = Write(intent: intent, resultDigest: EffectVerification.resultDigest, count: count + 1)
            try database.write(write.count, key: "counter")
            try database.write(write, key: "write:\(intent.id.rawValue)")
        }
    }

    /// 按原标识查询；查无记录不是明确失败，次数不唯一也不能自动确认。
    func uniqueWrite(for id: BoneEffectID) throws -> Write {
        try database.transaction {
            guard let write = try database.read(Write.self, key: "write:\(id.rawValue)") else {
                throw EffectVerification.Failure.missing
            }
            guard write.intent.id == id, write.count == 1,
                  try database.read(Int.self, key: "counter") == 1 else { throw EffectVerification.Failure.conflict }
            return write
        }
    }
}
