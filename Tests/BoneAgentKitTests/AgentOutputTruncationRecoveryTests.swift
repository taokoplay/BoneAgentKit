import Foundation
import XCTest
@testable import BoneAgentKit

final class AgentOutputTruncationRecoveryTests: XCTestCase {
    /// 三个工具恰好用完工具额度后，只重发命中上限的请求，复用续接和全部结果。
    func testApprovedRetryReusesThreeCompletedToolsAndExactRequest() async throws {
        let recorder = RecoveryRecorder()
        let continuation = try BoneInferenceProviderContinuation(provider: .google, data: Data("opaque".utf8))
        let toolResponse = try tools(3, continuation: continuation)
        let engineBudget = try BoneContextWindowBudget(contextWindowTokens: 2_700, maximumOutputTokens: 1_975, source: .runtime)
        let hostBudget = try BoneContextWindowBudget(contextWindowTokens: 2_800, maximumInputTokens: 1_850,
            maximumOutputTokens: 2_000, source: .host)
        let policy = try BoneContextManagementConfiguration(budgetProvider: { _ in hostBudget },
            protocolReserveTokens: 120, safetyMarginTokens: 80)
        let engine = RecoveryScriptEngine([.success(toolResponse), .failure(.outputTruncated), .success(.init(text: "完整回答"))],
            budget: engineBudget, inputTokens: 600)
        let agent = try makeAgent(engine, recorder: recorder, steps: 3, budget: runBudget(turns: 3, cost: 3_948),
            policy: policy, recovery: .init(maximumOutputTokens: 4_096) { await recorder.confirm($0, $1) })
        let conversation = try await agent.makeConversation(modelID: "fixture", bindingID: "site",
            generationOptions: .init(temperature: 0.2, maximumOutputTokens: 1_024), reasoningDisclosure: .summary)
        let result = try await conversation.send("读取三个结果后回答")

        let requests = await engine.requests
        XCTAssertEqual(requests.count, 3)
        let initial = try XCTUnwrap(requests.dropFirst().first)
        let retry = try XCTUnwrap(requests.last)
        XCTAssertEqual(retry, .init(modelID: initial.modelID, messages: initial.messages,
            availableTools: initial.availableTools, generationOptions: .init(temperature: 0.2, maximumOutputTokens: 1_900),
            responseFormat: initial.responseFormat, outputConstraint: initial.outputConstraint,
            providerContinuation: continuation, reasoningDisclosure: .summary))
        XCTAssertEqual(initial.providerContinuation, continuation)
        XCTAssertEqual(initial.messages.last?.toolResults?.results.count, 3)
        let counted = await engine.countedRequests
        XCTAssertEqual(Array(counted.suffix(2)), [initial, retry])
        let observed = await recorder.snapshot()
        // 原请求按实际 2,700 Token 窗口的默认四分之一预留输出。
        XCTAssertEqual(initial.generationOptions.maximumOutputTokens, 675)
        XCTAssertEqual(observed.approvals, [.init(previous: 675, retry: 1_900)])
        XCTAssertEqual(observed.toolExecutions, 3)
        XCTAssertEqual(observed.failures, [])
        XCTAssertEqual(result, .init(output: .text("完整回答"), steps: 3))
        let tokens = await agent.currentTokens
        XCTAssertEqual(tokens?.requests.map(\.state), [.responseReceived, .failed, .responseReceived])
        XCTAssertEqual(tokens?.requests.map(\.step), [1, 2, 3])
        XCTAssertEqual(tokens?.context?.reservedOutputTokens, 1_900)
        XCTAssertEqual(tokens?.context?.availableInputTokens, 600)
        let state = try BoneAgentConversationState.decode(await conversation.exportPrivateState())
        XCTAssertEqual(state.revision, 1)
        XCTAssertEqual(state.messages.map(\.role), [.user, .assistant, .tool, .assistant])
    }

    /// 未管理的窗口以 Host 容量计算，因此拒绝回调能收到实际的上限且只报告一次截断。
    func testDeclineUsesHostFallbackWithoutSendingAgain() async throws {
        let recorder = RecoveryRecorder(approves: false)
        let fallback = try BoneContextWindowBudget(contextWindowTokens: 8_192, maximumOutputTokens: 1_600, source: .host)
        let engine = RecoveryScriptEngine([.failure(.outputTruncated)])
        let agent = try makeAgent(engine, recorder: recorder, recovery: .init(maximumOutputTokens: 4_096,
            contextBudget: fallback) { await recorder.confirm($0, $1) })
        let chat = try await conversation(on: agent)
        await assertFailure(.inferenceFailed, sending: chat)
        let observed = await recorder.snapshot()
        let requests = await engine.requests
        XCTAssertEqual(observed.approvals, [.init(previous: 1_024, retry: 1_600)])
        XCTAssertEqual(observed.failures, [.outputTruncated])
        XCTAssertEqual(requests.count, 1)
    }

    /// 步数、未知窗口、过小窗口、输出硬上限和 Run 轮次均在显示确认前拦截。
    func testNoApprovalWhenRecoveryHasNoRoom() async throws {
        let wide = try BoneContextWindowBudget(contextWindowTokens: 8_192, source: .runtime)
        let narrow = try BoneContextWindowBudget(contextWindowTokens: 2_560, source: .runtime)
        let capped = try BoneContextWindowBudget(contextWindowTokens: 8_192, maximumOutputTokens: 1_024, source: .runtime)
        let cases: [(Int, BoneContextWindowBudget?, BoneRunBudget?, BoneAgentError)] = [
            (1, wide, nil, .inferenceFailed), (3, nil, nil, .inferenceFailed), (3, narrow, nil, .inferenceFailed),
            (3, capped, nil, .inferenceFailed), (3, wide, try runBudget(turns: 1), .budgetExceeded),
            (3, wide, try runBudget(turns: 3, cost: 2_000), .budgetExceeded)
        ]
        for (steps, window, budget, expected) in cases {
            let recorder = RecoveryRecorder()
            let engine = RecoveryScriptEngine([.failure(.outputTruncated)], budget: window)
            let agent = try makeAgent(engine, recorder: recorder, steps: steps, budget: budget,
                recovery: .init(maximumOutputTokens: 4_096) { await recorder.confirm($0, $1) })
            await assertFailure(expected, sending: try await conversation(on: agent))
            let observed = await recorder.snapshot()
            let requests = await engine.requests
            XCTAssertTrue(observed.approvals.isEmpty)
            XCTAssertEqual(observed.failures, [.outputTruncated])
            XCTAssertEqual(requests.count, 1)
        }
    }

    /// 恢复只能消费一次尝试，意外工具、空文本、继续截断与其他传输错误分别保留安全分类。
    func testRetryRejectsToolsAndIncompleteResultsWithoutAnotherAttempt() async throws {
        let window = try BoneContextWindowBudget(contextWindowTokens: 8_192, source: .runtime)
        let cases: [(RecoveryScriptEngine.Outcome, BoneAgentInferenceFailureDiagnostic)] = [
            (.success(try tools(1)), .invalidResponse), (.success(.init(text: " \n")), .invalidResponse),
            (.failure(.outputTruncated), .outputTruncated), (.failure(.rateLimited), .rateLimited)
        ]
        for (outcome, diagnostic) in cases {
            let recorder = RecoveryRecorder()
            let engine = RecoveryScriptEngine([.failure(.outputTruncated), outcome], budget: window)
            let agent = try makeAgent(engine, recorder: recorder,
                recovery: .init(maximumOutputTokens: 2_048) { await recorder.confirm($0, $1) })
            await assertFailure(.inferenceFailed, sending: try await conversation(on: agent))
            let observed = await recorder.snapshot()
            let requests = await engine.requests
            XCTAssertEqual(observed.approvals, [.init(previous: 1_024, retry: 2_048)])
            XCTAssertEqual(observed.failures, [diagnostic])
            XCTAssertEqual(observed.toolExecutions, 0)
            XCTAssertEqual(requests.count, 2)
        }
    }

    /// Host 取消沿用会话的取消终态，不发恢复请求或失败进度。
    func testCancelledApprovalPropagates() async throws {
        let recorder = RecoveryRecorder()
        let window = try BoneContextWindowBudget(contextWindowTokens: 8_192, source: .runtime)
        let engine = RecoveryScriptEngine([.failure(.outputTruncated)], budget: window)
        let agent = try makeAgent(engine, recorder: recorder, recovery: .init(maximumOutputTokens: 2_048) {
            _ = await recorder.confirm($0, $1)
            throw CancellationError()
        })
        let chat = try await conversation(on: agent)
        do { _ = try await chat.send("问题"); XCTFail("应收到取消") }
        catch { XCTAssertTrue(error is CancellationError) }
        let observed = await recorder.snapshot()
        let requests = await engine.requests
        let status = await agent.currentStatus
        XCTAssertEqual(observed.approvals, [.init(previous: 1_024, retry: 2_048)])
        XCTAssertEqual(observed.failures, [])
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(status?.phase, .finished(.cancelled))
    }

    /// 规范化截断也保留 Provider 用量，截断正文不写入会话。
    func testNormalizedLengthRetainsUsageAndCommitsOnlyFinalText() async throws {
        let usage = BoneInferenceUsage(inputTokens: 100, outputTokens: 1_024, cachedInputTokens: nil, reasoningTokens: nil)
        let partial = BoneInferenceResponse(assistantTurn: try .init(content: [.text("截断草稿")]),
            finishReason: .length, usage: usage, refusal: nil, providerContinuation: nil)
        let recorder = RecoveryRecorder()
        let window = try BoneContextWindowBudget(contextWindowTokens: 8_192, source: .runtime)
        let engine = RecoveryScriptEngine([.success(partial), .success(.init(text: "完整回答"))], budget: window)
        let agent = try makeAgent(engine, recorder: recorder,
            recovery: .init(maximumOutputTokens: 2_048) { await recorder.confirm($0, $1) })
        let chat = try await conversation(on: agent)
        let result = try await chat.send("问题")
        let state = try BoneAgentConversationState.decode(await chat.exportPrivateState())
        let tokens = await agent.currentTokens
        XCTAssertEqual(result, .init(output: .text("完整回答"), steps: 2))
        XCTAssertEqual(state.messages.count, 2)
        XCTAssertEqual(state.messages.last?.assistantTurn?.text, "完整回答")
        XCTAssertEqual(tokens?.business.knownUsage, usage)
        XCTAssertEqual(tokens?.business.responseCount, 2)
    }

    /// 最终响应已到账时仍要检查 Run 截止，消费事实不能被随后的拒绝抹除。
    func testRetryRetainsDeliveredUsageWhenFinalDeadlineExpires() async throws {
        let recorder = RecoveryRecorder()
        let clock = RecoveryClock()
        let window = try BoneContextWindowBudget(contextWindowTokens: 8_192, source: .runtime)
        let usage = BoneInferenceUsage(inputTokens: 90, outputTokens: 7, cachedInputTokens: nil, reasoningTokens: nil)
        let engine = RecoveryScriptEngine([.failure(.outputTruncated), .success(.finish(.init(text: "完整回答", usage: usage)))],
            budget: window)
        let agent = try makeAgent(engine, recorder: recorder, budget: runBudget(turns: 2),
            recovery: .init(maximumOutputTokens: 2_048) { await recorder.confirm($0, $1) },
            clock: { clock.time }, afterProgress: {
                if case .inferenceResponsePrepared(step: 2, kind: .finish) = $0 { clock.expire() }
            })
        await assertFailure(.budgetExceeded, sending: try await conversation(on: agent))
        let tokens = await agent.currentTokens
        XCTAssertEqual(tokens?.business.requestCount, 2)
        XCTAssertEqual(tokens?.business.knownUsage, usage)
        XCTAssertEqual(tokens?.terminalState, .failed(.budgetExceeded))
    }

    /// 默认策略、非截断错误和受约束请求继续走常规的一次错误诊断。
    func testDefaultOtherErrorsAndConstrainedRequestsDoNotRetry() async throws {
        let wide = try BoneContextWindowBudget(contextWindowTokens: 8_192, source: .runtime)
        let cases: [(Bool, BoneInferenceOutputConstraint?, BoneInferenceTransportError, BoneAgentInferenceFailureDiagnostic)] = [
            (false, nil, .outputTruncated, .outputTruncated), (true, nil, .rateLimited, .rateLimited),
            (true, .enumChoice(["one", "two"]), .outputTruncated, .outputTruncated)
        ]
        for (enabled, constraint, error, diagnostic) in cases {
            let recorder = RecoveryRecorder()
            let engine = RecoveryScriptEngine([.failure(error)], budget: wide)
            let recovery: BoneAgentOutputTruncationRecovery? = enabled
                ? .init(maximumOutputTokens: 2_048, confirm: { await recorder.confirm($0, $1) }) : nil
            let agent = try makeAgent(engine, recorder: recorder, recovery: recovery, includesTool: constraint == nil)
            await assertFailure(.inferenceFailed, sending: try await conversation(on: agent, constraint: constraint))
            let observed = await recorder.snapshot()
            let requests = await engine.requests
            XCTAssertTrue(observed.approvals.isEmpty)
            XCTAssertEqual(observed.failures, [diagnostic])
            XCTAssertEqual(requests.count, 1)
        }
    }

    /// 构造测试专用 Agent，费用直接等于请求的候选输出上限。
    private func makeAgent(_ engine: RecoveryScriptEngine, recorder: RecoveryRecorder, steps: Int = 3,
                           budget: BoneRunBudget? = nil, policy: BoneContextManagementConfiguration? = nil,
                           recovery: BoneAgentOutputTruncationRecovery?,
                           includesTool: Bool = true,
                           clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                           afterProgress: @escaping @Sendable (BoneAgentProgress) -> Void = { _ in }) throws -> BoneAgent {
        BoneAgent(inferenceEngine: engine,
            toolRegistry: try .init(tools: includesTool ? [BoneAnyAgentTool(RecoveryTool(recorder: recorder))] : []),
            toolContext: BoneAgentEmptyContext(), configuration: try .init(maximumSteps: steps, runBudget: budget,
                inferenceCostEstimator: { Int64($0.generationOptions.maximumOutputTokens ?? 0) },
                contextManagement: policy, outputTruncationRecovery: recovery),
            progressSink: .init { await recorder.record($0); afterProgress($0) }, monotonicClock: clock)
    }

    /// 生成具有可重复初始上限的普通会话。
    private func conversation(on agent: BoneAgent, constraint: BoneInferenceOutputConstraint? = nil) async throws -> BoneAgentConversation {
        try await agent.makeConversation(modelID: "fixture", bindingID: "site",
            generationOptions: .init(maximumOutputTokens: 1_024), outputConstraint: constraint)
    }

    /// 根据入参构造可用轮次和费用有界的 Run，工具额度固定为三次。
    private func runBudget(turns: Int, cost: Int64 = 10_000) throws -> BoneRunBudget {
        try .init(maximumInferenceCalls: 3, maximumToolCalls: 3, maximumInputBytes: 100_000, maximumOutputBytes: 100_000,
            maximumTurns: turns, maximumWallClockSeconds: 60, maximumConcurrentToolCalls: 1, maximumEstimatedCostMicrounits: cost)
    }

    /// 构造指定工具数量的正规 Assistant Turn，可附加测试续接数据。
    private func tools(_ count: Int, continuation: BoneInferenceProviderContinuation? = nil) throws -> BoneInferenceResponse {
        let blocks: [BoneInferenceAssistantContent] = (0..<count).map { index in
            .toolCall(.init(id: "tool-\(index)", toolID: RecoveryTool.definition.id, arguments: Data("{}".utf8)))
        }
        return .init(assistantTurn: try .init(content: blocks), finishReason: .toolCalls, usage: nil,
            refusal: nil, providerContinuation: continuation)
    }

    /// 发送测试消息并断言 Run 保留 SDK 的公开错误。
    private func assertFailure(_ expected: BoneAgentError, sending chat: BoneAgentConversation,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do { _ = try await chat.send("问题"); XCTFail("应收到运行错误", file: file, line: line) }
        catch { XCTAssertEqual(error as? BoneAgentError, expected, file: file, line: line) }
    }
}

/// 脚本引擎独立记录推理与计数请求，所有响应均来自可重复的测试脚本。
private actor RecoveryScriptEngine: BoneInferenceEngine, BoneInferenceContextBudgetProviding, BoneInferenceContextTokenCounting {
    typealias Outcome = Result<BoneInferenceResponse, BoneInferenceTransportError>
    nonisolated let nonImageCapabilities: Set<BoneInferenceCapability> = [.text, .toolCalling, .structuredOutput, .constrainedOutput]
    nonisolated let imageGenerator: (any BoneInferenceImageGenerating)? = nil
    private nonisolated let budget: BoneContextWindowBudget?
    private let outcomes: [Outcome]
    private let inputTokens: Int
    private(set) var requests: [BoneInferenceRequest] = []
    private(set) var countedRequests: [BoneInferenceRequest] = []

    init(_ outcomes: [Outcome], budget: BoneContextWindowBudget? = nil, inputTokens: Int = 100) {
        self.outcomes = outcomes; self.budget = budget; self.inputTokens = inputTokens
    }

    nonisolated func contextBudget(for modelID: String) throws -> BoneContextWindowBudget? { budget }

    func countContextTokens(request: BoneInferenceRequest) async throws -> Int {
        countedRequests.append(request)
        return inputTokens
    }

    func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
        let index = requests.count
        requests.append(request)
        guard outcomes.indices.contains(index) else { throw BoneInferenceError.invalidResponse }
        return try outcomes[index].get()
    }
}

/// 原子记录确认额度、失败诊断和实际工具次数，测试无需依赖调用时序。
private actor RecoveryRecorder {
    struct Approval: Equatable, Sendable { let previous: Int; let retry: Int }
    private let approves: Bool
    private var approvals: [Approval] = []
    private var failures: [BoneAgentInferenceFailureDiagnostic] = []
    private var toolExecutions = 0

    init(approves: Bool = true) { self.approves = approves }

    func confirm(_ previous: Int, _ retry: Int) -> Bool {
        approvals.append(.init(previous: previous, retry: retry))
        return approves
    }

    func record(_ progress: BoneAgentProgress) {
        if case let .inferenceFailed(diagnostic) = progress { failures.append(diagnostic) }
    }

    func executeTool() { toolExecutions += 1 }

    func snapshot() -> (approvals: [Approval], failures: [BoneAgentInferenceFailureDiagnostic], toolExecutions: Int) {
        (approvals, failures, toolExecutions)
    }
}

/// 无外部副作用的测试工具，只给录制器增加执行次数并交付空 JSON。
private struct RecoveryTool: BoneAgentTool {
    struct Payload: Codable, Sendable {}
    typealias Input = Payload
    typealias Output = Payload
    typealias Context = BoneAgentEmptyContext
    let recorder: RecoveryRecorder
    static let definition = BoneAgentToolDefinition(id: "recovery.test", version: "1", title: "Recovery test",
        summary: "Returns a synthetic result", wireName: "recovery_test", schemaVersion: 1,
        inputSchema: .object(properties: [:], required: [], additionalProperties: false), impact: .ordinaryPublicRead)
    var definition: BoneAgentToolDefinition { Self.definition }

    func execute(input: Input, context: Context) async throws -> Output {
        await recorder.executeTool()
        return .init()
    }
}

/// 测试用线程安全单调时钟，明确推进到 Run 截止之后。
private final class RecoveryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1

    var time: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func expire() {
        lock.lock(); defer { lock.unlock() }
        value += 61
    }
}
