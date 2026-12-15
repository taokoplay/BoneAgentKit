import Foundation

/// 模型可以申请整理自己的请求上下文，SDK 只替换 Host 许可的旧工具正文。
enum BoneContextMaintenance {
    /// 单一显式操作，让 Provider 使用正常带参数的 Tool Call 编码。
    private static let schema: BoneToolSchema = .object(
        properties: ["action": .string(enumValues: ["shorten"], minimumLength: nil, maximumLength: nil)],
        required: ["action"], additionalProperties: false
    )

    /// 固定定义供 Registry、调度器和私有会话验证共同使用。
    static let definition = BoneAgentToolDefinition(
        id: "context.requestCompaction", version: "1.0.0", title: "申请整理上下文",
        summary: "After a subtask, request shortening of older re-readable tool results. Recent results and the current request stay. Call only when older details are no longer needed. If needed later, call the original reader again. Accepted means queued for the next request.",
        wireName: "context_request_compaction", schemaVersion: 1,
        inputSchema: schema,
        impact: .init(dataAccess: .none, externalTransmission: .none, stateChange: .none,
                      economic: .none, userVisible: .none, permissionChange: .none)
    )

    /// 历史正文被精简时发给模型的标记。读取仍经过原工具的权限与版本校验。
    private static let marker = "[context-compacted: re-read with the original tool arguments if needed]"

    /// 只有本轮已成功返回的 SDK 工具结果才能触发下一次整理。
    static func wasRequested(in lastMessage: BoneInferenceMessage?) -> Bool {
        guard let lastMessage, lastMessage.role == .tool,
              let batch = try? lastMessage.requiredToolResults() else { return false }
        return batch.results.contains { $0.toolID == definition.id && !$0.isError }
    }

    /// 保留原始调用、用户消息和最近的业务交换，仅缩短合格结果的正文。
    /// - Parameters:
    ///   - messages: 已完成 Tool Call/Result 配对的原始历史。
    ///   - toolIDs: Host 允许精简且声明为本地只读的工具 ID。
    ///   - keepRecent: 最近必须原样保留的业务工具交换数量。
    /// - Returns: 候选历史及实际替换的结果数。
    static func shorten(
        _ messages: [BoneInferenceMessage], toolIDs: Set<String>, keepRecent: Int
    ) throws -> (messages: [BoneInferenceMessage], count: Int) {
        guard let currentUser = messages.lastIndex(where: { $0.role == .user }) else { return (messages, 0) }
        // 从最近的交换向前扫描。纯整理请求不占用受保护的业务交换名额。
        var remainingProtected = keepRecent
        var history = messages
        var count = 0
        for index in messages.indices.dropFirst(currentUser + 1).reversed() {
            guard messages[index].role == .tool,
                  messages[index - 1].assistantTurn?.toolCalls.contains(where: { $0.toolID != definition.id }) == true,
                  index + 1 == messages.count || messages[index + 1].role != .tool else { continue }
            if remainingProtected > 0 {
                remainingProtected -= 1
                continue
            }
            // 同一交换可能含多个结果。原子替换所有合格正文，其余结果和顺序原样保留。
            let batch = try messages[index].requiredToolResults()
            var replacements = batch.results
            var changed = 0
            for resultIndex in replacements.indices {
                let result = replacements[resultIndex]
                guard !result.isError, toolIDs.contains(result.toolID),
                      let content = shortened(result.content) else { continue }
                replacements[resultIndex] = try .init(callID: result.callID, toolID: result.toolID,
                                                       content: content, isError: false, ordinal: result.ordinal)
                changed += 1
            }
            guard changed > 0 else { continue }
            history[index] = if messages[index].toolResult != nil {
                .toolResult(replacements[0])
            } else {
                .toolResults(try .init(results: replacements))
            }
            count += changed
        }
        return (history, count)
    }

    /// 缩短纯文本或 JSON 根对象的 text 字段；JSON 的引用、页码、游标及其他字段原样保留。
    private static func shortened(_ content: BoneToolResultContent) -> BoneToolResultContent? {
        switch content {
        case .text(let text):
            return text.utf8.count > marker.utf8.count ? .text(marker) : nil
        case .json(let data):
            guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  object["contextCompacted"] == nil,
                  let text = object["text"] as? String, text.utf8.count > marker.utf8.count else { return nil }
            object.removeValue(forKey: "text")
            object["contextCompacted"] = marker
            guard let replacement = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  replacement.count < data.count else { return nil }
            return .json(replacement)
        case .multimodal:
            return nil
        }
    }

    /// 用同一工具身份附加本轮数值提示，供真实请求计数。Registry 使用固定定义。
    private static func annotatedDefinition(_ note: String) -> BoneAgentToolDefinition {
        .init(id: definition.id, version: definition.version, title: definition.title,
              summary: definition.summary + " " + note, wireName: "context_request_compaction", schemaVersion: 1,
              inputSchema: schema, impact: definition.impact)
    }

    /// 上下文或 Run 额度接近阈值时，构造本轮工具描述并测量最终请求。
    /// 参数只读取安全统计与现有额度，空间不足时返回原请求，描述不会写入会话目录。
    static func addingBudgetFeedback(
        to request: BoneInferenceRequest, engine: any BoneInferenceEngine, meter: BoneRunBudgetMeter?,
        costEstimator: BoneInferenceCostEstimator?, nowUptime: TimeInterval, observer: BoneAgentStatusReporter
    ) async throws -> BoneInferenceRequest {
        guard let stats = await observer.currentTokens, let context = stats.context,
              let input = context.inputTokens, let capacity = context.availableInputTokens,
              let target = context.compactionTargetTokens else { return request }
        let runBudget = await meter?.modelBudgetFeedback(nowUptime: nowUptime)
        guard input >= target || runBudget != nil else { return request }
        let countLabel = context.source == .tokenizer ? "measured" : "estimated"
        var note = "Input before this note: \(input)/\(capacity) tokens (\(countLabel))."
        if let usage = stats.total.knownUsage {
            let coverage = stats.total.isComplete ? "Reported" : "Partial reported"
            note += " \(coverage) run totals: \(usage.inputTokens) input, \(usage.outputTokens) output tokens."
        }
        if let runBudget { note += " " + runBudget }
        let annotated = BoneInferenceRequest(
            modelID: request.modelID, messages: request.messages,
            availableTools: request.availableTools.map { $0.id == definition.id ? annotatedDefinition(note) : $0 },
            generationOptions: request.generationOptions, responseFormat: request.responseFormat,
            outputConstraint: request.outputConstraint, providerContinuation: request.providerContinuation,
            reasoningDisclosure: request.reasoningDisclosure
        )
        try Task.checkCancellation()
        let count: Int
        do { count = try await BoneContextSession.count(annotated, engine: engine) }
        catch is CancellationError { throw CancellationError() }
        catch let error as BoneRunBudgetError { throw error }
        catch { return request }
        try Task.checkCancellation()
        guard count <= capacity else { return request }
        if let meter {
            guard let costEstimator, let cost = try? costEstimator(annotated),
                  let bytes = try? annotated.accountedInputBytes,
                  await meter.fitsInferencePayload(bytes: bytes, cost: cost) else { return request }
        }
        await observer.contextTokens(context.replacingReadyInputCount(count))
        return annotated
    }
}
