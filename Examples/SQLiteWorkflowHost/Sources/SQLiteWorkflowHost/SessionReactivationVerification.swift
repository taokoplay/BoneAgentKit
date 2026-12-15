import BoneAgentKit
import BoneAgentTesting
import Foundation

extension Verification {
    /// 合成宿主只允许首轮本地归档业务重新启用。两条控制连接竞争同一份审核，不重做归档或模型请求。
    static func verifyReactivation(_ file: URL) async throws {
        // 先发布一轮，归档记录与原请求、步骤和快照同时落库。
        // 此独立归档库的所有控制、检查和重开连接共享同一密钥。
        let key = SessionKey(sessionID: sessionID)
        let first = try SQLiteSessionStore(file, key: key)
        let engine = BoneScriptedInferenceEngine(script: [.finish(.init(text: "archived"))])
        let (agent, coordinator) = try fixture(first, engine: engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        _ = try await coordinator.start(session: initialSession(id: conversation.id), conversation: conversation,
                                        stepID: .init("step-1"), attemptID: .init("attempt-1"))
        _ = try await first.submit(originalID, sessionID: sessionID, input: "archive", via: coordinator)
        let published = try await coordinator.load(sessionID: sessionID)
        // 模拟事后复核触发的恢复锁。真实 recoverEffect 路由另有 SDK 测试覆盖。
        let lease = try await first.acquireLease(sessionID: sessionID, expectedRevision: published.revision)
        let locked = try lease.transitioned(to: .recoveryRequired, attention: .recovery(reason: .effectReceiptUnknown))
        _ = try await first.commit(locked, expectedRevision: lease.revision, leaseGeneration: lease.leaseGeneration)
        let inspection = try SessionVault(file, key: key)
        guard let archive = try inspection.read(SQLiteSessionStore.Archive.self, key: "archive:\(sessionID)"),
              archive.session == published else { throw VerificationError.failed("missing published archive") }
        // 即使已有数据库连接和公开引用，也不能直接解出私有会话。
        guard let reference = published.snapshotReference else { throw VerificationError.failed("missing archived reference") }
        let raw = try SQLiteDatabase(file)
        do {
            _ = try raw.read(BoneWorkflowAgentExecutionSnapshot.self, key: "snapshot:\(reference.referenceID)")
            throw VerificationError.failed("snapshot readable without host key")
        } catch is DecodingError {}
        // 尚未审核时，仅知道正确的历史回执和版本也不能改变锁定状态。
        do {
            _ = try await competeForReactivation(coordinator, archive: archive)
            throw VerificationError.failed("missing business review accepted")
        } catch BoneAgentExecutionSessionCoordinatorError.recoveryRequired {}
        // 审核来自宿主独立连接，记录所依据的准确锁定版本与业务事实。
        let review = SQLiteSessionStore.Review(locked: locked, archive: archive, revision: 2)
        try inspection.transaction { try inspection.write(review, key: "review:\(sessionID)", insertOnly: true) }
        do {
            _ = try await coordinator.reactivate(after: published, checkpoint: archive.step,
                                                 effects: [archive.effect], businessRevision: 1)
            throw VerificationError.failed("stale review accepted")
        } catch BoneAgentExecutionSessionCoordinatorError.revisionConflict {}
        try check(try await first.load(sessionID: sessionID) == locked, "review rejection changed state")
        // 两个连接各自加载、校验并尝试提交；无论调度顺序都只允许一个胜者。
        let second = try SQLiteSessionStore(file, key: key)
        let (_, other) = try fixture(second, engine: engine)
        async let left = competeForReactivation(coordinator, archive: archive)
        async let right = competeForReactivation(other, archive: archive)
        let winners = try await [left, right].compactMap { $0 }
        try check(winners.count == 1, "single reactivation winner")
        let active = winners[0]
        try check(active.state == .active && active.attention == nil && active.snapshotReference == published.snapshotReference
                  && active.revision == locked.revision + 1 && active.leaseGeneration == locked.leaseGeneration + 1,
                  "reactivation changed historical boundary")
        try check(try inspection.read(BoneAgentExecutionSession.self, key: "reactivated:\(sessionID)") == active,
                  "missing review consumption")
        try check(try inspection.snapshotCount() == 2, "reactivation created snapshot")
        try check(await engine.receivedRequests().count == 1, "reactivation invoked inference")
        // 从独立连接重读，重复调和和原请求重投都不允许产生新结果。
        let reopened = try SQLiteSessionStore(file, key: key)
        let nextEngine = BoneScriptedInferenceEngine(script: [.finish(.init(text: "next"))])
        let (_, next) = try fixture(reopened, engine: nextEngine)
        try check(try await next.load(sessionID: sessionID) == active, "reactivation not persisted")
        try check(try await competeForReactivation(next, archive: archive) == nil, "review consumed twice")
        try check(try await reopened.submit(originalID, sessionID: sessionID, input: "archive", via: next) == .alreadyCommitted,
                  "archive request replayed")
        try check(await nextEngine.receivedRequests().isEmpty, "replay consumed model")
        _ = try await reopened.submit(UUID(), sessionID: sessionID, input: "new", via: next)
        let requests = await nextEngine.receivedRequests()
        try check(requests.count == 1 && requests[0].messages.map { $0.assistantTurn?.text ?? $0.content } == ["archive", "archived", "new"],
                  "explicit turn lost history")
    }

    /// 按同一个审核版本竞争，只把明确的版本冲突视为落败，其他故障向外报告。
    private static func competeForReactivation(_ coordinator: BoneAgentExecutionSessionCoordinator,
                                               archive: SQLiteSessionStore.Archive) async throws -> BoneAgentExecutionSession? {
        do {
            return try await coordinator.reactivate(after: archive.session, checkpoint: archive.step,
                                                     effects: [archive.effect], businessRevision: 2)
        } catch BoneAgentExecutionSessionCoordinatorError.revisionConflict { return nil }
    }
}
