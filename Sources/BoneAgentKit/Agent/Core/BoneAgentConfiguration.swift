import Foundation

/// 第一版 Agent Runtime 配置；每次 infer 消耗一步，Tool 执行不额外消耗。
public typealias BoneInferenceCostEstimator = @Sendable (BoneInferenceRequest) throws -> Int64
public typealias BoneWorkflowToolExecutionContextProvider = @Sendable (
    BoneInferenceToolCall,
    BoneAgentToolDefinition
) async throws -> BoneWorkflowToolExecutionContext?

/// 流式只在完整结果返回后进入 Tool 执行；失败不自动回退。
public enum BoneAgentInferenceMode: Sendable {
    case nonStreaming
    case bufferedStreaming(BoneInferenceEventStreamOptions)
}

/// 普通会话的单次截断恢复策略，只有 Host 明确同意才会再次请求模型。
public struct BoneAgentOutputTruncationRecovery: Sendable {
    /// 允许请求的输出 Token 上限，运行时还会按实际上下文收紧。
    let maximumOutputTokens: Int
    /// 未管理上下文时可使用的 Host 容量，受引擎已知限制约束。
    let contextBudget: BoneContextWindowBudget?
    /// 返回 Host 对本次确切上限变更的决定，取消可通过抛错传回。
    let confirm: @Sendable (_ previousLimit: Int, _ retryLimit: Int) async throws -> Bool

    /// 配置恢复上限、可选的 Host 窗口和需要等待的用户交互回调。
    public init(
        maximumOutputTokens: Int,
        contextBudget: BoneContextWindowBudget? = nil,
        confirm: @escaping @Sendable (_ previousLimit: Int, _ retryLimit: Int) async throws -> Bool
    ) {
        self.maximumOutputTokens = maximumOutputTokens
        self.contextBudget = contextBudget
        self.confirm = confirm
    }
}

extension BoneContextManagementConfiguration {
    /// 固定本步 Host 预算，让上下文规划与恢复共用一次预算查询的结果。
    func bindingOutputRecoveryBudget(_ budget: BoneContextWindowBudget?) throws -> Self {
        try Self(budgetProvider: { _ in budget }, summarizer: summarizer,
            triggerFraction: triggerFraction, targetFraction: targetFraction,
            preferredOutputTokens: preferredOutputTokens, protocolReserveTokens: protocolReserveTokens,
            safetyMarginTokens: safetyMarginTokens, minimumRecentTurnCount: minimumRecentTurnCount,
            toolResultPolicy: toolResultPolicy, maximumSummaryOutputTokens: maximumSummaryOutputTokens,
            maximumSummaryCallsPerRun: maximumSummaryCallsPerRun, fallbackToTrimming: fallbackToTrimming,
            minimumRecentToolExchangeCount: minimumRecentToolExchangeCount, failureSink: failureSink,
            summaryAttemptSink: summaryAttemptSink, receiptSink: receiptSink,
            modelRequestedCompactionToolIDs: modelRequestedCompactionToolIDs)
    }
}

public struct BoneAgentConfiguration: Sendable {
    public let inferenceMode: BoneAgentInferenceMode
    public let maximumSteps: Int
    /// Optional provider-neutral context management. Nil preserves legacy behavior.
    public let contextManagement: BoneContextManagementConfiguration?
    public let toolSchedulingMode: BoneToolSchedulingMode
    public let toolFailureStrategy: BoneToolFailureStrategy
    public let runBudget: BoneRunBudget?
    public let toolImpactPolicy: BoneToolImpactPolicy?
    public let inferenceCostEstimator: BoneInferenceCostEstimator?
    public let toolExecutionPipeline: BoneWorkflowToolExecutionPipeline
    public let toolExecutionContextProvider: BoneWorkflowToolExecutionContextProvider?
    public let logging: BoneAgentLoggerConfiguration
    /// Content-free runtime observation shared by every Agent invocation mode.
    public let statusSink: BoneAgentStatusSink
    public let tokenSink: BoneAgentTokenSink
    public let observationPolicy: BoneAgentObservationPolicy
    /// 默认关闭。非正数上限不具备恢复资格。
    public let outputTruncationRecovery: BoneAgentOutputTruncationRecovery?
    /// 初始化时完成校验的 Tool 调度器，供 Agent 直接复用既有不变量。
    let toolScheduler: BoneToolCallScheduler

    public init(
        maximumSteps: Int,
        toolSchedulingMode: BoneToolSchedulingMode = .serial,
        toolFailureStrategy: BoneToolFailureStrategy = .failFast,
        runBudget: BoneRunBudget? = nil,
        toolImpactPolicy: BoneToolImpactPolicy? = nil,
        inferenceCostEstimator: BoneInferenceCostEstimator? = nil,
        toolExecutionPipeline: BoneWorkflowToolExecutionPipeline = .init(),
        toolExecutionContextProvider: BoneWorkflowToolExecutionContextProvider? = nil,
        logging: BoneAgentLoggerConfiguration = .init(),
        inferenceMode: BoneAgentInferenceMode = .nonStreaming,
        contextManagement: BoneContextManagementConfiguration? = nil,
        statusSink: BoneAgentStatusSink = .init(),
        tokenSink: BoneAgentTokenSink = .init(),
        observationPolicy: BoneAgentObservationPolicy = .init(),
        outputTruncationRecovery: BoneAgentOutputTruncationRecovery? = nil
    ) throws {
        guard maximumSteps > 0 else {
            throw BoneAgentError.invalidMaximumSteps
        }
        let toolScheduler = try BoneToolCallScheduler(
            mode: toolSchedulingMode,
            failureStrategy: toolFailureStrategy
        )
        self.inferenceMode = inferenceMode
        self.maximumSteps = maximumSteps
        self.contextManagement = contextManagement
        self.statusSink = statusSink
        self.tokenSink = tokenSink
        self.observationPolicy = observationPolicy
        self.outputTruncationRecovery = outputTruncationRecovery
        self.toolSchedulingMode = toolSchedulingMode
        self.toolFailureStrategy = toolFailureStrategy
        self.runBudget = runBudget
        self.toolImpactPolicy = toolImpactPolicy
        self.inferenceCostEstimator = inferenceCostEstimator
        self.toolExecutionPipeline = toolExecutionPipeline
        self.toolExecutionContextProvider = toolExecutionContextProvider
        self.logging = logging
        self.toolScheduler = toolScheduler
    }
}
