import Foundation

public enum BoneEffectOutcome: String, Codable, Equatable, Sendable {
    case succeeded
    case failed
    case reconciledSucceeded
    case reconciledFailed
    case compensated
}

public struct BoneEffectReceipt: Codable, Equatable, Sendable {
    public let effectID: BoneEffectID
    public let outcome: BoneEffectOutcome
    public let resultDigest: String
    public let leaseGeneration: UInt64

    public init(
        effectID: BoneEffectID,
        outcome: BoneEffectOutcome,
        resultDigest: String,
        leaseGeneration: UInt64
    ) throws {
        guard resultDigest.count == 64,
              resultDigest.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdef").contains($0) }) else {
            throw BoneEffectError.invalidDigest
        }
        self.effectID = effectID
        self.outcome = outcome
        self.resultDigest = resultDigest
        self.leaseGeneration = leaseGeneration
    }

    /// 从持久化回执恢复时复用构造校验，拒绝缺损或不是小写 SHA-256 的结果摘要。
    /// - Parameter decoder: 包含原 Effect 身份、结果和执行代次的解码器。
    /// - Throws: 字段解码失败或结果摘要不合法时抛出错误。
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(effectID: fields.decode(BoneEffectID.self, forKey: .effectID),
                      outcome: fields.decode(BoneEffectOutcome.self, forKey: .outcome),
                      resultDigest: fields.decode(String.self, forKey: .resultDigest),
                      leaseGeneration: fields.decode(UInt64.self, forKey: .leaseGeneration))
    }
}
