import Foundation

/// 第一版严格串行 Agent Loop；并发或 sink 重入 Run 会在发布事件前稳定拒绝。
public actor BoneAgent {
    private let inferenceEngine: any BoneInferenceEngine
    private let toolRegistry: BoneAgentToolRegistry
    /// 单次与批量调用始终使用同一目录、授权策略和执行管线。
    private let toolExecutor: BoneAgentToolExecutor
    private let configuration: BoneAgentConfiguration
    private let eventSink: BoneAgentEventSink
    private let progressSink: BoneAgentProgressSink
    private let modelSnapshotSink: BoneAgentModelSnapshotSink
    private let toolScheduler: BoneToolCallScheduler
    private let monotonicClock: @Sendable () -> TimeInterval
    private var isRunning = false
    private var statusReporter: BoneAgentStatusReporter?

    /// Latest in-memory status, including the last terminal state. Nil before the first accepted Run.
    public var currentStatus: BoneAgentStatus? {
        get async { await statusReporter?.current }
    }

    public var currentTokens: BoneAgentTokenSnapshot? {
        get async { await statusReporter?.currentTokens }
    }

    /// monotonicClock 必须返回同一时基的单调 uptime 秒数；默认使用系统时钟。
    /// 自定义时钟主要用于确定性验证协作截止，不改变 Host 的执行/Receipt 生命周期。
    public init(
        inferenceEngine: any BoneInferenceEngine,
        toolRegistry: BoneAgentToolRegistry,
        toolContext: any BoneAgentToolContext,
        configuration: BoneAgentConfiguration,
        eventSink: BoneAgentEventSink = BoneAgentEventSink(),
        progressSink: BoneAgentProgressSink = BoneAgentProgressSink(),
        monotonicClock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        modelSnapshotSink: BoneAgentModelSnapshotSink = BoneAgentModelSnapshotSink()
    ) {

        self.monotonicClock = monotonicClock
        self.modelSnapshotSink = modelSnapshotSink
        self.inferenceEngine = inferenceEngine
        // SDK 自动装配的整理工具也必须使用与模型相同的准入目录。
        let registry = configuration.contextManagement?.modelRequestedCompactionToolIDs.isEmpty == false
            ? toolRegistry.addingContextMaintenanceTool() : toolRegistry
        self.toolRegistry = registry
        self.toolExecutor = .init(registry: registry, context: toolContext, impactPolicy: configuration.toolImpactPolicy,
                                  contextProvider: configuration.toolExecutionContextProvider, pipeline: configuration.toolExecutionPipeline,
                                  progressSink: progressSink, clock: monotonicClock)
        self.configuration = configuration
        self.eventSink = eventSink
        self.progressSink = progressSink
        toolScheduler = configuration.toolScheduler
    }

    /// 便捷装配：将同一 Workflow Agent Step controller 绑定为进度 checkpoint sink。
    public init(
        inferenceEngine: any BoneInferenceEngine,
        toolRegistry: BoneAgentToolRegistry,
        toolContext: any BoneAgentToolContext,
        configuration: BoneAgentConfiguration,
        workflowController: BoneWorkflowAgentStepController,
        eventSink: BoneAgentEventSink = BoneAgentEventSink(),
        modelSnapshotSink: BoneAgentModelSnapshotSink = BoneAgentModelSnapshotSink()
    ) {
        self.init(
            inferenceEngine: inferenceEngine,
            toolRegistry: toolRegistry,
            toolContext: toolContext,
            configuration: configuration,
            eventSink: eventSink,
            progressSink: workflowController.progressSink(),
            modelSnapshotSink: modelSnapshotSink
        )
    }

    /// Host bindingID must identify the exact provider site/account scope or local
    /// runtime configuration. It is not a URL, credential, or authorization grant.
    public func makeConversation(
        modelID: String, bindingID: String, systemMessages: [BoneInferenceMessage] = [],
        generationOptions: BoneInferenceGenerationOptions = .init(),
        outputConstraint: BoneInferenceOutputConstraint? = nil,
        reasoningDisclosure: BoneInferenceReasoningDisclosure = .hidden,
        promptProfile: BonePromptProfile? = nil
    ) throws -> BoneAgentConversation {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        try validateContextMaintenanceTools()
        let compiledSystemMessages = try Self.composePromptMessages(profile: promptProfile, messages: systemMessages)
        let state = BoneAgentConversationState(schemaVersion: 1, id: UUID(), bindingID: bindingID, modelID: modelID,
            tools: toolRegistry.definitions, generationOptions: generationOptions, outputConstraint: outputConstraint,
            reasoningDisclosure: reasoningDisclosure, revision: 0, messages: compiledSystemMessages, summary: nil,
            contextRevision: 0, providerContinuation: nil)
        _ = try state.encoded()
        return BoneAgentConversation(agent: self, state: state)
    }

    /// Import only Host-authenticated private data after verifying no in-flight or
    /// unknown operation exists. An old blob is not evidence that retrying is safe.
    public func restoreConversation(privateState data: Data, modelID: String, bindingID: String,
                                    expectedID: UUID, expectedRevision: UInt64) throws -> BoneAgentConversation {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        try validateContextMaintenanceTools()
        let state = try BoneAgentConversationState.decode(data)
        guard state.id == expectedID, state.revision == expectedRevision else { throw BoneAgentConversationError.invalidState }
        guard state.modelID == modelID, state.bindingID == bindingID else { throw BoneAgentConversationError.bindingMismatch }
        guard state.tools == toolRegistry.definitions else { throw BoneAgentConversationError.toolsChanged }
        if state.summary != nil, configuration.contextManagement == nil { throw BoneAgentConversationError.contextPolicyRequired }
        try validateConversationContinuation(state)
        return BoneAgentConversation(agent: self, state: state)
    }

    func runConversation(state: BoneAgentConversationState, userMessage: BoneInferenceMessage,
                         snapshotContext: BoneAgentModelSnapshotContext?,
                         tokenObserver: BoneAgentTokenSink? = nil) async throws -> BoneAgentConversationCompletion {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        isRunning = true
        defer { isRunning = false }
        try state.validate()
        try validateConversationContinuation(state)
        guard state.tools == toolRegistry.definitions else { throw BoneAgentConversationError.toolsChanged }
        if state.summary != nil, configuration.contextManagement == nil { throw BoneAgentConversationError.contextPolicyRequired }
        let request = BoneInferenceRequest(modelID: state.modelID,
            messages: state.messages + [userMessage],
            generationOptions: state.generationOptions, outputConstraint: state.outputConstraint,
            reasoningDisclosure: state.reasoningDisclosure)
        let completed = try await executeRunUntilBoundary(request: request, boundary: .untilModelFinish,
            snapshotContext: snapshotContext, conversationSeed: state, tokenObserver: tokenObserver)
        guard let next = completed.conversation, case let .modelFinished(output) = completed.boundary.completion else {
            throw BoneAgentConversationError.invalidState
        }
        return .init(state: next, result: .init(output: output, steps: completed.boundary.steps))
    }

    /// 显式 opt-in 的真实实时 Agent 流。缺少逐事件 Provider 能力时 fail closed，
    /// 不把 buffered/non-streaming 结果伪装成 delta。
    public func runEvents(
        request initialRequest: BoneInferenceRequest,
        options: BoneInferenceEventStreamOptions,
        boundary: BoneAgentRunBoundary = .untilModelFinish,
        snapshotContext: BoneAgentModelSnapshotContext? = nil
    ) throws -> BoneAgentEventStream {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        guard initialRequest.responseFormat == .text else { throw BoneAgentError.inferenceFailed }
        guard inferenceEngine is any BoneInferenceEventStreaming else {
            throw BoneAgentError.unsupportedCapability(.streaming)
        }
        let prepared = BoneInferenceRequest(
            modelID: initialRequest.modelID,
            messages: initialRequest.messages,
            availableTools: toolRegistry.definitions,
            generationOptions: initialRequest.generationOptions,
            responseFormat: .text,
            outputConstraint: initialRequest.outputConstraint,
            reasoningDisclosure: initialRequest.reasoningDisclosure
        )
        do {
            let resolved = try inferenceEngine.resolvedCapabilities(for: prepared, invocation: .streaming)
            try BoneInferenceCapabilityValidator.validate(request: prepared, capabilities: resolved.capabilities, invocation: resolved.invocation)
        } catch let BoneInferenceError.unsupportedCapability(capability) {
            throw BoneAgentError.unsupportedCapability(capability)
        } catch {
            throw BoneAgentError.inferenceFailed
        }

        isRunning = true
        let cancellation = BoneAgentStreamCancellationBox()
        let stream = BoneAgentEventStream { [weak self] continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                do {
                    let result = try await self.executeRunUntilBoundary(
                        request: initialRequest,
                        boundary: boundary,
                        snapshotContext: snapshotContext,
                        streamingOverride: true,
                        streamEmitter: { event in _ = continuation.yield(event) },
                        streamOptions: options
                    ).boundary
                    continuation.yield(.completed(result))
                    continuation.finish()
                    await self.releaseStreamingRun()
                } catch {
                    continuation.finish(throwing: error)
                    await self.releaseStreamingRun()
                }
            }
            cancellation.install(task)
            continuation.onTermination = { @Sendable _ in cancellation.cancel() }
        }
        return stream
    }

    /// 带运行身份与本流序号的可选有界入口。要求 Engine 与其 Transport 明确支持流控。
    /// 观察错误不证明外部副作用未执行，不得据此自动重试。旧 runEvents 保持原有契约。
    public func runObservedEvents(
        request initialRequest: BoneInferenceRequest,
        options: BoneInferenceEventStreamOptions,
        buffering: BoneEventBufferLimits = .init(),
        boundary: BoneAgentRunBoundary = .untilModelFinish,
        snapshotContext: BoneAgentModelSnapshotContext? = nil
    ) throws -> BoneAgentObservedEventStream {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        guard initialRequest.responseFormat == .text else { throw BoneAgentError.inferenceFailed }
        guard let controlled = inferenceEngine as? any BoneInferenceFlowControlledEventStreaming else {
            throw BoneEventStreamError.flowControlUnavailable
        }
        try controlled.validateEventFlowControl()
        if let deadline = try BoneInferenceEventStreams.deadlineUptime(options: options),
           deadline <= ProcessInfo.processInfo.systemUptime {
            throw BoneInferenceStreamDeadlineExceeded()
        }
        let prepared = BoneInferenceRequest(
            modelID: initialRequest.modelID, messages: initialRequest.messages,
            availableTools: toolRegistry.definitions, generationOptions: initialRequest.generationOptions,
            responseFormat: .text, outputConstraint: initialRequest.outputConstraint,
            reasoningDisclosure: initialRequest.reasoningDisclosure
        )
        do {
            let resolved = try inferenceEngine.resolvedCapabilities(for: prepared, invocation: .streaming)
            try BoneInferenceCapabilityValidator.validate(
                request: prepared, capabilities: resolved.capabilities, invocation: resolved.invocation
            )
        } catch let BoneInferenceError.unsupportedCapability(capability) {
            throw BoneAgentError.unsupportedCapability(capability)
        } catch {
            throw BoneAgentError.inferenceFailed
        }
        isRunning = true
        let runID = UUID()
        let completion = BoneAgentObservedCompletion()
        let source = BoneInferenceEventStreams.bounded(
            buffering: buffering, payloadSize: { BoneEventPayloadSize.agent($0) }
        ) { [weak self] emit in
            guard let self else { throw CancellationError() }
            try await self.produceObservedRun(runID: runID, request: initialRequest, options: options,
                buffering: buffering, boundary: boundary, snapshotContext: snapshotContext,
                completion: completion, emit: emit)
        }
        return .init(runID: runID, source: source, completion: completion)
    }

    private func produceObservedRun(
        runID: UUID,
        request: BoneInferenceRequest,
        options: BoneInferenceEventStreamOptions,
        buffering: BoneEventBufferLimits,
        boundary: BoneAgentRunBoundary,
        snapshotContext: BoneAgentModelSnapshotContext?,
        completion: BoneAgentObservedCompletion,
        emit: @escaping BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>
    ) async throws {
        defer { isRunning = false }
        let result = try await executeRunUntilBoundary(
            request: request, boundary: boundary, snapshotContext: snapshotContext,
            streamingOverride: true, streamEmitter: emit, streamOptions: options,
            flowScope: .init(runID: runID, buffering: buffering)
        ).boundary
        // 执行成功已经线性化。这里的投递容量失败不得回写成执行失败，也不能再次执行工具。
        let bytes = BoneEventPayloadSize.agent(.completed(result))
        guard bytes >= 0 else { throw BoneEventStreamError.invalidPayloadSize }
        guard bytes <= buffering.maximumEventPayloadBytes else { throw BoneEventStreamError.eventTooLarge }
        completion.store(result)
    }

    public func run(
        modelID: String,
        messages: [BoneInferenceMessage],
        snapshotContext: BoneAgentModelSnapshotContext? = nil,
        promptProfile: BonePromptProfile? = nil
    ) async throws -> BoneAgentRunResult {
        let compiledMessages = try Self.composePromptMessages(profile: promptProfile, messages: messages)
        return try await run(
            request: BoneInferenceRequest(modelID: modelID, messages: compiledMessages),
            snapshotContext: snapshotContext
        )
    }

    /// 将显式业务 Profile 与已有前置 system 消息合并为一条供应商无关的 system 消息。
    /// - Parameters:
    ///   - profile: 可选的业务场景提示词配置。
    ///   - messages: 调用方已经组装的消息序列。
    /// - Returns: Profile 位于最前方、已有 system 约束紧随其后的消息序列。
    /// - Throws: Profile 校验失败时抛出配置错误。
    private static func composePromptMessages(
        profile: BonePromptProfile?,
        messages: [BoneInferenceMessage]
    ) throws -> [BoneInferenceMessage] {
        guard let profile else { return messages }
        return try profile.compose(messages: messages)
    }

    /// 使用调用方的文本生成参数运行传统自治 Agent；保持现有模型终态输出契约。
    public func run(
        request initialRequest: BoneInferenceRequest,
        snapshotContext: BoneAgentModelSnapshotContext? = nil
    ) async throws -> BoneAgentRunResult {
        let result = try await runUntilBoundary(
            request: initialRequest,
            boundary: .untilModelFinish,
            snapshotContext: snapshotContext
        )
        guard case .modelFinished(let output) = result.completion else {
            throw BoneAgentError.inferenceFailed
        }
        return BoneAgentRunResult(output: output, steps: result.steps)
    }

    /// 将一次 Agent Run 的终态提交给 Workflow Agent Step；progressSink 应绑定同一 controller。
    public func runWorkflowStep(
        modelID: String,
        messages: [BoneInferenceMessage],
        controller: BoneWorkflowAgentStepController,
        snapshotContext: BoneAgentModelSnapshotContext? = nil
    ) async throws -> BoneAgentRunResult {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        isRunning = true
        defer { isRunning = false }

        let result: BoneAgentBoundaryResult
        do {
            result = try await executeRunUntilBoundary(
                request: .init(modelID: modelID, messages: messages),
                boundary: .untilModelFinish,
                snapshotContext: snapshotContext
            ).boundary
        } catch {
            try await propagateWorkflowFailure(error, controller: controller)
        }
        // 成功终态提交不在执行 catch 中：提交结果未知时不得再写 failed。
        do { try await controller.finish(.succeeded) }
        catch {
            if await controller.checkpoint.state == .cancelled { throw CancellationError() }
            if await controller.hasUnconfirmedCommit { throw BoneAgentError.toolRecoveryRequired }
            throw error
        }
        guard case .modelFinished(let output) = result.completion else {
            throw BoneAgentError.inferenceFailed
        }
        return .init(output: output, steps: result.steps)
    }

    private func propagateWorkflowFailure(
        _ error: Error,
        controller: BoneWorkflowAgentStepController
    ) async throws -> Never {
        // 先保留副作用恢复分类；正常的已确认取消则不重复写终态。
        if let recovery = error as? BoneAgentError,
           recovery == .toolOutcomeUnknown || recovery == .toolRecoveryRequired {
            if !(await controller.hasUnconfirmedCommit) {
                try? await controller.requireRecovery()
            }
            throw recovery
        }
        if await controller.checkpoint.state == .cancelled { throw CancellationError() }
        if await controller.hasUnconfirmedCommit { throw BoneAgentError.toolRecoveryRequired }
        if let agentError = error as? BoneAgentError {
            switch agentError {
            case .unsupportedCapability, .invalidMaximumSteps, .runAlreadyInProgress: throw agentError
            default: break
            }
        }
        do { try await controller.finish(error is CancellationError ? .cancelled : .failed) }
        catch {
            if await controller.checkpoint.state == .cancelled { throw CancellationError() }
            if await controller.hasUnconfirmedCommit { throw BoneAgentError.toolRecoveryRequired }
            throw error
        }
        throw error
    }

    /// 运行至调用方指定的通用边界；Tool 集合和 continuation 始终由 Runtime 管理。
    /// 快照覆盖能力门禁之后的完整生命周期：门禁本身拒绝时不产出快照。
    public func runUntilBoundary(
        request initialRequest: BoneInferenceRequest,
        boundary: BoneAgentRunBoundary,
        snapshotContext: BoneAgentModelSnapshotContext? = nil
    ) async throws -> BoneAgentBoundaryResult {
        guard !isRunning else { throw BoneAgentError.runAlreadyInProgress }
        isRunning = true
        defer { isRunning = false }
        return try await executeRunUntilBoundary(
            request: initialRequest, boundary: boundary, snapshotContext: snapshotContext
        ).boundary
    }

    /// 调用者持有运行所有权；Workflow 入口还须覆盖最终 checkpoint 提交。
    private func executeRunUntilBoundary(
        request initialRequest: BoneInferenceRequest,
        boundary: BoneAgentRunBoundary,
        snapshotContext: BoneAgentModelSnapshotContext?,
        conversationSeed: BoneAgentConversationState? = nil,
        streamingOverride: Bool = false,
        streamEmitter: BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>? = nil,
        streamOptions: BoneInferenceEventStreamOptions? = nil,
        tokenObserver: BoneAgentTokenSink? = nil,
        flowScope: BoneAgentEventFlowScope? = nil
    ) async throws -> BoneAgentExecutionResult {
        // 每个入口显式建立或清除作用域，防止工具中的嵌套 Agent 继承父 Run 的身份。
        try await BoneEventFlowContext.$current.withValue(flowScope) {
            try await self.executeScopedRunUntilBoundary(request: initialRequest, boundary: boundary,
                snapshotContext: snapshotContext, conversationSeed: conversationSeed,
                streamingOverride: streamingOverride, streamEmitter: streamEmitter,
                streamOptions: streamOptions, tokenObserver: tokenObserver)
        }
    }

    private func executeScopedRunUntilBoundary(
        request initialRequest: BoneInferenceRequest,
        boundary: BoneAgentRunBoundary,
        snapshotContext: BoneAgentModelSnapshotContext?,
        conversationSeed: BoneAgentConversationState?,
        streamingOverride: Bool,
        streamEmitter: BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>?,
        streamOptions: BoneInferenceEventStreamOptions?,
        tokenObserver: BoneAgentTokenSink?
    ) async throws -> BoneAgentExecutionResult {
        let status = BoneAgentStatusReporter(sink: configuration.statusSink,
            tokenSink: .init { [configuration] value in
                await tokenObserver?.receive(value)
                await configuration.tokenSink.receive(value)
            }, clock: monotonicClock, policy: configuration.observationPolicy,
            runID: BoneEventFlowContext.observationID ?? UUID())
        statusReporter = status
        await status.transition(.preparingInput)
        do {
            let result = try await executeRunBody(request: initialRequest, boundary: boundary,
                snapshotContext: snapshotContext, conversationSeed: conversationSeed,
                streamingOverride: streamingOverride, streamEmitter: streamEmitter,
                streamOptions: streamOptions, status: status)
            // Success already crossed its commit boundary; observer cancellation cannot replace it.
            await status.transition(.finished(.succeeded))
            return result
        } catch {
            let terminal: BoneAgentRunTerminalState = error is CancellationError ? .cancelled
                : .failed((error as? BoneAgentError) ?? .inferenceFailed)
            await status.transition(.finished(terminal))
            throw error
        }
    }

    private func executeRunBody(
        request initialRequest: BoneInferenceRequest,
        boundary: BoneAgentRunBoundary,
        snapshotContext: BoneAgentModelSnapshotContext?,
        conversationSeed: BoneAgentConversationState?,
        streamingOverride: Bool,
        streamEmitter: BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>?,
        streamOptions: BoneInferenceEventStreamOptions?,
        status: BoneAgentStatusReporter
    ) async throws -> BoneAgentExecutionResult {
        guard initialRequest.responseFormat == .text else { throw BoneAgentError.inferenceFailed }
        try validateContextMaintenanceTools()
        let preparedInitialRequest = BoneInferenceRequest(
            modelID: initialRequest.modelID,
            messages: initialRequest.messages,
            availableTools: toolRegistry.definitions,
            generationOptions: initialRequest.generationOptions,
            responseFormat: .text,
            outputConstraint: initialRequest.outputConstraint,
            reasoningDisclosure: initialRequest.reasoningDisclosure
        )
        let invocation: BoneInferenceInvocationMode
        if streamingOverride {
            guard inferenceEngine is any BoneInferenceEventStreaming else {
                throw BoneAgentError.unsupportedCapability(.streaming)
            }
            invocation = .streaming
        } else {
            switch configuration.inferenceMode {
            case .nonStreaming: invocation = .nonStreaming
            case .bufferedStreaming(let options):
            guard options.totalTimeout.map({ $0.isFinite && $0 > 0 }) != false,
                  options.deadlineUptime.map({ $0.isFinite }) != false,
                  options.totalTimeout != nil || options.deadlineUptime != nil || configuration.runBudget != nil else {
                throw BoneAgentError.inferenceFailed
            }
            guard inferenceEngine is any BoneInferenceBufferedStreaming else {
                throw BoneAgentError.unsupportedCapability(.streaming)
            }
                invocation = .streaming
            }
        }
        let resolved: BoneResolvedInferenceCapabilities
        do {
            resolved = try inferenceEngine.resolvedCapabilities(
                for: preparedInitialRequest,
                invocation: invocation
            )
            try BoneInferenceCapabilityValidator.validate(
                request: preparedInitialRequest,
                capabilities: resolved.capabilities,
                invocation: resolved.invocation
            )
        } catch let BoneInferenceError.unsupportedCapability(capability) {
            throw BoneAgentError.unsupportedCapability(capability)
        } catch {
            throw BoneAgentError.inferenceFailed
        }
        await eventSink.receive(.runStarted)
        configuration.logging.write(.info, "run.started", context: BoneAgentLogContext(["modelID": preparedInitialRequest.modelID, "messageCount": "\(preparedInitialRequest.messages.count)"]))
        let runStartedAt = monotonicClock()
        var runSnapshot = BoneAgentRunSnapshotBuilder(
            request: preparedInitialRequest,
            resolved: resolved,
            context: snapshotContext,
            startedAt: runStartedAt
        )
        do {
            try await streamEmitter?(.runStarted)
            let runDeadline = configuration.runBudget.map { runStartedAt + $0.maximumWallClockSeconds }
            let budgetMeter = configuration.runBudget.map { BoneRunBudgetMeter(budget: $0, startedAtUptime: runStartedAt) }
            // 恢复仅在普通、无输出约束的会话内启用；Workflow 和独立 Run 沿用原有收口。
            let outputRecovery = conversationSeed != nil && preparedInitialRequest.outputConstraint == nil
                && BoneWorkflowExecutionScopeContext.current == nil ? configuration.outputTruncationRecovery : nil
            var messages = preparedInitialRequest.messages
            var providerContinuation = conversationSeed?.providerContinuation
            var contextSession = BoneContextSession(revision: conversationSeed?.contextRevision ?? 0,
                                                    summary: conversationSeed?.summary, summaryCalls: 0)
            for step in 1...configuration.maximumSteps {
                try Task.checkCancellation()
                await status.transition(.checkingBudget, step: step)
                try Task.checkCancellation()
                configuration.logging.write(.debug, "inference.step.started", context: BoneAgentLogContext(["step": "\(step)", "messageCount": "\(messages.count)"]))
                var nextRequest = BoneInferenceRequest(
                    modelID: preparedInitialRequest.modelID, messages: messages,
                    availableTools: toolRegistry.definitions, generationOptions: preparedInitialRequest.generationOptions,
                    outputConstraint: preparedInitialRequest.outputConstraint, providerContinuation: providerContinuation,
                    reasoningDisclosure: preparedInitialRequest.reasoningDisclosure
                )
                var contextManaged = false
                // 保留本步实际使用的 Host 硬上限，避免恢复时重新查询可能已变化的策略。
                var managedHostBudget: BoneContextWindowBudget?
                if conversationSeed != nil { _ = try BoneContextTurn.split(messages) }
                if let policy = configuration.contextManagement {
                    // 只观察本次 Run 完整执行的结果，初始会话材料不能触发整理。
                    let requestedTools: Set<String> = step > 1 && !policy.modelRequestedCompactionToolIDs.isEmpty
                        && BoneContextMaintenance.wasRequested(in: messages.last)
                        ? policy.modelRequestedCompactionToolIDs : []
                    let prepared: BoneContextSession.Prepared
                    do {
                        let stepPolicy: BoneContextManagementConfiguration
                        if outputRecovery != nil, step < configuration.maximumSteps, let budgetProvider = policy.budgetProvider {
                            try Task.checkCancellation()
                            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
                            managedHostBudget = budgetProvider(nextRequest)
                            stepPolicy = try policy.bindingOutputRecoveryBudget(managedHostBudget)
                        } else {
                            stepPolicy = policy
                        }
                        prepared = try await contextSession.prepare(request: nextRequest, engine: inferenceEngine,
                            policy: stepPolicy, meter: budgetMeter, clock: monotonicClock,
                            activity: { await status.transition($0 == .compacting ? .compactingContext : .summarizingContext, step: step) },
                            observer: status, step: step, modelRequestedToolIDs: requestedTools)
                    } catch is CancellationError { throw CancellationError() }
                    catch let error as BoneRunBudgetError { throw error }
                    catch {
                        await policy.failureSink(BoneContextFailureDiagnostic.classify(error))
                        throw BoneAgentError.contextManagementFailed
                    }
                    contextManaged = prepared.managed
                    messages = prepared.history
                    providerContinuation = prepared.request.providerContinuation
                    nextRequest = prepared.request
                    if let receipt = prepared.receipt {
                        configuration.logging.write(.debug, "context.compaction.committed", context: BoneAgentLogContext([
                            "strategy": receipt.strategy.rawValue, "revision": "\(receipt.resultingRevision)",
                            "removedTurns": "\(receipt.removedTurnCount)", "removedExchanges": "\(receipt.removedToolExchangeCount)", "clampedResults": "\(receipt.clampedToolResultCount)",
                            "tokenReduction": "\(receipt.estimatedRequestTokenReduction)", "fallback": "\(receipt.fallbackUsed)"
                        ]))
                        await policy.receiptSink(receipt)
                    }
                    if contextManaged, !policy.modelRequestedCompactionToolIDs.isEmpty {
                        nextRequest = try await BoneContextMaintenance.addingBudgetFeedback(
                            to: nextRequest, engine: inferenceEngine, meter: budgetMeter,
                            costEstimator: configuration.inferenceCostEstimator, nowUptime: monotonicClock(), observer: status)
                    }
                    try Task.checkCancellation()
                    try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
                }
                if !contextManaged {
                    await status.contextTokens(BoneContextTokenObservation.unmanaged(request: nextRequest, engine: inferenceEngine, step: step))
                }
                let response: BoneInferenceResponse
                do {
                    response = try await infer(request: nextRequest, budgetMeter: budgetMeter, runDeadline: runDeadline,
                        onResponseDelivered: { runSnapshot.record(response: $0) },
                        omitsPrivateRequest: conversationSeed != nil, streamEmitter: streamEmitter,
                        streamOptions: streamOptions, streamStep: step, status: status,
                        defersOutputTruncation: outputRecovery != nil)
                } catch is BoneAgentDeferredOutputTruncation {
                    let recovered = try await recoverTruncatedOutput(request: nextRequest, recovery: outputRecovery,
                        failedStep: step, contextManaged: contextManaged, managedHostBudget: managedHostBudget,
                        budgetMeter: budgetMeter, runDeadline: runDeadline, status: status,
                        onResponseDelivered: { runSnapshot.record(response: $0) })
                    // 恢复结果直接提交到文本终态，因此重试产生的 Tool Call 永远无法进入调度路径。
                    let conversation = try completedConversation(conversationSeed, history: messages,
                        context: contextSession, response: recovered.response, continuation: recovered.continuation ?? providerContinuation)
                    return try await succeedBoundary(completion: .modelFinished(.text(recovered.text)), steps: step + 1,
                        budgetMeter: budgetMeter, snapshot: runSnapshot, conversation: conversation, checksRecoveryDeadline: true)
                }
                try await progressSink.receive(.inferenceResponsePrepared(
                    step: step,
                    kind: response.workflowCheckpointKind
                ))
                try Task.checkCancellation()
                if conversationSeed != nil, let turn = response.terminalAssistantTurn, !turn.toolCalls.isEmpty {
                    let priorIDs = Set(messages.flatMap { $0.assistantTurn?.toolCalls.map(\.id) ?? [] })
                    guard priorIDs.isDisjoint(with: turn.toolCalls.map(\.id)) else { throw BoneAgentConversationError.invalidState }
                }

                switch response {
                case .finish(let finish):
                    return try await succeedBoundary(completion: .modelFinished(.text(finish.text)), steps: step, budgetMeter: budgetMeter, snapshot: runSnapshot, conversation: try completedConversation(conversationSeed, history: messages, context: contextSession, response: response, continuation: providerContinuation))
                case .structured(let structured):
                    return try await succeedBoundary(completion: .modelFinished(.structured(structured.data)), steps: step, budgetMeter: budgetMeter, snapshot: runSnapshot, conversation: try completedConversation(conversationSeed, history: messages, context: contextSession, response: response, continuation: providerContinuation))
                case .toolCall(let call):
                    if contextManaged || conversationSeed != nil
                        || configuration.contextManagement?.modelRequestedCompactionToolIDs.isEmpty == false {
                        messages.append(.assistant(try .init(content: [.toolCall(call)])))
                    }
                    try await executeLegacySingle(call, messages: &messages, budgetMeter: budgetMeter,
                                                  step: step, streamEmitter: streamEmitter, status: status)
                    runSnapshot.toolResultCount += 1
                    if boundary == .afterFirstToolTurn {
                        return try await succeedBoundary(completion: .toolTurnCompleted, steps: step, budgetMeter: budgetMeter, snapshot: runSnapshot)
                    }
                case let .assistantTurn(turn, finishReason, _, refusal, continuation):
                    guard refusal == nil else { throw BoneAgentError.inferenceFailed }
                    let calls = turn.toolCalls
                    switch finishReason {
                    case .stop:
                        guard calls.isEmpty else { throw BoneAgentError.inferenceFailed }
                        if let text = turn.text, turn.structuredOutputs.isEmpty {
                            return try await succeedBoundary(completion: .modelFinished(.text(text)), steps: step, budgetMeter: budgetMeter, snapshot: runSnapshot, conversation: try completedConversation(conversationSeed, history: messages, context: contextSession, response: response, continuation: continuation ?? providerContinuation))
                        }
                        if turn.text == nil,
                           turn.structuredOutputs.count == 1,
                           let structured = turn.structuredOutputs.first {
                            return try await succeedBoundary(completion: .modelFinished(.structured(structured)), steps: step, budgetMeter: budgetMeter, snapshot: runSnapshot, conversation: try completedConversation(conversationSeed, history: messages, context: contextSession, response: response, continuation: continuation ?? providerContinuation))
                        }
                        throw BoneAgentError.inferenceFailed
                    case .toolCalls:
                        guard !calls.isEmpty else { throw BoneAgentError.inferenceFailed }
                        providerContinuation = continuation
                        try await executeTurn(
                            turn,
                            messages: &messages,
                            budgetMeter: budgetMeter,
                            onResultsReceived: { runSnapshot.toolResultCount += $0 },
                            step: step,
                            streamEmitter: streamEmitter, status: status
                        )
                        if boundary == .afterFirstToolTurn {
                            return try await succeedBoundary(completion: .toolTurnCompleted, steps: step, budgetMeter: budgetMeter, snapshot: runSnapshot)
                        }
                    case .length, .contentFilter, .safety, .refusal, .other:
                        throw BoneAgentError.inferenceFailed
                    }
                }
            }
            throw BoneAgentError.stepLimitReached
        } catch is CancellationError {
            configuration.logging.write(.warning, "run.cancelled", context: BoneAgentLogContext(["modelID": preparedInitialRequest.modelID]))
            await eventSink.receive(.runFinished(.cancelled))
            await deliverSnapshot(runSnapshot, terminalState: .cancelled)
            throw CancellationError()
        } catch let error as BoneAgentConversationError {
            configuration.logging.write(.error, "run.failed", context: BoneAgentLogContext(["modelID": preparedInitialRequest.modelID, "error": String(describing: error)]))
            await eventSink.receive(.runFinished(.failed(.inferenceFailed)))
            await deliverSnapshot(runSnapshot, terminalState: .failed(.inferenceFailed))
            throw error
        } catch let error as BoneAgentError {
            configuration.logging.write(.error, "run.failed", context: BoneAgentLogContext(["modelID": preparedInitialRequest.modelID, "error": String(describing: error)]))
            await eventSink.receive(.runFinished(.failed(error)))
            await deliverSnapshot(runSnapshot, terminalState: .failed(error))
            throw error
        } catch is BoneRunBudgetError {
            await eventSink.receive(.runFinished(.failed(.budgetExceeded)))
            await deliverSnapshot(runSnapshot, terminalState: .failed(.budgetExceeded))
            throw BoneAgentError.budgetExceeded
        } catch {
            await eventSink.receive(.runFinished(.failed(.inferenceFailed)))
            await deliverSnapshot(runSnapshot, terminalState: .failed(.inferenceFailed))
            if BoneEventFlowContext.buffering != nil,
               error is BoneEventStreamError || error is BoneInferenceStreamDeadlineExceeded {
                throw error
            }
            throw BoneAgentError.inferenceFailed
        }
    }

    /// 恢复一次已截断文本。只接受完整文本，且只向 Host 询问实际可用的上限。
    private func recoverTruncatedOutput(
        request: BoneInferenceRequest, recovery: BoneAgentOutputTruncationRecovery?, failedStep: Int,
        contextManaged: Bool, managedHostBudget: BoneContextWindowBudget?, budgetMeter: BoneRunBudgetMeter?,
        runDeadline: TimeInterval?, status: BoneAgentStatusReporter, onResponseDelivered: (BoneInferenceResponse) -> Void
    ) async throws -> (response: BoneInferenceResponse, text: String, continuation: BoneInferenceProviderContinuation?) {
        let retry: BoneAgentOutputRetry
        do {
            try Task.checkCancellation()
            try checkBufferedOutputRecoveryDeadline()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            guard let recovery, failedStep < configuration.maximumSteps,
                  let previousLimit = request.generationOptions.maximumOutputTokens,
                  previousLimit > 0, previousLimit < recovery.maximumOutputTokens,
                  let candidate = try await prepareOutputRetry(request: request, previousLimit: previousLimit,
                      recovery: recovery, step: failedStep + 1, contextManaged: contextManaged,
                      managedHostBudget: managedHostBudget, budgetMeter: budgetMeter, status: status) else {
                throw BoneAgentDeferredOutputTruncation()
            }
            if let charge = candidate.budgetCharge {
                try await budgetMeter?.checkInferenceTurn(inputBytes: charge.inputBytes,
                    estimatedCostMicrounits: charge.estimatedCostMicrounits, nowUptime: monotonicClock())
            }
            try Task.checkCancellation()
            try checkBufferedOutputRecoveryDeadline()
            guard try await recovery.confirm(previousLimit, candidate.limit) else {
                throw BoneAgentDeferredOutputTruncation()
            }
            try Task.checkCancellation()
            try checkBufferedOutputRecoveryDeadline()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            retry = candidate
        } catch {
            if error is CancellationError || (error as? BoneInferenceTransportError) == .cancelled {
                throw CancellationError()
            }
            try await failOutputRecovery(.outputTruncated, budgetFailure: error as? BoneRunBudgetError)
        }

        let response: BoneInferenceResponse
        do {
            response = try await infer(request: retry.request, budgetMeter: budgetMeter, runDeadline: runDeadline,
                onResponseDelivered: onResponseDelivered, omitsPrivateRequest: true, streamStep: failedStep + 1,
                status: status, defersOutputTruncation: true, budgetCharge: retry.budgetCharge, retryContext: retry.context)
        } catch is BoneAgentDeferredOutputTruncation {
            try await failOutputRecovery(.outputTruncated)
        }

        // 只验收这次完整交付的文本，连带工具、结构化数据或拒绝的响应均不进入会话。
        let text: String
        let continuation: BoneInferenceProviderContinuation?
        switch response {
        case let .finish(finish):
            text = finish.text
            continuation = nil
        case let .assistantTurn(turn, reason, _, refusal, value):
            if refusal != nil || reason == .safety || reason == .contentFilter || reason == .refusal {
                try await failOutputRecovery(.safetyBlocked)
            }
            guard reason == .stop, turn.toolCalls.isEmpty, turn.structuredOutputs.isEmpty, let finalText = turn.text else {
                try await failOutputRecovery(.invalidResponse)
            }
            text = finalText
            continuation = value
        case .structured, .toolCall:
            try await failOutputRecovery(.invalidResponse)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            try await failOutputRecovery(.invalidResponse)
        }
        try await progressSink.receive(.inferenceResponsePrepared(step: failedStep + 1, kind: response.workflowCheckpointKind))
        return (response, text, continuation)
    }

    /// 基于原请求、精确的管理窗口及引擎硬上限计算恢复请求，期间不压缩历史或修改工具。
    private func prepareOutputRetry(
        request: BoneInferenceRequest, previousLimit: Int, recovery: BoneAgentOutputTruncationRecovery, step: Int,
        contextManaged: Bool, managedHostBudget: BoneContextWindowBudget?, budgetMeter: BoneRunBudgetMeter?,
        status: BoneAgentStatusReporter
    ) async throws -> BoneAgentOutputRetry? {
        let engineBudget = try (inferenceEngine as? any BoneInferenceContextBudgetProviding)?.contextBudget(for: request.modelID)
        let originalProjection = contextManaged ? await status.currentTokens?.context : nil
        let imageCount = request.imageInputs.count
        let budget: BoneContextWindowBudget
        let protocolReserve: Int
        let safetyMargin: Int
        if contextManaged {
            guard let originalProjection, originalProjection.stage == .ready, originalProjection.step == step - 1,
                  originalProjection.modelID == request.modelID, originalProjection.reservedOutputTokens == previousLimit,
                  let window = originalProjection.contextWindowTokens, let input = originalProjection.availableInputTokens,
                  let reserve = originalProjection.protocolReserveTokens, let margin = originalProjection.safetyMarginTokens else { return nil }
            // 增大输出只能减小输入空间，原可用输入额度可作为独立输入上限继续使用。
            let managed = try BoneContextWindowBudget(contextWindowTokens: window, maximumInputTokens: input,
                maximumOutputTokens: managedHostBudget?.maximumOutputTokens.map { min($0, window) }, source: .host)
            budget = try managed.constrained(by: engineBudget)
            protocolReserve = reserve
            safetyMargin = margin
        } else {
            guard let fallback = recovery.contextBudget ?? engineBudget else { return nil }
            budget = try fallback.constrained(by: engineBudget)
            protocolReserve = BoneContextWindowPlanner.defaultProtocolReserveTokens
            let imageMargin = imageCount == 0 ? 0
                : try (inferenceEngine as? any BoneInferenceImageTokenProviding)?.imageInputSafetyMarginTokens(for: request.modelID) ?? 0
            safetyMargin = max(imageMargin, BoneContextWindowPlanner.minimumSafetyMarginTokens, budget.contextWindowTokens / 100)
        }
        let window = budget.contextWindowTokens
        guard protocolReserve < window, safetyMargin < window - protocolReserve else { return nil }
        let usable = window - protocolReserve - safetyMargin
        let ceiling = min(recovery.maximumOutputTokens, budget.maximumOutputTokens ?? recovery.maximumOutputTokens)
        guard ceiling > previousLimit, usable > previousLimit else { return nil }
        let originalInput = try await BoneContextSession.count(request, engine: inferenceEngine)
        try Task.checkCancellation()
        try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
        let inputCeiling = min(budget.maximumInputTokens ?? usable, usable)
        guard originalInput <= inputCeiling else { return nil }
        let limit = min(ceiling, usable - max(1, originalInput))
        guard limit > previousLimit else { return nil }
        let retry = BoneContextSession.replacing(request, messages: request.messages, output: limit)
        let input = try await BoneContextSession.count(retry, engine: inferenceEngine)
        try Task.checkCancellation()
        let availableInput = min(inputCeiling, usable - limit)
        guard input <= availableInput else { return nil }
        let charge: BoneAgentInferenceBudgetCharge? = budgetMeter == nil ? nil
            : try (retry.accountedInputBytes, inferenceCost(for: retry))
        let managedPolicy = originalProjection == nil ? nil : configuration.contextManagement
        let context = BoneAgentContextTokens(modelID: request.modelID, step: step, stage: .ready,
            source: imageCount == 0 && inferenceEngine is any BoneInferenceContextTokenCounting ? .tokenizer : .estimate,
            inputTokens: input, inputTokensBeforeCompaction: originalProjection?.inputTokensBeforeCompaction,
            imageCount: imageCount, contextWindowTokens: window, availableInputTokens: availableInput,
            reservedOutputTokens: limit, protocolReserveTokens: protocolReserve, safetyMarginTokens: safetyMargin,
            compactionTriggerTokens: managedPolicy.map { BoneContextTokenObservation.fraction(availableInput, $0.triggerFraction) },
            compactionTargetTokens: managedPolicy.map { BoneContextTokenObservation.fraction(availableInput, $0.targetFraction) },
            revision: originalProjection?.revision ?? 0)
        return .init(request: retry, limit: limit, budgetCharge: charge, context: context)
    }

    /// 非流式只使用 Run 截止。缓冲流另检查 Host 的绝对截止，确认等待也计入期限。
    private func checkBufferedOutputRecoveryDeadline() throws {
        if case let .bufferedStreaming(options) = configuration.inferenceMode,
           let deadline = options.deadlineUptime, deadline <= ProcessInfo.processInfo.systemUptime {
            throw BoneInferenceStreamDeadlineExceeded()
        }
    }

    /// 恢复失败只报告一次终态分类，并保留 Run 预算的类型化结果。
    private func failOutputRecovery(_ diagnostic: BoneAgentInferenceFailureDiagnostic,
                                    budgetFailure: BoneRunBudgetError? = nil) async throws -> Never {
        try Task.checkCancellation()
        try await progressSink.receive(.inferenceFailed(diagnostic))
        try Task.checkCancellation()
        if let budgetFailure { throw budgetFailure }
        throw BoneAgentError.inferenceFailed
    }

    private func inferUsingEvents(
        request: BoneInferenceRequest,
        options: BoneInferenceEventStreamOptions,
        runDeadline: TimeInterval?,
        streamStep: Int,
        streamEmitter: @escaping BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>,
        status: BoneAgentStatusReporter, inferenceID: UUID
    ) async throws -> BoneInferenceResponse {
        guard let streaming = inferenceEngine as? any BoneInferenceEventStreaming else {
            throw BoneAgentError.unsupportedCapability(.streaming)
        }
        let remaining = runDeadline.map { $0 - monotonicClock() }
        if let remaining, remaining <= 0 { throw BoneRunBudgetError.wallClockLimitReached }
        let runDeadlineUptime = remaining.map { ProcessInfo.processInfo.systemUptime + $0 }
        let effectiveDeadline = [options.deadlineUptime, runDeadlineUptime].compactMap { $0 }.min()
        let effectiveOptions = BoneInferenceEventStreamOptions(
            firstEventTimeout: options.firstEventTimeout,
            idleTimeout: options.idleTimeout,
            maximumBytes: options.maximumBytes,
            totalTimeout: options.totalTimeout,
            deadlineUptime: effectiveDeadline
        )
        let source: BoneInferenceEventSource<BoneInferenceStreamEvent>
        if let buffering = BoneEventFlowContext.buffering {
            guard let controlled = streaming as? any BoneInferenceFlowControlledEventStreaming else {
                throw BoneEventStreamError.flowControlUnavailable
            }
            source = .bounded(controlled.inferenceEvents(request: request, options: effectiveOptions, buffering: buffering))
        } else {
            source = .legacy(streaming.inferenceEvents(request: request, options: effectiveOptions))
        }
        let deadline = BoneEventFlowContext.buffering == nil ? nil
            : try BoneInferenceEventStreams.deadlineUptime(options: effectiveOptions)
        return try await BoneInferenceEventStreams.withDeadline(deadline) {
            try await self.consumeInferenceEvents(source, streamStep: streamStep,
                streamEmitter: streamEmitter, status: status, inferenceID: inferenceID)
        }
    }

    private func consumeInferenceEvents(
        _ source: BoneInferenceEventSource<BoneInferenceStreamEvent>,
        streamStep: Int,
        streamEmitter: @escaping BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>,
        status: BoneAgentStatusReporter,
        inferenceID: UUID
    ) async throws -> BoneInferenceResponse {
        var completed: BoneInferenceDetailedResult?
        var toolIDs: [String: String] = [:]
        for try await event in source {
            guard completed == nil else { throw BoneInferenceError.invalidResponse }
            switch event {
            case let .reasoningStarted(kind):
                await status.streamActivity(.reasoning, id: inferenceID)
                try await streamEmitter(.reasoningStarted(step: streamStep, kind: kind))
            case let .reasoningDelta(text):
                await status.streamActivity(.reasoning, id: inferenceID)
                try await streamEmitter(.reasoningDelta(step: streamStep, text: text))
            case .reasoningCompleted:
                await status.streamReasoningCompleted(id: inferenceID)
                try await streamEmitter(.reasoningCompleted(step: streamStep))
            case let .textDelta(text):
                await status.streamActivity(.generatingResponse, id: inferenceID)
                try await streamEmitter(.textDelta(step: streamStep, text: text))
            case let .toolCallStarted(id, toolID):
                await status.streamActivity(.generatingToolCall, id: inferenceID)
                toolIDs[id] = toolID
                try await streamEmitter(.modelToolCallStarted(step: streamStep, callID: id, toolID: toolID))
            case let .toolArgumentsDelta(id, _):
                // Raw arguments are intentionally not exposed by the Agent stream.
                _ = id
            case let .toolCallCompleted(id):
                guard let toolID = toolIDs[id] else { throw BoneInferenceError.invalidResponse }
                try await streamEmitter(.modelToolCallFinished(step: streamStep, callID: id, toolID: toolID))
            case let .usage(usage):
                await status.streamUsage(usage, id: inferenceID)
                try await streamEmitter(.usage(step: streamStep, usage: usage))
            case let .completed(result):
                await status.streamActivity(.validatingResponse, id: inferenceID)
                guard completed == nil else { throw BoneInferenceError.invalidResponse }
                completed = result
            }
        }
        guard let result = completed else {
            try Task.checkCancellation()
            throw BoneInferenceError.invalidResponse
        }
        return result.response
    }

    private func infer(
        request: BoneInferenceRequest,
        budgetMeter: BoneRunBudgetMeter?,
        runDeadline: TimeInterval?,
        onResponseDelivered: (BoneInferenceResponse) -> Void,
        omitsPrivateRequest: Bool = false,
        streamEmitter: BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>? = nil,
        streamOptions: BoneInferenceEventStreamOptions? = nil,
        streamStep: Int = 0,
        status: BoneAgentStatusReporter,
        defersOutputTruncation: Bool = false,
        budgetCharge: BoneAgentInferenceBudgetCharge? = nil,
        retryContext: BoneAgentContextTokens? = nil
    ) async throws -> BoneInferenceResponse {
        do {
            // 恢复请求沿用确认前已经计量的完整请求与同一 Run 预算。
            await status.transition(.checkingBudget, step: streamStep)
            if let retryContext { await status.contextTokens(retryContext) }
            try Task.checkCancellation()
            // 复用单次请求编码；恢复请求沿用预计费值，私有正文只在日志实际允许时生成。
            let measurement = try BoneInferenceRequestMeasurement(request: request,
                precomputedInputBytes: budgetCharge?.inputBytes, logging: configuration.logging,
                permitsPrivatePayload: configuration.contextManagement == nil && !omitsPrivateRequest)
            configuration.logging.write(.debug, "inference.request", context: BoneAgentLogContext(["modelID": request.modelID, "requestBytes": "\(measurement.inputBytes)", "request": measurement.privatePayload ?? "[omitted]"]))
            let estimatedCostMicrounits = try budgetCharge?.estimatedCostMicrounits
                ?? (budgetMeter == nil ? 0 : inferenceCost(for: request))
            try await budgetMeter?.reserveInferenceTurn(
                inputBytes: measurement.inputBytes,
                estimatedCostMicrounits: estimatedCostMicrounits,
                nowUptime: monotonicClock()
            )
            let inferenceID = await status.beginInference(step: streamStep, modelID: request.modelID)
            let activitySink = BoneInferenceActivitySink { await status.inferenceActivity($0, id: inferenceID) }
            let response: BoneInferenceResponse
            do {
                response = try await BoneInferenceTelemetryReporting.withSink(.init { await status.telemetry($0, id: inferenceID) }) {
                    try await BoneInferenceActivityReporting.withSink(activitySink) { [inferenceEngine, configuration, monotonicClock] in
                    try Task.checkCancellation()
                    try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
                    if let streamEmitter {
                        return try await self.inferUsingEvents(
                            request: request,
                            options: streamOptions ?? .init(),
                            runDeadline: runDeadline,
                            streamStep: streamStep,
                            streamEmitter: streamEmitter, status: status, inferenceID: inferenceID
                        )
                    }
                    switch configuration.inferenceMode {
                    case .nonStreaming:
                        return try await inferenceEngine.infer(request: request)
                    case .bufferedStreaming(let options):
                        guard let streaming = inferenceEngine as? any BoneInferenceBufferedStreaming else {
                            throw BoneAgentError.unsupportedCapability(.streaming)
                        }
                        // 将注入时钟的剩余额度转换为真实 uptime，不逐步重置 Run 预算。
                        let remaining = runDeadline.map { $0 - monotonicClock() }
                        let budgetDeadline = remaining.map { ProcessInfo.processInfo.systemUptime + $0 }
                        let deadline = [options.deadlineUptime, budgetDeadline].compactMap { $0 }.min()
                        if let remaining, remaining <= 0 { throw BoneRunBudgetError.wallClockLimitReached }
                        if let deadline, deadline <= ProcessInfo.processInfo.systemUptime { throw BoneInferenceStreamDeadlineExceeded() }
                        return try await streaming.inferUsingStream(request: request, options: .init(
                            firstEventTimeout: options.firstEventTimeout, idleTimeout: options.idleTimeout,
                            maximumBytes: options.maximumBytes, totalTimeout: options.totalTimeout,
                            deadlineUptime: deadline
                        ))
                    }
                }
                }
                await status.endInference(inferenceID)
            } catch {
                await status.endInference(inferenceID)
                let flowFailure = error is BoneEventStreamError || error is BoneInferenceStreamDeadlineExceeded
                let cancelled = (!flowFailure && Task.isCancelled) || error is CancellationError
                    || (error as? BoneInferenceTransportError) == .cancelled
                await status.finishTokenRequest(inferenceID, state: cancelled ? .cancelled : .failed, usage: nil)
                if cancelled { throw CancellationError() }
                // 只有引擎终态的截断能进入恢复，预算估算或进度回调的错误沿用原有映射。
                if defersOutputTruncation, (error as? BoneInferenceTransportError) == .outputTruncated {
                    throw BoneAgentDeferredOutputTruncation()
                }
                throw error
            }
            // Engine 已交付该响应，Provider 调用已经发生；先记录事实，再做取消、预算与
            // checkpoint 判定，之后任何失败都不能把已计费的响应从记录里抹掉。
            onResponseDelivered(response)
            await status.finishTokenRequest(inferenceID, state: .responseReceived, usage: response.usage)
            await status.transition(.validatingResponse, step: streamStep)
            configuration.logging.write(.debug, "inference.result.validated", context: BoneAgentLogContext(["modelID": request.modelID, "messageCount": "\(request.messages.count)", "responseBytes": (try? JSONEncoder().encode(response)).map { String($0.count) } ?? "unknown"]))
            try Task.checkCancellation()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            try await budgetMeter?.commitInference(outputBytes: JSONEncoder().encode(response).count)
            // 规范化的长度终态也已经产生费用，须在记录响应和扣除输出后才进入恢复。
            if defersOutputTruncation, case .assistantTurn(_, .length, _, nil, _) = response {
                throw BoneAgentDeferredOutputTruncation()
            }
            return response
        } catch BoneInferenceTransportError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoneRunBudgetError {
            throw error
        } catch let truncation as BoneAgentDeferredOutputTruncation {
            throw truncation
        } catch {
            if let shapeError = error as? BoneInferenceProtocolShapeError {
                try await progressSink.receive(.inferenceProtocolShapeFailed(shapeError.diagnostic))
            }
            try await progressSink.receive(.inferenceFailed(Self.inferenceFailureDiagnostic(for: error)))
            if BoneEventFlowContext.buffering != nil,
               error is BoneEventStreamError || error is BoneInferenceStreamDeadlineExceeded {
                throw error
            }
            throw BoneAgentError.inferenceFailed
        }
    }

    /// 预检与实际执行共用同一估算规则，只接受预算支持的非负费用。
    private func inferenceCost(for request: BoneInferenceRequest) throws -> Int64 {
        guard let estimator = configuration.inferenceCostEstimator else { throw BoneRunBudgetError.invalidBudget }
        let cost = try estimator(request)
        guard cost >= 0 else { throw BoneRunBudgetError.invalidBudget }
        return cost
    }

    private static func inferenceFailureDiagnostic(
        for error: Error
    ) -> BoneAgentInferenceFailureDiagnostic {
        if let error = error as? BoneInferenceTransportError {
            switch error {
            case .invalidCredential: return .invalidCredential
            case .invalidConfiguration, .invalidEndpoint, .insecureEndpoint, .reservedHeader:
                return .invalidConfiguration
            case .httpStatus(let status): return .httpStatus(status)
            case .rateLimited: return .rateLimited
            case .quotaExceeded: return .quotaExceeded
            case .unsupportedModel: return .unsupportedModel
            case .safetyBlocked: return .safetyBlocked
            case .outputTruncated: return .outputTruncated
            case .firstEventTimedOut: return .firstEventTimedOut
            case .idleTimedOut: return .idleTimedOut
            case .network: return .network
            case .responseTooLarge, .invalidResponse: return .invalidResponse
            case .cancelled: return .unknown
            }
        }
        if error is BoneInferenceProtocolShapeError { return .invalidResponse }
        if error is BoneInferenceError { return .invalidResponse }
        return .unknown
    }

    private func executeLegacySingle(
        _ call: BoneInferenceToolCall,
        messages: inout [BoneInferenceMessage],
        budgetMeter: BoneRunBudgetMeter?,
        step: Int = 0,
        streamEmitter: BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>? = nil,
        status: BoneAgentStatusReporter
    ) async throws {
        // 单次调用没有调度器，在入口直接把内部中断标记转换为公开错误。
        let tool: BoneAnyAgentTool
        do {
            tool = try await toolExecutor.prepare(call, budgetMeter: budgetMeter)
        } catch is BoneToolBatchAbortError {
            throw BoneAgentError.toolExecutionFailed
        }
        await eventSink.receive(.toolCallStarted)
        configuration.logging.write(.info, "tool.started", context: BoneAgentLogContext(["toolID": call.toolID, "callID": call.id, "argumentBytes": "\(call.arguments.count)"]))
        let output: Data
        do {
            try Task.checkCancellation()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            try await streamEmitter?(.toolExecutionStarted(step: step, callID: call.id, toolID: call.toolID))
            output = try await status.withTool(call, step: step) { [toolExecutor] in
                try await toolExecutor.execute(tool, call: call, budgetMeter: budgetMeter, step: step, status: status)
            }
        } catch {
            await budgetMeter?.releaseConcurrentTool()
            if error is BoneToolBatchAbortError { throw BoneAgentError.toolExecutionFailed }
            throw error
        }
        await budgetMeter?.releaseConcurrentTool()
        do {
            try Task.checkCancellation()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            guard output.count <= BoneInferenceToolResult.maximumResultByteCount else {
                throw BoneAgentError.toolPayloadTooLarge
            }
            try await budgetMeter?.commitTool(resultBytes: output.count)
            try await streamEmitter?(.toolResultReady(step: step, callID: call.id, toolID: call.toolID, isError: false))
            try await progressSink.receive(.toolResultPrepared(step: messages.count + 1, ordinal: 0))
            await eventSink.receive(.toolCallFinished)
            configuration.logging.write(.info, "tool.finished", context: BoneAgentLogContext(["toolID": call.toolID, "callID": call.id, "resultBytes": "\(output.count)"]))
            try Task.checkCancellation()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            let content = try tool.resultContent(output)
            messages.append(.toolResult(try .init(callID: call.id, toolID: call.toolID,
                                                 content: content, isError: false, ordinal: 0)))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoneAgentError {
            throw error
        } catch let error as BoneRunBudgetError {
            throw error
        } catch {
            // Tool 已执行并返回结果；Agent Step 结果提交或组装失败必须走恢复语义，
            // 不得归为 Tool 执行失败，也不允许 Host 直接重试 Tool。
            throw BoneAgentError.toolRecoveryRequired
        }
    }

    /// 执行一个完整 Assistant Tool Turn；已受理的结果数通过 `onResultsReceived` 立即上报，
    /// 因此结果发布中途失败时，已经执行的 Tool 仍然计入快照。
    private func executeTurn(
        _ turn: BoneInferenceAssistantTurn,
        messages: inout [BoneInferenceMessage],
        budgetMeter: BoneRunBudgetMeter?,
        onResultsReceived: (Int) -> Void,
        step: Int = 0,
        streamEmitter: BoneInferenceEventStreams.Emit<BoneAgentStreamEvent>? = nil,
        status: BoneAgentStatusReporter
    ) async throws {
        messages.append(.assistant(turn))
        let results: [BoneInferenceToolResult]
        do {
            results = try await toolScheduler.execute(
                calls: turn.toolCalls,
                definitions: toolRegistry.definitions
            ) { [toolExecutor, eventSink, monotonicClock] call in
                try await status.withTool(call, step: step) {
                    let tool = try await toolExecutor.prepare(call, budgetMeter: budgetMeter)
                    let output: Data
                    do {
                        do {
                            try await streamEmitter?(.toolExecutionStarted(step: step, callID: call.id, toolID: call.toolID))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw BoneToolBatchAbortError.controlPlaneFailure
                        }
                        await eventSink.receive(.toolCallStarted)
                        try Task.checkCancellation()
                        try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
                        output = try await toolExecutor.execute(tool, call: call, budgetMeter: budgetMeter, step: step, status: status)
                    } catch {
                        await budgetMeter?.releaseConcurrentTool()
                        throw error
                    }
                    await budgetMeter?.releaseConcurrentTool()
                    try Task.checkCancellation()
                    try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
                    guard output.count <= BoneInferenceToolResult.maximumResultByteCount else {
                        throw BoneAgentError.toolPayloadTooLarge
                    }
                    try await budgetMeter?.commitTool(resultBytes: output.count)
                    do {
                        try await streamEmitter?(.toolResultReady(step: step, callID: call.id, toolID: call.toolID, isError: false))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw BoneAgentError.toolRecoveryRequired
                    }
                    await eventSink.receive(.toolCallFinished)
                    do { return try tool.resultContent(output) }
                    catch { throw BoneAgentError.toolRecoveryRequired }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoneAgentError {
            throw error
        } catch let error as BoneRunBudgetError {
            throw error
        } catch is BoneToolBatchAbortError {
            // 预执行控制面拒绝（授权、Schema 或 Effect Intent 未持久化）：Tool 未运行，
            // 归类为 Tool 失败是安全的；不得声称“已返回、禁止重试”。
            throw BoneAgentError.toolExecutionFailed
        } catch let error as BoneToolSchedulerError {
            switch error {
            case .missingToolDefinition: throw BoneAgentError.toolNotFound
            case .invalidConcurrencyLimit, .invalidCallOrder, .duplicateToolDefinition:
                throw BoneAgentError.toolExecutionFailed
            }
        } catch let error as BoneInferenceError {
            switch error {
            case .toolResultTooLarge: throw BoneAgentError.toolPayloadTooLarge
            default: throw BoneAgentError.toolExecutionFailed
            }
        } catch {
            throw BoneAgentError.toolExecutionFailed
        }
        // Tool 已执行、结果已受理；此后失败属于结果提交或组装，走恢复语义。
        onResultsReceived(results.count)
        do {
            for result in results {
                try Task.checkCancellation()
                try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
                try await progressSink.receive(.toolResultPrepared(
                    step: messages.count,
                    ordinal: result.ordinal
                ))
            }
            try Task.checkCancellation()
            try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
            messages.append(.toolResults(try .init(results: results)))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as BoneRunBudgetError {
            throw error
        } catch {
            // Tool 已执行、结果已受理；Agent Step 结果提交或组装失败必须走恢复语义，
            // 不得归为 Tool 执行失败，也不允许 Host 直接重试 Tool。
            throw BoneAgentError.toolRecoveryRequired
        }
    }

    /// 校验 SDK 工具身份与 Host 允许精简的工具。配置错误在首次推理前返回。
    private func validateContextMaintenanceTools() throws {
        guard let toolIDs = configuration.contextManagement?.modelRequestedCompactionToolIDs,
              !toolIDs.isEmpty else { return }
        guard toolRegistry.tool(id: BoneContextMaintenance.definition.id)?.isContextMaintenanceTool == true,
              toolIDs.allSatisfy({ id in
                  guard let tool = toolRegistry.tool(id: id), !tool.isContextMaintenanceTool,
                        let impact = tool.definition.impact else { return false }
                  return impact.isLocalReadOnly && impact.dataAccess < .credential
              }) else { throw BoneAgentError.contextManagementFailed }
    }

    private func releaseStreamingRun() {
        isRunning = false
    }

    private func validateConversationContinuation(_ state: BoneAgentConversationState) throws {
        guard let value = state.providerContinuation else { return }
        guard let adapter = inferenceEngine as? any BoneInferenceContextRebinding else {
            // A custom engine owns its opaque continuation validation at infer time.
            return
        }
        let effectiveMessages: [BoneInferenceMessage]
        if let summary = state.summary {
            let head = state.messages.prefix { $0.role == .system }
            effectiveMessages = Array(head) + [try BoneContextSummaryCodec.message(summary)] + state.messages.dropFirst(head.count)
        } else {
            effectiveMessages = state.messages
        }
        do { _ = try adapter.rebindContextContinuation(value, from: effectiveMessages, to: effectiveMessages) }
        catch { throw BoneAgentConversationError.invalidState }
    }

    private func completedConversation(_ seed: BoneAgentConversationState?, history: [BoneInferenceMessage],
                                       context: BoneContextSession, response: BoneInferenceResponse,
                                       continuation: BoneInferenceProviderContinuation?) throws -> BoneAgentConversationState? {
        guard var next = seed else { return nil }
        guard next.revision < UInt64.max, let turn = response.terminalAssistantTurn, turn.toolCalls.isEmpty else {
            throw BoneAgentConversationError.invalidState
        }
        next.messages = history + [.assistant(turn)]
        next.summary = context.summary
        next.contextRevision = context.revision
        next.providerContinuation = continuation
        next.revision += 1
        _ = try next.encoded() // Validate the entire candidate before success is observable.
        try validateConversationContinuation(next)
        return next
    }

    /// runFinished delivery 的开始是成功 Run 的线性化点；此后不再读取取消/截止状态。
    /// 快照在同一个线性化点之后、返回值之前投递，因此调用方拿到结果时快照已交付。
    private func succeedBoundary(
        completion: BoneAgentBoundaryCompletion,
        steps: Int,
        budgetMeter: BoneRunBudgetMeter?,
        snapshot: BoneAgentRunSnapshotBuilder,
        conversation: BoneAgentConversationState? = nil,
        checksRecoveryDeadline: Bool = false
    ) async throws -> BoneAgentExecutionResult {
        try await budgetMeter?.checkWallClock(nowUptime: monotonicClock())
        if checksRecoveryDeadline { try checkBufferedOutputRecoveryDeadline() }
        try Task.checkCancellation()
        await eventSink.receive(.runFinished(.succeeded))
        await deliverSnapshot(snapshot, terminalState: .succeeded)
        return .init(boundary: .init(completion: completion, steps: steps), conversation: conversation)
    }

    /// 终态快照的唯一投递点：必须在返回结果或抛出错误之前 await。
    private func deliverSnapshot(
        _ builder: BoneAgentRunSnapshotBuilder,
        terminalState: BoneAgentRunTerminalState
    ) async {
        await modelSnapshotSink.receive(
            builder.snapshot(
                terminalState: terminalState,
                wallClockSeconds: max(0, monotonicClock() - builder.startedAt)
            )
        )
    }
}

/// 仅在当前 Run 内传播的截断信号，等待恢复有明确结论后才报告进度诊断。
private struct BoneAgentDeferredOutputTruncation: Error {}

/// 同一份恢复请求用于确认前预检和实际计费的字节数及费用估计。
private typealias BoneAgentInferenceBudgetCharge = (inputBytes: Int, estimatedCostMicrounits: Int64)

/// 已校验的原样恢复请求，以及实际承诺的上限、额度与观测数据。
private struct BoneAgentOutputRetry {
    let request: BoneInferenceRequest
    let limit: Int
    let budgetCharge: BoneAgentInferenceBudgetCharge?
    let context: BoneAgentContextTokens
}

/// Run 期间的模型事实累加器；只保存白名单事实，不保存 Prompt、响应正文或 Tool 内容。
private struct BoneAgentRunSnapshotBuilder {
    let request: BoneInferenceRequest
    let resolved: BoneResolvedInferenceCapabilities
    let context: BoneAgentModelSnapshotContext?
    let startedAt: TimeInterval
    var inferenceResponseCount = 0
    var toolResultCount = 0
    var finishReason: BoneInferenceFinishReason?
    var usageByResponse: [BoneInferenceUsage] = []

    /// 记录一次 Engine 已交付响应的可读事实；在取消、预算与 checkpoint 判定之前调用。
    ///
    /// `finishReason` 始终跟随最后一次响应：legacy 单结果形态不携带终止原因，
    /// 因此该次记录会把它重置为 nil（未知），而不是保留上一次 Assistant Turn 的值。
    /// 未报告用量的响应不产生条目，也不按 0 计入合计。
    mutating func record(response: BoneInferenceResponse) {
        inferenceResponseCount += 1
        if let usage = response.usage { usageByResponse.append(usage) }
        switch response {
        case .finish, .structured, .toolCall:
            finishReason = nil
        case let .assistantTurn(_, finishReason, _, _, _):
            self.finishReason = finishReason
        }
    }

    func snapshot(
        terminalState: BoneAgentRunTerminalState,
        wallClockSeconds: TimeInterval?
    ) -> BoneAgentRunModelSnapshot {
        BoneAgentRunModelSnapshot(
            modelID: request.modelID,
            modelDisplayName: context?.modelDisplayName,
            modelAlias: context?.modelAlias,
            providerKind: context?.providerKind,
            invocation: resolved.invocation,
            resolvedCapabilities: resolved.capabilities,
            capabilityProfileSource: context?.capabilityProfile?.source,
            capabilityProfileVerifiedAt: context?.capabilityProfile?.verifiedAt,
            contextLimits: context?.contextLimits,
            catalogVersion: context?.catalogVersion,
            catalogVerifiedAt: context?.catalogVerifiedAt,
            generationOptions: request.generationOptions,
            serverReasoning: context?.serverReasoning,
            usesOutputConstraint: request.outputConstraint != nil,
            availableToolCount: request.availableTools.count,
            terminalState: terminalState,
            finishReason: finishReason,
            inferenceResponseCount: inferenceResponseCount,
            toolResultCount: toolResultCount,
            usageByResponse: usageByResponse,
            wallClockSeconds: wallClockSeconds,
            generatedAt: BoneAgentRunModelSnapshot.currentUTCTimestamp()
        )
    }
}

private extension BoneInferenceResponse {
    var workflowCheckpointKind: BoneAgentInferenceCheckpointKind {
        switch self {
        case .finish: return .finish
        case .structured: return .structured
        case .toolCall: return .toolCall
        case .assistantTurn: return .assistantTurn
        }
    }
}

private struct BoneAgentExecutionResult {
    let boundary: BoneAgentBoundaryResult
    let conversation: BoneAgentConversationState?
}
