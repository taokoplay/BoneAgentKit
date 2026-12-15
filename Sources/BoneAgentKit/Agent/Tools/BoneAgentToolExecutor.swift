import Foundation

/// 单次与批量调用共用的工具准入和执行逻辑。事件顺序、结果发布、并发槽释放由调用方管理。
struct BoneAgentToolExecutor: Sendable {
    /// 与模型可见目录一致的工具索引。
    let registry: BoneAgentToolRegistry
    /// 宿主提供的实际工具上下文，不进入模型消息。
    let context: any BoneAgentToolContext
    /// 准入时检查的影响上限，缺省只允许无需宿主授权的工具。
    let impactPolicy: BoneToolImpactPolicy?
    /// 提供本次调用对应的授权及副作用身份。
    let contextProvider: BoneWorkflowToolExecutionContextProvider?
    /// 统一执行授权消费、意图持久化与回执提交。
    let pipeline: BoneWorkflowToolExecutionPipeline
    /// 仅上报工具身份和安全的 Schema 诊断。
    let progressSink: BoneAgentProgressSink
    /// 与当前 Run 的预算共用单调时钟。
    let clock: @Sendable () -> TimeInterval

    /// 校验模型调用并预留预算，成功返回本次唯一可执行的工具，失败不占用并发槽。
    func prepare(_ call: BoneInferenceToolCall, budgetMeter: BoneRunBudgetMeter?) async throws -> BoneAnyAgentTool {
        guard call.arguments.count <= BoneInferenceToolCall.maximumArgumentsByteCount else {
            throw BoneAgentError.toolPayloadTooLarge
        }
        try Task.checkCancellation()
        guard let tool = registry.tool(id: call.toolID) else { throw BoneAgentError.toolNotFound }
        // 目录或授权策略错误是宿主配置问题，不是模型可以更正的参数错误。
        let mismatch: BoneToolSchemaMismatch?
        do {
            let impact = try tool.definition.requiredImpact()
            if let impactPolicy {
                try impactPolicy.authorize(impact)
            } else if impact.requiresHostAuthorization {
                throw BoneToolPolicyError.impactExceedsHostPolicy
            }
            guard let schema = tool.definition.inputSchema else { throw BoneToolSchemaError.missingInputSchema }
            try BoneToolSchemaValidator.validateDefinition(schema)
            mismatch = BoneToolSchemaValidator.firstMismatch(arguments: call.arguments, against: schema)
        } catch {
            throw BoneToolBatchAbortError.controlPlaneFailure
        }
        try await hostPreparation {
            if let mismatch {
                try await progressSink.receive(.toolArgumentsRejected(toolID: call.toolID, mismatch: mismatch))
            } else {
                try await progressSink.receive(.toolExecutionPrepared(toolID: call.toolID))
            }
        }
        if mismatch != nil { throw BoneAgentError.toolArgumentsInvalid }
        try await budgetMeter?.reserveToolExecution(argumentsBytes: call.arguments.count, nowUptime: clock())
        return tool
    }

    /// 返回宿主准备操作的值。拒绝时保留取消、预算和恢复分类，其他失败禁止被 collectAll 收集。
    private func hostPreparation<Value: Sendable>(_ operation: () async throws -> Value) async throws -> Value {
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoneRunBudgetError {
            throw error
        } catch let error as BoneAgentError where error != .toolExecutionFailed && error != .toolArgumentsInvalid {
            throw error
        } catch BoneWorkflowToolExecutionError.cancelledBeforeExecution {
            throw CancellationError()
        } catch BoneWorkflowToolExecutionError.outcomeUnknown {
            throw BoneAgentError.toolOutcomeUnknown
        } catch BoneWorkflowToolExecutionError.recoveryRequired {
            throw BoneAgentError.toolRecoveryRequired
        } catch {
            throw BoneToolBatchAbortError.controlPlaneFailure
        }
    }

    /// 使用已准入的工具和调用执行管线，按当前步骤计时并返回原始结果；保留未知副作用和待恢复语义。
    func execute(_ tool: BoneAnyAgentTool, call: BoneInferenceToolCall, budgetMeter: BoneRunBudgetMeter?,
                 step: Int, status: BoneAgentStatusReporter) async throws -> Data {
        // 授权上下文生成失败与工具本身执行失败使用不同的收集规则。
        let executionContext = try await hostPreparation { try await contextProvider?(call, tool.definition) }
        do {
            try Task.checkCancellation()
            try await budgetMeter?.checkWallClock(nowUptime: clock())
            return try await pipeline.execute(arguments: call.arguments, definition: tool.definition, context: executionContext) { [context, clock] in
                try await status.measureTool(call, step: step) {
                    try Task.checkCancellation()
                    try await budgetMeter?.checkWallClock(nowUptime: clock())
                    return try await tool.execute(input: call.arguments, context: context)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoneRunBudgetError {
            throw error
        } catch let error as BoneWorkflowToolExecutionError {
            switch error {
            case .cancelledBeforeExecution: throw CancellationError()
            case .toolExecutionFailed: throw BoneAgentError.toolExecutionFailed
            case .outcomeUnknown: throw BoneAgentError.toolOutcomeUnknown
            case .recoveryRequired: throw BoneAgentError.toolRecoveryRequired
            case .invalidContext, .identityMismatch, .pipelineUnavailable, .authorizationRejected, .effectStoreRejected:
                throw BoneToolBatchAbortError.controlPlaneFailure
            }
        } catch let error as BoneAgentToolError {
            switch error.safeReason {
            case .toolNotFound: throw BoneAgentError.toolNotFound
            case .invalidArguments: throw BoneAgentError.toolExecutionFailed
            case .invalidContext: throw BoneToolBatchAbortError.controlPlaneFailure
            }
        } catch {
            throw BoneAgentError.toolExecutionFailed
        }
    }
}
