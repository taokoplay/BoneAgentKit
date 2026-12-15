import Foundation

/// 仅由协调器生成的一次调和命令。含私有正文和业务身份，不得记录到日志或作为授权凭据。
public struct BoneAgentExecutionSessionReconciliation: Sendable {
    /// 宿主最后一次联合发布的 active 记录，不是根据恢复态反推的近似版本。
    public let publishedSession: BoneAgentExecutionSession
    /// 调和事务必须精确匹配的恢复锁，包含旧 revision 与当前控制代次。
    public let lockedSession: BoneAgentExecutionSession
    /// 复核通过后唯一允许写入的新会话。
    public let reactivatedSession: BoneAgentExecutionSession
    /// 原快照和步骤必须仍与已发布的业务结果对应。
    public let snapshot: BoneWorkflowAgentExecutionSnapshot
    public let checkpoint: BoneWorkflowAgentStepCheckpoint
    /// 宿主完整业务账本中的已确认结果，不能只提供触发锁定的那一笔。
    public let effects: [BoneEffectRecoverySnapshot]
    /// 本次审核依据的宿主业务版本，独立于历史快照的版本。
    public let businessRevision: UInt64

    /// 校验从发布到锁定的精确路径以及可由 SDK 判断的事实；证据来源和完整性由 Store 复核。
    init(published: BoneAgentExecutionSession, locked: BoneAgentExecutionSession,
         snapshot: BoneWorkflowAgentExecutionSnapshot, checkpoint: BoneWorkflowAgentStepCheckpoint,
         effects: [BoneEffectRecoverySnapshot], businessRevision: UInt64) throws {
        // 只接纳已发布轮次紧接一次审查锁定的情况，排除初始快照、等待、在途或中断轮次。
        let reference = snapshot.reference
        guard published.state == .active, published.leaseGeneration == reference.leaseGeneration,
              reference.schemaVersion == 1, reference.conversationRevision > 0,
              locked.state == .recoveryRequired, locked.attention == .recovery(reason: .effectReceiptUnknown),
              businessRevision > 0, !effects.isEmpty else {
            throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired
        }
        guard try published.acquiringLease().transitioned(to: .recoveryRequired, attention: locked.attention) == locked else {
            throw BoneAgentExecutionSessionCoordinatorError.identityMismatch
        }
        do {
            try BoneAgentExecutionSessionBindingValidator.validate(session: locked, checkpoint: checkpoint, snapshot: snapshot)
        } catch { throw BoneAgentExecutionSessionCoordinatorError.snapshotBindingMismatch }
        guard checkpoint.state == .running, checkpoint.terminalState == nil, !checkpoint.cancellationPersisted,
              checkpoint.pendingAuthorizationTicketID == nil, checkpoint.inferenceResponseCount > 0,
              checkpoint.toolResultCount >= 0 else { throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired }

        // 已发布之后才开始的操作不在该快照中，即使补录了回执也不能据此继续。
        let scope = BoneWorkflowEffectRecoveryScope(sessionID: locked.sessionID, runID: locked.runID,
                                                    stepID: reference.stepID, attemptID: reference.attemptID)
        let planner = BoneWorkflowRecoveryPlanner()
        // 每个 Effect 和调用身份只能出现一次，禁止用重复回执凑齐条数。
        var ids = Set<BoneEffectID>()
        var calls = Set<BoneToolCallID>()
        for effect in effects {
            let intent = effect.intent
            guard scope.matches(intent) else { throw BoneAgentExecutionSessionCoordinatorError.identityMismatch }
            guard ids.insert(intent.id).inserted, calls.insert(intent.toolCallID).inserted,
                  intent.leaseGeneration <= reference.leaseGeneration, !effect.cancellationPersisted,
                  planner.plan(effect) == .completed, let receipt = effect.receipt,
                  receipt.outcome == .succeeded || receipt.outcome == .reconciledSucceeded else {
                throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired
            }
        }
        self.publishedSession = published
        self.lockedSession = locked
        self.reactivatedSession = try locked.reactivatingAfterEffectReview()
        self.snapshot = snapshot
        self.checkpoint = checkpoint
        self.effects = effects
        self.businessRevision = businessRevision
    }
}

/// 可选的宿主调和能力。原 Store 不具备该能力时，恢复锁保持不变。
public protocol BoneAgentExecutionSessionReconciliationStore: BoneAgentExecutionSessionStore {
    /// 一个事务内复核授权、锁定版本与租约、原发布记录、Step、快照正文、业务版本及全部业务事实。
    /// 必须确认无遗漏、在途、取消或未知操作，旧执行者不能再写；同时消费审核依据并发布新会话。
    /// - Parameter command: 协调器核对过形状的请求，不是业务真实性证明。
    /// - Returns: 已原子提交的 `command.reactivatedSession`。
    /// - Throws: 仅确定未写入时可报告 Session 冲突或 `BoneAgentExecutionSessionCoordinatorError.recoveryRequired`；
    ///   提交结果不明时抛出其他错误，调用方必须独立重读。
    func commitReactivation(_ command: BoneAgentExecutionSessionReconciliation) async throws -> BoneAgentExecutionSession
}
