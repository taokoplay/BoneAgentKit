import Foundation
import XCTest
import BoneAgentTesting
@testable import BoneAgentKit

final class ModelRequestedContextCompactionTests: XCTestCase {
    /// 用真正的分页工具跑完整对话，检查正文缩减、精确引用回读、预算提示和私有会话恢复。
    func testRequestShortensOldPageAndKeepsReferenceForReread() async throws {
        let source = try BoneToolTextResourceSnapshot(id: "report", version: "v3",
            text: "EXACT-17" + String(repeating: " old result", count: 550))
        let first = try BoneToolTextResourceReadRequest(reference: source.reference, maximumBytes: 4_096)
        let latest = try BoneToolTextResourceReadRequest(reference: source.reference, offset: 4_096, maximumBytes: 32)
        let reread = try BoneToolTextResourceReadRequest(reference: source.reference, maximumBytes: 8)
        let tracking = Tracking()
        let scripted = BoneScriptedInferenceEngine(script: [
            try Self.turn("first", tool: "resource.readText", arguments: JSONEncoder().encode(first)),
            .toolCall(.init(id: "latest", toolID: "resource.readText", arguments: try JSONEncoder().encode(latest))),
            try Self.turn("maintenance", tool: "context.requestCompaction", arguments: Data(#"{"action":"shorten"}"#.utf8)),
            try Self.turn("reread", tool: "resource.readText", arguments: JSONEncoder().encode(reread)),
            .init(text: "EXACT-17")
        ])
        let policy = try Self.policy(ids: ["resource.readText"], tracking: tracking)
        let budget = try BoneRunBudget(maximumInferenceCalls: 5, maximumToolCalls: 4, maximumInputBytes: 100_000,
            maximumOutputBytes: 100_000, maximumTurns: 5, maximumWallClockSeconds: 60,
            maximumConcurrentToolCalls: 1, maximumEstimatedCostMicrounits: 100)
        let agent = try Self.makeAgent(scripted, source: source, policy: policy, tracking: tracking, budget: budget)
        let system = BoneInferenceMessage(role: .system, content: "Check the original before quoting.")
        let userText = "Analyze the report and quote its identifier."
        let conversation = try await agent.makeConversation(modelID: "test", bindingID: "local", systemMessages: [system])
        let answer = try await conversation.send(userText)
        XCTAssertEqual(answer.output, .text("EXACT-17"))

        let requests = await scripted.receivedRequests()
        XCTAssertEqual(requests.count, 5)
        let before = requests[2]
        let after = requests[3]
        XCTAssertEqual(after.messages.filter { $0.role == .system }, [system])
        XCTAssertEqual(after.messages.filter { $0.role == .user }, [.init(role: .user, content: userText)])
        let previousCalls = before.messages.flatMap { $0.assistantTurn?.toolCalls ?? [] }
        let currentCalls = after.messages.flatMap { $0.assistantTurn?.toolCalls ?? [] }
        XCTAssertEqual(previousCalls, Array(currentCalls.dropLast()))
        let firstBefore = try Self.result("first", in: before)
        let firstAfter = try Self.result("first", in: after)
        XCTAssertEqual(try JSONDecoder().decode(BoneToolTextResourcePage.self, from: firstBefore).text.utf8.count, 4_096)
        let projected = try XCTUnwrap(JSONSerialization.jsonObject(with: firstAfter) as? [String: Any])
        let reference = try JSONSerialization.data(withJSONObject: XCTUnwrap(projected["reference"]))
        XCTAssertEqual(try JSONDecoder().decode(BoneToolTextResourceReference.self, from: reference), source.reference)
        XCTAssertEqual(projected["nextOffset"] as? Int, 4_096)
        XCTAssertNil(projected["text"])
        XCTAssertNotNil(projected["contextCompacted"])
        XCTAssertEqual(try Self.result("latest", in: before), try Self.result("latest", in: after))
        XCTAssertEqual(String(decoding: try Self.result("maintenance", in: after), as: UTF8.self), #"{"accepted":true}"#)
        let rereadPage = try JSONDecoder().decode(BoneToolTextResourcePage.self, from: Self.result("reread", in: requests[4]))
        XCTAssertEqual(rereadPage.text, "EXACT-17")
        let reads = await tracking.reads
        let receipts = await tracking.receipts
        XCTAssertEqual(reads, [first, latest, reread])
        XCTAssertEqual(receipts.count, 1)
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertTrue(receipt.modelRequested)
        XCTAssertEqual(receipt.clampedToolResultCount, 1)
        XCTAssertGreaterThan(receipt.estimatedRequestTokenReduction, 1_000)
        XCTAssertTrue(Self.description(in: after)?.contains("2 inference calls, 2 turns") == true)
        XCTAssertNil(Self.description(in: requests[0])?.range(of: "Run budget before"))
        let state = try await conversation.exportPrivateState()
        let saved = try BoneAgentConversationState.decode(state)
        XCTAssertEqual(saved.contextRevision, 1)
        XCTAssertEqual(saved.tools.first { $0.id == "context.requestCompaction" }, BoneContextMaintenance.definition)
        let afterRestoreEngine = BoneScriptedInferenceEngine(script: [.init(text: "continued")])
        let nextAgent = try Self.makeAgent(afterRestoreEngine, source: source, policy: policy, tracking: tracking)
        let restored = try await nextAgent.restoreConversation(privateState: state, modelID: "test", bindingID: "local",
            expectedID: saved.id, expectedRevision: saved.revision)
        let continuation = try await restored.send("Use the existing report.")
        XCTAssertEqual(continuation.output, .text("continued"))
        let finalReadCount = await tracking.reads.count
        XCTAssertEqual(finalReadCount, 3)
    }

    /// 验证默认关闭与未知 ID，确保错误配置无法发送模型请求。
    func testOptInAndConfigurationValidation() async throws {
        let source = try BoneToolTextResourceSnapshot(id: "report", version: "v1", text: "short")
        let tracking = Tracking()
        let normal = BoneScriptedInferenceEngine(script: [.init(text: "done")])
        let off = try Self.makeAgent(normal, source: source, policy: Self.policy(ids: [], tracking: tracking), tracking: tracking)
        _ = try await off.run(modelID: "test", messages: [.init(role: .user, content: "Hello")])
        let requests = await normal.receivedRequests()
        XCTAssertEqual(requests[0].availableTools.map(\.id), ["resource.readText"])

        let engine = BoneScriptedInferenceEngine(script: [.init(text: "unused")])
        let policy = try Self.policy(ids: ["unknown"], tracking: tracking)
        let agent = try Self.makeAgent(engine, source: source, policy: policy, tracking: tracking)
        do {
            _ = try await agent.run(modelID: "test", messages: [.init(role: .user, content: "Hello")])
            XCTFail("Expected configuration rejection")
        } catch { XCTAssertEqual(error as? BoneAgentError, .contextManagementFailed) }
        let rejected = await engine.receivedRequests()
        XCTAssertTrue(rejected.isEmpty)
    }

    /// 装不下的提示应省略，装得下的提示需要体现在真实请求计数中。
    func testBudgetFeedbackUsesFinalRequestCountAndIsOmittedOutsideCapacity() async throws {
        let source = try BoneToolTextResourceSnapshot(id: "report", version: "v1", text: "short")
        let tracking = Tracking()
        for annotatedCount in [100, 101] {
            let engine = CountingEngine(annotatedCount: annotatedCount)
            let policy = try Self.policy(ids: ["resource.readText"], tracking: tracking, window: 128)
            let agent = try Self.makeAgent(engine, source: source, policy: policy, tracking: tracking)
            _ = try await agent.run(modelID: "test", messages: [.init(role: .user, content: "Hello")])
            let sent = await engine.request
            let tokens = await agent.currentTokens?.context
            XCTAssertEqual(Self.description(in: try XCTUnwrap(sent))?.contains("90/100 tokens (measured)"), annotatedCount == 100)
            XCTAssertEqual(tokens?.inputTokens, annotatedCount == 100 ? 100 : 90)
        }
    }

    /// 预算提示的额外费用装不下时，保留可以正常发送的业务请求。
    func testBudgetFeedbackFallsBackWhenCostHeadroomIsExhausted() async throws {
        let source = try BoneToolTextResourceSnapshot(id: "report", version: "v1", text: "short")
        let tracking = Tracking()
        let engine = CountingEngine(annotatedCount: 99)
        let budget = try BoneRunBudget(maximumInferenceCalls: 1, maximumToolCalls: 1, maximumInputBytes: 100_000,
            maximumOutputBytes: 100_000, maximumTurns: 1, maximumWallClockSeconds: 60,
            maximumConcurrentToolCalls: 1, maximumEstimatedCostMicrounits: 1)
        let agent = try Self.makeAgent(engine, source: source,
            policy: Self.policy(ids: ["resource.readText"], tracking: tracking, window: 128),
            tracking: tracking, budget: budget, estimator: { Self.description(in: $0)?.contains("Input before this note") == true ? 2 : 1 })
        let result = try await agent.run(modelID: "test", messages: [.init(role: .user, content: "Hello")])
        XCTAssertEqual(result.output, .text("done"))
        let sent = await engine.request
        XCTAssertFalse(Self.description(in: try XCTUnwrap(sent))?.contains("Input before this note") ?? true)
    }

    /// 两种单独超限的整理应能合并，在同一个 revision 提交有效投影。
    func testRequestedProjectionAlsoFeedsAutomaticTrimming() async throws {
        let tracking = Tracking()
        let policy = try Self.policy(ids: ["resource.readText"], tracking: tracking, window: 628)
        let olderTurn: [BoneInferenceMessage] = [.init(role: .user, content: "Previous user request"),
            .init(role: .assistant, content: String(repeating: "previous data ", count: 115))]
        let current = BoneInferenceMessage(role: .user, content: "Current user request")
        let first = try XCTUnwrap(try Self.turn("older-read", tool: "resource.readText").terminalAssistantTurn)
        let latest = try XCTUnwrap(try Self.turn("latest-read", tool: "resource.readText").terminalAssistantTurn)
        let firstResult = try BoneInferenceMessage.toolResult(.init(callID: "older-read", toolID: "resource.readText",
            content: .text(String(repeating: "old text ", count: 160)), isError: false, ordinal: 0))
        let latestResult = try BoneInferenceMessage.toolResult(.init(callID: "latest-read", toolID: "resource.readText",
            content: .text(String(repeating: "kept text ", count: 110)), isError: false, ordinal: 0))
        let request = BoneInferenceRequest(modelID: "test",
            messages: olderTurn + [current, .assistant(first), firstResult, .assistant(latest), latestResult])
        var session = BoneContextSession()
        let prepared = try await session.prepare(request: request, engine: BoneScriptedInferenceEngine(script: []),
            policy: policy, meter: nil, clock: { 0 }, modelRequestedToolIDs: ["resource.readText"])
        let receipt = try XCTUnwrap(prepared.receipt)
        XCTAssertEqual(receipt.resultingRevision, 1)
        XCTAssertEqual(receipt.removedTurnCount, 1)
        XCTAssertEqual(receipt.clampedToolResultCount, 1)
        XCTAssertTrue(receipt.modelRequested)
        XCTAssertEqual(prepared.history.first, current)
        XCTAssertEqual(prepared.history.last, latestResult)
    }

    /// Host 可按请求跳过管理，也可通过现有执行回调拒绝整理工具。
    func testHostCanSkipContextManagementOrRejectMaintenance() async throws {
        let source = try BoneToolTextResourceSnapshot(id: "report", version: "v1", text: "short")
        let tracking = Tracking()
        let response = try Self.turn("maintenance", tool: "context.requestCompaction",
            arguments: Data(#"{"action":"shorten"}"#.utf8))
        let messages = [BoneInferenceMessage(role: .user, content: "Hello")]
        let skippedEngine = BoneScriptedInferenceEngine(script: [response, .init(text: "done")])
        let skipped = try Self.makeAgent(skippedEngine, source: source,
            policy: .init(budgetProvider: { _ in nil }, modelRequestedCompactionToolIDs: ["resource.readText"]),
            tracking: tracking)
        let result = try await skipped.run(modelID: "test", messages: messages)
        XCTAssertEqual(result.output, .text("done"))
        let sent = await skippedEngine.receivedRequests()
        XCTAssertEqual(sent.count, 2)
        XCTAssertFalse(Self.description(in: sent[1])?.contains("Input before this note") ?? true)

        let rejectedEngine = BoneScriptedInferenceEngine(script: [response])
        let rejected = try Self.makeAgent(rejectedEngine, source: source,
            policy: Self.policy(ids: ["resource.readText"], tracking: tracking), tracking: tracking,
            toolContextProvider: { _, _ in throw BoneWorkflowToolExecutionError.authorizationRejected })
        do {
            _ = try await rejected.run(modelID: "test", messages: messages)
            XCTFail("Expected the Host to deny maintenance")
        } catch { XCTAssertEqual(error as? BoneAgentError, .toolExecutionFailed) }
        let refusedRequests = await rejectedEngine.receivedRequests()
        let receipts = await tracking.receipts
        XCTAssertEqual(refusedRequests.count, 1)
        XCTAssertTrue(receipts.isEmpty)
    }

    /// 创建带显式容量和工具选择的策略，记录只含元数据的整理回执。
    private static func policy(ids: Set<String>, tracking: Tracking, window: Int = 16_384) throws -> BoneContextManagementConfiguration {
        let budget = try BoneContextWindowBudget(contextWindowTokens: window, maximumOutputTokens: 28, source: .host)
        return try .init(budgetProvider: { _ in budget }, triggerFraction: 0.95, protocolReserveTokens: 0,
            safetyMarginTokens: 0, receiptSink: { await tracking.record($0) }, modelRequestedCompactionToolIDs: ids)
    }

    /// 组装真正的文本读取工具，每次调用记录和校验 Host 实际获得的版本引用。
    private static func makeAgent(_ engine: any BoneInferenceEngine, source: BoneToolTextResourceSnapshot,
                                  policy: BoneContextManagementConfiguration, tracking: Tracking,
                                  budget: BoneRunBudget? = nil,
                                  estimator: @escaping BoneInferenceCostEstimator = { _ in 1 },
                                  toolContextProvider: BoneWorkflowToolExecutionContextProvider? = nil) throws -> BoneAgent {
        let reader = BoneToolTextResourceReadTool<BoneAgentEmptyContext>(reader: .init { request, _ in
            let page = try source.page(for: request)
            await tracking.record(request)
            return page
        })
        return try BoneAgentBuilder(inferenceEngine: engine).withTool(reader).withConfiguration(.init(maximumSteps: 6,
            runBudget: budget, toolImpactPolicy: .init(maximumAllowed: type(of: reader).definition.requiredImpact()),
            inferenceCostEstimator: estimator, toolExecutionContextProvider: toolContextProvider, contextManagement: policy)).build()
    }

    /// 创建一个包含可报告用量的现代 Tool Turn，执行传统结果与批次结果的混合历史。
    private static func turn(_ id: String, tool: String, arguments: Data = Data("{}".utf8)) throws -> BoneInferenceResponse {
        .assistantTurn(turn: try .init(content: [.toolCall(.init(id: id, toolID: tool, arguments: arguments))]),
            finishReason: .toolCalls, usage: .init(inputTokens: 12, outputTokens: 3, cachedInputTokens: nil, reasoningTokens: nil),
            refusal: nil, providerContinuation: nil)
    }

    /// 在真实请求中按调用身份找到保留的 JSON 正文。
    private static func result(_ id: String, in request: BoneInferenceRequest) throws -> Data {
        let result = request.messages.compactMap { try? $0.requiredToolResults() }.flatMap(\.results)
            .first { $0.callID == id }
        return try XCTUnwrap(result?.legacyResult)
    }

    /// 读取本轮描述中的预算提示，身份来自固定工具目录。
    private static func description(in request: BoneInferenceRequest) -> String? {
        request.availableTools.first { $0.id == "context.requestCompaction" }?.summary
    }

    /// 记录实际读取与压缩回执，确保断言覆盖执行而非仅检查工具定义。
    private actor Tracking {
        private(set) var reads: [BoneToolTextResourceReadRequest] = []
        private(set) var receipts: [BoneContextCompactionReceipt] = []
        func record(_ request: BoneToolTextResourceReadRequest) { reads.append(request) }
        func record(_ receipt: BoneContextCompactionReceipt) { receipts.append(receipt) }
    }

    /// 模拟按最终工具描述计数的引擎，精确控制恰好装下与超限一 Token 的边界。
    private actor CountingEngine: BoneInferenceEngine, BoneInferenceContextTokenCounting {
        nonisolated let nonImageCapabilities: Set<BoneInferenceCapability> = [.text, .toolCalling]
        nonisolated let imageGenerator: (any BoneInferenceImageGenerating)? = nil
        let annotatedCount: Int
        private(set) var request: BoneInferenceRequest?
        init(annotatedCount: Int) { self.annotatedCount = annotatedCount }
        func countContextTokens(request: BoneInferenceRequest) async throws -> Int {
            ModelRequestedContextCompactionTests.description(in: request)?.contains("Input before this note") == true ? annotatedCount : 90
        }
        func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
            self.request = request
            return .init(text: "done")
        }
    }
}
