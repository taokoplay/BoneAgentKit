import Foundation
import XCTest
import BoneAgentKit

/// 使用真实 conversation 与可控离线引擎的独立进程基线，不访问 Provider 或凭据。
final class AgentSessionBaselineTests: XCTestCase {
    /// 运行 16 个会话各 500 轮，断言累计统计与有界存档，再测量确定开始后的取消响应。
    func testLongSessionsAndStartedCancellation() async throws {
        guard ProcessInfo.processInfo.environment["BONE_RESOURCE_BASELINE"] == "1" else {
            throw XCTSkip("Run bash Scripts/check-resource-baseline.sh")
        }
        // 复用既有性能测试的自动压缩窗口配置，使长会话覆盖真实维护链路。
        let budget = try BoneContextWindowBudget(contextWindowTokens: 192, maximumOutputTokens: 16, source: .host)
        let start = ProcessInfo.processInfo.systemUptime
        let exportBytes = try await Self.exerciseSessions(budget: budget)
        let workloadSeconds = ProcessInfo.processInfo.systemUptime - start
        // 引擎通过 continuation 发出确定的开始信号；取消计时不包含排队或启动时间。
        let engine = BaselineBlockingEngine()
        let agent = try BoneAgentBuilder(inferenceEngine: engine).build()
        let conversation = try await agent.makeConversation(modelID: "offline", bindingID: "baseline")
        let task = Task { try await conversation.send("cancel after engine entry") }
        await engine.waitUntilStarted()
        let cancelStart = ProcessInfo.processInfo.systemUptime
        task.cancel()
        do { _ = try await task.value; XCTFail("取消后不应返回成功结果") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let cancelSeconds = ProcessInfo.processInfo.systemUptime - cancelStart
        let phase = await conversation.phase
        let revision = await conversation.revision
        XCTAssertEqual(phase, .recoveryRequired)
        XCTAssertEqual(revision, 0)
        print("BASELINE_METRIC {\"case\":\"agent-session\",\"sessions\":16,\"rounds_per_session\":500,\"total_rounds\":8000,\"maximum_export_bytes\":\(exportBytes),\"workload_seconds\":\(workloadSeconds),\"cancel_after_engine_started_seconds\":\(cancelSeconds),\"persistent_payload_bytes\":0}")
    }

    /// 输入压缩预算；返回各会话最终私有存档的最大字节数，并检查会话释放与统计完整性。
    private static func exerciseSessions(budget: BoneContextWindowBudget) async throws -> Int {
        var sessions: [BoneAgentConversation] = []
        for _ in 0..<16 {
            let agent = try BoneAgentBuilder(inferenceEngine: BaselineFinishEngine())
                .withConfiguration(.init(maximumSteps: 1, logging: .init(minimumLevel: .error),
                    contextManagement: .init(budgetProvider: { _ in budget }, protocolReserveTokens: 0, safetyMarginTokens: 0))).build()
            sessions.append(try await agent.makeConversation(modelID: "offline", bindingID: "baseline"))
        }
        for _ in 0..<500 {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for session in sessions { group.addTask { _ = try await session.send("continue") } }
                try await group.waitForAll()
            }
        }
        var maximumExportBytes = 0
        for session in sessions {
            let statistics = await session.statistics
            XCTAssertEqual(statistics.roundCount, 500)
            XCTAssertEqual(statistics.stepCount, 500)
            XCTAssertEqual(statistics.tokens.knownUsage?.inputTokens, 50_000)
            let data = try await session.exportPrivateState()
            XCTAssertLessThan(data.count, 8_192)
            maximumExportBytes = max(maximumExportBytes, data.count)
        }
        let retained = sessions.map { session in { [weak session] in session != nil } }
        sessions.removeAll()
        await Task.yield()
        XCTAssertFalse(retained.contains { $0() }, "已完成会话应释放")
        return maximumExportBytes
    }
}

/// 固定响应引擎，不保留请求或会话历史；每次输入请求返回确定的 token usage。
private struct BaselineFinishEngine: BoneInferenceEngine {
    let nonImageCapabilities: Set<BoneInferenceCapability> = [.text]
    let imageGenerator: (any BoneInferenceImageGenerating)? = nil
    /// 输入任意离线请求，返回固定完成结果，无网络或持久化副作用。
    func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
        .finish(.init(text: "done", usage: .init(inputTokens: 100, outputTokens: 20, cachedInputTokens: nil, reasoningTokens: nil)))
    }
}

/// 进入 infer 后阻塞在可取消的 sleep，用于观测 SDK 从取消到 send 返回的传播耗时。
private actor BaselineBlockingEngine: BoneInferenceEngine {
    nonisolated let nonImageCapabilities: Set<BoneInferenceCapability> = [.text]
    nonisolated let imageGenerator: (any BoneInferenceImageGenerating)? = nil
    // 开始标记和一次性等待者仅由 actor 访问，避免丢失先到的开始信号。
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    /// 无输入；在引擎确实开始后返回，避免按固定延迟猜测启动时机。
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { waiter = $0 }
    }
    /// 输入真实推理请求，先发开始信号；取消 sleep 时抛出 CancellationError，无成功输出。
    func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
        started = true
        waiter?.resume()
        waiter = nil
        try await Task.sleep(nanoseconds: 3_600_000_000_000)
        throw CancellationError()
    }
}
