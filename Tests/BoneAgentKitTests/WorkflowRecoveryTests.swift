import Foundation
import XCTest
import BoneAgentTesting
@testable import BoneAgentKit

private enum RecoveryFault: Error { case injected, invariant }
private enum RecoveryCut: Sendable, CaseIterable {
    case beforeIntent, afterIntent, afterExecutionStarted, afterExternalWrite, beforeReceipt, afterReceipt, afterCommit, none
}

/// Deliberately in-memory Host seam. Mutations validate identities and fencing, not a scripted event list.
/// A thrown post-mutation error simulates loss of acknowledgement; it is NOT a real process crash.
private actor RecoveryStore: BoneWorkflowEffectStore {
    let cut: RecoveryCut
    private var intent: BoneEffectIntent?
    private var receipt: BoneEffectReceipt?
    private var consumed = false
    private var cancelled = false
    private var committed = false
    private var checkpoint: BoneEffectReceipt?
    private var generation: UInt64 = 1
    private var unknown = false
    private var externalWrites = 0
    private var queries = 0
    private var events = 0
    private var grant: BoneAuthorizationGrant
    /// 故意注入越权或矛盾的 Host 返回值，验证 SDK 自身的恢复边界。
    private var snapshotOverride: BoneEffectRecoverySnapshot?
    /// 统计恢复写入调用；即使 Host 拒绝写入，也必须检测到 SDK 曾越过边界。
    private var recoveryMutations = 0

    /// 设置不经 Host 身份检查的快照；入参为测试事实，无返回值。
    func overrideSnapshot(_ snapshot: BoneEffectRecoverySnapshot) { snapshotOverride = snapshot }
    /// 返回恢复写入次数，供拒绝路径断言没有调用 Store 写入。
    func recoveryMutationCount() -> Int { recoveryMutations }

    init(cut: RecoveryCut, grant: BoneAuthorizationGrant) { self.cut = cut; self.grant = grant }
    func takeover() { generation += 1 }
    func facts() -> (writes: Int, queries: Int, events: Int, consumed: Bool, unknown: Bool, checkpoint: BoneEffectReceipt?) {
        (externalWrites, queries, events, consumed, unknown, checkpoint)
    }
    private func fence(_ lease: UInt64) throws { guard lease == generation else { throw RecoveryFault.invariant } }
    private func execution(_ id: BoneEffectID, _ lease: UInt64) throws -> BoneEffectIntent {
        guard let intent, intent.id == id, intent.leaseGeneration == lease else { throw RecoveryFault.invariant }
        return intent
    }
    private func copy(_ old: BoneEffectIntent, phase: BoneEffectPhase, lease: UInt64) throws -> BoneEffectIntent {
        try .init(id: old.id, sessionID: old.sessionID, runID: old.runID, stepID: old.stepID, attemptID: old.attemptID, toolCallID: old.toolCallID,
            recoveryStrategy: old.recoveryStrategy, idempotencyKey: old.idempotencyKey,
            idempotencyKeyDigest: old.idempotencyKeyDigest, argumentsDigest: old.argumentsDigest,
            phase: phase, leaseGeneration: lease)
    }
    func consumeAuthorizationAndPersistIntent(_ validation: BoneAuthorizationValidation, intent next: BoneEffectIntent) throws {
        try fence(next.leaseGeneration)
        guard !consumed, intent == nil, validation.ticketID == grant.ticketID,
              validation.canonicalCall == grant.canonicalCall, validation.runID == grant.runID,
              validation.stepID == grant.stepID, validation.attemptID == grant.attemptID,
              validation.toolCallID == grant.toolCallID, validation.principal == grant.principal,
              validation.resourceScope == grant.resourceScope, validation.resourceRevision == grant.resourceRevision,
              validation.impact == grant.impact, validation.nonce == grant.nonce,
              validation.nowUptime >= grant.grantedAtUptime, validation.nowUptime <= grant.expiresAtUptime,
              next.argumentsDigest == validation.canonicalCall.argumentsDigest else { throw BoneAuthorizationError.bindingMismatch }
        if cut == .beforeIntent { throw RecoveryFault.injected }
        consumed = true
        intent = next
        if cut == .afterIntent { throw RecoveryFault.injected }
    }
    func persistCancellation(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        try fence(leaseGeneration)
        let old = try execution(effectID, leaseGeneration)
        guard old.phase == .intentPersisted else { throw RecoveryFault.invariant }
        cancelled = true
    }
    func markExecutionStarted(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        try fence(leaseGeneration)
        let old = try execution(effectID, leaseGeneration)
        guard old.phase == .intentPersisted, !cancelled else { throw RecoveryFault.invariant }
        intent = try copy(old, phase: .executionStarted, lease: leaseGeneration)
        if cut == .afterExecutionStarted { throw RecoveryFault.injected }
    }
    func performExternalWrite() throws -> Data {
        guard intent?.phase == .executionStarted else { throw RecoveryFault.invariant }
        externalWrites += 1
        if cut == .afterExternalWrite { throw RecoveryFault.injected }
        return Data("result".utf8)
    }
    func recordReceipt(_ next: BoneEffectReceipt) throws {
        try fence(next.leaseGeneration)
        let old = try execution(next.effectID, next.leaseGeneration)
        guard old.phase == .executionStarted, receipt == nil else { throw RecoveryFault.invariant }
        if cut == .beforeReceipt { throw RecoveryFault.injected }
        receipt = next
        if cut == .afterReceipt { throw RecoveryFault.injected }
    }
    func commitReceipt(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        try fence(leaseGeneration)
        _ = try execution(effectID, leaseGeneration)
        guard let receipt, receipt.effectID == effectID, receipt.leaseGeneration == leaseGeneration else { throw RecoveryFault.invariant }
        checkpoint = receipt
        committed = true
        if cut == .afterCommit { throw RecoveryFault.injected }
    }
    func observe(effectID: BoneEffectID, outcome: BoneEffectOutcome) {
        XCTAssertTrue(committed)
        XCTAssertEqual(checkpoint?.effectID, effectID)
        XCTAssertEqual(checkpoint?.outcome, outcome)
        events += 1
    }
    func recoverySnapshot(effectID: BoneEffectID, currentLeaseGeneration: UInt64) throws -> BoneEffectRecoverySnapshot? {
        if let snapshotOverride { return snapshotOverride }
        try fence(currentLeaseGeneration)
        guard let intent else { return nil }
        guard intent.id == effectID else { throw RecoveryFault.invariant }
        return .init(intent: intent, receipt: receipt, stepCommitted: committed, cancellationPersisted: cancelled)
    }
    func persistOutcomeUnknown(effectID: BoneEffectID, currentLeaseGeneration: UInt64) throws {
        recoveryMutations += 1
        try fence(currentLeaseGeneration)
        guard intent?.id == effectID, intent?.phase == .executionStarted, receipt == nil else { throw RecoveryFault.invariant }
        unknown = true
    }
    func resumePreparedEffect(effectID: BoneEffectID, expectedExecutionLeaseGeneration: UInt64, currentLeaseGeneration: UInt64) throws {
        recoveryMutations += 1
        try fence(currentLeaseGeneration)
        let old = try execution(effectID, expectedExecutionLeaseGeneration)
        guard old.phase == .intentPersisted, receipt == nil, !cancelled else { throw RecoveryFault.invariant }
        intent = try copy(old, phase: old.phase, lease: currentLeaseGeneration)
    }
    func commitRecoveredReceipt(effectID: BoneEffectID, receiptLeaseGeneration: UInt64, currentLeaseGeneration: UInt64) throws {
        recoveryMutations += 1
        try fence(currentLeaseGeneration)
        _ = try execution(effectID, receiptLeaseGeneration)
        guard let receipt, receipt.effectID == effectID, receipt.leaseGeneration == receiptLeaseGeneration else { throw RecoveryFault.invariant }
        checkpoint = receipt
        committed = true
    }
    func queryExternalOutcome() throws -> BoneEffectReceipt {
        guard let intent, intent.phase == .executionStarted, externalWrites == 1 else { throw RecoveryFault.invariant }
        queries += 1
        return try .init(effectID: intent.id, outcome: .reconciledSucceeded, resultDigest: BoneSHA256.hexDigest(Data("result".utf8)), leaseGeneration: intent.leaseGeneration)
    }
    func recordRecoveredReceipt(_ next: BoneEffectReceipt, expectedExecutionLeaseGeneration: UInt64, currentLeaseGeneration: UInt64) throws {
        try fence(currentLeaseGeneration)
        _ = try execution(next.effectID, expectedExecutionLeaseGeneration)
        guard queries > 0, next.leaseGeneration == expectedExecutionLeaseGeneration, receipt == nil else { throw RecoveryFault.invariant }
        receipt = next
    }
}

final class WorkflowRecoveryTests: XCTestCase {
    /// 构造指定身份、代次和阶段的持久化事实；返回供恶意 Host 与 Planner 共用的快照。
    private static func recoverySnapshot(
        effectID: BoneEffectID? = nil,
        sessionID: String? = nil,
        runID: BoneRunID? = nil,
        stepID: BoneStepID? = nil,
        attemptID: BoneAttemptID? = nil,
        generation: UInt64 = 1,
        phase: BoneEffectPhase = .executionStarted,
        receipt: BoneEffectReceipt? = nil,
        committed: Bool = false
    ) throws -> BoneEffectRecoverySnapshot {
        // Intent 保留原有构造契约，零代次事实由恢复边界负责拒绝。
        let intent = try BoneEffectIntent(id: effectID ?? .init("effect"), sessionID: sessionID, runID: runID ?? .init("run"),
            stepID: stepID ?? .init("step"), attemptID: attemptID ?? .init("attempt"), toolCallID: .init("call"),
            recoveryStrategy: .nonRecoverableRequiresUserDecision, idempotencyKey: nil,
            argumentsDigest: String(repeating: "a", count: 64), phase: phase, leaseGeneration: generation)
        return .init(intent: intent, receipt: receipt, stepCommitted: committed, cancellationPersisted: false)
    }

    /// 调用指定恢复入口；布尔参数区分显式补交与恢复决策，返回实际恢复动作。
    private static func recover(
        _ store: RecoveryStore,
        commit: Bool,
        generation: UInt64 = 2,
        scope: BoneWorkflowEffectRecoveryScope? = nil
    ) async throws -> BoneWorkflowRecoveryAction {
        if commit {
            return try await pipeline(store).commitRecoveredReceipt(effectID: .init("effect"),
                currentLeaseGeneration: generation, expectedScope: scope)
        }
        return try await pipeline(store).recoveryAction(effectID: .init("effect"),
            currentLeaseGeneration: generation, expectedScope: scope)
    }

    /// 两个公开恢复入口均须拒绝错绑 Effect、缺失 Session 范围与各维度的范围错配。
    func testRecoveryEntrypointsRejectWrongIdentityBeforeAnyMutation() async throws {
        // 当前请求的完整恢复范围，分别与每一项错误事实对比。
        let scope = try BoneWorkflowEffectRecoveryScope(sessionID: "session", runID: .init("run"),
            stepID: .init("step"), attemptID: .init("attempt"))
        // 原 matches 将 nil Session 当通配，但不能用于恢复带 Session 的事实。
        let wildcardScope = try BoneWorkflowEffectRecoveryScope(runID: .init("run"),
            stepID: .init("step"), attemptID: .init("attempt"))
        // prepared、已执行和已提交窗口都不能绕过入口身份校验。
        for phase: BoneEffectPhase in [.intentPersisted, .executionStarted] {
            for committed in [false, true] {
                // 每个用例只破坏一项归属；nil 范围仅对无 Session 的旧事实合法。
                let cases: [(BoneEffectRecoverySnapshot, BoneWorkflowEffectRecoveryScope?)] = [
                    (try Self.recoverySnapshot(effectID: .init("other"), phase: phase, committed: committed), nil),
                    (try Self.recoverySnapshot(sessionID: "session", phase: phase, committed: committed), nil),
                    (try Self.recoverySnapshot(sessionID: "session", phase: phase, committed: committed), wildcardScope),
                    (try Self.recoverySnapshot(sessionID: "other", phase: phase, committed: committed), scope),
                    (try Self.recoverySnapshot(sessionID: "session", runID: .init("other"), phase: phase, committed: committed), scope),
                    (try Self.recoverySnapshot(sessionID: "session", stepID: .init("other"), phase: phase, committed: committed), scope),
                    (try Self.recoverySnapshot(sessionID: "session", attemptID: .init("other"), phase: phase, committed: committed), scope)
                ]
                for (snapshot, expectedScope) in cases {
                    for hasReceipt in [false, true] {
                        // 回执即使正确绑定返回的 Intent，仍不能替代请求身份与范围检查。
                        let receipt = try BoneEffectReceipt(effectID: snapshot.intent.id, outcome: .succeeded,
                            resultDigest: String(repeating: "a", count: 64), leaseGeneration: 1)
                        let suppliedSnapshot = BoneEffectRecoverySnapshot(intent: snapshot.intent,
                            receipt: hasReceipt ? receipt : nil, stepCommitted: committed, cancellationPersisted: false)
                        for commit in [false, true] {
                            // Store 故意跳过自身校验，确保失败来自 SDK。
                            let (store, _) = try Self.setup(.beforeIntent)
                            await store.overrideSnapshot(suppliedSnapshot)
                            do {
                                _ = try await Self.recover(store, commit: commit, scope: expectedScope)
                                XCTFail("Invalid recovery identity accepted")
                            } catch {
                                XCTAssertEqual(error as? BoneWorkflowToolExecutionError, .identityMismatch)
                            }
                            let mutations = await store.recoveryMutationCount()
                            XCTAssertEqual(mutations, 0)
                        }
                    }
                }
            }
        }
    }

    /// 零代次和未来代次不能接管 prepared、补交 Receipt 或冒充已完成。
    func testRecoveryEntrypointsRejectInvalidFactGenerations() async throws {
        for generation: UInt64 in [0, 3] {
            for phase: BoneEffectPhase in [.intentPersisted, .executionStarted] {
                for committed in [false, true] {
                    for commit in [false, true] {
                        // Receipt 使用同代次，排除回执错绑对围栏检查的干扰。
                        let receipt = try BoneEffectReceipt(effectID: .init("effect"), outcome: .succeeded,
                            resultDigest: String(repeating: "a", count: 64), leaseGeneration: generation)
                        let snapshot = try Self.recoverySnapshot(generation: generation, phase: phase,
                            receipt: phase == .executionStarted ? receipt : nil, committed: committed)
                        let (store, _) = try Self.setup(.beforeIntent)
                        await store.overrideSnapshot(snapshot)
                        do {
                            let action = try await Self.recover(store, commit: commit)
                            XCTAssertEqual(action, .recoveryRequired(.fencingConflict))
                        } catch {
                            XCTFail("Invalid fact generation reached Store mutation: \(error)")
                        }
                        let mutations = await store.recoveryMutationCount()
                        XCTAssertEqual(mutations, 0)
                    }
                }
            }
        }
    }

    /// 请求自身没有有效 lease 时，两个入口均按现有上下文错误拒绝。
    func testRecoveryEntrypointsRejectZeroCurrentGeneration() async throws {
        for commit in [false, true] {
            let (store, _) = try Self.setup(.beforeIntent)
            await store.overrideSnapshot(try Self.recoverySnapshot(committed: true))
            do {
                _ = try await Self.recover(store, commit: commit, generation: 0)
                XCTFail("Zero current lease accepted")
            } catch {
                XCTAssertEqual(error as? BoneWorkflowToolExecutionError, .invalidContext)
            }
            let mutations = await store.recoveryMutationCount()
            XCTAssertEqual(mutations, 0)
        }
    }

    /// 损坏的落盘摘要不能绕过公开构造器的校验，也不能破坏历史合法回执的读写。
    func testPersistedReceiptRejectsInvalidDigest() throws {
        // 只替换摘要字段，其他字段保持编码器产生的真实格式。
        let receipt = try BoneEffectReceipt(effectID: .init("effect"), outcome: .reconciledSucceeded,
            resultDigest: String(repeating: "a", count: 64), leaseGeneration: 1)
        let data = try JSONEncoder().encode(receipt)
        XCTAssertEqual(try JSONDecoder().decode(BoneEffectReceipt.self, from: data), receipt)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for digest in ["", String(repeating: "g", count: 64)] {
            fields["resultDigest"] = digest
            let broken = try JSONSerialization.data(withJSONObject: fields)
            XCTAssertThrowsError(try JSONDecoder().decode(BoneEffectReceipt.self, from: broken)) { error in
                XCTAssertEqual(error as? BoneEffectError, .invalidDigest)
            }
        }
    }

    /// 已提交标记不得盖过缺失或错绑回执，prepared 也不能拥有有效执行回执。
    func testPlannerRejectsContradictoryReceiptFacts() throws {
        for committed in [false, true] {
            for phase: BoneEffectPhase in [.intentPersisted, .executionStarted] {
                // 错绑身份和错绑代次保持现有独立错误分类。
                for wrongIdentity in [false, true] {
                    let receipt = try BoneEffectReceipt(effectID: .init(wrongIdentity ? "other" : "effect"),
                        outcome: .succeeded, resultDigest: String(repeating: "a", count: 64),
                        leaseGeneration: wrongIdentity ? 1 : 2)
                    let snapshot = try Self.recoverySnapshot(phase: phase, receipt: receipt, committed: committed)
                    XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(snapshot),
                        .recoveryRequired(wrongIdentity ? .receiptMismatch : .fencingConflict))
                }
            }
        }
        let receipt = try BoneEffectReceipt(effectID: .init("effect"), outcome: .succeeded,
            resultDigest: String(repeating: "a", count: 64), leaseGeneration: 1)
        for committed in [false, true] {
            let prepared = try Self.recoverySnapshot(phase: .intentPersisted, receipt: receipt, committed: committed)
            XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(prepared), .recoveryRequired(.receiptMismatch))
        }
        for phase: BoneEffectPhase in [.intentPersisted, .executionStarted] {
            let missing = try Self.recoverySnapshot(phase: phase, committed: true)
            XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(missing), .recoveryRequired(.receiptMismatch))
        }
    }

    /// 旧无 Session 事实在同代与接管代次下，两个入口仍可补交且不重复执行。
    func testLegacyUnscopedReceiptRecoveryRemainsValidForBothEntrypoints() async throws {
        // nil 范围和 nil Session 范围均保留旧 Workflow 的合法用法。
        let legacyScope = try BoneWorkflowEffectRecoveryScope(runID: .init("run"),
            stepID: .init("step"), attemptID: .init("attempt"))
        for generation: UInt64 in [1, 2] {
            for commit in [false, true] {
                for scope in [nil, legacyScope] {
                    let (store, context) = try Self.setup(.afterReceipt)
                    _ = await Self.execute(store, context)
                    if generation == 2 { await store.takeover() }
                    let action = try await Self.recover(store, commit: commit, generation: generation, scope: scope)
                    XCTAssertEqual(action, commit || generation == 2 ? .completed : .commitReceipt)
                    let facts = await store.facts()
                    XCTAssertEqual(facts.writes, 1)
                    XCTAssertEqual(facts.checkpoint != nil, commit || generation == 2)
                }
            }
        }
    }

    /// 精确匹配的 Session 事实可在两种代次和两个入口补交，完整回执仍可识别已完成。
    func testSessionScopedReceiptRecoveryRemainsValid() async throws {
        let scope = try BoneWorkflowEffectRecoveryScope(sessionID: "session", runID: .init("run"),
            stepID: .init("step"), attemptID: .init("attempt"))
        for generation: UInt64 in [1, 2] {
            for committed in [false, true] {
                for commit in [false, true] {
                    let (store, context) = try Self.setup(.afterReceipt)
                    _ = await Self.execute(store, context)
                    if generation == 2 { await store.takeover() }
                    let receipt = try BoneEffectReceipt(effectID: context.effectID, outcome: .succeeded,
                        resultDigest: String(repeating: "a", count: 64), leaseGeneration: 1)
                    await store.overrideSnapshot(try Self.recoverySnapshot(sessionID: "session",
                        receipt: receipt, committed: committed))
                    let action = try await Self.recover(store, commit: commit, generation: generation, scope: scope)
                    XCTAssertEqual(action, committed || commit || generation == 2 ? .completed : .commitReceipt)
                    let facts = await store.facts()
                    XCTAssertEqual(facts.writes, 1)
                    let mutations = await store.recoveryMutationCount()
                    XCTAssertEqual(mutations, !committed && (commit || generation == 2) ? 1 : 0)
                }
            }
        }
    }

    /// Planner 拒绝的矛盾事实经过任一入口都不得补交、接管或写入未知状态。
    func testRecoveryEntrypointsPreserveReceiptFailureClassifications() async throws {
        let validReceipt = try BoneEffectReceipt(effectID: .init("effect"), outcome: .succeeded,
            resultDigest: String(repeating: "a", count: 64), leaseGeneration: 1)
        let wrongReceipt = try BoneEffectReceipt(effectID: .init("other"), outcome: .succeeded,
            resultDigest: String(repeating: "a", count: 64), leaseGeneration: 1)
        let staleReceipt = try BoneEffectReceipt(effectID: .init("effect"), outcome: .succeeded,
            resultDigest: String(repeating: "a", count: 64), leaseGeneration: 2)
        // 已提交缺回执与 prepared 有回执都属于回执矛盾，不应降级到 outcomeUnknown。
        let cases: [(BoneEffectRecoverySnapshot, BoneWorkflowRecoveryReason)] = [
            (try Self.recoverySnapshot(committed: true), .receiptMismatch),
            (try Self.recoverySnapshot(receipt: wrongReceipt, committed: true), .receiptMismatch),
            (try Self.recoverySnapshot(receipt: staleReceipt, committed: true), .fencingConflict),
            (try Self.recoverySnapshot(phase: .intentPersisted, receipt: validReceipt), .receiptMismatch)
        ]
        for (snapshot, reason) in cases {
            for commit in [false, true] {
                let (store, _) = try Self.setup(.beforeIntent)
                await store.overrideSnapshot(snapshot)
                let action = try await Self.recover(store, commit: commit)
                XCTAssertEqual(action, .recoveryRequired(reason))
                let mutations = await store.recoveryMutationCount()
                XCTAssertEqual(mutations, 0)
            }
        }
    }

    private static let definition = BoneAgentToolDefinition(id: "write", version: "1", title: "Write", summary: "In-memory recovery contract", wireName: "write", schemaVersion: 1,
        inputSchema: .object(properties: [:], required: [], additionalProperties: false),
        impact: .init(dataAccess: .public, externalTransmission: .none, stateChange: .irreversible, economic: .none, userVisible: .none, permissionChange: .none))

    private static func setup(_ cut: RecoveryCut, strategy: BoneEffectRecoveryStrategy = .nonRecoverableRequiresUserDecision) throws -> (RecoveryStore, BoneWorkflowToolExecutionContext) {
        let context = try BoneWorkflowToolExecutionContext(ticketID: .init("ticket"), runID: .init("run"), stepID: .init("step"), attemptID: .init("attempt"), toolCallID: .init("call"), effectID: .init("effect"),
            principal: "host", resourceScope: "fixture", resourceRevision: 1, authorizationNonce: "nonce", nowUptime: 15, leaseGeneration: 1,
            recoveryStrategy: strategy, idempotencyKey: strategy == .idempotencyKeyRequired ? "stable-key" : nil)
        let grant = try BoneAuthorizationGrant(ticketID: context.ticketID, runID: context.runID, stepID: context.stepID, attemptID: context.attemptID, toolCallID: context.toolCallID,
            canonicalCall: .init(toolID: definition.id, toolVersion: definition.version, schemaVersion: 1, arguments: Data("{}".utf8)),
            principal: context.principal, resourceScope: context.resourceScope, resourceRevision: context.resourceRevision, impact: definition.impact!, grantedAtUptime: 10, expiresAtUptime: 20, nonce: context.authorizationNonce)
        return (RecoveryStore(cut: cut, grant: grant), context)
    }
    private static func pipeline(_ store: RecoveryStore) -> BoneWorkflowToolExecutionPipeline {
        .init(effectStore: store, commitObserver: .init { await store.observe(effectID: $0, outcome: $1) })
    }
    private static func execute(_ store: RecoveryStore, _ context: BoneWorkflowToolExecutionContext) async -> BoneWorkflowToolExecutionError? {
        do {
            _ = try await pipeline(store).execute(arguments: Data("{}".utf8), definition: definition, context: context) { try await store.performExternalWrite() }
            return nil
        } catch { return error as? BoneWorkflowToolExecutionError ?? .invalidContext }
    }

    func testExecutionCrashMatrixUsesPersistedFactsNotObserverEvents() async throws {
        for cut in RecoveryCut.allCases {
            let (store, context) = try Self.setup(cut)
            let error = await Self.execute(store, context)
            let expectedError: BoneWorkflowToolExecutionError?
            switch cut {
            case .beforeIntent, .afterIntent, .afterExecutionStarted: expectedError = .recoveryRequired
            case .afterExternalWrite: expectedError = .outcomeUnknown
            case .beforeReceipt, .afterReceipt, .afterCommit: expectedError = .recoveryRequired
            case .none: expectedError = nil
            }
            XCTAssertEqual(error, expectedError, "\(cut)")
            let snapshot = try await store.recoverySnapshot(effectID: context.effectID, currentLeaseGeneration: 1)
            let facts = await store.facts()
            XCTAssertEqual(facts.writes, [.beforeIntent, .afterIntent, .afterExecutionStarted].contains(cut) ? 0 : 1, "\(cut)")
            XCTAssertEqual(facts.consumed, cut != .beforeIntent)
            XCTAssertEqual(facts.events, cut == .none ? 1 : 0)
            XCTAssertEqual(facts.checkpoint != nil, cut == .afterCommit || cut == .none)
            if cut == .beforeIntent {
                XCTAssertNil(snapshot)
                continue
            }
            let saved = try XCTUnwrap(snapshot)
            XCTAssertEqual(saved.intent.id, context.effectID)
            XCTAssertEqual(saved.intent.phase, cut == .afterIntent ? .intentPersisted : .executionStarted)
            XCTAssertEqual(saved.receipt != nil, [.afterReceipt, .afterCommit, .none].contains(cut))
            let action = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 1)
            switch cut {
            case .afterIntent: XCTAssertEqual(action, .execute)
            case .afterReceipt: XCTAssertEqual(action, .commitReceipt)
            case .afterCommit, .none: XCTAssertEqual(action, .completed)
            default:
                XCTAssertEqual(action, .recoveryRequired(.outcomeUnknown))
                let recovered = await store.facts()
                XCTAssertTrue(recovered.unknown)
            }
            let after = await store.facts()
            XCTAssertEqual(after.writes, facts.writes, "Recovery must never blindly execute")
        }
    }

    func testCrashHarnessCommitWindowsRecoverWithoutReexecutionOrEventAssumption() async throws {
        _ = try await BoneCrashBoundaryHarness().run { boundary in
            let cut: RecoveryCut = boundary == .beforePersistenceCommit ? .afterReceipt : boundary == .afterPersistenceCommitBeforeEvent ? .afterCommit : .none
            let (store, context) = try Self.setup(cut)
            _ = await Self.execute(store, context)
            let before = await store.facts()
            XCTAssertEqual(before.checkpoint != nil, boundary != .beforePersistenceCommit)
            XCTAssertEqual(before.events, boundary == .afterEventBeforeNextWork ? 1 : 0)
            await store.takeover()
            // A new pipeline has no knowledge of observer delivery; only persisted facts matter.
            for _ in 0..<2 {
                let action = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 2)
                XCTAssertEqual(action, .completed)
            }
            let after = await store.facts()
            XCTAssertEqual(after.writes, 1)
            XCTAssertNotNil(after.checkpoint)
            XCTAssertEqual(after.events, before.events, "Recovery does not promise exactly-once event delivery")
            return "reloaded checkpoint and receipt"
        }
    }

    func testPreparedIntentTakeoverPreservesIdentityAndFencesOldWorker() async throws {
        let (store, context) = try Self.setup(.afterIntent)
        _ = await Self.execute(store, context)
        await store.takeover()
        let action = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 2)
        XCTAssertEqual(action, .execute)
        let value = try await store.recoverySnapshot(effectID: context.effectID, currentLeaseGeneration: 2)
        let saved = try XCTUnwrap(value)
        XCTAssertEqual(saved.intent.leaseGeneration, 2)
        XCTAssertEqual(saved.intent.id, context.effectID)
        XCTAssertEqual(saved.intent.attemptID, context.attemptID)
        do { try await store.markExecutionStarted(effectID: context.effectID, leaseGeneration: 1); XCTFail("Old execution allowed") }
        catch { XCTAssertTrue(error is RecoveryFault) }
        do { _ = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 1); XCTFail("Stale recovery allowed") }
        catch { XCTAssertEqual(error as? BoneWorkflowToolExecutionError, .effectStoreRejected) }
        let facts = await store.facts()
        XCTAssertEqual(facts.writes, 0)
        XCTAssertTrue(facts.consumed)
    }

    func testReconcileQueriesBeforeReceiptAndNeverRepeatsExternalWrite() async throws {
        for strategy: BoneEffectRecoveryStrategy in [.reconcilable, .compensatable] {
            let (store, context) = try Self.setup(.afterExternalWrite, strategy: strategy)
            _ = await Self.execute(store, context)
            await store.takeover()
            let action = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 2)
            XCTAssertEqual(action, strategy == .reconcilable ? .reconcile : .reconcileBeforeCompensation)
            let before = await store.facts()
            XCTAssertEqual(before.queries, 0, "SDK returns a decision; Host owns the query")
            XCTAssertNil(before.checkpoint)
            let receipt = try await store.queryExternalOutcome()
            try await store.recordRecoveredReceipt(receipt, expectedExecutionLeaseGeneration: 1, currentLeaseGeneration: 2)
            let completed = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 2)
            XCTAssertEqual(completed, .completed)
            let facts = await store.facts()
            XCTAssertEqual(facts.writes, 1)
            XCTAssertEqual(facts.queries, 1)
            XCTAssertEqual(facts.checkpoint?.outcome, .reconciledSucceeded)
            XCTAssertEqual(facts.checkpoint?.leaseGeneration, 1)
        }
    }

    func testCancelledPreparedIntentIsNotTakenOverOrExecuted() async throws {
        let (store, context) = try Self.setup(.afterIntent)
        _ = await Self.execute(store, context)
        try await store.persistCancellation(effectID: context.effectID, leaseGeneration: 1)
        await store.takeover()
        let action = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 2)
        XCTAssertEqual(action, .cancelWithoutExecution)
        let snapshot = try await store.recoverySnapshot(effectID: context.effectID, currentLeaseGeneration: 2)
        XCTAssertEqual(snapshot?.intent.leaseGeneration, 1)
        let facts = await store.facts()
        XCTAssertEqual(facts.writes, 0)
        XCTAssertNil(facts.checkpoint)
    }

    func testMismatchedReceiptCannotBecomeCommitDecision() async throws {
        let (store, context) = try Self.setup(.afterReceipt)
        _ = await Self.execute(store, context)
        let value = try await store.recoverySnapshot(effectID: context.effectID, currentLeaseGeneration: 1)
        let snapshot = try XCTUnwrap(value)
        for wrongIdentity in [false, true] {
            let receipt = try BoneEffectReceipt(effectID: wrongIdentity ? .init("other") : context.effectID,
                outcome: .succeeded, resultDigest: String(repeating: "a", count: 64), leaseGeneration: wrongIdentity ? 1 : 2)
            let action = BoneWorkflowRecoveryPlanner().plan(.init(intent: snapshot.intent, receipt: receipt, stepCommitted: false, cancellationPersisted: false))
            XCTAssertEqual(action, .recoveryRequired(wrongIdentity ? .receiptMismatch : .fencingConflict))
        }
    }

    func testIdempotencyDeclarationCannotProveOutcomeOrAuthorizeRetry() async throws {
        for strategy: BoneEffectRecoveryStrategy in [.naturallyIdempotent, .idempotencyKeyRequired, .nonRecoverableRequiresUserDecision] {
            let (store, context) = try Self.setup(.afterExternalWrite, strategy: strategy)
            _ = await Self.execute(store, context)
            await store.takeover()
            for _ in 0..<2 {
                let action = try await Self.pipeline(store).recoveryAction(effectID: context.effectID, currentLeaseGeneration: 2)
                XCTAssertEqual(action, .recoveryRequired(.outcomeUnknown))
            }
            let facts = await store.facts()
            XCTAssertTrue(facts.unknown)
            XCTAssertEqual(facts.writes, 1)
            XCTAssertEqual(facts.queries, 0)
            XCTAssertNil(facts.checkpoint)
        }
    }
}
