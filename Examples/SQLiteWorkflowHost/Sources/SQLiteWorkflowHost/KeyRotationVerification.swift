import BoneAgentKit
import BoneAgentTesting
import Foundation

extension Verification {
    /// 在真实的 running 提交与结果发布之间尝试换钥，无需依赖延时来制造竞争。
    private struct RotationProbe: BoneInferenceEngine {
        /// 只支持本验收的一次文本响应。
        let nonImageCapabilities: Set<BoneInferenceCapability> = [.text]
        let imageGenerator: (any BoneInferenceImageGenerating)? = nil
        /// 与执行方共享文件，但不共用连接。
        let observer: SQLiteSessionStore
        let proposed: SessionKey

        /// 忽略合成请求正文；只有在途保护确实生效时才返回模型结果。
        func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
            let current = try await observer.load(sessionID: proposed.sessionID)
            try check(current.state == .running, "rotation probe missing pending turn")
            do {
                try await observer.rotate(to: proposed)
                throw VerificationError.failed("rotated during inference")
            } catch SessionVault.Failure.busy {}
            return .finish(.init(text: "retained"))
        }
    }

    /// 核验中途回滚、两个不同新钥竞争、旧连接隔离及新钥重开后的业务连续性。
    static func verifyKeyRotation(in directory: URL) async throws {
        // 密钥由调用方在换钥前持有，提交是否成功以重开核对为准。
        let file = directory.appendingPathComponent("rotation.sqlite")
        let original = SessionKey(sessionID: sessionID)
        let candidate = SessionKey(sessionID: sessionID, storeID: original.storeID)
        let alternative = SessionKey(sessionID: sessionID, storeID: original.storeID)
        let first = try SQLiteSessionStore(file, key: original)
        let second = try SQLiteSessionStore(file, key: original)
        let (agent, coordinator) = try fixture(first, engine: RotationProbe(observer: second, proposed: candidate))
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let initial = try await coordinator.start(session: initialSession(id: conversation.id), conversation: conversation,
                                                  stepID: .init("step-1"), attemptID: .init("attempt-1"))
        _ = try await first.submit(originalID, sessionID: sessionID, input: "first", via: coordinator)
        let published = try await first.load(sessionID: sessionID)
        guard let start = initial.snapshotReference, let latest = published.snapshotReference else {
            throw VerificationError.failed("rotation references")
        }
        let before = try await first.load(reference: start)
        let after = try await first.load(reference: latest)
        // 同材料改名、重复标识和不同库均不是有效的下一把密钥。
        for invalid in [SessionKey(sessionID: sessionID, storeID: original.storeID, material: original.material),
                        SessionKey(sessionID: sessionID, storeID: original.storeID, id: original.id),
                        SessionKey(sessionID: sessionID)] {
            do {
                try await first.rotate(to: invalid)
                throw VerificationError.failed("invalid key change")
            } catch SessionVault.Failure.invalidKey {}
        }
        // turn 排在快照之后。故障发生时前面的密文应逐字节回滚，旧钥仍能读取它们。
        let raw = try SQLiteDatabase(file)
        let receipt = "turn:\(sessionID):\(originalID.uuidString)"
        let row = "snapshot:\(latest.referenceID)"
        guard let valid = try raw.read(SessionVault.Envelope.self, key: receipt),
              let prior = try raw.read(SessionVault.Envelope.self, key: row) else {
            throw VerificationError.failed("rotation records")
        }
        try raw.transaction { try raw.write(prior, key: receipt) }
        do {
            try await first.rotate(to: candidate)
            throw VerificationError.failed("rotation signed damaged receipt")
        } catch SessionVault.Failure.authentication {}
        try check(try raw.read(SessionVault.Envelope.self, key: row) == prior, "partial key rotation")
        try check(try await second.load(reference: latest) == after, "rotation lost original snapshot")
        try raw.transaction { try raw.write(valid, key: receipt) }
        // 每条连接固定在原密钥上。仅把明确的旧钥拒绝计为失败方。
        async let left = attemptRotation(first, to: candidate)
        async let right = attemptRotation(second, to: alternative)
        let winners = try await [left, right].compactMap { $0 }
        try check(winners.count == 1, "single rotation winner")
        let winner = winners[0]
        let engine = BoneScriptedInferenceEngine(script: [.finish(.init(text: "after"))])
        let (_, stale) = try fixture(first, engine: engine)
        do {
            _ = try await first.submit(UUID(), sessionID: sessionID, input: "blocked", via: stale)
            throw VerificationError.failed("retired connection scheduled input")
        } catch SessionVault.Failure.authentication {}
        do {
            _ = try await second.acquireLease(sessionID: sessionID, expectedRevision: published.revision)
            throw VerificationError.failed("retired connection acquired lease")
        } catch SessionVault.Failure.authentication {}
        do {
            _ = try SQLiteSessionStore(file, key: original)
            throw VerificationError.failed("retired key reopened")
        } catch SessionVault.Failure.authentication {}
        // 不再传旧钥，历史快照、业务版本、原请求去重和新轮历史必须全部保留。
        let reopened = try SQLiteSessionStore(file, key: winner)
        let (_, next) = try fixture(reopened, engine: engine)
        try check(try await reopened.load(sessionID: sessionID) == published, "rotation changed session")
        try check(try await reopened.load(reference: start) == before, "rotation lost history")
        try check(try await reopened.load(reference: latest) == after, "rotation changed latest")
        try check(try await reopened.submit(originalID, sessionID: sessionID, input: "first", via: next) == .alreadyCommitted,
                  "rotation lost request")
        try check(await engine.receivedRequests().isEmpty, "rotation repeated inference")
        _ = try await reopened.submit(UUID(), sessionID: sessionID, input: "second", via: next)
        let requests = await engine.receivedRequests()
        try check(requests.count == 1 && requests[0].messages.map { $0.assistantTurn?.text ?? $0.content } ==
                  ["first", "retained", "second"], "rotation lost conversation")
        // 所有行包含审核以外的本次发布记录和新一轮的回执，不应遗留任何旧代次。
        var cursor: String?
        while let name = try raw.nextKey(after: cursor) {
            try check(try raw.read(SessionVault.Envelope.self, key: name)?.keyID == winner.id, "mixed key identifiers")
            cursor = name
        }
    }

    /// 成功时返回呼叫方预先持有的新钥；活动密钥已改变则返回 nil。
    private static func attemptRotation(_ store: SQLiteSessionStore, to key: SessionKey) async throws -> SessionKey? {
        do {
            try await store.rotate(to: key)
            return key
        } catch SessionVault.Failure.authentication { return nil }
    }
}
