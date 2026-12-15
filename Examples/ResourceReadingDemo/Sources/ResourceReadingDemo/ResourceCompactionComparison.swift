import Foundation
import BoneAgentKit

/// CLI 与 iOS 共用的离线对照，验证 SDK 主动精简旧页后仍能按版本回读并逐字引用。
enum ResourceCompactionComparison {
    /// 调用方未提供数据时使用的合成账本数值。
    static let defaultValues: [Int] = [17, 23, 60]

    /// 两次独立运行的指标及统一验收结果。
    struct Report: Codable, Sendable {
        /// 报告编码格式的版本。
        let schemaVersion: Int
        /// 生成答案的模型运行模式。
        let modelMode: String
        /// 是否调用了真实的模型 Provider。
        let liveProvider: Bool
        /// 独立验收使用的原始输入值。
        let expectedValues: [Int]
        /// 根据原始输入计算的合计。
        let expectedTotal: Int
        /// 共享快照的 UTF-8 字节数。
        let sourceUTF8Bytes: Int
        /// 共享快照的不可变版本。
        let sourceVersion: String
        /// 仅启用自动上下文管理的实际运行指标。
        let automatic: Measurement
        /// 额外允许模型申请精简的实际运行指标。
        let proactive: Measurement
        /// 两组回答、原文引用、对照流程及净 Token 节省均通过验收。
        let passed: Bool
    }

    /// 一次 Agent 运行实际产生的回答、验证状态和开销。
    struct Measurement: Codable, Sendable {
        /// 模型从回读原文中解析的数值。
        let actualValues: [Int]
        /// 模型计算的合计。
        let actualTotal: Int
        /// 原文中逐字引用的 `VALUES=...` 行，不含换行符。
        let citation: String
        /// 引用行首相对于原文起点的 UTF-8 字节偏移。
        let citationOffset: Int
        /// 数值序列及合计均符合独立预期。
        let answerVerified: Bool
        /// 引用偏移和字节均与原始快照匹配。
        let citationVerified: Bool
        /// 全部实际推理请求的完整估算输入 Token 之和，包含整理轮。
        let estimatedInputTokens: Int
        /// 实际进入脚本引擎的推理次数。
        let inferenceCalls: Int
        /// SDK 实际完成的工具调用数，含整理调用。
        let toolCalls: Int
        /// 本地快照实际完成的有界读取次数。
        let readCalls: Int
        /// SDK 回执中由模型申请精简的工具结果数。
        let compactedResults: Int
        /// SDK 发出的自动压缩回执数。
        let automaticCompactions: Int
        /// 由单调时钟计量的 Agent 运行毫秒数。
        let elapsedMilliseconds: Double
    }

    /// `values` 提供 1 至 32 个范围为 ±100000 的整数，返回同源同任务的对照报告。
    static func run(values: [Int] = defaultValues) async throws -> Report {
        guard (1...32).contains(values.count), values.allSatisfy({ (-100_000...100_000).contains($0) }) else {
            throw Failure.invalidValues
        }

        // 前两页各 8192 字节，接着是受保护的引用规则。模拟归档使总大小超过 1 MiB。
        let index = longPage(opening: "SECTION=INDEX\nNEXT=LEDGER\n", row: "index|area=archive|status=reviewed\n")
        let ledgerHeading = "SECTION=LEDGER\n账簿说明\n"
        let citationLine = "VALUES=" + values.map(String.init).joined(separator: ",")
        let ledger = longPage(opening: ledgerHeading + citationLine + "\n", row: "ledger|source=invoices|status=reconciled\n")
        let rules = "SECTION=RULES\nFIELD=VALUES=\n"
        let archive = String(repeating: "ARCHIVE|status=closed|region=sample\n", count: 32_768)
        let text = index + ledger + rules + archive
        // 每次生成内容时签发新的 ID。两个 Agent 共用该 ID 下同一个版本和快照。
        let source = try BoneToolTextResourceSnapshot(id: "comparison-" + UUID().uuidString, version: "v1", text: text)
        // Host 从完整原文建立独立验收基准。脚本只能从工具结果找到这行的位置及内容。
        let expectedOffset = index.utf8.count + ledgerHeading.utf8.count
        let expectedCitation = Data(text.utf8.dropFirst(expectedOffset).prefix(citationLine.utf8.count))
        let expectedTotal = values.reduce(0, +)
        let prompt: [BoneInferenceMessage] = [
            .init(role: .system, content: "Use the exact version and UTF-8 byte offsets from the resource reads."),
            .init(role: .user, content: "Read the index, ledger, and citation rules. Sum the VALUES line and quote it exactly with its byte offset.")
        ]
        let automaticRun = try await measure(source: source, prompt: prompt, modelRequested: false)
        let proactiveRun = try await measure(source: source, prompt: prompt, modelRequested: true)
        let automatic = automaticRun.measurement(expectedValues: values, expectedTotal: expectedTotal,
            expectedOffset: expectedOffset, expectedCitation: expectedCitation)
        let proactive = proactiveRun.measurement(expectedValues: values, expectedTotal: expectedTotal,
            expectedOffset: expectedOffset, expectedCitation: expectedCitation)

        let requestedReceipts = proactiveRun.receipts.filter(\.modelRequested)
        let verifiedCompaction = requestedReceipts.count == 1 && requestedReceipts.allSatisfy {
            $0.strategy == .toolResultClamp && $0.clampedToolResultCount == 2
                && $0.removedMessageCount == 0 && $0.estimatedRequestTokenReduction > 0
        }
        let sameReads = automaticRun.reads.count == readLimit && automaticRun.reads == proactiveRun.reads
        let verifiedCalls = automatic.toolCalls == automatic.readCalls && proactive.toolCalls == proactive.readCalls + 1
            && automatic.inferenceCalls == automatic.toolCalls + 1 && proactive.inferenceCalls == proactive.toolCalls + 1
        return .init(schemaVersion: 1, modelMode: "offline-deterministic", liveProvider: false,
            expectedValues: values, expectedTotal: expectedTotal, sourceUTF8Bytes: source.reference.utf8ByteCount,
            sourceVersion: source.reference.version, automatic: automatic, proactive: proactive,
            passed: automatic.answerVerified && automatic.citationVerified && proactive.answerVerified && proactive.citationVerified
                && sameReads && verifiedCalls && automatic.compactedResults == 0 && verifiedCompaction
                && proactive.estimatedInputTokens < automatic.estimatedInputTokens)
    }

    /// SDK 文本读取工具使用空上下文，每次运行仅注入一份已授权快照。
    private typealias ReadTool = BoneToolTextResourceReadTool<BoneAgentEmptyContext>
    /// 两个旧页的单次最大读取字节数。
    private static let longReadBytes = 8_192
    /// 业务读取上限，包含索引、账本、规则、回读定位和精确引用。
    private static let readLimit = 5
    /// SDK 自动装配的模型申请整理工具 ID。
    private static let maintenanceToolID = "context.requestCompaction"

    /// 在多字节标题 `opening` 后补齐 ASCII 示例 `row`，返回固定字节数且以换行结尾的页。
    private static func longPage(opening: String, row: String) -> String {
        let remaining = longReadBytes - opening.utf8.count - 1
        let rows = String(repeating: row, count: remaining / row.utf8.count + 1)
        return opening + String(decoding: rows.utf8.prefix(remaining), as: UTF8.self) + "\n"
    }

    /// 在同一快照和提示词上运行独立的 Agent，`modelRequested` 只改变允许精简的工具集合。
    /// 返回实际答案、调用记录及 SDK 压缩回执，供 Host 统一验收。
    private static func measure(source: BoneToolTextResourceSnapshot, prompt: [BoneInferenceMessage],
                                modelRequested: Bool) async throws -> Attempt {
        let host = ReadHost(source: source)
        let engine = ScriptedEngine(reference: source.reference)
        let tool = ReadTool(reader: .init { request, _ in try await host.read(request) })
        // 两组都保持自动上下文管理。该容量让同样的业务请求低于自动触发阈值。
        let window = try BoneContextWindowBudget(contextWindowTokens: 16_384, maximumOutputTokens: 512, source: .host)
        let policy = try BoneContextManagementConfiguration(budgetProvider: { _ in window }, triggerFraction: 0.85,
            protocolReserveTokens: 0, safetyMarginTokens: 0, maximumSummaryCallsPerRun: 0,
            minimumRecentToolExchangeCount: 1, receiptSink: { await host.record($0) },
            modelRequestedCompactionToolIDs: modelRequested ? [ReadTool.definition.id] : [])
        let budget = try BoneRunBudget(maximumInferenceCalls: 7, maximumToolCalls: 6, maximumInputBytes: 256 * 1_024,
            maximumOutputBytes: 64 * 1_024, maximumTurns: 7, maximumWallClockSeconds: 60,
            maximumConcurrentToolCalls: 1, maximumEstimatedCostMicrounits: 0)
        let agent = BoneAgent(inferenceEngine: engine, toolRegistry: try .init(tools: [BoneAnyAgentTool(tool)]),
            toolContext: BoneAgentEmptyContext(), configuration: try .init(maximumSteps: 7, runBudget: budget,
                toolImpactPolicy: .init(maximumAllowed: ReadTool.definition.requiredImpact()),
                inferenceCostEstimator: { _ in 0 }, logging: .init(logger: QuietLogger()), contextManagement: policy),
            eventSink: .init { event in
                if case .toolCallFinished = event { await host.recordToolCompletion() }
            })

        let startedAt = ProcessInfo.processInfo.systemUptime
        let result = try await agent.run(modelID: "offline-deterministic", messages: prompt)
        let elapsedMilliseconds = (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        guard case .structured(let data) = result.output else { throw Failure.invalidAnswer }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        let (reads, receipts, toolCalls) = await (host.reads, host.receipts, host.toolCalls)
        let (inferenceCalls, estimatedInputTokens) = await (engine.inferenceCalls, engine.estimatedInputTokens)
        return Attempt(answer: answer, reads: reads, receipts: receipts, toolCalls: toolCalls,
            inferenceCalls: inferenceCalls, estimatedInputTokens: estimatedInputTokens, elapsedMilliseconds: elapsedMilliseconds)
    }

    /// 对照运行遇到的输入、脚本流程或结果错误。
    private enum Failure: Error {
        case invalidValues, invalidRead, invalidProjection, invalidAnswer
    }

    /// 模型实际生成的结构化回答。
    private struct Answer: Codable, Sendable {
        /// 从引用的账本行解析的数值。
        let values: [Int]
        /// 数值的合计。
        let total: Int
        /// 从精确回读页逐字取出的引用。
        let citation: String
        /// 精确回读页的起始字节偏移。
        let citationOffset: Int
    }

    /// 一次运行的原始观测，由 Host 和独立原文基准比较。
    private struct Attempt: Sendable {
        /// Agent 返回的答案。
        let answer: Answer
        /// Host 实际执行的分页请求，用于确认对照组读取完全相同。
        let reads: [BoneToolTextResourceReadRequest]
        /// SDK 提交的上下文整理回执。
        let receipts: [BoneContextCompactionReceipt]
        /// SDK 报告已完成的工具次数。
        let toolCalls: Int
        /// 脚本引擎实际运行次数。
        let inferenceCalls: Int
        /// 脚本引擎收到的完整请求的估算输入 Token 总数。
        let estimatedInputTokens: Int
        /// Agent 执行的单调时钟毫秒数。
        let elapsedMilliseconds: Double

        /// 用独立预期数值、合计、字节偏移与原始引用字节验证回答，返回可编码的指标。
        func measurement(expectedValues: [Int], expectedTotal: Int, expectedOffset: Int,
                         expectedCitation: Data) -> Measurement {
            let requestedReceipts = receipts.filter(\.modelRequested)
            return .init(actualValues: answer.values, actualTotal: answer.total, citation: answer.citation,
                citationOffset: answer.citationOffset,
                answerVerified: answer.values == expectedValues && answer.total == expectedTotal,
                citationVerified: answer.citationOffset == expectedOffset && Data(answer.citation.utf8) == expectedCitation,
                estimatedInputTokens: estimatedInputTokens, inferenceCalls: inferenceCalls, toolCalls: toolCalls,
                readCalls: reads.count, compactedResults: requestedReceipts.reduce(0) { $0 + $1.clampedToolResultCount },
                automaticCompactions: receipts.count - requestedReceipts.count, elapsedMilliseconds: elapsedMilliseconds)
        }
    }

    /// 每次运行独立的快照授权、读取预算与 SDK 度量记录。
    private actor ReadHost {
        /// 唯一授权的资源版本，快照分页会核对完整引用。
        private let source: BoneToolTextResourceSnapshot
        /// 已完成的有界读取。
        private(set) var reads: [BoneToolTextResourceReadRequest] = []
        /// SDK 已提交的整理回执。
        private(set) var receipts: [BoneContextCompactionReceipt] = []
        /// SDK 已完成的工具调用数。
        private(set) var toolCalls = 0

        /// 授权读取传入的唯一快照。
        init(source: BoneToolTextResourceSnapshot) { self.source = source }

        /// 核对 `request` 的预算，再从 SDK 快照取得同一版本的实际页并登记请求。
        func read(_ request: BoneToolTextResourceReadRequest) throws -> BoneToolTextResourcePage {
            guard reads.count < readLimit, request.maximumBytes <= longReadBytes else { throw Failure.invalidRead }
            let page = try source.page(for: request)
            reads.append(request)
            return page
        }

        /// 记录 SDK 已提交的整理 `receipt`。
        func record(_ receipt: BoneContextCompactionReceipt) { receipts.append(receipt) }

        /// 记录 SDK 的一次工具完成事件。
        func recordToolCompletion() { toolCalls += 1 }
    }

    /// 脚本与 SDK 历史中的调用对应关系。
    private enum Call: String {
        case index, ledger, rules, maintenance, locate, cite
    }

    /// 解析 SDK 精简后的页。保留版本和定位字段，`contextCompacted` 替代正文。
    private struct ProjectedPage: Decodable {
        /// 与被精简页相同的版本引用。
        let reference: BoneToolTextResourceReference
        /// 被精简页的原始起始字节。
        let offset: Int
        /// 被精简页的原始下一页游标。
        let nextOffset: Int?
        /// 精简后应不存在的旧正文。
        let text: String?
        /// SDK 投影的精简标记。
        let contextCompacted: String
    }

    /// SDK 整理工具的真实受理结果。
    private struct MaintenanceReply: Decodable {
        /// 工具是否受理本次申请，应结合下一请求的投影和 SDK 回执验证。
        let accepted: Bool
    }

    /// 脚本只知道起始引用和读取步骤，回答来自 Agent 交付的真实工具结果。
    private actor ScriptedEngine: BoneInferenceEngine {
        /// 声明脚本实际支持的文本、工具调用和结构化输出。
        nonisolated let nonImageCapabilities: Set<BoneInferenceCapability> = [.text, .toolCalling, .structuredOutput]
        /// 离线脚本不提供图像能力。
        nonisolated let imageGenerator: (any BoneInferenceImageGenerating)? = nil
        /// 首次读取的版本引用，后续定位从实际页或投影恢复。
        private let reference: BoneToolTextResourceReference
        /// 申请整理前的最近页原始工具结果，用于验证该页完整保留。
        private var protectedResult: Data?
        /// 实际收到的推理请求数。
        private(set) var inferenceCalls = 0
        /// 实际收到的完整请求的估算输入 Token 之和。
        private(set) var estimatedInputTokens = 0

        /// 用 `reference` 定位第一次读取的资源。
        init(reference: BoneToolTextResourceReference) { self.reference = reference }

        /// 计量实际 `request`，根据历史的最近工具结果返回下一次调用或最终答案。
        func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
            inferenceCalls += 1
            estimatedInputTokens += try BoneTokenEstimator.estimateRequestTokens(request, imageTokenEstimator: nil)
            let results = request.messages.flatMap { $0.toolResults?.results ?? $0.toolResult.map { [$0] } ?? [] }
            switch results.last.flatMap({ Call(rawValue: $0.callID) }) {
            case nil:
                guard results.isEmpty else { throw Failure.invalidRead }
                return try Self.read(.index, reference: reference, offset: 0, maximumBytes: longReadBytes)
            case .some(.index):
                let page = try Self.page(.index, in: results)
                guard page.text.hasPrefix("SECTION=INDEX\nNEXT=LEDGER\n"), page.text.utf8.count == longReadBytes,
                      let next = page.nextOffset else { throw Failure.invalidRead }
                return try Self.read(.ledger, reference: page.reference, offset: next, maximumBytes: longReadBytes)
            case .some(.ledger):
                let page = try Self.page(.ledger, in: results)
                guard page.text.hasPrefix("SECTION=LEDGER\n"), page.text.utf8.count == longReadBytes,
                      let next = page.nextOffset else { throw Failure.invalidRead }
                return try Self.read(.rules, reference: page.reference, offset: next, maximumBytes: 128)
            case .some(.rules):
                if request.availableTools.contains(where: { $0.id == maintenanceToolID }) {
                    protectedResult = try Self.result(.rules, in: results)
                    return try Self.call(.maintenance, toolID: maintenanceToolID, arguments: Data(#"{"action":"shorten"}"#.utf8))
                }
                let ledger = try Self.page(.ledger, in: results)
                return try Self.read(.locate, reference: ledger.reference, offset: ledger.offset, maximumBytes: 512)
            case .some(.maintenance):
                let decoder = JSONDecoder()
                let response = try decoder.decode(MaintenanceReply.self, from: Self.result(.maintenance, in: results))
                let index = try decoder.decode(ProjectedPage.self, from: Self.result(.index, in: results))
                let ledger = try decoder.decode(ProjectedPage.self, from: Self.result(.ledger, in: results))
                let rules = try Self.result(.rules, in: results)
                let rulesPage = try decoder.decode(BoneToolTextResourcePage.self, from: rules)
                // 验证 SDK 实际送到下一请求的标记、引用、连续游标与受保护页。
                let marker = "[context-compacted: re-read with the original tool arguments if needed]"
                guard response.accepted, rules == protectedResult,
                      index.contextCompacted == marker, ledger.contextCompacted == marker,
                      index.text == nil, ledger.text == nil, index.offset == 0,
                      index.reference == reference, ledger.reference == reference, rulesPage.reference == reference,
                      index.nextOffset == ledger.offset, ledger.nextOffset == rulesPage.offset else { throw Failure.invalidProjection }
                return try Self.read(.locate, reference: ledger.reference, offset: ledger.offset, maximumBytes: 512)
            case .some(.locate):
                let page = try Self.page(.locate, in: results)
                let prefix = try Self.fieldPrefix(in: Self.page(.rules, in: results))
                let line = try Self.findLine(in: page, prefix: prefix)
                return try Self.read(.cite, reference: page.reference, offset: line.offset, maximumBytes: line.byteCount)
            case .some(.cite):
                let page = try Self.page(.cite, in: results)
                let prefix = try Self.fieldPrefix(in: Self.page(.rules, in: results))
                guard page.text.hasPrefix(prefix) else { throw Failure.invalidAnswer }
                let fields = page.text.dropFirst(prefix.count).split(separator: ",", omittingEmptySubsequences: false)
                guard (1...32).contains(fields.count) else { throw Failure.invalidAnswer }
                let values = try fields.map { field in
                    guard let value = Int(field), (-100_000...100_000).contains(value) else { throw Failure.invalidAnswer }
                    return value
                }
                let answer = Answer(values: values, total: values.reduce(0, +), citation: page.text, citationOffset: page.offset)
                return .structured(.init(data: try JSONEncoder().encode(answer)))
            }
        }

        /// 从当前请求的 `results` 按调用 `id` 和工具身份取出成功结果的 JSON 字节。
        private static func result(_ id: Call, in results: [BoneInferenceToolResult]) throws -> Data {
            let toolID = id == .maintenance ? maintenanceToolID : ReadTool.definition.id
            guard let result = results.first(where: { $0.callID == id.rawValue && $0.toolID == toolID }),
                  !result.isError, case .json(let data) = result.content else { throw Failure.invalidRead }
            return data
        }

        /// 按调用 `id` 从 `results` 解码普通文本页。
        private static func page(_ id: Call, in results: [BoneInferenceToolResult]) throws -> BoneToolTextResourcePage {
            try JSONDecoder().decode(BoneToolTextResourcePage.self, from: result(id, in: results))
        }

        /// 从最近的规则 `page` 读取用于定位引用行的字段前缀。
        private static func fieldPrefix(in page: BoneToolTextResourcePage) throws -> String {
            guard page.text.hasPrefix("SECTION=RULES\n"),
                  let field = page.text.split(separator: "\n").first(where: { $0.hasPrefix("FIELD=") }),
                  field.count > "FIELD=".count else { throw Failure.invalidRead }
            return String(field.dropFirst("FIELD=".count))
        }

        /// 在 `page` 的完整行中按 `prefix` 定位，返回行首的绝对 UTF-8 偏移和引用字节数。
        private static func findLine(in page: BoneToolTextResourcePage, prefix: String) throws -> (offset: Int, byteCount: Int) {
            var offset = page.offset
            for line in page.text.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
                if line.hasPrefix(prefix) { return (offset, line.utf8.count) }
                offset += line.utf8.count + 1
            }
            throw Failure.invalidAnswer
        }

        /// 将精确 `reference`、字节 `offset` 和 `maximumBytes` 编码为一次资源读取调用。
        private static func read(_ id: Call, reference: BoneToolTextResourceReference, offset: Int,
                                 maximumBytes: Int) throws -> BoneInferenceResponse {
            let request = try BoneToolTextResourceReadRequest(reference: reference, offset: offset, maximumBytes: maximumBytes)
            return try call(id, toolID: ReadTool.definition.id, arguments: JSONEncoder().encode(request))
        }

        /// 使用调用 `id`、`toolID` 和 JSON `arguments` 构造实际工具轮，Provider 用量留空。
        private static func call(_ id: Call, toolID: String, arguments: Data) throws -> BoneInferenceResponse {
            .assistantTurn(turn: try .init(content: [.toolCall(.init(id: id.rawValue, toolID: toolID, arguments: arguments))]),
                finishReason: .toolCalls, usage: nil, refusal: nil, providerContinuation: nil)
        }
    }

    /// 保持 CLI 的 stdout 可直接解析为 JSON。
    private struct QuietLogger: BoneAgentLogger {
        /// 忽略 SDK 日志级别、消息和上下文，不写入输出流。
        func log(_ level: BoneAgentLogLevel, message: @autoclosure @Sendable () -> String, context: BoneAgentLogContext?) {}
    }
}
