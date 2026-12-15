import Foundation
import XCTest
import BoneAgentTesting
@testable import BoneAgentKit

final class AgentExecutionSessionCoordinatorTests: XCTestCase {
    func testSuccessfulTurnCommitsSnapshotAndCanResumeWithNewAgentInstance() async throws {
        let firstEngine = BoneScriptedInferenceEngine(script: [])
        let secondEngine = BoneScriptedInferenceEngine(script: [.init(text: "first answer")])
        let thirdEngine = BoneScriptedInferenceEngine(script: [.init(text: "second answer")])
        let sessionStore = TestSessionStore()
        let snapshotStore = sessionStore
        let binding = try fixtureBinding()
        let firstAgent = try makeAgent(firstEngine)
        let initial = try await firstAgent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: initial, binding: binding)
        let firstCoordinator = BoneAgentExecutionSessionCoordinator(
            agent: firstAgent,
            sessionStore: sessionStore,
            snapshotStore: snapshotStore,
            binding: binding
        )
        let started = try await firstCoordinator.start(
            session: session,
            conversation: initial,
            stepID: .init("step-1"),
            attemptID: .init("attempt-1")
        )
        XCTAssertEqual(started.state, .active)
        XCTAssertEqual(started.leaseGeneration, 1)
        XCTAssertNotNil(started.snapshotReference)

        let secondCoordinator = BoneAgentExecutionSessionCoordinator(
            agent: try makeAgent(secondEngine),
            sessionStore: sessionStore,
            snapshotStore: snapshotStore,
            binding: binding
        )
        let firstResult = try await secondCoordinator.run(sessionID: session.sessionID, userMessage: "first question")
        XCTAssertEqual(firstResult.output, .text("first answer"))
        let afterFirst = try await secondCoordinator.load(sessionID: session.sessionID)
        XCTAssertEqual(afterFirst.state, .active)
        // 仅取得租约、进入 running、联合提交 active 和快照各推进一次版本。
        XCTAssertEqual(afterFirst.revision, started.revision + 3)
        XCTAssertEqual(afterFirst.leaseGeneration, 2)
        XCTAssertEqual(afterFirst.snapshotReference?.conversationRevision, 1)

        let thirdCoordinator = BoneAgentExecutionSessionCoordinator(
            agent: try makeAgent(thirdEngine),
            sessionStore: sessionStore,
            snapshotStore: snapshotStore,
            binding: binding
        )
        let secondResult = try await thirdCoordinator.run(sessionID: session.sessionID, userMessage: "second question")
        XCTAssertEqual(secondResult.output, .text("second answer"))
        let final = try await thirdCoordinator.load(sessionID: session.sessionID)
        XCTAssertEqual(final.state, .active)
        XCTAssertEqual(final.leaseGeneration, 3)
        XCTAssertEqual(final.snapshotReference?.conversationRevision, 2)
        let secondRequests = await secondEngine.receivedRequests()
        let thirdRequests = await thirdEngine.receivedRequests()
        XCTAssertEqual(secondRequests.count, 1)
        XCTAssertEqual(thirdRequests.count, 1)

        // 已提交的末轮快照应随业务完成保留，重复完成不能再写租约。
        let completed = try await thirdCoordinator.complete(sessionID: session.sessionID)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.snapshotReference, final.snapshotReference)
        do {
            _ = try await thirdCoordinator.complete(sessionID: session.sessionID)
            XCTFail("不允许对终态重复完成")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
        }
        let persisted = try await sessionStore.load(sessionID: session.sessionID)
        XCTAssertEqual(persisted, completed)
    }

    /// 验证暂停时拒绝调度，不消费模型请求或写入新租约，显式恢复后只调用一次。
    func testPausedTurnRequiresExplicitResume() async throws {
        // 仅提供一条回复，留给明确恢复后的请求。
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "resumed")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        let paused = try await coordinator.pause(sessionID: "session-1")
        do {
            _ = try await coordinator.run(sessionID: paused.sessionID, userMessage: "blocked")
            XCTFail("暂停后必须显式恢复")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
        }
        // 被拒绝的调用不得改动控制面或消耗预算。
        let unchanged = try await store.load(sessionID: paused.sessionID)
        let blockedRequests = await engine.receivedRequests()
        XCTAssertEqual(unchanged, paused)
        XCTAssertTrue(blockedRequests.isEmpty)

        _ = try await coordinator.resume(sessionID: paused.sessionID)
        let result = try await coordinator.run(sessionID: paused.sessionID, userMessage: "continue")
        let sent = await engine.receivedRequests()
        XCTAssertEqual(result.output, .text("resumed"))
        XCTAssertEqual(sent.count, 1)
    }

    /// 模拟联合写入已落盘但回执丢失，重新加载后必须能从新快照继续而不重放原轮。
    func testLostCommitReceiptRestoresActiveSessionFromDisk() async throws {
        #if os(macOS)
        // 子进程只负责写入并核对错误分类，退出后再由父进程恢复。
        let fileKey = "BONE_AGENT_SESSION_RECEIPT_TEST_FILE"
        if let path = ProcessInfo.processInfo.environment[fileKey] {
            try await persistTurnLosingReceipt(at: URL(fileURLWithPath: path))
            print("BONE_SESSION_RECEIPT_LOST")
            return
        }
        #endif
        // 仅向测试专用临时文件写入合成消息，退出本用例即清除。
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        #if os(macOS)
        // 只传递文件路径，不通过环境变量或命令行共享会话内容。
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        writer.arguments = ["xctest", "-XCTest", "AgentExecutionSessionCoordinatorTests/testLostCommitReceiptRestoresActiveSessionFromDisk",
                            Bundle(for: AgentExecutionSessionCoordinatorTests.self).bundleURL.path]
        writer.environment = ProcessInfo.processInfo.environment.merging([fileKey: url.path]) { _, path in path }
        // 先排空管道再等待退出，避免过多诊断信息阻塞写入进程。
        let output = Pipe()
        writer.standardOutput = output
        writer.standardError = output
        try writer.run()
        let report = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        writer.waitUntilExit()
        XCTAssertEqual(writer.terminationStatus, 0, report)
        XCTAssertTrue(report.contains("BONE_SESSION_RECEIPT_LOST"), report)
        #else
        try await persistTurnLosingReceipt(at: url)
        #endif

        // 用全新 Store、Agent 和协调器验证实际写入的联合记录，不复用内存对象。
        let restored = try TestSessionStore(restoringFrom: url)
        let saved = try await restored.load(sessionID: "session-1")
        XCTAssertEqual(saved.state, .active)
        XCTAssertEqual(saved.snapshotReference?.conversationRevision, 1)
        let nextEngine = BoneScriptedInferenceEngine(script: [.init(text: "next")])
        let next = try BoneAgentExecutionSessionCoordinator(
            agent: makeAgent(nextEngine), sessionStore: restored, snapshotStore: restored, binding: fixtureBinding()
        )
        _ = try await next.run(sessionID: saved.sessionID, userMessage: "second")
        let final = try await restored.load(sessionID: saved.sessionID)
        let nextRequests = await nextEngine.receivedRequests()
        XCTAssertEqual(final.snapshotReference?.conversationRevision, 2)
        XCTAssertEqual(nextRequests.count, 1)
        let history = try XCTUnwrap(nextRequests.first?.messages)
        XCTAssertEqual(history.map(\.role), [.user, .assistant, .user])
        XCTAssertEqual(history.map { $0.assistantTurn?.text ?? $0.content }, ["first", "saved", "second"])
    }

    /// 将第一轮联合记录写到指定测试文件，确认回执丢失不会自动重发模型请求。
    private func persistTurnLosingReceipt(at url: URL) async throws {
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "saved"), .init(text: "must not replay")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        await store.loseNextReceipt(afterWritingTo: url)
        do {
            _ = try await coordinator.run(sessionID: "session-1", userMessage: "first")
            XCTFail("丢失回执不能向调用方报告成功")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .persistenceOutcomeUnknown)
        }
        // 存储已可读到新快照，但旧协调器尚未收到确认，不能凭 active 接受重发。
        let published = try await coordinator.load(sessionID: "session-1")
        XCTAssertEqual(published.state, .active)
        XCTAssertEqual(published.snapshotReference?.conversationRevision, 1)
        do {
            _ = try await coordinator.run(sessionID: published.sessionID, userMessage: "first")
            XCTFail("结果未确认时旧协调器不能重放原轮")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
        }
        let unchanged = try await store.load(sessionID: published.sessionID)
        XCTAssertEqual(unchanged, published)
        let sent = await engine.receivedRequests()
        XCTAssertEqual(sent.count, 1)
    }

    /// 旧版曾先写入 running 与完整新快照，再单独写 active。中断时只能读取事实，不能自动续跑。
    func testLegacyRunningSessionWithNewSnapshotRemainsAvailableForReconciliation() async throws {
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "saved")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        await store.persistLegacyRunningSnapshot()
        do {
            _ = try await coordinator.run(sessionID: "session-1", userMessage: "first")
            XCTFail("模拟旧版在写 active 前中断")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .persistenceOutcomeUnknown)
        }
        // 新实例没有旧进程的内存保护，必须仅凭历史状态拒绝重放。
        let next = try BoneAgentExecutionSessionCoordinator(
            agent: makeAgent(engine), sessionStore: store, snapshotStore: store, binding: fixtureBinding()
        )
        let legacy = try await next.load(sessionID: "session-1")
        XCTAssertEqual(legacy.state, .running)
        let reference = try XCTUnwrap(legacy.snapshotReference)
        XCTAssertEqual(reference.conversationRevision, 1)
        do {
            _ = try await next.resume(sessionID: legacy.sessionID)
            XCTFail("旧版 running 不是可恢复的暂停状态")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
        }
        do {
            _ = try await next.run(sessionID: legacy.sessionID, userMessage: "first")
            XCTFail("不得重放旧版 running 的原输入")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
        }
        let unchanged = try await next.load(sessionID: legacy.sessionID)
        let snapshot = try await store.load(reference: reference)
        let sent = await engine.receivedRequests()
        XCTAssertEqual(unchanged, legacy)
        XCTAssertEqual(snapshot.reference, reference)
        XCTAssertEqual(sent.count, 1)
    }

    func testMissingSnapshotEntersRecoveryWithoutCallingModel() async throws {
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "must not run")])
        let store = TestSessionStore()
        let snapshotStore = store
        let binding = try fixtureBinding()
        let agent = try makeAgent(engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: binding)
        _ = try await store.open(session)
        let coordinator = BoneAgentExecutionSessionCoordinator(
            agent: agent,
            sessionStore: store,
            snapshotStore: snapshotStore,
            binding: binding
        )

        do {
            _ = try await coordinator.run(sessionID: session.sessionID, userMessage: "question")
            XCTFail("missing snapshot must stop before model call")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .missingSnapshot)
        }
        let recovered = try await store.load(sessionID: session.sessionID)
        XCTAssertEqual(recovered.state, .recoveryRequired)
        XCTAssertEqual(recovered.attention, .recovery(reason: .missingSnapshot))
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 0)
    }

    func testUnknownJointCommitStopsBeforeASecondModelCall() async throws {
        let firstEngine = BoneScriptedInferenceEngine(script: [.init(text: "answer")])
        let secondEngine = BoneScriptedInferenceEngine(script: [.init(text: "must not replay")])
        let store = TestSessionStore()
        let binding = try fixtureBinding()
        let firstAgent = try makeAgent(firstEngine)
        let conversation = try await firstAgent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: binding)
        let firstCoordinator = BoneAgentExecutionSessionCoordinator(
            agent: firstAgent,
            sessionStore: store,
            snapshotStore: store,
            binding: binding
        )
        _ = try await firstCoordinator.start(
            session: session,
            conversation: conversation,
            stepID: .init("step-1"),
            attemptID: .init("attempt-1")
        )
        await store.injectUnknownSnapshotCommit()

        let secondCoordinator = BoneAgentExecutionSessionCoordinator(
            agent: try makeAgent(secondEngine),
            sessionStore: store,
            snapshotStore: store,
            binding: binding
        )
        do {
            _ = try await secondCoordinator.run(sessionID: session.sessionID, userMessage: "question")
            XCTFail("unknown joint commit must be surfaced")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .persistenceOutcomeUnknown)
        }
        let requestsAfterFailure = await secondEngine.receivedRequests()
        XCTAssertEqual(requestsAfterFailure.count, 1)
        let persistedAfterFailure = try await store.load(sessionID: session.sessionID)
        XCTAssertEqual(persistedAfterFailure.state, .running)

        do {
            _ = try await secondCoordinator.run(sessionID: session.sessionID, userMessage: "retry")
            XCTFail("a session with an uncertain commit must not continue")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
        }
        let requestsAfterRetry = await secondEngine.receivedRequests()
        XCTAssertEqual(requestsAfterRetry.count, 1)
    }

    /// 旧 Store 抛出的同名错误不是新调和接口的明确拒绝；写后抛错不能解除实例保护。
    func testOrdinarySnapshotCommitCannotClaimReconciliationRejection() async throws {
        // 让已发布结果可被读到，以确保阻塞来自协调器而非持久状态。
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "published"), .init(text: "unexpected")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        await store.rejectAfterNextPublication()
        do {
            _ = try await coordinator.run(sessionID: "session-1", userMessage: "first")
            XCTFail("旧 Store 的错误不证明未提交")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .persistenceOutcomeUnknown) }
        do {
            _ = try await coordinator.run(sessionID: "session-1", userMessage: "blocked")
            XCTFail("不能继续推理")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable) }
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 1)
    }

    func testKnownEffectReceiptReturnsCommitActionWithoutReexecutingTool() async throws {
        let engine = BoneScriptedInferenceEngine(script: [])
        let sessionStore = TestSessionStore()
        let binding = try fixtureBinding()
        let agent = try makeAgent(engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: binding)
        _ = try await sessionStore.open(session)
        let coordinator = BoneAgentExecutionSessionCoordinator(
            agent: agent,
            sessionStore: sessionStore,
            snapshotStore: sessionStore,
            binding: binding
        )
        let started = try await coordinator.start(
            session: session,
            conversation: conversation,
            stepID: .init("step-1"),
            attemptID: .init("attempt-1")
        )
        let effectID = try BoneEffectID("effect-1")
        let effectStore = CoordinatorEffectStore(snapshot: try makeEffectSnapshot(
            effectID: effectID,
            leaseGeneration: started.leaseGeneration,
            receipt: try BoneEffectReceipt(
                effectID: effectID,
                outcome: .succeeded,
                resultDigest: String(repeating: "e", count: 64),
                leaseGeneration: started.leaseGeneration
            )
        ))
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: effectStore)

        let decision = try await coordinator.recoverEffect(
            sessionID: session.sessionID,
            effectID: effectID,
            pipeline: pipeline
        )

        XCTAssertEqual(decision.action, .completed)
        XCTAssertEqual(decision.leaseGeneration, started.leaseGeneration)
        let facts = await effectStore.facts()
        XCTAssertEqual(facts.executionCount, 0)
        XCTAssertEqual(facts.commitRecoveredReceiptCount, 1)
        let current = try await sessionStore.load(sessionID: session.sessionID)
        XCTAssertEqual(current.state, .active)
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 0)
    }

    func testUnknownEffectOutcomeEntersRecoveryWithoutReexecutingTool() async throws {
        let engine = BoneScriptedInferenceEngine(script: [])
        let sessionStore = TestSessionStore()
        let binding = try fixtureBinding()
        let agent = try makeAgent(engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: binding)
        _ = try await sessionStore.open(session)
        let coordinator = BoneAgentExecutionSessionCoordinator(
            agent: agent,
            sessionStore: sessionStore,
            snapshotStore: sessionStore,
            binding: binding
        )
        let started = try await coordinator.start(
            session: session,
            conversation: conversation,
            stepID: .init("step-1"),
            attemptID: .init("attempt-1")
        )
        let effectID = try BoneEffectID("effect-1")
        let effectStore = CoordinatorEffectStore(snapshot: try makeEffectSnapshot(
            effectID: effectID,
            leaseGeneration: started.leaseGeneration,
            receipt: nil
        ))
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: effectStore)

        let decision = try await coordinator.recoverEffect(
            sessionID: session.sessionID,
            effectID: effectID,
            pipeline: pipeline
        )
        XCTAssertEqual(decision.action, .recoveryRequired(.outcomeUnknown))

        let recovered = try await sessionStore.load(sessionID: session.sessionID)
        XCTAssertEqual(recovered.state, .recoveryRequired)
        XCTAssertEqual(recovered.attention, .recovery(reason: .effectReceiptUnknown))
        XCTAssertEqual(decision.leaseGeneration, recovered.leaseGeneration)
        let facts = await effectStore.facts()
        XCTAssertEqual(facts.executionCount, 0)
        XCTAssertEqual(facts.persistOutcomeUnknownCount, 1)
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 0)
    }

    /// 对账或补偿决策不能让未确认的副作用被后续轮次绕过；重复审查不能再换租约。
    func testPendingReconciliationStopsSessionUntilHostResolvesEffect() async throws {
        for strategy: BoneEffectRecoveryStrategy in [.reconcilable, .compensatable] {
            // 每种策略都从可运行会话开始，脚本能观察到误发的推理。
            let engine = BoneScriptedInferenceEngine(script: [.init(text: "unexpected")])
            let store = TestSessionStore()
            let coordinator = try await startSession(engine: engine, store: store)
            let session = try await store.load(sessionID: "session-1")
            // 固定归属和首次执行代次，只改变恢复策略。
            let effectID = try BoneEffectID("pending-effect")
            let effectStore = CoordinatorEffectStore(snapshot: try makeEffectSnapshot(
                effectID: effectID, leaseGeneration: session.leaseGeneration, receipt: nil, strategy: strategy))
            let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: effectStore)
            for _ in 0..<2 {
                // 保留具体对账动作，返回锁定会话实际持有的代次而非审查前的旧值。
                let decision = try await coordinator.recoverEffect(
                    sessionID: session.sessionID, effectID: effectID, pipeline: pipeline)
                let locked = try await store.load(sessionID: session.sessionID)
                XCTAssertEqual(decision.action, strategy == .reconcilable ? .reconcile : .reconcileBeforeCompensation)
                XCTAssertEqual(locked.state, .recoveryRequired)
                XCTAssertEqual(locked.attention, .recovery(reason: .effectReceiptUnknown))
                XCTAssertEqual(locked.leaseGeneration, session.leaseGeneration + 1)
                XCTAssertEqual(decision.leaseGeneration, locked.leaseGeneration)
            }
            do {
                _ = try await coordinator.run(sessionID: session.sessionID, userMessage: "blocked")
                XCTFail("对账未完成不应继续推理")
            } catch {
                XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable)
            }
            // 只审查未确认事实，不申请执行、不补交、更不架空 Host 的对账。
            let facts = await effectStore.facts()
            let requests = await engine.receivedRequests()
            XCTAssertEqual(facts.executionCount, 0)
            XCTAssertEqual(facts.commitRecoveredReceiptCount, 0)
            XCTAssertEqual(facts.persistOutcomeUnknownCount, 0)
            XCTAssertTrue(requests.isEmpty)
        }
    }

    /// 新租约接管历史回执，提交已生效但响应丢失时，必须先重读，不能让会话继续运行。
    func testLostCrossLeaseCommitAcknowledgementRequiresRecovery() async throws {
        // 先创建第一代快照，再由宿主取得第二代控制权。
        let engine = BoneScriptedInferenceEngine(script: [])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        let first = try await store.load(sessionID: "session-1")
        _ = try await store.acquireLease(sessionID: first.sessionID, expectedRevision: first.revision)
        // 原回执仍属于第一代，Store 将在首次提交后抛出模拟的回执丢失错误。
        let effectID = try BoneEffectID("lost-commit")
        let receipt = try BoneEffectReceipt(effectID: effectID, outcome: .succeeded,
            resultDigest: String(repeating: "a", count: 64), leaseGeneration: first.leaseGeneration)
        let effectStore = CoordinatorEffectStore(snapshot: try makeEffectSnapshot(
            effectID: effectID, leaseGeneration: first.leaseGeneration, receipt: receipt), loseCommitReply: true)
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: effectStore)
        do {
            _ = try await coordinator.recoverEffect(sessionID: first.sessionID, effectID: effectID, pipeline: pipeline)
            XCTFail("提交未确认不能报告成功")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .recoveryRequired)
        }
        // 再审查时必须识别已提交事实，既不补写第二次，也不主动解除会话的恢复态。
        let second = try await coordinator.recoverEffect(sessionID: first.sessionID, effectID: effectID, pipeline: pipeline)
        let session = try await store.load(sessionID: first.sessionID)
        let facts = await effectStore.facts()
        XCTAssertEqual(session.state, .recoveryRequired)
        XCTAssertEqual(second.action, .completed)
        XCTAssertEqual(second.leaseGeneration, session.leaseGeneration)
        XCTAssertEqual(facts.commitRecoveredReceiptCount, 1)
        XCTAssertEqual(facts.executionCount, 0)
    }

    func testEffectFromAnotherRunCannotBeRecoveredThroughThisSession() async throws {
        let engine = BoneScriptedInferenceEngine(script: [])
        let sessionStore = TestSessionStore()
        let binding = try fixtureBinding()
        let agent = try makeAgent(engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: binding)
        _ = try await sessionStore.open(session)
        let coordinator = BoneAgentExecutionSessionCoordinator(
            agent: agent,
            sessionStore: sessionStore,
            snapshotStore: sessionStore,
            binding: binding
        )
        let started = try await coordinator.start(
            session: session,
            conversation: conversation,
            stepID: .init("step-1"),
            attemptID: .init("attempt-1")
        )
        let effectID = try BoneEffectID("foreign-effect")
        let effectStore = CoordinatorEffectStore(snapshot: try makeEffectSnapshot(
            effectID: effectID,
            runID: .init("other-run"),
            leaseGeneration: started.leaseGeneration,
            receipt: try BoneEffectReceipt(
                effectID: effectID,
                outcome: .succeeded,
                resultDigest: String(repeating: "e", count: 64),
                leaseGeneration: started.leaseGeneration
            )
        ))
        let pipeline = BoneWorkflowToolExecutionPipeline(effectStore: effectStore)

        do {
            _ = try await coordinator.recoverEffect(
                sessionID: session.sessionID,
                effectID: effectID,
                pipeline: pipeline
            )
            XCTFail("an Effect from another Run must be rejected")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .identityMismatch)
        }

        let facts = await effectStore.facts()
        XCTAssertEqual(facts.commitRecoveredReceiptCount, 0)
    }

    private func makeEffectSnapshot(
        effectID: BoneEffectID,
        runID: BoneRunID? = nil,
        sessionID: String? = "session-1",
        leaseGeneration: UInt64,
        receipt: BoneEffectReceipt?,
        strategy: BoneEffectRecoveryStrategy = .naturallyIdempotent,
        callID: String = "tool-call-1"
    ) throws -> BoneEffectRecoverySnapshot {
        let resolvedRunID = try runID ?? BoneRunID("run-1")
        return try BoneEffectRecoverySnapshot(
            intent: BoneEffectIntent(
                id: effectID,
                sessionID: sessionID,
                runID: resolvedRunID,
                stepID: .init("step-1"),
                attemptID: .init("attempt-1"),
                toolCallID: .init(callID),
                recoveryStrategy: strategy,
                idempotencyKey: nil,
                argumentsDigest: String(repeating: "a", count: 64),
                phase: .executionStarted,
                leaseGeneration: leaseGeneration
            ),
            receipt: receipt,
            stepCommitted: false,
            cancellationPersisted: false
        )
    }

    /// 只有已发布轮次的完整业务事实可以解锁；重投调和命令不能再次换代或执行模型。
    func testReactivationRequiresCompletePublishedBoundaryAndExplicitNewInput() async throws {
        // 两笔回执共用一轮；只给一笔即使合法也不等于宿主完整账本。
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "published"), .init(text: "next")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        let (published, step, effects) = try await lockPublishedTurn(coordinator, store: store)
        let locked = try await coordinator.load(sessionID: published.sessionID)
        XCTAssertThrowsError(try locked.transitioned(to: .active))
        XCTAssertThrowsError(try locked.acquiringLease())
        do {
            _ = try await coordinator.resume(sessionID: published.sessionID)
            XCTFail("普通恢复不允许解锁")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable) }

        // 重复身份、查无记录、部分账本、取消和未确认回执都不能作为完整依据。
        let first = effects[0]
        let pending = BoneEffectRecoverySnapshot(intent: first.intent, receipt: nil, stepCommitted: false, cancellationPersisted: false)
        let cancelled = BoneEffectRecoverySnapshot(intent: first.intent, receipt: first.receipt, stepCommitted: true, cancellationPersisted: true)
        for facts in [[], [first], [first, first], [pending, effects[1]], [cancelled, effects[1]]] {
            do {
                _ = try await coordinator.reactivate(after: published, checkpoint: step, effects: facts, businessRevision: 9)
                XCTFail("缺失、重复或未解决的事实不允许解锁")
            } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .recoveryRequired) }
        }
        // 调和期间发生业务版本变化，必须由提交事务拒绝。
        do {
            _ = try await coordinator.reactivate(after: published, checkpoint: step, effects: effects, businessRevision: 8)
            XCTFail("旧业务版本不允许提交")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .revisionConflict) }
        let unchanged = try await store.load(sessionID: published.sessionID)
        XCTAssertEqual(unchanged, locked)
        // 解锁仅推进控制代次，不改动原执行快照。
        let active = try await coordinator.reactivate(after: published, checkpoint: step, effects: effects, businessRevision: 9)
        XCTAssertEqual(active.state, .active)
        XCTAssertNil(active.attention)
        XCTAssertEqual(active.revision, locked.revision + 1)
        XCTAssertEqual(active.leaseGeneration, locked.leaseGeneration + 1)
        XCTAssertEqual(active.snapshotReference, published.snapshotReference)
        do {
            _ = try await coordinator.reactivate(after: published, checkpoint: step, effects: effects, businessRevision: 9)
            XCTFail("已消费的证据不能解锁第二次")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .revisionConflict) }
        let before = await engine.receivedRequests()
        XCTAssertEqual(before.count, 1)
        _ = try await coordinator.run(sessionID: published.sessionID, userMessage: "explicit")
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.messages.map(\.role), [.user, .assistant, .user])
    }

    /// 不同范围、旧快照之后的新副作用及待授权的步骤都不能通过原业务审核。
    func testReactivationRejectsForeignOrNewerEffectsAndInconsistentStep() async throws {
        // 使用真实发布和恢复锁，逐次替换单一证据。
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "published")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        let (published, step, effects) = try await lockPublishedTurn(coordinator, store: store)
        let locked = try await coordinator.load(sessionID: published.sessionID)
        // 先直接校验命令构造，避免由 Store 拒绝而掩盖 SDK 漏检。
        let snapshot = try await store.load(reference: XCTUnwrap(published.snapshotReference))
        for foreign in [true, false] {
            let generation = foreign ? published.leaseGeneration : locked.leaseGeneration
            let receipt = try BoneEffectReceipt(effectID: effects[0].intent.id, outcome: .succeeded,
                resultDigest: String(repeating: "a", count: 64), leaseGeneration: generation)
            let fact = try makeEffectSnapshot(effectID: receipt.effectID, sessionID: foreign ? "other" : published.sessionID,
                                              leaseGeneration: generation, receipt: receipt)
            let completed = BoneEffectRecoverySnapshot(intent: fact.intent, receipt: receipt, stepCommitted: true, cancellationPersisted: false)
            XCTAssertThrowsError(try BoneAgentExecutionSessionReconciliation(published: published, locked: locked, snapshot: snapshot,
                checkpoint: step, effects: [completed], businessRevision: 9)) {
                XCTAssertEqual($0 as? BoneAgentExecutionSessionCoordinatorError, foreign ? .identityMismatch : .recoveryRequired)
            }
        }
        // Step 状态和引用版本分别判断。
        for waiting in [true, false] {
            let invalid = BoneWorkflowAgentStepCheckpoint(runID: step.runID, stepID: step.stepID, attemptID: step.attemptID,
                state: waiting ? .waiting : .running, inferenceResponseCount: 1,
                pendingAuthorizationTicketID: waiting ? try .init("ticket") : nil,
                persistenceRevision: step.persistenceRevision + (waiting ? 0 : 1), leaseGeneration: step.leaseGeneration,
                executionSnapshotReference: step.executionSnapshotReference)
            do {
                _ = try await coordinator.reactivate(after: published, checkpoint: invalid, effects: effects, businessRevision: 9)
                XCTFail("步骤仍在等待授权或指向其他版本")
            } catch {
                XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, waiting ? .recoveryRequired : .snapshotBindingMismatch)
            }
        }
        let reread = try await coordinator.load(sessionID: published.sessionID)
        XCTAssertEqual(reread, locked)
    }

    /// 调和已提交但确认丢失时，同一实例不能继续发起模型调用，独立重读可见已发布事实。
    func testLostReactivationReplyFencesCoordinator() async throws {
        // 成功写入后由测试 Store 丢弃回执。
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "published"), .init(text: "unexpected")])
        let store = TestSessionStore()
        let coordinator = try await startSession(engine: engine, store: store)
        let (published, step, effects) = try await lockPublishedTurn(coordinator, store: store, loseReply: true)
        do {
            _ = try await coordinator.reactivate(after: published, checkpoint: step, effects: effects, businessRevision: 9)
            XCTFail("不能推定调和写入成功")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .persistenceOutcomeUnknown) }
        let reread = try await coordinator.load(sessionID: published.sessionID)
        XCTAssertEqual(reread.state, .active)
        do {
            _ = try await coordinator.run(sessionID: published.sessionID, userMessage: "blocked")
            XCTFail("回执未知时原实例应只读")
        } catch { XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .sessionNotRunnable) }
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 1)
    }

    /// 发布一轮并通过真实审查入口锁定，返回宿主保留的发布版本、Step 与后续核实的完整账本。
    private func lockPublishedTurn(_ coordinator: BoneAgentExecutionSessionCoordinator, store: TestSessionStore,
                                   loseReply: Bool = false) async throws
        -> (BoneAgentExecutionSession, BoneWorkflowAgentStepCheckpoint, [BoneEffectRecoverySnapshot]) {
        _ = try await coordinator.run(sessionID: "session-1", userMessage: "original")
        // 用宿主独立的发布记录定位快照和执行代次。
        let published = try await coordinator.load(sessionID: "session-1")
        let reference = try XCTUnwrap(published.snapshotReference)
        let step = BoneWorkflowAgentStepCheckpoint(runID: published.runID, stepID: reference.stepID,
            attemptID: reference.attemptID, inferenceResponseCount: 1, persistenceRevision: reference.checkpointRevision,
            leaseGeneration: reference.leaseGeneration, executionSnapshotReference: reference)
        // 首次读取其中一笔时回执未知，业务后续才确认两笔均已提交。
        let missing = try makeEffectSnapshot(effectID: .init("effect-1"), leaseGeneration: published.leaseGeneration,
                                             receipt: nil, strategy: .reconcilable)
        _ = try await coordinator.recoverEffect(sessionID: published.sessionID, effectID: missing.intent.id,
            pipeline: .init(effectStore: CoordinatorEffectStore(snapshot: missing)))
        let second = try makeEffectSnapshot(effectID: .init("effect-2"), leaseGeneration: published.leaseGeneration,
                                            receipt: nil, strategy: .reconcilable, callID: "tool-call-2")
        let effects = try [missing.intent, second.intent].map { intent in
            // 回执代次必须属于原执行者，不使用审查者代次。
            let receipt = try BoneEffectReceipt(effectID: intent.id, outcome: .reconciledSucceeded,
                resultDigest: String(repeating: "b", count: 64), leaseGeneration: intent.leaseGeneration)
            return BoneEffectRecoverySnapshot(intent: intent, receipt: receipt, stepCommitted: true, cancellationPersisted: false)
        }
        try await store.approve(published, step: step, effects: effects, loseReply: loseReply)
        return (published, step, effects)
    }

    func testConfigurationDriftEntersRecoveryWithoutCallingModel() async throws {
        let engine = BoneScriptedInferenceEngine(script: [.init(text: "must not run")])
        let store = TestSessionStore()
        let snapshotStore = store
        let originalBinding = try fixtureBinding(configurationDigest: String(repeating: "a", count: 64))
        let changedBinding = try fixtureBinding(configurationDigest: String(repeating: "b", count: 64))
        let agent = try makeAgent(engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: originalBinding)
        _ = try await store.open(session)
        let coordinator = BoneAgentExecutionSessionCoordinator(
            agent: agent,
            sessionStore: store,
            snapshotStore: snapshotStore,
            binding: changedBinding
        )

        do {
            _ = try await coordinator.run(sessionID: session.sessionID, userMessage: "question")
            XCTFail("configuration drift must stop before model call")
        } catch {
            XCTAssertEqual(error as? BoneAgentExecutionSessionCoordinatorError, .configurationDrift)
        }
        let recovered = try await store.load(sessionID: session.sessionID)
        XCTAssertEqual(recovered.state, .recoveryRequired)
        XCTAssertEqual(recovered.attention, .recovery(reason: .configurationDrift))
        let requests = await engine.receivedRequests()
        XCTAssertEqual(requests.count, 0)
    }

    /// 用指定脚本引擎和测试存储创建已绑定初始快照的协调器，供暂停及落盘故障场景复用。
    private func startSession(engine: BoneScriptedInferenceEngine, store: TestSessionStore) async throws -> BoneAgentExecutionSessionCoordinator {
        // 初始会话和恢复实例共用同一配置绑定。
        let binding = try fixtureBinding()
        let agent = try makeAgent(engine)
        let conversation = try await agent.makeConversation(modelID: "model-1", bindingID: "binding-1")
        let session = try await makeSession(conversation: conversation, binding: binding)
        let coordinator = BoneAgentExecutionSessionCoordinator(agent: agent, sessionStore: store, snapshotStore: store, binding: binding)
        _ = try await coordinator.start(session: session, conversation: conversation, stepID: .init("step-1"), attemptID: .init("attempt-1"))
        return coordinator
    }

    private func makeAgent(_ engine: any BoneInferenceEngine) throws -> BoneAgent {
        BoneAgent(
            inferenceEngine: engine,
            toolRegistry: try .init(tools: []),
            toolContext: BoneAgentEmptyContext(),
            configuration: try .init(maximumSteps: 2, inferenceCostEstimator: { _ in 0 })
        )
    }

    private func makeSession(
        conversation: BoneAgentConversation,
        binding: BoneAgentExecutionSessionBinding
    ) async throws -> BoneAgentExecutionSession {
        try .init(
            sessionID: "session-1",
            runID: .init("run-1"),
            conversationID: await conversation.id,
            modelID: await conversation.modelID,
            bindingID: await conversation.bindingID,
            workflowIdentity: binding.workflowIdentity,
            workflowRevision: binding.workflowRevision,
            configurationDigest: binding.configurationDigest,
            toolCatalogDigest: binding.toolCatalogDigest,
            promptProfileDigest: binding.promptProfileDigest
        )
    }

    private func fixtureBinding(configurationDigest: String = String(repeating: "a", count: 64)) throws -> BoneAgentExecutionSessionBinding {
        try .init(
            workflowIdentity: "workflow-1",
            workflowRevision: 1,
            configurationDigest: configurationDigest,
            toolCatalogDigest: String(repeating: "c", count: 64),
            promptProfileDigest: String(repeating: "d", count: 64)
        )
    }
}

private actor TestSessionStore: BoneAgentExecutionSessionReconciliationStore, BoneWorkflowAgentExecutionSnapshotStore {
    /// 模拟宿主业务复核后保留的原始发布边界，不从提交参数推导批准结果。
    private var approval: (session: BoneAgentExecutionSession, step: BoneWorkflowAgentStepCheckpoint,
                           effects: [BoneEffectRecoverySnapshot], snapshot: BoneWorkflowAgentExecutionSnapshot, loseReply: Bool)?

    /// 记录审核时的会话、步骤、业务账本和不可变快照，可注入提交后丢失响应。
    func approve(_ session: BoneAgentExecutionSession, step: BoneWorkflowAgentStepCheckpoint,
                 effects: [BoneEffectRecoverySnapshot], loseReply: Bool) throws {
        guard let reference = session.snapshotReference else { throw BoneAgentExecutionSessionError.invalidInput }
        approval = (session, step, effects, try load(reference: reference), loseReply)
    }

    /// 同步复核全部已批准事实，成功时只消费一次并返回新的持久化版本。
    func commitReactivation(_ command: BoneAgentExecutionSessionReconciliation) throws -> BoneAgentExecutionSession {
        guard let approval, command.businessRevision == 9,
              try load(sessionID: command.lockedSession.sessionID) == command.lockedSession else {
            throw BoneAgentExecutionSessionError.revisionConflict
        }
        guard approval.session == command.publishedSession, approval.step == command.checkpoint,
              approval.effects == command.effects, approval.snapshot == command.snapshot,
              snapshots[command.snapshot.reference.referenceID] == command.snapshot else {
            throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired
        }
        sessions[command.lockedSession.sessionID] = command.reactivatedSession
        self.approval = nil
        if approval.loseReply { throw TestUnknownPersistenceError.commitResultUnknown }
        return command.reactivatedSession
    }

    /// 仅用于模拟联合提交的单文件记录，不作为生产私有快照存储格式。
    private struct PersistedTurn: Codable {
        /// 与快照同一版本提交的控制面。
        let session: BoneAgentExecutionSession
        /// 离线脚本生成的私有会话快照。
        let snapshot: BoneWorkflowAgentExecutionSnapshot
    }

    /// 非空时下一次联合提交写入此文件，随后模拟回执丢失。
    private var lostReceiptURL: URL?
    /// 下一轮改用历史提交顺序，保留带有新引用的 running 记录。
    private var useLegacyCommit = false
    private var sessions: [String: BoneAgentExecutionSession] = [:]
    private var snapshots: [String: BoneWorkflowAgentExecutionSnapshot] = [:]
    private var shouldFailNextSnapshotCommit: Bool
    /// 只在普通联合提交完成后抛出一个未经协议约定的错误。
    private var rejectPublication = false

    /// 启用一次已提交但未正确确认的普通快照写入。
    func rejectAfterNextPublication() { rejectPublication = true }

    init(failNextSnapshotCommit: Bool = false) {
        self.shouldFailNextSnapshotCommit = failNextSnapshotCommit
    }

    /// 从测试文件恢复单个已提交的会话和快照，引用不匹配时拒绝恢复。
    init(restoringFrom url: URL) throws {
        let turn = try JSONDecoder().decode(PersistedTurn.self, from: Data(contentsOf: url))
        guard turn.session.snapshotReference == turn.snapshot.reference else {
            throw BoneAgentExecutionSessionError.identityMismatch
        }
        shouldFailNextSnapshotCommit = false
        sessions = [turn.session.sessionID: turn.session]
        snapshots = [turn.snapshot.reference.referenceID: turn.snapshot]
    }

    /// 指定下一次写入后丢失回执的测试文件，不影响普通控制面提交。
    func loseNextReceipt(afterWritingTo url: URL) {
        lostReceiptURL = url
    }

    /// 注入旧版两次提交之间的中断，仅供历史兼容回归。
    func persistLegacyRunningSnapshot() {
        useLegacyCommit = true
    }

    func open(_ session: BoneAgentExecutionSession) throws -> BoneAgentExecutionSession {
        if let current = sessions[session.sessionID] {
            guard current == session else { throw BoneAgentExecutionSessionError.identityReused }
            return current
        }
        sessions[session.sessionID] = session
        return session
    }

    func load(sessionID: String) throws -> BoneAgentExecutionSession {
        guard let session = sessions[sessionID] else { throw BoneAgentExecutionSessionError.missingSession }
        return session
    }

    func commit(
        _ session: BoneAgentExecutionSession,
        expectedRevision: UInt64,
        leaseGeneration: UInt64
    ) throws -> BoneAgentExecutionSession {
        try commitChecked(session, snapshot: nil, expectedRevision: expectedRevision, leaseGeneration: leaseGeneration)
    }

    func commit(
        _ session: BoneAgentExecutionSession,
        snapshot: BoneWorkflowAgentExecutionSnapshot?,
        expectedRevision: UInt64,
        leaseGeneration: UInt64
    ) throws -> BoneAgentExecutionSession {
        try commitChecked(session, snapshot: snapshot, expectedRevision: expectedRevision, leaseGeneration: leaseGeneration)
    }

    func injectUnknownSnapshotCommit() {
        shouldFailNextSnapshotCommit = true
    }

    func acquireLease(sessionID: String, expectedRevision: UInt64) throws -> BoneAgentExecutionSession {
        guard let current = sessions[sessionID], current.revision == expectedRevision else {
            throw BoneAgentExecutionSessionError.revisionConflict
        }
        let next = try current.acquiringLease()
        sessions[sessionID] = next
        return next
    }

    func load(reference: BoneWorkflowAgentExecutionSnapshotReference) throws -> BoneWorkflowAgentExecutionSnapshot {
        guard let snapshot = snapshots[reference.referenceID] else {
            throw BoneWorkflowAgentExecutionSnapshotError.missingSnapshot
        }
        return snapshot
    }

    func commit(
        _ snapshot: BoneWorkflowAgentExecutionSnapshot,
        expectedReference: BoneWorkflowAgentExecutionSnapshotReference?,
        leaseGeneration: UInt64
    ) throws -> BoneWorkflowAgentExecutionSnapshot {
        guard snapshot.reference.leaseGeneration == leaseGeneration,
              expectedReference == nil || expectedReference == snapshot.reference else {
            throw BoneWorkflowAgentExecutionSnapshotError.revisionConflict
        }
        snapshots[snapshot.reference.referenceID] = snapshot
        return snapshot
    }

    private func commitChecked(
        _ session: BoneAgentExecutionSession,
        snapshot: BoneWorkflowAgentExecutionSnapshot?,
        expectedRevision: UInt64,
        leaseGeneration: UInt64
    ) throws -> BoneAgentExecutionSession {
        guard let current = sessions[session.sessionID],
              current.revision == expectedRevision,
              current.leaseGeneration == leaseGeneration,
              session.revision == expectedRevision + 1,
              session.leaseGeneration == leaseGeneration else {
            throw BoneAgentExecutionSessionError.revisionConflict
        }
        if let snapshot {
            guard snapshot.reference == session.snapshotReference else {
                throw BoneAgentExecutionSessionError.identityMismatch
            }
            if shouldFailNextSnapshotCommit {
                shouldFailNextSnapshotCommit = false
                throw TestUnknownPersistenceError.commitResultUnknown
            }
            if useLegacyCommit {
                useLegacyCommit = false
                let legacy = try current.binding(snapshot: snapshot.reference)
                sessions[session.sessionID] = try JSONDecoder().decode(BoneAgentExecutionSession.self, from: JSONEncoder().encode(legacy))
                snapshots[snapshot.reference.referenceID] = snapshot
                throw TestUnknownPersistenceError.commitResultUnknown
            }
            if let url = lostReceiptURL {
                lostReceiptURL = nil
                // 联合提交对本进程和后续进程都可见，仅调用方未收到回执。
                let turn = PersistedTurn(session: session, snapshot: snapshot)
                try JSONEncoder().encode(turn).write(to: url, options: .atomic)
                sessions[session.sessionID] = session
                snapshots[snapshot.reference.referenceID] = snapshot
                throw TestUnknownPersistenceError.commitResultUnknown
            }
            snapshots[snapshot.reference.referenceID] = snapshot
        }
        sessions[session.sessionID] = session
        if snapshot != nil, rejectPublication {
            rejectPublication = false
            throw BoneAgentExecutionSessionCoordinatorError.recoveryRequired
        }
        return session
    }
}


private actor CoordinatorEffectStore: BoneWorkflowEffectStore {
    struct Facts: Sendable {
        let executionCount: Int
        let commitRecoveredReceiptCount: Int
        let persistOutcomeUnknownCount: Int
    }

    private var storedSnapshot: BoneEffectRecoverySnapshot?
    private var executionCount = 0
    private var commitRecoveredReceiptCount = 0
    private var persistOutcomeUnknownCount = 0
    /// 仅用于在已提交后丢弃确认的故障测试。
    private let loseCommitReply: Bool

    init(snapshot: BoneEffectRecoverySnapshot, loseCommitReply: Bool = false) {
        storedSnapshot = snapshot
        self.loseCommitReply = loseCommitReply
    }

    func consumeAuthorizationAndPersistIntent(
        _ validation: BoneAuthorizationValidation,
        intent: BoneEffectIntent
    ) async throws {}

    func persistCancellation(effectID: BoneEffectID, leaseGeneration: UInt64) async throws {}

    func markExecutionStarted(effectID: BoneEffectID, leaseGeneration: UInt64) async throws {
        executionCount += 1
    }

    func recordReceipt(_ receipt: BoneEffectReceipt) async throws {}

    func commitReceipt(effectID: BoneEffectID, leaseGeneration: UInt64) async throws {}

    func recoverySnapshot(
        effectID: BoneEffectID,
        currentLeaseGeneration: UInt64
    ) async throws -> BoneEffectRecoverySnapshot? {
        guard storedSnapshot?.intent.id == effectID else { return nil }
        return storedSnapshot
    }

    func persistOutcomeUnknown(effectID: BoneEffectID, currentLeaseGeneration: UInt64) async throws {
        persistOutcomeUnknownCount += 1
    }

    func resumePreparedEffect(
        effectID: BoneEffectID,
        expectedExecutionLeaseGeneration: UInt64,
        currentLeaseGeneration: UInt64
    ) async throws {
        executionCount += 1
    }

    func commitRecoveredReceipt(
        effectID: BoneEffectID,
        receiptLeaseGeneration: UInt64,
        currentLeaseGeneration: UInt64
    ) async throws {
        commitRecoveredReceiptCount += 1
        if loseCommitReply, let snapshot = storedSnapshot {
            storedSnapshot = .init(intent: snapshot.intent, receipt: snapshot.receipt,
                                   stepCommitted: true, cancellationPersisted: false)
            throw TestUnknownPersistenceError.commitResultUnknown
        }
    }

    func recordRecoveredReceipt(
        _ receipt: BoneEffectReceipt,
        expectedExecutionLeaseGeneration: UInt64,
        currentLeaseGeneration: UInt64
    ) async throws {}

    func facts() -> Facts {
        Facts(
            executionCount: executionCount,
            commitRecoveredReceiptCount: commitRecoveredReceiptCount,
            persistOutcomeUnknownCount: persistOutcomeUnknownCount
        )
    }
}

private enum TestUnknownPersistenceError: Error {
    case commitResultUnknown
}
