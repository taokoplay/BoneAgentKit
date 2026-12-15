import Foundation
import XCTest
@testable import BoneAgentKit

private enum EffectFault: Error { case injected }
private enum EffectMode: Sendable {
    case throwsAfterWrite, cancelAfterWrite, cancelThenReturn, rejectAuthorization, cancelBeforeExecution
    case rejectReceipt, rejectCommit, succeed, lostIntentAck, lostStartedAck
}

private actor EffectFixture: BoneWorkflowEffectStore {
    let mode: EffectMode
    var intents: [BoneEffectID: BoneEffectIntent] = [:]
    var receipt: BoneEffectReceipt?
    var committed = false
    var cancelled = false
    var writes = 0
    var events: [BoneAgentEvent] = []
    init(_ mode: EffectMode) { self.mode = mode }
    func observe(_ event: BoneAgentEvent) { events.append(event) }
    func execute() throws {
        writes += 1
        switch mode {
        case .throwsAfterWrite: throw EffectFault.injected
        case .cancelAfterWrite:
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        case .cancelThenReturn: withUnsafeCurrentTask { $0?.cancel() }
        default: break
        }
    }
    func consumeAuthorizationAndPersistIntent(_ validation: BoneAuthorizationValidation, intent: BoneEffectIntent) throws {
        if mode == .rejectAuthorization { throw BoneAuthorizationError.denied }
        guard intents[intent.id] == nil else { throw EffectFault.injected }
        intents[intent.id] = intent
        if mode == .lostIntentAck { throw EffectFault.injected }
        if mode == .cancelBeforeExecution { withUnsafeCurrentTask { $0?.cancel() } }
    }
    func persistCancellation(effectID: BoneEffectID, leaseGeneration: UInt64) { cancelled = true }
    func markExecutionStarted(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        guard let old = intents[effectID], old.id == effectID, old.phase == .intentPersisted else { throw EffectFault.injected }
        intents[effectID] = try .init(id: old.id, sessionID: old.sessionID, runID: old.runID, stepID: old.stepID, attemptID: old.attemptID,
                           toolCallID: old.toolCallID, recoveryStrategy: old.recoveryStrategy,
                           idempotencyKey: old.idempotencyKey, idempotencyKeyDigest: old.idempotencyKeyDigest,
                           argumentsDigest: old.argumentsDigest, phase: .executionStarted,
                           leaseGeneration: leaseGeneration)
        if mode == .lostStartedAck { throw EffectFault.injected }
    }
    func recordReceipt(_ receipt: BoneEffectReceipt) throws {
        if mode == .rejectReceipt { throw EffectFault.injected }
        guard intents[receipt.effectID]?.phase == .executionStarted else { throw EffectFault.injected }
        self.receipt = receipt
    }
    func commitReceipt(effectID: BoneEffectID, leaseGeneration: UInt64) throws {
        if mode == .rejectCommit { throw EffectFault.injected }
        guard receipt?.effectID == effectID else { throw EffectFault.injected }
        committed = true
    }
    func recoverySnapshot(effectID: BoneEffectID, currentLeaseGeneration: UInt64) -> BoneEffectRecoverySnapshot? {
        guard let intent = intents[effectID] else { return nil }
        return .init(intent: intent, receipt: receipt, stepCommitted: committed, cancellationPersisted: cancelled)
    }
    func persistOutcomeUnknown(effectID: BoneEffectID, currentLeaseGeneration: UInt64) {}
    func resumePreparedEffect(effectID: BoneEffectID, expectedExecutionLeaseGeneration: UInt64, currentLeaseGeneration: UInt64) throws { throw EffectFault.injected }
    func commitRecoveredReceipt(effectID: BoneEffectID, receiptLeaseGeneration: UInt64, currentLeaseGeneration: UInt64) throws { throw EffectFault.injected }
    func recordRecoveredReceipt(_ receipt: BoneEffectReceipt, expectedExecutionLeaseGeneration: UInt64, currentLeaseGeneration: UInt64) throws { throw EffectFault.injected }
    func observations() -> (Int, [BoneAgentEvent]) { (writes, events) }
}

private struct EffectWriteTool: BoneAgentTool {
    struct Payload: Codable, Sendable {}
    typealias Input = Payload
    typealias Output = Payload
    typealias Context = BoneAgentEmptyContext
    static let definition = BoneAgentToolDefinition(
        id: "effect-write", version: "1", title: "Write", summary: "In-memory write",
        wireName: "effect_write", schemaVersion: 1,
        inputSchema: .object(properties: [:], required: [], additionalProperties: false),
        impact: .init(dataAccess: .public, externalTransmission: .none, stateChange: .irreversible,
                      economic: .none, userVisible: .none, permissionChange: .none))
    let fixture: EffectFixture
    func execute(input: Input, context: Context) async throws -> Output {
        try await fixture.execute()
        return .init()
    }
}

private struct EffectReadTool: BoneAgentTool {
    typealias Input = EffectWriteTool.Payload
    typealias Output = EffectWriteTool.Payload
    typealias Context = BoneAgentEmptyContext
    static let definition = BoneAgentToolDefinition(
        id: "effect-read", version: "1", title: "Read", summary: "Failing local read",
        wireName: "effect_read", schemaVersion: 1,
        inputSchema: .object(properties: [:], required: [], additionalProperties: false), impact: .ordinaryPublicRead)
    func execute(input: Input, context: Context) async throws -> Output { throw EffectFault.injected }
}

private actor EffectEngine: BoneInferenceEngine {
    nonisolated let nonImageCapabilities: Set<BoneInferenceCapability> = [.text, .toolCalling]
    nonisolated let imageGenerator: (any BoneInferenceImageGenerating)? = nil
    let first: BoneInferenceResponse
    var count = 0
    init(legacy: Bool, readOnly: Bool) throws {
        let id = readOnly ? EffectReadTool.definition.id : EffectWriteTool.definition.id
        let a = BoneInferenceToolCall(id: "a", toolID: id, arguments: Data("{}".utf8), ordinal: 0)
        let b = BoneInferenceToolCall(id: "b", toolID: id, arguments: Data("{}".utf8), ordinal: 1)
        first = legacy ? .toolCall(a) : .assistantTurn(
            turn: try .init(content: [.toolCall(a), .toolCall(b)]), finishReason: .toolCalls,
            usage: nil, refusal: nil, providerContinuation: nil)
    }
    func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
        count += 1
        return count == 1 ? first : .finish(.init(text: "done"))
    }
    func calls() -> Int { count }
}

final class WorkflowEffectExecutionTests: XCTestCase {
    private static func makeContext(_ call: BoneInferenceToolCall, strategy: BoneEffectRecoveryStrategy = .reconcilable) throws -> BoneWorkflowToolExecutionContext {
        try .init(ticketID: .init("ticket"), runID: .init("run"), stepID: .init("step"), attemptID: .init("attempt"),
                  toolCallID: .init(call.id), effectID: .init(call.id), principal: "host", resourceScope: "fixture",
                  resourceRevision: 1, authorizationNonce: "nonce", nowUptime: 1, leaseGeneration: 1,
                  recoveryStrategy: strategy, idempotencyKey: nil)
    }
    private func run(_ mode: EffectMode, legacy: Bool = false, readOnly: Bool = false,
                     progressSink: BoneAgentProgressSink = .init(),
                     contextProvider: BoneWorkflowToolExecutionContextProvider? = nil) async throws -> (Error?, EffectFixture, EffectEngine) {
        let fixture = EffectFixture(mode)
        let engine = try EffectEngine(legacy: legacy, readOnly: readOnly)
        let agent = BoneAgent(inferenceEngine: engine,
            toolRegistry: try .init(tools: [BoneAnyAgentTool(EffectWriteTool(fixture: fixture)), BoneAnyAgentTool(EffectReadTool())]),
            toolContext: BoneAgentEmptyContext(),
            configuration: try .init(maximumSteps: 3, toolFailureStrategy: .collectAll,
                toolImpactPolicy: .init(maximumAllowed: EffectWriteTool.definition.impact!),
                toolExecutionPipeline: .init(effectStore: fixture),
                toolExecutionContextProvider: contextProvider ?? { call, _ in try Self.makeContext(call) }),
            eventSink: .init { await fixture.observe($0) }, progressSink: progressSink)
        let task = Task { () -> Error? in
            do { _ = try await agent.run(modelID: "fixture", messages: [.init(role: .user, content: "test")]); return nil }
            catch { return error }
        }
        return await (task.value, fixture, engine)
    }

    /// 宿主拒绝准备阶段时，collectAll 不能伪造普通工具失败并发起下一轮推理。
    func testCollectAllStopsWhenPreparationSinkFails() async throws {
        // 故障发生在预留工具预算和签发授权之前。
        let sink = BoneAgentProgressSink { progress in
            if case .toolExecutionPrepared = progress { throw EffectFault.injected }
        }
        let (error, fixture, engine) = try await run(.succeed, progressSink: sink)
        let calls = await engine.calls()
        let observed = await fixture.observations()
        XCTAssertEqual(error as? BoneAgentError, .toolExecutionFailed)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(observed.0, 0)
        XCTAssertFalse(observed.1.contains(.toolCallStarted))
    }

    /// 宿主的上下文错误即使与普通工具失败同名，也必须中止单次和批量调用。
    func testHostContextFailureCannotBeCollectedAsToolResult() async throws {
        for legacy in [false, true] {
            let (error, fixture, engine) = try await run(.succeed, legacy: legacy, contextProvider: { _, _ in
                throw BoneAgentError.toolExecutionFailed
            })
            let calls = await engine.calls()
            let observed = await fixture.observations()
            XCTAssertEqual(error as? BoneAgentError, .toolExecutionFailed)
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(observed.0, 0)
        }
    }

    func testWorkflowWrapperPreservesRecoveryAfterRealEffectPipelineFailure() async throws {
        for legacy in [false, true] {
            for mode in [EffectMode.throwsAfterWrite, .rejectReceipt, .rejectCommit, .lostIntentAck, .lostStartedAck] {
                let fixture = EffectFixture(mode)
                let engine = try EffectEngine(legacy: legacy, readOnly: false)
                let controller = try BoneWorkflowAgentStepController(
                    runID: .init("run"), stepID: .init("step"), attemptID: .init("attempt"),
                    persistence: .init { n, revision, generation in
                        .init(runID: n.runID, stepID: n.stepID, attemptID: n.attemptID, state: n.state,
                              inferenceResponseCount: n.inferenceResponseCount, toolResultCount: n.toolResultCount,
                              pendingAuthorizationTicketID: n.pendingAuthorizationTicketID,
                              cancellationPersisted: n.cancellationPersisted, terminalState: n.terminalState,
                              persistenceRevision: revision + 1, leaseGeneration: generation,
                              executionSnapshotReference: n.executionSnapshotReference)
                    })
                let agent = BoneAgent(inferenceEngine: engine,
                    toolRegistry: try .init(tools: [BoneAnyAgentTool(EffectWriteTool(fixture: fixture))]),
                    toolContext: BoneAgentEmptyContext(), configuration: try .init(maximumSteps: 3,
                        toolImpactPolicy: .init(maximumAllowed: EffectWriteTool.definition.impact!),
                        toolExecutionPipeline: .init(effectStore: fixture),
                        toolExecutionContextProvider: { call, _ in try Self.makeContext(call) }),
                    workflowController: controller)
                do {
                    _ = try await agent.runWorkflowStep(modelID: "model", messages: [], controller: controller)
                    XCTFail("Effect failure must require recovery")
                } catch {
                    XCTAssertEqual(error as? BoneAgentError, mode == .throwsAfterWrite ? .toolOutcomeUnknown : .toolRecoveryRequired)
                }
                let checkpoint = await controller.checkpoint
                XCTAssertEqual(checkpoint.state, .commitUncertain)
                XCTAssertNil(checkpoint.terminalState)
                let observations = await fixture.observations()
                XCTAssertEqual(observations.0, [EffectMode.lostIntentAck, .lostStartedAck].contains(mode) ? 0 : 1)
                let count = await engine.calls()
                XCTAssertEqual(count, 1)
            }
        }
    }

    func testUnknownWriteStopsBatchAndNextInference() async throws {
        let (error, fixture, engine) = try await run(.throwsAfterWrite)
        XCTAssertEqual(error as? BoneAgentError, .toolOutcomeUnknown)
        let count = await engine.calls()
        let observed = await fixture.observations()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(observed.0, 1)
        XCTAssertFalse(observed.1.contains(.runFinished(.succeeded)))
        let snapshot = await fixture.recoverySnapshot(effectID: try .init("a"), currentLeaseGeneration: 1)
        XCTAssertEqual(snapshot?.intent.phase, .executionStarted)
        XCTAssertNil(snapshot?.receipt)
        let action = try await BoneWorkflowToolExecutionPipeline(effectStore: fixture).recoveryAction(effectID: .init("a"), currentLeaseGeneration: 1)
        XCTAssertEqual(action, .reconcile)
    }

    func testLegacyUnknownWritePreservesRecoveryClassification() async throws {
        try await assertStopped(.throwsAfterWrite, expected: .toolOutcomeUnknown, legacy: true)
    }

    func testPostExecutionCancellationIsUnknownNotCancelled() async throws {
        for legacy in [false, true] {
            try await assertStopped(.cancelAfterWrite, expected: .toolOutcomeUnknown, legacy: legacy)
        }
    }

    func testReceiptRecordingFailureRequiresRecoveryWithNoReceipt() async throws {
        for legacy in [false, true] {
            try await assertStopped(.rejectReceipt, expected: .toolRecoveryRequired, legacy: legacy)
        }
    }

    func testReceiptCommitFailureRequiresCommitNotReexecution() async throws {
        for legacy in [false, true] {
            try await assertStopped(.rejectCommit, expected: .toolRecoveryRequired, legacy: legacy)
        }
    }

    private func assertStopped(_ mode: EffectMode, expected: BoneAgentError, legacy: Bool) async throws {
        let (error, fixture, engine) = try await run(mode, legacy: legacy)
        XCTAssertEqual(error as? BoneAgentError, expected)
        let count = await engine.calls()
        let observed = await fixture.observations()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(observed.0, 1)
        XCTAssertEqual(observed.1.last, .runFinished(.failed(expected)))
        let value = await fixture.recoverySnapshot(effectID: try .init("a"), currentLeaseGeneration: 1)
        let snapshot = try XCTUnwrap(value)
        XCTAssertEqual(snapshot.intent.phase, .executionStarted)
        XCTAssertFalse(snapshot.stepCommitted)
        if mode == .rejectCommit {
            XCTAssertNotNil(snapshot.receipt)
            XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(snapshot), .commitReceipt)
        } else {
            XCTAssertNil(snapshot.receipt)
            XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(snapshot), .reconcile)
        }
    }

    func testAuthorizationRejectionDoesNotExecuteOrCreateIntent() async throws {
        for legacy in [false, true] {
            let (error, fixture, engine) = try await run(.rejectAuthorization, legacy: legacy)
            XCTAssertEqual(error as? BoneAgentError, .toolExecutionFailed)
            let count = await engine.calls()
            let observed = await fixture.observations()
            let snapshot = await fixture.recoverySnapshot(effectID: try .init("a"), currentLeaseGeneration: 1)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(observed.0, 0)
            XCTAssertNil(snapshot)
        }
    }

    func testPreExecutionCancellationPersistsWithoutExecuting() async throws {
        for legacy in [false, true] {
            let (error, fixture, engine) = try await run(.cancelBeforeExecution, legacy: legacy)
            XCTAssertTrue(error is CancellationError)
            let count = await engine.calls()
            let observed = await fixture.observations()
            let value = await fixture.recoverySnapshot(effectID: try .init("a"), currentLeaseGeneration: 1)
            let snapshot = try XCTUnwrap(value)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(observed.0, 0)
            XCTAssertEqual(snapshot.intent.phase, .intentPersisted)
            XCTAssertTrue(snapshot.cancellationPersisted)
            XCTAssertNil(snapshot.receipt)
            XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(snapshot), .cancelWithoutExecution)
        }
    }

    func testCancellationWithReturnedOutputStillCommitsReceiptBeforeStopping() async throws {
        for legacy in [false, true] {
            let (error, fixture, engine) = try await run(.cancelThenReturn, legacy: legacy)
            XCTAssertTrue(error is CancellationError)
            let count = await engine.calls()
            let observed = await fixture.observations()
            let value = await fixture.recoverySnapshot(effectID: try .init("a"), currentLeaseGeneration: 1)
            let snapshot = try XCTUnwrap(value)
            XCTAssertEqual(count, 1)
            XCTAssertEqual(observed.0, 1)
            XCTAssertEqual(observed.1.last, .runFinished(.cancelled))
            XCTAssertNotNil(snapshot.receipt)
            XCTAssertTrue(snapshot.stepCommitted)
            XCTAssertEqual(BoneWorkflowRecoveryPlanner().plan(snapshot), .completed)
        }
    }

    func testNonReconcilableUnknownOutcomeRequiresHostDecisionWithoutNewIntent() async throws {
        let fixture = EffectFixture(.throwsAfterWrite)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: fixture)
        let call = BoneInferenceToolCall(id: "a", toolID: EffectWriteTool.definition.id, arguments: Data("{}".utf8))
        let context = try Self.makeContext(call, strategy: .nonRecoverableRequiresUserDecision)
        do {
            _ = try await pipeline.execute(arguments: call.arguments, definition: EffectWriteTool.definition, context: context) {
                try await fixture.execute()
                return Data("{}".utf8)
            }
            XCTFail("Unknown effect must throw")
        } catch let error as BoneWorkflowToolExecutionError {
            XCTAssertEqual(error, .outcomeUnknown)
        }
        let action = try await pipeline.recoveryAction(effectID: context.effectID, currentLeaseGeneration: 1)
        XCTAssertEqual(action, .recoveryRequired(.outcomeUnknown))
        let observed = await fixture.observations()
        XCTAssertEqual(observed.0, 1)
    }

    func testSessionExecutionScopeRejectsMismatchedContextFieldsBeforeIntent() async throws {
        let fixture = EffectFixture(.succeed)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: fixture)
        let call = BoneInferenceToolCall(id: "scoped", toolID: EffectWriteTool.definition.id, arguments: Data("{}".utf8))
        let scope = try BoneWorkflowExecutionScope(
            sessionID: "session-1",
            runID: .init("run-1"),
            stepID: .init("step-1"),
            attemptID: .init("attempt-1"),
            leaseGeneration: 2
        )
        let context = try BoneWorkflowToolExecutionContext(
            ticketID: .init("ticket"),
            runID: scope.runID,
            stepID: scope.stepID,
            attemptID: scope.attemptID,
            toolCallID: .init(call.id),
            effectID: .init(call.id),
            principal: "host",
            resourceScope: "fixture",
            resourceRevision: 1,
            authorizationNonce: "nonce",
            nowUptime: 1,
            leaseGeneration: scope.leaseGeneration,
            recoveryStrategy: .reconcilable,
            idempotencyKey: nil,
            executionScope: scope
        )

        let staleScope = try BoneWorkflowExecutionScope(
            sessionID: "session-1",
            runID: scope.runID,
            stepID: scope.stepID,
            attemptID: scope.attemptID,
            leaseGeneration: 1
        )
        do {
            _ = try await BoneWorkflowExecutionScopeContext.$current.withValue(staleScope) {
                try await pipeline.execute(
                    arguments: call.arguments,
                    definition: EffectWriteTool.definition,
                    context: context
                ) {
                    try await fixture.execute()
                    return Data("{}".utf8)
                }
            }
            XCTFail("a context with a stale lease must be rejected before Intent persistence")
        } catch let error as BoneWorkflowToolExecutionError {
            XCTAssertEqual(error, .identityMismatch)
        }

        let snapshot = await fixture.recoverySnapshot(effectID: context.effectID, currentLeaseGeneration: 1)
        XCTAssertNil(snapshot)
        let observations = await fixture.observations()
        XCTAssertEqual(observations.0, 0)
    }

    func testContextRejectsMismatchedExecutionScopeWithoutTaskLocal() throws {
        let scope = try BoneWorkflowExecutionScope(
            sessionID: "session-context",
            runID: .init("run-scope"),
            stepID: .init("step-scope"),
            attemptID: .init("attempt-scope"),
            leaseGeneration: 2
        )

        XCTAssertThrowsError(
            try BoneWorkflowToolExecutionContext(
                ticketID: .init("ticket-context"),
                runID: .init("run-context"),
                stepID: scope.stepID,
                attemptID: scope.attemptID,
                toolCallID: .init("call-context"),
                effectID: .init("effect-context"),
                principal: "host",
                resourceScope: "fixture",
                resourceRevision: 1,
                authorizationNonce: "nonce-context",
                nowUptime: 1,
                leaseGeneration: scope.leaseGeneration,
                recoveryStrategy: .reconcilable,
                idempotencyKey: nil,
                executionScope: scope
            )
        ) { error in
            XCTAssertEqual(error as? BoneWorkflowToolExecutionError, .identityMismatch)
        }
    }

    func testExecutionStartedPhasePreservesSessionID() async throws {
        let fixture = EffectFixture(.succeed)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: fixture)
        let call = BoneInferenceToolCall(id: "session-preserved", toolID: EffectWriteTool.definition.id, arguments: Data("{}".utf8))
        let scope = try BoneWorkflowExecutionScope(
            sessionID: "session-preserved",
            runID: .init("run-preserved"),
            stepID: .init("step-preserved"),
            attemptID: .init("attempt-preserved"),
            leaseGeneration: 1
        )
        let context = try BoneWorkflowToolExecutionContext(
            ticketID: .init("ticket-preserved"),
            runID: scope.runID,
            stepID: scope.stepID,
            attemptID: scope.attemptID,
            toolCallID: .init(call.id),
            effectID: .init(call.id),
            principal: "host",
            resourceScope: "fixture",
            resourceRevision: 1,
            authorizationNonce: "nonce-preserved",
            nowUptime: 1,
            leaseGeneration: 1,
            recoveryStrategy: .reconcilable,
            idempotencyKey: nil,
            executionScope: scope
        )

        _ = try await BoneWorkflowExecutionScopeContext.$current.withValue(scope) {
            try await pipeline.execute(
                arguments: call.arguments,
                definition: EffectWriteTool.definition,
                context: context
            ) {
                try await fixture.execute()
                return Data("{}".utf8)
            }
        }

        let storedSnapshot = await fixture.recoverySnapshot(
            effectID: context.effectID,
            currentLeaseGeneration: 1
        )
        let snapshot = try XCTUnwrap(storedSnapshot)
        XCTAssertEqual(snapshot.intent.sessionID, scope.sessionID)
        XCTAssertEqual(snapshot.intent.phase, .executionStarted)
    }

    func testLegacyEffectIntentWithoutSessionIDRemainsDecodable() throws {
        let current = try BoneEffectIntent(
            id: .init("effect-legacy"),
            sessionID: "session-current",
            runID: .init("run-legacy"),
            stepID: .init("step-legacy"),
            attemptID: .init("attempt-legacy"),
            toolCallID: .init("call-legacy"),
            recoveryStrategy: .reconcilable,
            idempotencyKey: nil,
            argumentsDigest: String(repeating: "a", count: 64),
            phase: .intentPersisted,
            leaseGeneration: 1
        )
        let encoded = try JSONEncoder().encode(current)
        var legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyObject.removeValue(forKey: "sessionID")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)

        let decoded = try JSONDecoder().decode(BoneEffectIntent.self, from: legacyData)

        XCTAssertNil(decoded.sessionID)
        XCTAssertEqual(decoded.runID, current.runID)
        XCTAssertEqual(decoded.argumentsDigest, current.argumentsDigest)
    }

    func testOrdinaryReadFailureStillCollectsAndContinuesInference() async throws {
        let (error, _, engine) = try await run(.succeed, readOnly: true)
        XCTAssertNil(error)
        let count = await engine.calls()
        XCTAssertEqual(count, 2)
    }
}
