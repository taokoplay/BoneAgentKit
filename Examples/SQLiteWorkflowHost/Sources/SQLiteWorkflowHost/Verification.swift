import BoneAgentKit
import BoneAgentTesting
import Foundation

/// 验收失败只报告固定检查点，避免把私有快照和路径写到 CI 日志。
enum VerificationError: Error { case failed(String) }

/// 条件不成立时终止验收；Release 优化下也保留检查。
func check(_ condition: Bool, _ label: String) throws {
    guard condition else { throw VerificationError.failed(label) }
}

/// 独立包只通过公开 API 创建和重开合成 Session。
@main enum Verification {
    /// 固定测试身份在每个独立临时库内复用。
    static let sessionID = "session-1"

    /// 创建不含凭据或正文的初始控制面，返回尚未取得租约的 Session。
    static func initialSession(id: UUID = UUID()) throws -> BoneAgentExecutionSession {
        try .init(sessionID: sessionID, runID: .init("run-1"), conversationID: id,
                  modelID: "model-1", bindingID: "binding-1", workflowIdentity: "offline",
                  workflowRevision: 1, configurationDigest: String(repeating: "a", count: 64),
                  toolCatalogDigest: String(repeating: "c", count: 64))
    }

    /// 验证两个独立连接观察到同一个已提交版本，同一 revision 只能接管一次。
    static func verifyLease(_ first: any BoneAgentExecutionSessionStore,
                            _ second: any BoneAgentExecutionSessionStore) async throws {
        // 先在两个实例上固定旧版本，禁止失败方重新加载后再试。
        let original = try await first.open(initialSession())
        try check(try await second.load(sessionID: sessionID) == original, "reopen")
        async let left = compete(first, at: original.revision)
        async let right = compete(second, at: original.revision)
        let winners = try await [left, right].compactMap { $0 }
        try check(winners == [try original.acquiringLease()], "single lease winner")
        try check(try await first.load(sessionID: sessionID) == winners[0], "winning lease persisted")

        // 分别隔离版本、代次和不可变身份，避免一个检查掩盖另一个检查。
        let winner = winners[0]
        let paused = try winner.transitioned(to: .paused)
        do {
            _ = try await second.commit(paused, expectedRevision: original.revision, leaseGeneration: winner.leaseGeneration)
            throw VerificationError.failed("accepted stale revision")
        } catch BoneAgentExecutionSessionError.revisionConflict {}
        do {
            _ = try await second.commit(paused, expectedRevision: winner.revision, leaseGeneration: original.leaseGeneration)
            throw VerificationError.failed("accepted stale lease")
        } catch BoneAgentExecutionSessionError.leaseConflict {}
        do {
            let foreign = try initialSession().acquiringLease().transitioned(to: .paused)
            _ = try await second.commit(foreign, expectedRevision: winner.revision, leaseGeneration: winner.leaseGeneration)
            throw VerificationError.failed("accepted different conversation")
        } catch BoneAgentExecutionSessionError.identityMismatch {}
        try check(try await second.load(sessionID: sessionID) == winner, "rejected CAS changed state")
        let terminal = try winner.transitioned(to: .completed)
        _ = try await first.commit(terminal, expectedRevision: winner.revision, leaseGeneration: winner.leaseGeneration)
        do {
            _ = try await second.acquireLease(sessionID: sessionID, expectedRevision: terminal.revision)
            throw VerificationError.failed("acquired terminal lease")
        } catch BoneAgentExecutionSessionError.terminalState {}
    }

    /// 用传入旧版本竞争，只有预期的 revision 冲突才记为落败。
    static func compete(_ store: any BoneAgentExecutionSessionStore, at revision: UInt64) async throws -> BoneAgentExecutionSession? {
        do { return try await store.acquireLease(sessionID: sessionID, expectedRevision: revision) }
        catch BoneAgentExecutionSessionError.revisionConflict { return nil }
    }

    /// 执行全部离线断言；失败时返回非零退出码。
    static func main() async {
        do {
            // 子进程只接收枚举与 UUID，不接收数据库路径或清理目录参数。
            let arguments = CommandLine.arguments
            if arguments.count > 1 {
                guard arguments.count == 4, arguments[1] == "--child", let point = ExitPoint(rawValue: arguments[2]),
                      let token = UUID(uuidString: arguments[3]) else { throw VerificationError.failed("arguments") }
                try await runChild(point, file: point.file(in: directory(for: token)))
                throw VerificationError.failed("child returned without injected exit")
            }
            // 仅删除本次进程成功创建的私有目录。
            let manager = FileManager.default
            let token = UUID()
            let directory = directory(for: token)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: directory) }
            try SQLiteIntegrityVerification.verify(in: directory)
            print("PASS: SQLite schema migration, rollback and row integrity")
            try await verifySessionProtection(in: directory)
            print("PASS: session protection")
            try await verifyKeyRotation(in: directory)
            print("PASS: key rotation")
            try await verifyReactivation(directory.appendingPathComponent("reactivation.sqlite"))
            print("PASS: reviewed publication reactivated once; replay skipped after reopen")
            let file = directory.appendingPathComponent("lease.sqlite")
            // 租约验收库独占随机密钥；两个连接共享同一身份与密钥材料。
            let key = SessionKey(sessionID: sessionID)
            try await verifyLease(SQLiteSessionStore(file, key: key), SQLiteSessionStore(file, key: key))
            print("PASS: independent connections and lease CAS")
            try launch(.effectStarted, token: token)
            try await EffectVerification.verifyMissingEvidence(ExitPoint.effectStarted.file(in: directory))
            print("PASS: missing or foreign business evidence blocks recovery")
            try launch(.effectWrite, token: token)
            try await EffectVerification.verifyUnknown(ExitPoint.effectWrite.file(in: directory))
            print("PASS: effect without receipt requires reconciliation")
            try await EffectVerification.verifyTakeover(ExitPoint.effectWrite.file(in: directory))
            print("PASS: expired owners fenced; reconciled the original write exactly once locally")
            try launch(.effectReceipt, token: token)
            try await EffectVerification.recover(ExitPoint.effectReceipt.file(in: directory))
            print("PASS: recovered effect receipt without repeating business write")
            for point in [ExitPoint.beforeCommit, .afterCommit, .duringRotation, .afterRotation] {
                // 每个退出点使用独立库密钥，父子进程与恢复连接共享该值。
                let restartKey = SessionKey(sessionID: sessionID)
                var keys = [restartKey]
                if point.keyCount == 2 { keys.append(SessionKey(sessionID: sessionID, storeID: restartKey.storeID)) }
                try launch(point, token: token, keys: keys)
                // 事务内退出只能用旧钥，事务后退出只能用新钥；拒绝另一把后再验证业务连续性。
                let active = point == .afterRotation ? 1 : 0
                let file = point.file(in: directory)
                if keys.count == 2 {
                    do {
                        _ = try SQLiteSessionStore(file, key: keys[1 - active])
                        throw VerificationError.failed("inactive key after exit")
                    } catch SessionVault.Failure.authentication {}
                }
                try await verifyRestart(point, file: file, key: keys[active])
                print("PASS: \(point.rawValue) restart")
            }
        } catch let VerificationError.failed(label) {
            print("FAIL: \(label)")
            exit(1)
        } catch let category as SessionVault.Failure {
            print("FAIL: session vault \(category)")
            exit(1)
        } catch {
            if let category = error as? BoneAgentExecutionSessionCoordinatorError {
                print("FAIL: coordinator \(category)")
                exit(1)
            }
            print("FAIL: \(type(of: error))")
            exit(1)
        }
    }
}
