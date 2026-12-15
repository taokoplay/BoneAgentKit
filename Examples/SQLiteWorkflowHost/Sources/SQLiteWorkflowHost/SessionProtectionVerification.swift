import BoneAgentKit
import BoneAgentTesting
import CryptoKit
import Foundation

extension Verification {
    /// 用独立连接模拟有能力重算外层摘要的写入方，验证私有快照只能经认证后用于推理。
    static func verifySessionProtection(in directory: URL) async throws {
        // 每个合成库都有独立的信任域和密钥，不从数据库反推凭据。
        let file = directory.appendingPathComponent("protection.sqlite")
        let key = SessionKey(sessionID: sessionID)
        let store = try SQLiteSessionStore(file, key: key)
        let engine = BoneScriptedInferenceEngine(script: [.finish(.init(text: "private-answer"))])
        let (agent, coordinator) = try fixture(store, engine: engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let initial = try await coordinator.start(session: initialSession(id: conversation.id), conversation: conversation,
                                                  stepID: .init("step-1"), attemptID: .init("attempt-1"))
        _ = try await store.submit(originalID, sessionID: sessionID, input: "private-input", via: coordinator)
        let published = try await store.load(sessionID: sessionID)
        guard let reference = published.snapshotReference, let previous = initial.snapshotReference else {
            throw VerificationError.failed("protection references")
        }
        // 同名错钥、同钥错域、错会话或错标识均不得打开已存在的库。
        let invalidKeys = [SessionKey(sessionID: sessionID, storeID: key.storeID, id: key.id),
                           SessionKey(sessionID: sessionID, id: key.id, material: key.material),
                           SessionKey(sessionID: "other", storeID: key.storeID, id: key.id, material: key.material),
                           SessionKey(sessionID: sessionID, storeID: key.storeID, material: key.material)]
        for invalid in invalidKeys {
            do {
                _ = try SQLiteSessionStore(file, key: invalid)
                throw VerificationError.failed("foreign key opened vault")
            } catch SessionVault.Failure.authentication {}
        }
        // 先保留原始密文，确保每个损坏用例独立且没有改变历史。
        let raw = try SQLiteDatabase(file)
        let row = "snapshot:\(reference.referenceID)"
        let snapshot = try await store.load(reference: reference)
        guard let original = try raw.read(SessionVault.Envelope.self, key: row),
              let other = try raw.read(SessionVault.Envelope.self, key: "snapshot:\(previous.referenceID)") else {
            throw VerificationError.failed("missing protected row")
        }
        // 正常改写会重算 SQLite 摘要，失败必须来自内层认证，不能只靠外层 SHA-256。
        var modified = original
        modified.combined[12] ^= 1
        var badTag = original
        badTag.combined[badTag.combined.count - 1] ^= 1
        var unknown = original
        unknown.version += 1
        var wrongID = original
        wrongID.keyID = UUID()
        for replacement in [modified, badTag, unknown, wrongID, other] {
            try raw.transaction { try raw.write(replacement, key: row) }
            do {
                _ = try await store.submit(UUID(), sessionID: sessionID, input: "blocked", via: coordinator)
                throw VerificationError.failed("tampered snapshot accepted")
            } catch SessionVault.Failure.authentication {}
        }
        // 历史明文即使具备正确引用，也不允许自动降级或在换钥时补签。
        try raw.transaction { try raw.write(snapshot, key: row) }
        do {
            _ = try await store.load(reference: reference)
            throw VerificationError.failed("plaintext downgrade")
        } catch SessionVault.Failure.authentication {}
        try check(try raw.read(BoneWorkflowAgentExecutionSnapshot.self, key: row) == snapshot, "legacy row overwritten")
        try raw.transaction { try raw.write(original, key: row) }
        // 同一不透明 ID、其他字段不同，不能获得历史正文。
        let foreign = try BoneWorkflowAgentExecutionSnapshotReference(referenceID: reference.referenceID, schemaVersion: 1,
            runID: reference.runID, stepID: reference.stepID, attemptID: reference.attemptID,
            conversationRevision: reference.conversationRevision, contextRevision: reference.contextRevision,
            effectLedgerRevision: 9, checkpointRevision: reference.checkpointRevision, leaseGeneration: reference.leaseGeneration)
        do {
            _ = try await store.load(reference: foreign)
            throw VerificationError.failed("foreign metadata accepted")
        } catch BoneWorkflowAgentExecutionSnapshotError.invalidSnapshot {}
        try check(try await store.load(sessionID: sessionID) == published, "authentication failure acquired lease")
        try check(await engine.receivedRequests().count == 1, "authentication failure invoked model")
        try check(try await store.load(reference: reference) == snapshot, "restored original ciphertext")
        try verifySnapshotLimit(directory.appendingPathComponent("limit.sqlite"), reference: reference)
    }

    /// 在 16 MiB 单行限制内完整往返最大私有状态和可选上下文引用，重复封装不得复用 nonce。
    private static func verifySnapshotLimit(_ file: URL, reference: BoneWorkflowAgentExecutionSnapshotReference) throws {
        // 高比例斜杠会放大错误的嵌套 Base64 JSON 编码。
        let key = SessionKey(sessionID: sessionID)
        let vault = try SessionVault(file, key: key)
        let raw = try SQLiteDatabase(file)
        let row = "snapshot:\(reference.referenceID)"
        let data = Data(repeating: 0xff, count: BoneWorkflowAgentExecutionSnapshot.maximumPrivateConversationStateBytes)
        let snapshot = try BoneWorkflowAgentExecutionSnapshot(reference: reference, privateConversationState: data,
            contextHistoryReference: .init(opaqueID: "private-context", revision: .max, leaseGeneration: 1))
        try vault.transaction { try vault.write(snapshot, key: row) }
        guard let original = try raw.read(SessionVault.Envelope.self, key: row) else { throw VerificationError.failed("limit row") }
        try vault.transaction { try vault.write(snapshot, key: row) }
        guard let second = try raw.read(SessionVault.Envelope.self, key: row) else { throw VerificationError.failed("limit rewrite") }
        try check(original.combined.prefix(12) != second.combined.prefix(12), "repeated nonce")
        try check(try SessionVault(file, key: key).read(BoneWorkflowAgentExecutionSnapshot.self, key: row) == snapshot,
                  "maximum snapshot with context")
    }
}
