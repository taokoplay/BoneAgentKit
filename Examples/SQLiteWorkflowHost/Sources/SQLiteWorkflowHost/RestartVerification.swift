import BoneAgentKit
import BoneAgentTesting
import CryptoKit
import Foundation

/// 每个故障点独占数据库和退出码，启动失败或普通抛错不算注入成功。
enum ExitPoint: String {
    case beforeCommit, afterCommit, effectReceipt, effectWrite, effectStarted, duringRotation, afterRotation

    /// 父进程核对真实退出码，不解析子进程日志。
    var code: Int32 {
        switch self {
        case .beforeCommit: return 71
        case .afterCommit: return 72
        case .effectReceipt: return 73
        case .effectWrite: return 74
        case .effectStarted: return 75
        case .duringRotation: return 76
        case .afterRotation: return 77
        }
    }

    /// 仅 Session 场景注入密钥，轮换场景同时持有原钥与候选新钥。
    var keyCount: Int {
        switch self {
        case .beforeCommit, .afterCommit: return 1
        case .duringRotation, .afterRotation: return 2
        case .effectReceipt, .effectWrite, .effectStarted: return 0
        }
    }

    /// 在父进程创建的目录内派生固定文件名。
    func file(in directory: URL) -> URL { directory.appendingPathComponent(rawValue + ".sqlite") }
}

extension Verification {
    /// 父、子进程共享的业务请求 ID，与用户输入的字节内容无关。
    static let originalID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    /// 用随机标识定位本次运行的临时目录。
    static func directory(for token: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bone-host-\(token.uuidString)")
    }

    /// 运行当前可执行文件的单个子场景，进程真正退出后再打开数据库。
    static func launch(_ point: ExitPoint, token: UUID, keys: [SessionKey] = []) throws {
        try check(point.keyCount == keys.count, "child key scope")
        // 匿名管道只存在于 Session 场景，不将秘密写入参数、环境或磁盘。
        let pipe = keys.isEmpty ? nil : Pipe()
        defer {
            try? pipe?.fileHandleForReading.close()
            try? pipe?.fileHandleForWriting.close()
        }
        // 固定帧由两个 36 字节 UUID 和 32 字节随机材料组成。
        var payload = Data()
        for key in keys {
            try check(key.sessionID == sessionID && key.material.bitCount == 256, "child key identity")
            payload.append(contentsOf: key.storeID.uuidString.utf8)
            payload.append(contentsOf: key.id.uuidString.utf8)
            payload.append(key.material.withUnsafeBytes { Data($0) })
        }
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--child", point.rawValue, token.uuidString]
        if let pipe { child.standardInput = pipe }
        else { child.standardInput = FileHandle.nullDevice }
        try child.run()
        // 父进程关闭读端，写入固定长度的帧后关闭写端，供子进程确认 EOF。
        if let pipe {
            try pipe.fileHandleForReading.close()
            try pipe.fileHandleForWriting.write(contentsOf: payload)
            try pipe.fileHandleForWriting.close()
        }
        child.waitUntilExit()
        try check(child.terminationReason == .exit && child.terminationStatus == point.code, "exit: \(point.rawValue)")
    }

    /// 按退出点从匿名管道读取一到两帧，返回校验后的 256 位密钥。
    private static func readChildKeys(for point: ExitPoint) throws -> [SessionKey] {
        // 每帧依次为两个 36 字节 UUID 和 32 字节密钥。
        let frameSize = 104
        let expected = point.keyCount * frameSize
        // 多读一个字节用于拒绝超长帧，短读时继续累积直到 EOF 或达到上限。
        var payload = Data()
        defer { try? FileHandle.standardInput.close() }
        while payload.count <= expected {
            // 每次只请求剩余预算，避免无界读取恶意或错误的子进程输入。
            guard let chunk = try FileHandle.standardInput.read(upToCount: expected + 1 - payload.count), !chunk.isEmpty else { break }
            payload.append(chunk)
        }
        try check(payload.count == expected, "child key frame length")
        return try (0..<point.keyCount).map { index in
            // 按约定切分固定帧，标识错误时不能生成临时替代密钥。
            let frame = payload.dropFirst(index * frameSize).prefix(frameSize)
            guard let storeID = UUID(uuidString: String(decoding: frame.prefix(36), as: UTF8.self)),
                  let keyID = UUID(uuidString: String(decoding: frame.dropFirst(36).prefix(36), as: UTF8.self)) else {
                throw VerificationError.failed("child key frame")
            }
            return SessionKey(sessionID: sessionID, storeID: storeID, id: keyID,
                              material: SymmetricKey(data: frame.suffix(32)))
        }
    }

    /// 创建独立 Agent、配置和协调器；只注入一次离线文本响应。
    static func fixture(_ store: SQLiteSessionStore, engine: any BoneInferenceEngine) throws
        -> (BoneAgent, BoneAgentExecutionSessionCoordinator) {
        let agent = BoneAgent(inferenceEngine: engine, toolRegistry: try .init(tools: []),
                              toolContext: BoneAgentEmptyContext(),
                              configuration: try .init(maximumSteps: 2, inferenceCostEstimator: { _ in 0 },
                                                       logging: .init(minimumLevel: .error)))
        let initial = try initialSession()
        let binding = try BoneAgentExecutionSessionBinding(
            workflowIdentity: initial.workflowIdentity, workflowRevision: initial.workflowRevision,
            configurationDigest: initial.configurationDigest, toolCatalogDigest: initial.toolCatalogDigest)
        return (agent, BoneAgentExecutionSessionCoordinator(agent: agent, sessionStore: store,
                                                           snapshotStore: store, binding: binding))
    }

    /// 子进程先正常保存初始边界，再在首轮联合提交或随后换钥时触发故障。
    static func runChild(_ point: ExitPoint, file: URL) async throws {
        switch point {
        case .effectReceipt, .effectWrite, .effectStarted: return try await EffectVerification.crash(file, at: point)
        case .beforeCommit, .afterCommit, .duringRotation, .afterRotation: break
        }
        // Session 子进程仅通过匿名管道取得与父进程相同的密钥。
        let keys = try readChildKeys(for: point)
        let store = try SQLiteSessionStore(file, key: keys[0], exitPoint: point)
        let (agent, coordinator) = try fixture(store, engine: BoneScriptedInferenceEngine(script: [.finish(.init(text: "answer"))]))
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        _ = try await coordinator.start(session: initialSession(id: conversation.id), conversation: conversation,
                                        stepID: .init("step-1"), attemptID: .init("attempt-1"))
        _ = try await store.submit(originalID, sessionID: sessionID, input: "same input", via: coordinator)
        if keys.count == 2 { try await store.rotate(to: keys[1]) }
    }

    /// 重新打开后必须为完整旧边界或完整新边界，不允许未引用的快照残留。
    static func verifyRestart(_ point: ExitPoint, file: URL, key: SessionKey) async throws {
        let store = try SQLiteSessionStore(file, key: key)
        let session = try await store.load(sessionID: sessionID)
        let committed = point != .beforeCommit
        try check(session.state == (committed ? .active : .running), "restart state")
        try check(session.revision == (committed ? 6 : 5) && session.leaseGeneration == 2, "restart revision")
        guard let reference = session.snapshotReference else { throw VerificationError.failed("missing reference") }
        try check(reference.conversationRevision == (committed ? 1 : 0), "conversation revision")
        try check(reference.checkpointRevision == (committed ? 2 : 1), "checkpoint revision")
        let snapshot = try await store.load(reference: reference)
        let inspection = try SessionVault(file, key: key)
        guard let step = try inspection.read(BoneWorkflowAgentStepCheckpoint.self, key: "step:\(sessionID)") else {
            throw VerificationError.failed("step missing after restart")
        }
        try BoneAgentExecutionSessionBindingValidator.validate(session: session, checkpoint: step, snapshot: snapshot)
        try check(try inspection.snapshotCount() == (committed ? 2 : 1), "partial snapshot write")
        if point.keyCount == 2 {
            // 重开后检查两个历史快照与首轮归档，不能只凭活动标记判定换钥完整。
            let raw = try SQLiteDatabase(file)
            var cursor: String?
            while let row = try raw.nextKey(after: cursor) {
                if row.hasPrefix("snapshot:") {
                    guard let saved = try inspection.read(BoneWorkflowAgentExecutionSnapshot.self, key: row),
                          row == "snapshot:\(saved.reference.referenceID)" else { throw VerificationError.failed("rotation history") }
                }
                cursor = row
            }
            try check(try inspection.read(SQLiteSessionStore.Archive.self, key: "archive:\(sessionID)")?.session == session,
                      "rotation lost archive")
        }

        // 退出后的首个调度是原输入的再次投递，不应占用新租约或发起推理。
        let engine = BoneScriptedInferenceEngine(script: [.finish(.init(text: "next"))])
        let (_, coordinator) = try fixture(store, engine: engine)
        let replay = try await store.submit(originalID, sessionID: sessionID, input: "same input", via: coordinator)
        try check(replay == (committed ? .alreadyCommitted : .pending), "request receipt after exit")
        do {
            _ = try await store.submit(originalID, sessionID: sessionID, input: "changed", via: coordinator)
            throw VerificationError.failed("accepted conflicting request")
        } catch BoneAgentExecutionSessionError.identityReused {}
        if !committed {
            do {
                _ = try await store.submit(UUID(), sessionID: sessionID, input: "new input", via: coordinator)
                throw VerificationError.failed("continued interrupted turn")
            } catch BoneAgentExecutionSessionCoordinatorError.sessionNotRunnable {}
        }
        try check(await engine.receivedRequests().isEmpty, "duplicate inference after restart")
        try check(try await store.load(sessionID: sessionID) == session, "duplicate changed state")
        guard committed else { return }

        // 不同 ID 允许用户重复同一句话；恢复出的历史必须严格包含上一轮且只请求一次。
        let next = try await store.submit(UUID(), sessionID: sessionID, input: "same input", via: coordinator)
        let requests = await engine.receivedRequests()
        try check(next == .completed && requests.count == 1, "next turn inference count")
        let history = requests[0].messages
        try check(history.map(\.role) == [.user, .assistant, .user], "restored roles")
        try check(history.map { $0.assistantTurn?.text ?? $0.content } == ["same input", "answer", "same input"],
                  "restored conversation")
        let old = try await store.submit(originalID, sessionID: sessionID, input: "same input", via: coordinator)
        try check(old == .alreadyCommitted, "historical receipt lost")
        try check(await engine.receivedRequests().count == 1, "historical replay")
    }
}
