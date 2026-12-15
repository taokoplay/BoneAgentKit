import Foundation

public enum BoneWorkflowRecoveryReason: String, Codable, Equatable, Sendable {
    case outcomeUnknown
    case fencingConflict
    case receiptMismatch
}

public enum BoneWorkflowRecoveryAction: Codable, Equatable, Sendable {
    case execute
    case reexecuteWithSameIdentity
    case reconcile
    case reconcileBeforeCompensation
    case cancelWithoutExecution
    case commitReceipt
    case completed
    case recoveryRequired(BoneWorkflowRecoveryReason)
}

public struct BoneEffectRecoverySnapshot: Codable, Equatable, Sendable {
    public let intent: BoneEffectIntent
    public let receipt: BoneEffectReceipt?
    public let stepCommitted: Bool
    public let cancellationPersisted: Bool

    public init(
        intent: BoneEffectIntent,
        receipt: BoneEffectReceipt?,
        stepCommitted: Bool,
        cancellationPersisted: Bool
    ) {
        self.intent = intent
        self.receipt = receipt
        self.stepCommitted = stepCommitted
        self.cancellationPersisted = cancellationPersisted
    }
}

public struct BoneWorkflowRecoveryPlanner: Sendable {
    public init() {}

    public func plan(_ snapshot: BoneEffectRecoverySnapshot) -> BoneWorkflowRecoveryAction {
        guard snapshot.intent.leaseGeneration > 0 else { return .recoveryRequired(.fencingConflict) }
        // 已提交标记不能覆盖回执错绑；必须先验证事实之间的一致性。
        if let receipt = snapshot.receipt {
            guard receipt.effectID == snapshot.intent.id else {
                return .recoveryRequired(.receiptMismatch)
            }
            guard receipt.leaseGeneration == snapshot.intent.leaseGeneration else {
                return .recoveryRequired(.fencingConflict)
            }
            guard snapshot.intent.phase == .executionStarted else {
                return .recoveryRequired(.receiptMismatch)
            }
            return snapshot.stepCommitted ? .completed : .commitReceipt
        }
        if snapshot.stepCommitted { return .recoveryRequired(.receiptMismatch) }
        if snapshot.intent.phase == .intentPersisted {
            return snapshot.cancellationPersisted ? .cancelWithoutExecution : .execute
        }
        switch snapshot.intent.recoveryStrategy {
        case .naturallyIdempotent, .idempotencyKeyRequired:
            // executionStarted 后缺少 Receipt 时，不能从“幂等声明”推导第一次执行的真实结果；
            // 生产管线不盲目重试，交由 Host/用户显式恢复。
            return .recoveryRequired(.outcomeUnknown)
        case .reconcilable:
            return .reconcile
        case .compensatable:
            return .reconcileBeforeCompensation
        case .nonRecoverableRequiresUserDecision:
            return .recoveryRequired(.outcomeUnknown)
        }
    }
}
