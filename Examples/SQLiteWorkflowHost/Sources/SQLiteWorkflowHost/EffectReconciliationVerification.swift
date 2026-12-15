import BoneAgentKit
import Foundation

extension EffectVerification {
    /// 子进程只标记开始就退出。没有记录或索引错指其他调用时，连摘要正确的回执也不能补录。
    static func verifyMissingEvidence(_ file: URL) async throws {
        // 以当前所有者的身份重开控制库；业务库起初为空。
        let store = try SQLiteEffectStore(file)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: store)
        let claimed = try BoneEffectReceipt(effectID: effectID, outcome: .reconciledSucceeded,
                                             resultDigest: resultDigest, leaseGeneration: 1)
        try await rejects(.missing) {
            try await store.recordRecoveredReceipt(claimed, expectedExecutionLeaseGeneration: 1,
                                                   currentLeaseGeneration: 1)
        }
        // 模拟查询服务返回同 Effect ID、同摘要、不同 Tool Call 的错绑记录。
        guard let intent = try await store.recoverySnapshot(effectID: effectID, currentLeaseGeneration: 1)?.intent else {
            throw Failure.missing
        }
        let foreign = try BoneEffectIntent(id: effectID, sessionID: intent.sessionID, runID: intent.runID,
            stepID: intent.stepID, attemptID: intent.attemptID, toolCallID: .init("unrelated-call"),
            recoveryStrategy: intent.recoveryStrategy, idempotencyKey: nil, argumentsDigest: intent.argumentsDigest,
            phase: .executionStarted, leaseGeneration: 1)
        try EffectBusinessLedger(file).increment(for: foreign)
        try await rejects(.conflict) {
            try await store.recordRecoveredReceipt(claimed, expectedExecutionLeaseGeneration: 1,
                                                   currentLeaseGeneration: 1)
        }
        let action = try await pipeline.commitRecoveredReceipt(effectID: effectID, currentLeaseGeneration: 1,
                                                               expectedScope: scope)
        try check(action == .reconcile, "effect: missing or unrelated evidence must not advance")
    }

    /// 用同一份已写业务、未写回执的崩溃现场，依次检查竞争接管、查询过期和最终补交。
    static func verifyTakeover(_ file: URL) async throws {
        // 独立连接共享持久时钟，不靠 sleep 或进程执行顺序猜测过期时间。
        let original = try SQLiteEffectStore(file)
        let left = try SQLiteEffectStore(file, owner: "left")
        let right = try SQLiteEffectStore(file, owner: "right")
        try await original.advanceClock(to: 9)
        try check(try await !left.takeOver(expected: 1), "effect: cannot acquire a live lease")
        try await original.advanceClock(to: 10)
        // 即使新所有者还没写入，已到期的租约也必须拒绝迟到回执。
        let late = try BoneEffectReceipt(effectID: effectID, outcome: .succeeded,
                                         resultDigest: resultDigest, leaseGeneration: 1)
        try await rejects(.staleLease) { try await original.recordReceipt(late) }
        async let first = left.takeOver(expected: 1)
        async let second = right.takeOver(expected: 1)
        let (wonLeft, wonRight) = try await (first, second)
        try check(wonLeft != wonRight, "effect: exactly one owner wins the expired lease")
        // 即使落败者知道正确代次也不能冒用租约。
        let winner = wonLeft ? left : right
        let loser = wonLeft ? right : left
        try await rejects(.staleLease) {
            _ = try await loser.recoverySnapshot(effectID: effectID, currentLeaseGeneration: 2)
        }
        let pending = try await BoneWorkflowToolExecutionPipeline(effectStore: winner).recoveryAction(
            effectID: effectID, currentLeaseGeneration: 2, expectedScope: scope)
        try check(pending == .reconcile, "effect: lease takeover cannot prove the outcome")
        // 对账查询已取得正确结果，但提交前租约又丢失；旧查询者必须停止。
        let receipt = try await winner.queryBusinessReceipt(currentLeaseGeneration: 2)
        try await winner.advanceClock(to: 20)
        let current = try SQLiteEffectStore(file, owner: "third")
        try check(try await current.takeOver(expected: 2), "effect: takeover during reconciliation")
        try await rejects(.staleLease) {
            try await winner.recordRecoveredReceipt(receipt, expectedExecutionLeaseGeneration: 1,
                                                    currentLeaseGeneration: 2)
        }
        try await current.verify(committed: false, hasReceipt: false, generation: 3)
        try await rejectRetries(BoneWorkflowToolExecutionPipeline(effectStore: current), generation: 3)
        try await verifyRecoveredReceipt(current, file: file)
    }

    /// 当前所有者重查证据；原始执行代次不随接管变化，回执落盘后只允许补交一次。
    private static func verifyRecoveredReceipt(_ current: SQLiteEffectStore, file: URL) async throws {
        // 与 SDK 正常回执分流，拒绝把第三代接管者伪装成首次执行者。
        let confirmed = try await current.queryBusinessReceipt(currentLeaseGeneration: 3)
        let forged = try BoneEffectReceipt(effectID: effectID, outcome: .succeeded,
                                            resultDigest: resultDigest, leaseGeneration: 3)
        try await rejects(.conflict) { try await current.recordReceipt(forged) }
        try await rejects(.conflict) {
            try await current.recordRecoveredReceipt(confirmed, expectedExecutionLeaseGeneration: 3,
                                                     currentLeaseGeneration: 3)
        }
        for _ in 0..<2 {
            try await current.recordRecoveredReceipt(confirmed, expectedExecutionLeaseGeneration: 1,
                                                     currentLeaseGeneration: 3)
        }
        try await current.verify(committed: false, generation: 3, outcome: .reconciledSucceeded)
        // 新连接只能依据已确认的回执补交；重复审查和迟到写入不能改变持久结果。
        let reopened = try SQLiteEffectStore(file, owner: "third")
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: reopened)
        for _ in 0..<2 {
            let result = try await pipeline.recoveryAction(effectID: effectID, currentLeaseGeneration: 3,
                                                           expectedScope: scope)
            try check(result == .completed, "effect: cross-generation receipt commit")
        }
        try await reopened.commitRecoveredReceipt(effectID: effectID, receiptLeaseGeneration: 1,
                                                  currentLeaseGeneration: 3)
        try await rejectRetries(pipeline, generation: 3)
        try await current.verify(committed: true, generation: 3, outcome: .reconciledSucceeded)
    }
}
