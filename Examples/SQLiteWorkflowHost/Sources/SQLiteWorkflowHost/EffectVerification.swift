import Foundation
import CryptoKit
import Darwin
import BoneAgentKit

/// 固定合成业务的跨进程验收；进程调度和退出码检查由外层 Host 负责。
enum EffectVerification {
    /// 仅供本切片使用的拒绝原因，避免未实现路径被误认为成功。
    enum Failure: Error, Equatable {
        case unsupported, missing, conflict, staleLease, invalidState, didNotCrash
    }

    /// 唯一工具定义；不可逆本地计数必须经过 SDK 高风险执行管线。
    fileprivate static let definition = BoneAgentToolDefinition(
        id: "sqlite-effect-counter", version: "1", title: "合成计数器", summary: "仅本地验收",
        wireName: "sqlite_effect_counter", schemaVersion: 1,
        inputSchema: .object(properties: [:], required: [], additionalProperties: false),
        impact: .init(dataAccess: .public, externalTransmission: .none, stateChange: .irreversible,
                      economic: .none, userVisible: .none, permissionChange: .none))
    /// 固定参数和固定输出，均不含真实业务资料。
    fileprivate static let payload = Data("{}".utf8)
    /// 固定输出摘要由系统 CryptoKit 计算，不访问 SDK 内部散列实现。
    static let resultDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    /// 固定合法字面量的夹具身份，重试必须复用；不接受外部输入。
    static let effectID = try! BoneEffectID("sqlite-effect")
    /// 固定合法字面量的恢复归属；强制初始化仅用于这些不可变测试常量。
    static let scope = try! BoneWorkflowEffectRecoveryScope(
        sessionID: "sqlite-effect-session", runID: .init("sqlite-effect-run"),
        stepID: .init("sqlite-effect-step"), attemptID: .init("sqlite-effect-attempt"))

    /// 用指定控制代次构造同一份合成授权，验证接管不会产生新的授权。
    fileprivate static func context(generation: UInt64 = 1) throws -> BoneWorkflowToolExecutionContext {
        try .init(ticketID: .init("sqlite-effect-ticket"), runID: scope.runID,
                  stepID: scope.stepID, attemptID: scope.attemptID,
                  toolCallID: .init("sqlite-effect-call"), effectID: effectID,
                  principal: "synthetic-host", resourceScope: "synthetic-counter", resourceRevision: 1,
                  authorizationNonce: "synthetic-nonce", nowUptime: 1, leaseGeneration: generation,
                  recoveryStrategy: .reconcilable, idempotencyKey: nil,
                  executionScope: .init(sessionID: scope.sessionID, runID: scope.runID,
                                        stepID: scope.stepID, attemptID: scope.attemptID, leaseGeneration: generation))
    }

    /// 子进程首次使用指定的合成授权，写入业务计数，在指定的提交边界退出。
    static func crash(_ file: URL, at point: ExitPoint) async throws {
        // actor 在自身初始化中创建连接，不跨隔离域传递非 Sendable 数据库。
        let store = try SQLiteEffectStore(file, exitPoint: point)
        try await store.prepare()
        // 只有真实公开管线能进入下面的业务闭包。
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: store)
        _ = try await pipeline.execute(arguments: payload, definition: definition, context: context()) {
            try await store.increment()
        }
        throw Failure.didNotCrash
    }

    /// 业务已发生但没有回执，重启后必须要求对账，不能推定成功或重新执行。
    static func verifyUnknown(_ file: URL) async throws {
        let store = try SQLiteEffectStore(file)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: store)
        let action = try await pipeline.recoveryAction(effectID: effectID, currentLeaseGeneration: 1, expectedScope: scope)
        try check(action == .reconcile, "effect: missing receipt must require reconciliation")
        let attempted = try await pipeline.commitRecoveredReceipt(
            effectID: effectID, currentLeaseGeneration: 1, expectedScope: scope)
        try check(attempted == .reconcile, "effect: missing receipt cannot be committed")
        // 只有确切的业务事实才能补录，调用者自行声明失败不能覆盖已发生的写入。
        let conflicting = try BoneEffectReceipt(effectID: effectID, outcome: .reconciledFailed,
                                                resultDigest: resultDigest, leaseGeneration: 1)
        try await rejects(.conflict) {
            try await store.recordRecoveredReceipt(conflicting, expectedExecutionLeaseGeneration: 1,
                                                   currentLeaseGeneration: 1)
        }
        try await rejectRetries(pipeline)
        try await store.verify(committed: false, hasReceipt: false)
    }

    /// 父进程入口：重读崩溃事实，只补 checkpoint，再验收重复和冲突均不重执行业务。
    static func recover(_ file: URL) async throws {
        // 每次入口均打开新连接，不依赖子进程内存。
        let store = try SQLiteEffectStore(file)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: store)
        try await store.verify(committed: false)
        // 同租约恢复必须先明确给出补提交动作，不能提前报告完成。
        let action = try await pipeline.recoveryAction(
            effectID: effectID, currentLeaseGeneration: 1, expectedScope: scope)
        try check(action == .commitReceipt, "effect: receipt 已落盘且 checkpoint 尚未提交")
        // 同一 receipt 的重复记录幂等，冲突 receipt 必须拒绝且保留旧事实。
        let receipt = try BoneEffectReceipt(effectID: effectID, outcome: .succeeded,
                                            resultDigest: resultDigest, leaseGeneration: 1)
        try await store.recordReceipt(receipt)
        let conflict = try BoneEffectReceipt(effectID: effectID, outcome: .failed,
                                             resultDigest: resultDigest, leaseGeneration: 1)
        try await rejects(.conflict) { try await store.recordReceipt(conflict) }
        try await rejects(.staleLease) {
            _ = try await store.recoverySnapshot(effectID: effectID, currentLeaseGeneration: 2)
        }
        try await rejects(.staleLease) {
            try await store.commitRecoveredReceipt(effectID: effectID, receiptLeaseGeneration: 1,
                                                   currentLeaseGeneration: 2)
        }
        try await rejects(.conflict) {
            try await store.commitRecoveredReceipt(effectID: effectID, receiptLeaseGeneration: 2,
                                                   currentLeaseGeneration: 1)
        }
        // 恢复归属不匹配时由 SDK 拒绝，不能先写 checkpoint。
        do {
            _ = try await pipeline.commitRecoveredReceipt(
                effectID: effectID, currentLeaseGeneration: 1,
                expectedScope: .init(sessionID: "wrong-session", runID: scope.runID,
                                     stepID: scope.stepID, attemptID: scope.attemptID))
            try check(false, "effect: 错误恢复作用域必须拒绝")
        } catch BoneWorkflowToolExecutionError.identityMismatch { }
        try await store.verify(committed: false)
        // SDK 再读持久事实并调用 Host 原子提交，不执行 operation。
        let committed = try await pipeline.commitRecoveredReceipt(
            effectID: effectID, currentLeaseGeneration: 1, expectedScope: scope)
        try check(committed == .completed, "effect: 恢复提交完成")
        let repeated = try await pipeline.commitRecoveredReceipt(
            effectID: effectID, currentLeaseGeneration: 1, expectedScope: scope)
        try check(repeated == .completed, "effect: 重复恢复保持 completed")
        // 直接重复 Host 提交也必须保持单一 checkpoint。
        try await store.commitRecoveredReceipt(effectID: effectID, receiptLeaseGeneration: 1, currentLeaseGeneration: 1)
        try await rejectRetries(pipeline)
        try await store.verify(committed: true)
        // 再用独立连接确认最终事实已经提交，而非只在当前 actor 中可见。
        let reopened = try SQLiteEffectStore(file)
        try await reopened.verify(committed: true)
        let completed = try await BoneWorkflowToolExecutionPipeline(effectStore: reopened).recoveryAction(
            effectID: effectID, currentLeaseGeneration: 1, expectedScope: scope)
        try check(completed == .completed, "effect: 重开连接仍然 completed")
    }

    /// 同 ID 同参数和同 ID 冲突参数都必须在业务闭包前停止。
    static func rejectRetries(_ pipeline: BoneWorkflowToolExecutionPipeline, generation: UInt64 = 1) async throws {
        for arguments in [payload, Data("{\"unexpected\":true}".utf8)] {
            do {
                _ = try await pipeline.execute(arguments: arguments, definition: definition,
                                               context: context(generation: generation)) {
                    // 即使业务库自身会拒绝重复写入，进入闭包也算验收失败。
                    throw VerificationError.failed("effect: duplicate operation entered")
                }
                throw VerificationError.failed("effect: retried an already consumed authorization")
            } catch BoneWorkflowToolExecutionError.authorizationRejected { }
        }
    }

    /// 执行预期拒绝操作；错误种类不符或意外成功均使验收失败。
    static func rejects(_ expected: Failure, operation: () async throws -> Void) async throws {
        do {
            try await operation()
            try check(false, "effect: 预期拒绝 \(expected)")
        } catch let error as Failure {
            try check(error == expected, "effect: expected \(expected), got \(error)")
        }
    }
}

/// 仅接受上述固定合成授权和单 Effect；不是可复用的生产 Store。
actor SQLiteEffectStore: BoneWorkflowEffectStore {
    /// 合成所有者与持久代次必须同时匹配；时钟到达截止刻度即失效。
    private struct Lease: Codable {
        let owner: String
        let generation: UInt64
        let expiresAt: UInt64
    }
    /// 仅用于可重复验收，不表示真实时间单位或生产续租策略。
    private static let duration: UInt64 = 10
    /// 单行控制事实；与独立业务 checkpoint 在同一事务内提交。
    private struct State: Codable {
        /// 固定授权是否已消费，随 Intent 原子持久化。
        var consumed = false
        /// SDK 请求写入的完整 Intent，含执行阶段和身份围栏。
        var intent: BoneEffectIntent?
        /// SDK 基于实际业务输出构造的执行 receipt。
        var receipt: BoneEffectReceipt?
        /// 与独立业务 checkpoint 同一事务更新的提交事实。
        var committed = false
    }
    /// 控制库连接只在此 actor 内使用。
    private let database: SQLiteDatabase
    /// 模拟外部业务系统，使用不同的文件与提交事务。
    private let business: EffectBusinessLedger
    /// 此连接代表的固定合成所有者；重开连接时可使用同一身份。
    private let owner: String
    /// 仅子进程指定的故障边界会在对应事务完成后生效。
    private let exitPoint: ExitPoint?

    /// 为指定临时数据库创建 actor 私有连接。
    init(_ file: URL, owner: String = "original", exitPoint: ExitPoint? = nil) throws {
        database = try SQLiteDatabase(file)
        business = try EffectBusinessLedger(file)
        self.owner = owner
        self.exitPoint = exitPoint
    }

    /// 首次创建固定授权槽与固定租约；重复初始化直接失败，避免复用旧库误成功。
    func prepare() throws {
        try database.transaction {
            try database.write(State(), key: "effect:state", insertOnly: true)
            try database.write(UInt64(0), key: "effect:clock", insertOnly: true)
            try database.write(Lease(owner: owner, generation: 1, expiresAt: Self.duration),
                               key: "effect:lease", insertOnly: true)
        }
    }

    /// 验收驱动器统一推进数据库内的逻辑时钟，所有旧连接下次读写都能看到过期。
    func advanceClock(to tick: UInt64) throws {
        try database.transaction {
            guard let now = try database.read(UInt64.self, key: "effect:clock"), tick > now else {
                throw EffectVerification.Failure.invalidState
            }
            try database.write(tick, key: "effect:clock")
        }
    }

    /// 在控制事务内读取所有者、代次和权威测试时钟；缺失时不回退到初始值。
    private func currentLease() throws -> (Lease, UInt64) {
        guard let lease = try database.read(Lease.self, key: "effect:lease"), lease.generation > 0,
              let now = try database.read(UInt64.self, key: "effect:clock") else {
            throw EffectVerification.Failure.missing
        }
        return (lease, now)
    }

    /// 旧代次匹配且已过期时才接管未完成对账，返回是否赢得竞争，不修改原 Intent。
    func takeOver(expected: UInt64) throws -> Bool {
        try database.transaction {
            // 先加写锁再验证时钟和代次，禁止两个实例同时成为接管者。
            let (old, now) = try currentLease()
            guard old.generation == expected, now >= old.expiresAt else { return false }
            guard expected < .max, now <= UInt64.max - Self.duration,
                  let record = try database.read(State.self, key: "effect:state"), record.consumed,
                  let intent = record.intent, intent.phase == .executionStarted,
                  intent.id == EffectVerification.effectID, EffectVerification.scope.matches(intent),
                  (1...expected).contains(intent.leaseGeneration), !record.committed else {
                throw EffectVerification.Failure.invalidState
            }
            let next = Lease(owner: owner, generation: expected + 1, expiresAt: now + Self.duration)
            try database.write(next, key: "effect:lease")
            return true
        }
    }

    /// 检查固定身份和磁盘租约，返回已存在的控制事实；不接受任意新 Effect。
    private func state(_ effectID: BoneEffectID, lease: UInt64) throws -> State {
        guard effectID == EffectVerification.effectID else { throw EffectVerification.Failure.unsupported }
        // 当前控制代次与原始执行代次分开，后者在对账时不能被重写。
        let (current, now) = try currentLease()
        guard current.owner == owner, current.generation == lease, now < current.expiresAt else {
            throw EffectVerification.Failure.staleLease
        }
        guard let state = try database.read(State.self, key: "effect:state") else {
            throw EffectVerification.Failure.missing
        }
        return state
    }

    /// 原子消费唯一合成授权并写入 Intent；逐项绑定公开 Validation 字段。
    func consumeAuthorizationAndPersistIntent(_ validation: BoneAuthorizationValidation, intent: BoneEffectIntent) throws {
        try database.transaction {
            // 先校验绑定再判重，使冲突参数不会被当作正常重复。
            let expected = try EffectVerification.context()
            let canonical = try BoneCanonicalToolCall(toolID: EffectVerification.definition.id,
                toolVersion: EffectVerification.definition.version, schemaVersion: 1, arguments: EffectVerification.payload)
            guard validation.ticketID == expected.ticketID, validation.runID == expected.runID,
                  validation.stepID == expected.stepID, validation.attemptID == expected.attemptID,
                  validation.toolCallID == expected.toolCallID, validation.canonicalCall == canonical,
                  validation.principal == expected.principal, validation.resourceScope == expected.resourceScope,
                  validation.resourceRevision == expected.resourceRevision,
                  validation.impact == EffectVerification.definition.impact,
                  validation.nonce == expected.authorizationNonce, validation.nowUptime == expected.nowUptime,
                  intent.id == expected.effectID, EffectVerification.scope.matches(intent),
                  intent.toolCallID == expected.toolCallID, intent.argumentsDigest == canonical.argumentsDigest,
                  intent.phase == .intentPersisted, intent.recoveryStrategy == .reconcilable,
                  intent.idempotencyKey == nil, intent.idempotencyKeyDigest == nil else {
                throw BoneAuthorizationError.bindingMismatch
            }
            var record = try state(intent.id, lease: intent.leaseGeneration)
            guard !record.consumed, record.intent == nil else { throw BoneAuthorizationError.alreadyConsumed }
            record.consumed = true
            record.intent = intent
            try database.write(record, key: "effect:state")
        }
    }

    /// 持久化 executionStarted；只有已消费授权且尚未开始的固定 Intent 能推进。
    func markExecutionStarted(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        try database.transaction {
            var record = try state(effectID, lease: leaseGeneration)
            guard record.consumed, let old = record.intent, old.phase == .intentPersisted,
                  record.receipt == nil, !record.committed else { throw EffectVerification.Failure.invalidState }
            record.intent = try .init(id: old.id, sessionID: old.sessionID, runID: old.runID,
                stepID: old.stepID, attemptID: old.attemptID, toolCallID: old.toolCallID,
                recoveryStrategy: old.recoveryStrategy, idempotencyKey: old.idempotencyKey,
                idempotencyKeyDigest: old.idempotencyKeyDigest, argumentsDigest: old.argumentsDigest,
                phase: .executionStarted, leaseGeneration: leaseGeneration)
            try database.write(record, key: "effect:state")
        }
        if exitPoint == .effectStarted { Darwin._exit(ExitPoint.effectStarted.code) }
    }

    /// 实际本地业务操作：每次调用都会增加持久计数，重执行不能被测试桩幂等逻辑隐藏。
    func increment() throws -> Data {
        // 不在控制库写锁内执行业务。原租约失效也不能推断这次写入是否已经发生。
        let intent = try database.transaction {
            let record = try state(EffectVerification.effectID, lease: 1)
            guard let intent = record.intent, intent.phase == .executionStarted else {
                throw EffectVerification.Failure.invalidState
            }
            return intent
        }
        try business.increment(for: intent)
        if exitPoint == .effectWrite { Darwin._exit(ExitPoint.effectWrite.code) }
        return EffectVerification.payload
    }

    /// 持久化 SDK 构造的 receipt；事务返回后直接退出，不运行 commitReceipt 或清理代码。
    func recordReceipt(_ receipt: BoneEffectReceipt) throws {
        try persist(receipt, outcome: .succeeded, execution: receipt.leaseGeneration, current: receipt.leaseGeneration)
        if exitPoint == .effectReceipt { Darwin._exit(ExitPoint.effectReceipt.code) }
    }

    /// 查询业务系统并返回原执行代次的候选回执；查不到或归属不符时保留待对账状态。
    func queryBusinessReceipt(currentLeaseGeneration: UInt64) throws -> BoneEffectReceipt {
        // 不能用查询时的所有权替代写入时的围栏，也不能持控制库写锁查询外部系统。
        guard let snapshot = try recoverySnapshot(effectID: EffectVerification.effectID,
                                                  currentLeaseGeneration: currentLeaseGeneration),
              BoneWorkflowRecoveryPlanner().plan(snapshot) == .reconcile else {
            throw EffectVerification.Failure.invalidState
        }
        let write = try business.uniqueWrite(for: snapshot.intent.id)
        guard write.intent == snapshot.intent, write.resultDigest == EffectVerification.resultDigest else {
            throw EffectVerification.Failure.conflict
        }
        return try BoneEffectReceipt(effectID: write.intent.id, outcome: .reconciledSucceeded,
                                     resultDigest: write.resultDigest, leaseGeneration: write.intent.leaseGeneration)
    }

    /// 当前所有者只能为已获独立确认的原执行补录回执，不接收调用者自行推断的成功或失败。
    func recordRecoveredReceipt(_ receipt: BoneEffectReceipt, expectedExecutionLeaseGeneration: UInt64,
                                currentLeaseGeneration: UInt64) throws {
        try persist(receipt, outcome: .reconciledSucceeded, execution: expectedExecutionLeaseGeneration,
                    current: currentLeaseGeneration)
    }

    /// 两个写入口共用同一校验。先独立复查业务记录，再在控制事务内复核完整身份与当前租约。
    private func persist(_ receipt: BoneEffectReceipt, outcome: BoneEffectOutcome,
                         execution: UInt64, current: UInt64) throws {
        // 协议只传回执，不传可信查询凭据；不能只比对调用者提供的摘要。
        let write = try business.uniqueWrite(for: receipt.effectID)
        try database.transaction {
            var record = try state(receipt.effectID, lease: current)
            guard record.consumed, record.intent == write.intent, EffectVerification.scope.matches(write.intent),
                  write.intent.phase == .executionStarted, write.intent.recoveryStrategy == .reconcilable,
                  write.intent.leaseGeneration == execution, execution > 0, execution <= current,
                  receipt.leaseGeneration == execution, receipt.outcome == outcome,
                  receipt.resultDigest == write.resultDigest, write.resultDigest == EffectVerification.resultDigest else {
                throw EffectVerification.Failure.conflict
            }
            if let old = record.receipt {
                guard old == receipt else { throw EffectVerification.Failure.conflict }
                return
            }
            guard !record.committed else { throw EffectVerification.Failure.invalidState }
            record.receipt = receipt
            try database.write(record, key: "effect:state")
        }
    }

    /// 正常路径也执行真实原子提交；崩溃子进程不应到达此入口。
    func commitReceipt(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        try commitRecoveredReceipt(effectID: effectID, receiptLeaseGeneration: leaseGeneration,
                                   currentLeaseGeneration: leaseGeneration)
    }

    /// 返回数据库中的一致快照；未知身份、缺失记录或旧租约均明确抛错。
    func recoverySnapshot(effectID: BoneEffectID, currentLeaseGeneration: UInt64) throws -> BoneEffectRecoverySnapshot? {
        try database.transaction {
            let record = try state(effectID, lease: currentLeaseGeneration)
            guard let intent = record.intent else { throw EffectVerification.Failure.missing }
            // 已提交标志不能代替实际的业务 checkpoint；不一致时不向 Planner 报告完成。
            let checkpoint = try database.read(BoneEffectReceipt.self, key: "effect:checkpoint")
            guard record.committed == (checkpoint != nil), !record.committed || checkpoint == record.receipt else {
                throw EffectVerification.Failure.invalidState
            }
            return .init(intent: intent, receipt: record.receipt,
                         stepCommitted: record.committed, cancellationPersisted: false)
        }
    }

    /// 同一事务提交 checkpoint 和 Effect committed；重复提交只验证已有事实。
    func commitRecoveredReceipt(effectID: BoneEffectID, receiptLeaseGeneration: UInt64,
                                currentLeaseGeneration: UInt64) throws {
        try database.transaction {
            var record = try state(effectID, lease: currentLeaseGeneration)
            guard record.consumed, let intent = record.intent, intent.phase == .executionStarted,
                  intent.id == effectID, EffectVerification.scope.matches(intent),
                  receiptLeaseGeneration > 0, receiptLeaseGeneration <= currentLeaseGeneration,
                  intent.leaseGeneration == receiptLeaseGeneration,
                  let receipt = record.receipt, receipt.effectID == effectID,
                  receipt.leaseGeneration == receiptLeaseGeneration,
                  receipt.outcome == .succeeded || receipt.outcome == .reconciledSucceeded,
                  receipt.resultDigest == EffectVerification.resultDigest else {
                throw EffectVerification.Failure.conflict
            }
            if record.committed {
                guard try database.read(BoneEffectReceipt.self, key: "effect:checkpoint") == receipt else {
                    throw EffectVerification.Failure.invalidState
                }
                return
            }
            try database.write(receipt, key: "effect:checkpoint", insertOnly: true)
            record.committed = true
            try database.write(record, key: "effect:state")
        }
    }

    /// 从磁盘验证授权、Intent、receipt、计数和 checkpoint 的联合事实。
    func verify(committed: Bool, hasReceipt: Bool = true, generation: UInt64 = 1,
                outcome: BoneEffectOutcome = .succeeded) throws {
        // 业务库与控制库分开读取；仅用于子进程已经退出、没有在途写入的验收时刻。
        let write = try business.uniqueWrite(for: EffectVerification.effectID)
        try database.transaction {
            let record = try state(EffectVerification.effectID, lease: generation)
            try check(record.consumed, "effect: 授权只消费一次且已持久化")
            try check(record.intent.map { EffectVerification.scope.matches($0) } == true,
                      "effect: Intent 绑定固定恢复作用域")
            try check(record.intent?.phase == .executionStarted, "effect: 已持久化执行边界")
            let expected = try BoneEffectReceipt(effectID: EffectVerification.effectID, outcome: outcome,
                                                 resultDigest: EffectVerification.resultDigest, leaseGeneration: 1)
            try check(record.receipt == (hasReceipt ? expected : nil), "effect: SDK receipt 与退出阶段一致")
            try check(write.intent == record.intent && write.count == 1 && write.resultDigest == expected.resultDigest,
                      "effect: 原始调用与唯一业务记录一致")
            try check(record.committed == committed, "effect: committed 状态符合阶段")
            let checkpoint = try database.read(BoneEffectReceipt.self, key: "effect:checkpoint")
            try check(checkpoint == (committed ? expected : nil), "effect: checkpoint 与 committed 一致")
        }
    }

    /// 本切片不覆盖取消；调用即明确失败，不伪造持久化成功。
    func persistCancellation(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        throw EffectVerification.Failure.unsupported
    }
    /// 本切片仅用可对账策略，不为其他策略伪造未知结果的持久化。
    func persistOutcomeUnknown(effectID: BoneEffectID, currentLeaseGeneration: UInt64) throws {
        throw EffectVerification.Failure.unsupported
    }
    /// 本切片不覆盖尚未开始执行的 prepared 接管；调用即明确失败。
    func resumePreparedEffect(effectID: BoneEffectID, expectedExecutionLeaseGeneration: UInt64,
                              currentLeaseGeneration: UInt64) throws {
        throw EffectVerification.Failure.unsupported
    }
}
