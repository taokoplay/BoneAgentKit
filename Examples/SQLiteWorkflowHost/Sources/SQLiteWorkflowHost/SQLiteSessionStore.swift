import BoneAgentKit
import CryptoKit
import Darwin
import Foundation

/// 一个实例一条连接；CAS 完全依靠 SQLite 事务，不依赖多个调用者共用 actor。
actor SQLiteSessionStore: BoneAgentExecutionSessionReconciliationStore, BoneWorkflowAgentExecutionSnapshotStore {
    /// 本连接只允许在同步的存储操作内使用。
    private let db: SessionVault
    /// 本库允许的唯一会话由宿主指定，不能从磁盘记录反推。
    private let sessionID: String
    /// 仅在测试子进程内，注入非初始联合提交或密钥轮换的退出点。
    private let exitPoint: ExitPoint?

    /// 回执未确认时只能对账，不把在途输入解释为一次新的请求。
    enum Delivery { case completed, alreadyCommitted, pending }

    /// 请求 ID 由调用者保留；摘要仅用于拒绝同一 ID 携带不同输入。
    private struct Request: Sendable {
        let key: String
        let digest: Data

        /// 将请求身份沿当前协调器调用链传给 Store，避免 actor 重入时串用其他输入。
        @TaskLocal static var current: Request?
    }

    /// 进入 running 时登记代次和版本，联合提交时补齐终态引用。
    private struct Receipt: Codable {
        let digest: Data
        let runningRevision: UInt64
        let generation: UInt64
        var reference: BoneWorkflowAgentExecutionSnapshotReference?
    }

    /// 用给定的隔离测试文件打开新连接。
    init(_ file: URL, key: SessionKey, exitPoint: ExitPoint? = nil) throws {
        db = try SessionVault(file, key: key)
        sessionID = key.sessionID
        self.exitPoint = exitPoint
    }

    /// 用宿主提前准备的新钥离线轮换；成功后本连接退役，调用方用新钥重开。
    func rotate(to replacement: SessionKey) throws {
        try db.rotate(to: replacement, exitPoint: exitPoint)
    }

    /// 以宿主业务 ID 投递一次明确的输入；已登记的请求只返回持久事实，不复用文本判重。
    func submit(_ id: UUID, sessionID: String, input: String,
                via coordinator: BoneAgentExecutionSessionCoordinator) async throws -> Delivery {
        guard sessionID == self.sessionID else { throw BoneAgentExecutionSessionError.identityMismatch }
        let request = Request(key: "turn:\(sessionID):\(id.uuidString)", digest: Data(SHA256.hash(data: Data(input.utf8))))
        if let receipt = try db.read(Receipt.self, key: request.key) {
            guard receipt.digest == request.digest else { throw BoneAgentExecutionSessionError.identityReused }
            guard let reference = receipt.reference else { return .pending }
            // 历史请求即使不是最新一轮，也必须能定位到当时发布的快照。
            let session = try load(sessionID: sessionID)
            guard reference.runID == session.runID, receipt.generation == reference.leaseGeneration,
                  receipt.runningRevision < session.revision else { throw BoneAgentExecutionSessionError.identityMismatch }
            _ = try load(reference: reference)
            return .alreadyCommitted
        }
        _ = try await Request.$current.withValue(request) {
            try await coordinator.run(sessionID: sessionID, userMessage: input)
        }
        return .completed
    }

    /// 按完整引用校验快照，不能只凭随机 ID 获取另一轮的正文。
    func load(reference: BoneWorkflowAgentExecutionSnapshotReference) throws -> BoneWorkflowAgentExecutionSnapshot {
        try Task.checkCancellation()
        guard let snapshot = try db.read(BoneWorkflowAgentExecutionSnapshot.self, key: "snapshot:\(reference.referenceID)") else {
            throw BoneWorkflowAgentExecutionSnapshotError.missingSnapshot
        }
        guard snapshot.reference == reference else { throw BoneWorkflowAgentExecutionSnapshotError.invalidSnapshot }
        return snapshot
    }

    /// 本宿主不接受脱离 Session / Step 的单独快照写入。
    func commit(_ snapshot: BoneWorkflowAgentExecutionSnapshot,
                expectedReference: BoneWorkflowAgentExecutionSnapshotReference?,
                leaseGeneration: UInt64) throws -> BoneWorkflowAgentExecutionSnapshot {
        throw BoneAgentExecutionSessionError.persistenceCapabilityUnavailable
    }

    /// 初次登记只接受未绑定的新 Session，重复打开不得重置进度。
    func open(_ session: BoneAgentExecutionSession) throws -> BoneAgentExecutionSession {
        try session.validate()
        guard session.sessionID == sessionID else { throw BoneAgentExecutionSessionError.identityMismatch }
        return try db.transaction {
            let key = "session:\(session.sessionID)"
            if let existing = try db.read(BoneAgentExecutionSession.self, key: key) {
                guard existing == session else { throw BoneAgentExecutionSessionError.identityReused }
                return existing
            }
            guard session.revision == 1, session.leaseGeneration == 0, session.state == .active,
                  session.snapshotReference == nil else { throw BoneAgentExecutionSessionError.invalidInput }
            try db.write(session, key: key, insertOnly: true)
            return session
        }
    }

    /// 根据固定身份读取并校验当前控制面；缺失和损坏分别上报。
    func load(sessionID: String) throws -> BoneAgentExecutionSession {
        try Task.checkCancellation()
        guard sessionID == self.sessionID else { throw BoneAgentExecutionSessionError.identityMismatch }
        guard let session = try db.read(BoneAgentExecutionSession.self, key: "session:\(sessionID)") else {
            throw BoneAgentExecutionSessionError.missingSession
        }
        guard session.sessionID == sessionID else { throw BoneAgentExecutionSessionError.identityMismatch }
        return session
    }

    /// 取得新租约前在事务内复核调用方看到的旧版本，返回胜出的新版本。
    func acquireLease(sessionID: String, expectedRevision: UInt64) throws -> BoneAgentExecutionSession {
        try db.transaction {
            let current = try load(sessionID: sessionID)
            guard current.revision == expectedRevision else { throw BoneAgentExecutionSessionError.revisionConflict }
            // 预读和取得写锁之间，同一请求可能在另一个进程完成；此时连租约也不应变更。
            if let request = Request.current, try db.read(Receipt.self, key: request.key) != nil {
                throw BoneAgentExecutionSessionError.identityReused
            }
            let leased = try current.acquiringLease()
            try db.write(leased, key: "session:\(sessionID)")
            return leased
        }
    }

    /// 无快照命令也必须使用相同的版本、代次与身份校验。
    func commit(_ session: BoneAgentExecutionSession, expectedRevision: UInt64,
                leaseGeneration: UInt64) throws -> BoneAgentExecutionSession {
        try commit(session, snapshot: nil, expectedRevision: expectedRevision, leaseGeneration: leaseGeneration)
    }

    /// 对照数据库中的旧记录重建允许的迁移，不接受任意 Codable 记录覆盖已有事实。
    func commit(_ session: BoneAgentExecutionSession, snapshot: BoneWorkflowAgentExecutionSnapshot?,
                expectedRevision: UInt64, leaseGeneration: UInt64) throws -> BoneAgentExecutionSession {
        // 只对完成用户输入的联合提交注入故障，初始空快照正常持久化。
        let isTurn = snapshot != nil && session.snapshotReference?.conversationRevision != 0
        try db.transaction {
            let current = try load(sessionID: session.sessionID)
            guard current.revision == expectedRevision else { throw BoneAgentExecutionSessionError.revisionConflict }
            guard current.leaseGeneration == leaseGeneration, session.leaseGeneration == leaseGeneration else {
                throw BoneAgentExecutionSessionError.leaseConflict
            }
            if let snapshot {
                try validateJointCommit(current: current, next: session, reference: snapshot.reference)
                let step = try checkpoint(for: session, snapshot: snapshot)
                try db.write(snapshot, key: "snapshot:\(snapshot.reference.referenceID)", insertOnly: true)
                if isTurn {
                    guard let request = Request.current, var receipt = try db.read(Receipt.self, key: request.key),
                          receipt.digest == request.digest, receipt.reference == nil,
                          receipt.runningRevision == current.revision, receipt.generation == leaseGeneration else {
                        throw BoneAgentExecutionSessionError.identityMismatch
                    }
                    receipt.reference = snapshot.reference
                    try db.write(receipt, key: request.key)
                    // 独立合成业务：仅首轮归档一次，归档与请求完成、快照及步骤同生共灭。
                    if snapshot.reference.conversationRevision == 1 {
                        let archive = try Archive(session: session, step: step, requestKey: request.key,
                                                  digest: request.digest, snapshot: snapshot)
                        try db.write(archive, key: "archive:\(session.sessionID)", insertOnly: true)
                    }
                }
                if isTurn, exitPoint == .beforeCommit { Darwin._exit(ExitPoint.beforeCommit.code) }
                try db.write(step, key: "step:\(session.sessionID)")
            } else {
                let next = try current.transitioned(to: session.state, attention: session.attention)
                guard next.revision == session.revision else { throw BoneAgentExecutionSessionError.revisionConflict }
                guard next == session else { throw BoneAgentExecutionSessionError.identityMismatch }
                if session.state == .running {
                    guard let request = Request.current else { throw BoneAgentExecutionSessionError.invalidInput }
                    let pending = Receipt(digest: request.digest, runningRevision: session.revision, generation: leaseGeneration)
                    try db.write(pending, key: request.key, insertOnly: true)
                }
            }
            try db.write(session, key: "session:\(session.sessionID)")
        }
        if isTurn, exitPoint == .afterCommit { Darwin._exit(ExitPoint.afterCommit.code) }
        return session
    }

    /// 只允许首次绑定或正常结束一轮；静态身份必须与持久化记录一致。
    private func validateJointCommit(current: BoneAgentExecutionSession, next: BoneAgentExecutionSession,
                                     reference: BoneWorkflowAgentExecutionSnapshotReference) throws {
        try next.validate()
        guard next.snapshotReference == reference, reference.schemaVersion == 1,
              reference.leaseGeneration == current.leaseGeneration else { throw BoneAgentExecutionSessionError.leaseConflict }
        guard let old = current.snapshotReference else {
            guard current.state == .active, next == (try current.binding(snapshot: reference)),
                  reference.checkpointRevision == 1, reference.conversationRevision == 0 else {
                throw BoneAgentExecutionSessionError.identityMismatch
            }
            return
        }
        guard current.state == .running, next.state == .active else { throw BoneAgentExecutionSessionError.invalidTransition }
        guard current.revision < .max, next.revision == current.revision + 1,
              old.checkpointRevision < .max, reference.checkpointRevision == old.checkpointRevision + 1,
              old.conversationRevision < .max, reference.conversationRevision == old.conversationRevision + 1 else {
            throw BoneAgentExecutionSessionError.revisionConflict
        }
        guard reference.stepID == old.stepID, reference.attemptID == old.attemptID,
              current.runID == next.runID, current.conversationID == next.conversationID,
              current.modelID == next.modelID, current.bindingID == next.bindingID,
              current.workflowIdentity == next.workflowIdentity, current.workflowRevision == next.workflowRevision,
              current.configurationDigest == next.configurationDigest, current.toolCatalogDigest == next.toolCatalogDigest,
              current.promptProfileDigest == next.promptProfileDigest else { throw BoneAgentExecutionSessionError.identityMismatch }
    }

    /// 本脚本每轮恰有一次文本响应，无工具；只投影最后一个已发布的恢复边界。
    private func checkpoint(for session: BoneAgentExecutionSession, snapshot: BoneWorkflowAgentExecutionSnapshot) throws
        -> BoneWorkflowAgentStepCheckpoint {
        let reference = snapshot.reference
        guard let responses = Int(exactly: reference.conversationRevision) else {
            throw BoneAgentExecutionSessionError.counterOverflow
        }
        let step = BoneWorkflowAgentStepCheckpoint(
            runID: reference.runID, stepID: reference.stepID, attemptID: reference.attemptID,
            inferenceResponseCount: responses, persistenceRevision: reference.checkpointRevision,
            leaseGeneration: reference.leaseGeneration, executionSnapshotReference: reference)
        try BoneAgentExecutionSessionBindingValidator.validate(session: session, checkpoint: step, snapshot: snapshot)
        return step
    }
}

extension SQLiteSessionStore {
    /// 固定单笔本地归档，保存发布时的身份和摘要，不从恢复锁反推业务成功。
    struct Archive: Codable, Equatable, Sendable {
        /// 发布时的完整会话和步骤。
        let session: BoneAgentExecutionSession
        let step: BoneWorkflowAgentStepCheckpoint
        /// 原请求的持久键与唯一一次归档的业务事实。
        let requestKey: String
        let effect: BoneEffectRecoverySnapshot

        /// 将首轮请求摘要和快照内容摘要绑定到本地归档；不是模拟模型发出的工具调用。
        init(session: BoneAgentExecutionSession, step: BoneWorkflowAgentStepCheckpoint, requestKey: String,
             digest: Data, snapshot: BoneWorkflowAgentExecutionSnapshot) throws {
            self.session = session
            self.step = step
            self.requestKey = requestKey
            // 限定此独立临时库的唯一业务，摘要仅用于检查，不代替授权。
            let intent = try BoneEffectIntent(id: .init("archive-first-turn"), sessionID: session.sessionID,
                runID: session.runID, stepID: step.stepID, attemptID: step.attemptID, toolCallID: .init("archive-call"),
                recoveryStrategy: .reconcilable, idempotencyKey: nil,
                argumentsDigest: digest.map { String(format: "%02x", $0) }.joined(),
                phase: .executionStarted, leaseGeneration: session.leaseGeneration)
            let hash = SHA256.hash(data: snapshot.privateConversationState)
            let receipt = try BoneEffectReceipt(effectID: intent.id, outcome: .succeeded,
                resultDigest: hash.map { String(format: "%02x", $0) }.joined(), leaseGeneration: intent.leaseGeneration)
            effect = .init(intent: intent, receipt: receipt, stepCommitted: true, cancellationPersisted: false)
        }
    }

    /// 由宿主审核方另行保存，与原始发布和当次恢复锁严格绑定。
    struct Review: Codable {
        /// 审核依据、原业务归档及审批版本。
        let locked: BoneAgentExecutionSession
        let archive: Archive
        let revision: UInt64
    }

    /// 原子消费本地首轮归档的审核；只写入新控制面与消费记录，返回确认版本。
    func commitReactivation(_ command: BoneAgentExecutionSessionReconciliation) throws -> BoneAgentExecutionSession {
        try db.transaction {
            // 同一锁只允许一条连接获胜，未发布或发生过后续轮次的请求不能套用首轮审核。
            let id = command.lockedSession.sessionID
            guard try load(sessionID: id) == command.lockedSession else { throw BoneAgentExecutionSessionError.revisionConflict }
            guard let review = try db.read(Review.self, key: "review:\(id)") else {
                throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired
            }
            guard review.revision == command.businessRevision, review.locked == command.lockedSession else {
                throw BoneAgentExecutionSessionError.revisionConflict
            }
            // 本例每库只有一个文本 Session、一次首轮归档。核对全部请求而非只看成功标记。
            let reference = command.snapshot.reference
            guard reference.conversationRevision == 1, try db.turnCount() == 1,
                  let archive = try db.read(Archive.self, key: "archive:\(id)"), archive == review.archive,
                  archive.session == command.publishedSession, archive.step == command.checkpoint,
                  [archive.effect] == command.effects, archive.requestKey.hasPrefix("turn:\(id):"),
                  let receipt = try db.read(Receipt.self, key: archive.requestKey), receipt.reference == reference,
                  receipt.generation == reference.leaseGeneration, receipt.runningRevision < UInt64.max,
                  receipt.runningRevision + 1 == archive.session.revision,
                  try db.read(BoneWorkflowAgentStepCheckpoint.self, key: "step:\(id)") == command.checkpoint,
                  try load(reference: reference) == command.snapshot,
                  try Archive(session: archive.session, step: archive.step, requestKey: archive.requestKey,
                              digest: receipt.digest, snapshot: command.snapshot) == archive else {
                throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired
            }
            try db.write(command.reactivatedSession, key: "reactivated:\(id)", insertOnly: true)
            try db.write(command.reactivatedSession, key: "session:\(id)")
            return command.reactivatedSession
        }
    }
}
