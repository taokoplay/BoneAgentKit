# BoneAgentKit 公开 API 基线

本基线对应预发布的 `0.3.0-alpha.3`，涵盖本版及此前已实现的公开契约。带版本号的条目标明迁移背景；后续改动见 [变更记录](CHANGELOG.md) 的未发布部分。

## 稳定范围

公开库 Product（[Package.swift](Package.swift) 另有独立可执行产品 `BoneAgentLiveProviderSmoke`）：

- `BoneAgentKit`：生产 Agent、Inference、Workflow、Provider 和 Persistence 契约。
- `BoneAgentTools`：可选内置工具、文件资源和宿主授权接入；不由核心库反向引入。
- `BoneAgentTesting`：测试 fixture、scripted engine、recorder、assertion、crash harness 和 Host 持久化契约验收套件。
- `BoneAgentLocalModels`：本地模型 Catalog、Artifact、安全下载、断点恢复、安装状态、安全存储、环境快照、运行规划及两阶段 Runtime Probe 契约。
- `BoneAgentLlama`：llama Runtime seam、Probe Backend、canonical Conversation Renderer，以及默认 text-only、可显式扩展 Tool Calling 的 `BoneInferenceEngine`。

最低平台：iOS 13、macOS 13。最低工具链：Swift 5.9。

2026-12-15 工作树静态盘点：五个公开库共有 668 个行首 public 类型声明。`BoneAgentKit` 376（Agent 87、Inference 181、Workflow 101、Compatibility 7），`BoneAgentTools` 136，`BoneAgentTesting` 65，`BoneAgentLocalModels` 40，`BoneAgentLlama` 51。含条件编译分支、别名、`final class` 和 `indirect enum`；不含嵌套类型、内部资源目标和可执行产品。原 491 是四库旧口径，不能据数字增长推断没有删除。兼容性仍需检查符号、签名和旧客户端编译。

```bash
rg --no-heading --with-filename '^public ((indirect|final) )?(struct|enum|class|actor|protocol|typealias) ' \
  Sources/{BoneAgentKit,BoneAgentTools,BoneAgentTesting,BoneAgentLocalModels,BoneAgentLlama} -g '*.swift' \
  | cut -d/ -f2 | sort | uniq -c
```

## 1.0 候选关键入口

- `BoneAgentBuilder`、`BoneAgentProviderFactory`
- `BoneAgent`、`BoneAgentConfiguration`、`BoneAgentKitVersion`
- `BoneInferenceEngine`、`BoneInferenceBufferedStreaming`、`BoneInferenceDetailedBufferedStreaming`、`BoneInferenceEventStreaming`
- `BoneInferenceRequest`、`BoneInferenceMessage`、`BoneInferenceResponse`、`BoneInferenceOutputConstraint`
- `BoneInferenceGenerationOptions`、`BoneInferenceReasoningOptions`、`BoneInferenceReasoningProfile`
- `BoneInferenceProviderCatalog`、`BoneInferenceProviderModelList`、`BoneInferenceService`
- `BoneModelMetadata`（目录声明与来源追踪，不等同执行能力）
- `BoneResolvedInferenceCapabilities`、`BoneModelCapabilityProfile`、`BoneModelCapabilityEvidenceSource`
- `BoneAgentRunModelSnapshot`、`BoneAgentModelSnapshotContext`、`BoneAgentModelSnapshotSink`
- `BoneLocalExecutionVerificationIdentity`、`BoneProviderCapabilityVerificationIdentity`、`BoneInferenceInvocationMode`
- `BoneLiveConstraintSmoke`、`BoneLiveConstraintSmokeReport`、`BoneLiveConstraintSmokeFailure`
- `BoneAgentTool`、`BoneAgentToolDefinition`、`BoneAgentToolRegistry`
- `BoneWorkflowPlan`、`BoneWorkflowCheckpoint`、`BoneWorkflowPersistence`
- `BoneOpenAIInferenceEngine`、`BoneAnthropicInferenceEngine`、`BoneGeminiInferenceEngine`
- `BoneLocalModelCatalog`、`BoneLocalModelStore`、`BoneLocalRuntimePlanner`
- `BoneLocalModelDownloadCoordinator`、`BoneLocalModelDownloadTransport`、`BoneURLSessionLocalModelDownloadTransport`
- `BoneLocalModelArtifactInspector`、`BoneLocalRuntimeProbeCoordinator`、`BoneLocalModelBackendDescriptor`、`BoneLocalModelBackendProbing`
- `BoneLlamaRuntime`、`BoneLlamaRuntimeStateObserving`、`BoneLlamaRuntimeState`、`BoneLlamaModelState`
- `BoneLlamaPromptTokenization`、`BoneLlamaPromptExecutionPlan`、`BoneLlamaPromptExecutionPlanner`
- `BoneLlamaConversation`、`BoneLlamaConversationRendering`、`BoneLlamaChatMLConversationRenderer`、`BoneLlamaNativeTemplateRenderer`
- `BoneToolSchemaCanonicalEncoder`、`BoneLlamaGenerationControlCanonicalizer`
- `BoneLlamaGenerationControl`、`BoneLlamaControlledGenerationRuntime`、`BoneLlamaConstraintGenerationRuntime`、`BoneLlamaGenerationTermination`
- `BoneLlamaCompiledConstraint`、`BoneLlamaResolvedGenerationControl`、`BoneLlamaConstraintCompiling`、`BoneLlamaGBNFCompiler`
- `BoneLlamaStopMatcher`、`BoneLlamaTerminationValidator`、`BoneLlamaNativeTemplateCapabilities`
- `BoneLlamaRuntimeProbeAdapter`、`BoneLlamaToolEnvelopeCoding`、`BoneLlamaConstrainedJSONToolEnvelopeCodec`、`BoneLlamaInferenceEngine`

## 0.3.0-alpha.1：可选长文件读取

- `BoneAgentTools.BoneFileResourceStore` 保留 `init(directory:)`，增加 `init(directory:maximumStorageBytes:)`、`storageUsage()` 和 `collectGarbage()`。`BoneFileResourceStorageUsage` 按逻辑字节报告原文、视图、元数据、总量和可回收量。旧版存档可读，引用版本和分页偏移不变；新建无 BOM UTF-8 存档使用原文复用标记，旧 SDK 不支持该布局。见[持久文件容量管理](Documentation/BuiltInTools.md#持久文件容量管理)。
- `BoneAgentTools.BoneDiskTextResource` 公开 `descriptor`、`init(importing:name:maximumBytes:)`、`read(_:)`、`search(_:maximumScanBytes:)`；`BoneDiskTextResourceError` 提供不含路径的导入错误。作用域和模型外传授权由 Host 管理。
- 复用现有 UTF-8 字节偏移、工具引用与返回类型，没有给 `BoneAgentKit` 的 `resource.readText` 增加新参数或持久化义务。见[接入说明](Documentation/BuiltInTools.md#读取长文件)。

## 0.3.0-alpha.1：有界观察流与运行关联

- 新增 `BoneAgent.runObservedEvents`、`BoneAgentObservedEvent`、`BoneAgentObservedEventStream`。信封包含与状态和 Token 一致的观测 Run ID、本流交付序号和原事件；不自动 Codable，不等同于 Workflow 持久身份。嵌套普通 Run 显式清除继承的观察作用域。
- 新增 `BoneEventBufferLimits`、`BoneEventBufferSnapshot`、`BoneEventStreamError`、`BoneBoundedEventStream<Element>`：单消费者、事件数/逻辑载荷/单事件限制、可取消 FIFO 发送、原生回调显式 offer 失败与容量统计。
- 新增可选协议 `BoneInferenceFlowControlledEventStreaming`、`BoneInferenceFlowControlledHTTPTransport`。内置三家 Engine 与默认 URLSession Transport 贯通新路径，不兼容的实现明确拒绝；既有必需协议、事件 enum 和默认流入口不变。
- 每层队列分别有界，Agent 另有一个受限完成结果槽位；已执行成功后的投递失败不改写执行事实，也不授权重跑工具。排队载荷预算不是 RSS，接入方仍负责生产并发与自身保留的数据。
- 有界观察流不新增独立 Product、UI 依赖或最低平台要求，不改动现有持久化格式。详见 [实时流契约](Documentation/AgentStreaming.md#可选的有界观察流)。

## 0.3.0-alpha.1：普通会话的可选恢复

- `BoneAgentConfiguration.outputTruncationRecovery` 接受 `BoneAgentOutputTruncationRecovery`，显式确认后仅恢复本轮被截断的文本生成，不重放已完成的工具调用。见[输出截断后的同轮恢复](Documentation/ConversationContinuity.md#输出截断后的同轮恢复)。
- `BoneContextManagementConfiguration.modelRequestedCompactionToolIDs` 由宿主指定可回读的只读工具，整理后再次读取仍须通过授权与预算检查。见[上下文压缩](Documentation/ContextCompaction.md)。

## 0.3.0-alpha.1：Agent Workflow 执行快照

- 新增可选 `BoneAgentExecutionSessionReconciliationStore.commitReactivation(_:)`、只读命令 `BoneAgentExecutionSessionReconciliation` 和 `BoneAgentExecutionSessionCoordinator.reactivate(after:checkpoint:effects:businessRevision:)`。仅用于已发布轮次之后的历史回执复核，要求完整业务审核与原子提交。旧 Store 不增加必需方法；缺少能力时拒绝，不降级普通提交。见[重新启用边界](Documentation/WorkflowAndRecovery.md#历史回执调和后重新启用)。
- 快照及其引用解码复用公开构造器的字节和版本检查；合法 JSON 格式不变。内存 Store 普通提交不能由其他状态分支覆盖当前状态，终态和恢复锁不能重新绑定快照。
- 新增 `BoneWorkflowAgentExecutionSnapshotReference`、`BoneWorkflowAgentExecutionSnapshot`、`BoneWorkflowAgentExecutionSnapshotError` 和 `BoneWorkflowAgentExecutionSnapshotStore`。普通 `BoneWorkflowAgentStepCheckpoint` 只保存绑定到 run、step、attempt、checkpoint revision 与 lease generation 的引用。
- `BoneWorkflowAgentStepCheckpointStore` 新增 `commitWithSnapshot` 初始化入口和可选快照提交参数，允许 Host 在同一 CAS 与 lease 边界内提交快照正文和步骤 checkpoint。原三参数初始化入口继续可用，收到完整快照时明确返回 `executionSnapshotCommitUnavailable`。
- 快照正文上限为 8 MiB，SDK 不提供默认磁盘或内存实现，不自动加密、认证、跨进程持久化或恢复。旧 checkpoint 缺少引用字段时保持可解码。

## Alpha.30 观测性能与有界保留

- 新增 `BoneAgentObservationPolicy` / `BoneAgentObservationPolicyError`，通过 Agent configuration 注入。默认保留 64 条已完成请求、128 条已结束工具明细、16 个模型分项；活动调用额外保留，累计总数不受淘汰影响。
- Token snapshot 新增 `omittedRequestCount` / `omittedToolTimingCount` / `omittedModelRequestCount` / `hasModelBreakdown(for:)`。明细数组不再承诺完整 Run 历史，调用方须使用聚合 totals/statistics，不得自行把明细求和作为总量。
- 高频统计默认合并 100 ms 内的更新，生命周期/终态立即投递；间隔 0 显式恢复逐次变化通知。无后台定时器。`currentTokens` 主动查询可取得尚未通知的累计值及活动时长；`currentStatus.tokens` 保留最近一次生成状态快照时的值。会话统计只保留当前轮快照和固定大小累计量，不再归档全部结束轮次。
- 只收紧观察数据保留，不改变上下文、执行或旧模型快照契约。详见 [Token 与会话统计](Documentation/TokenStatistics.md)。

## Alpha.30 Token 与会话统计

- 新增 `BoneAgentContextTokens`、`BoneAgentTokenRequest`、`BoneAgentTokenTotals`、`BoneAgentTokenSnapshot`、`BoneAgentTokenSink`；`BoneAgentConfiguration.tokenSink`、`BoneAgent.currentTokens`、`BoneAgentStatus.tokens` 贯通普通、buffered、实时流与会话，预算估算与实际用量分开。
- 新增 `BoneAgentToolTiming`、`BoneAgentStatistics` 和 Conversation `statistics`：轮次/步骤、模型与摘要尝试耗时、工具累计及去重并行时间、TTFT 均值和加权 TPS；统计采用安全元数据，不改变会话存储。恢复 revision 大于 0 的会话时 `isHistoryComplete = false`，revision 为 0 时仍为 `true`；历史计时/用量不会恢复。
- 新增 `BoneInferenceTelemetryEvent/Sink/Reporting`，按调用作用域观察累计 usage 和实际传输时点。Anthropic 流合并累计用量，三家 Provider 支持；同 ID 临时报告替换、最终响应累计一次，缺失/中断/溢出明确标识。
- `BoneInferenceHTTPTransport.providesLiveEventTiming` 新增默认 false 的可选实现，默认 URLSession 逐事件桥接为 true，缓冲回放不伪造 TTFT/TPS。状态阶段相同但统计变化时也会通知；既有事件 enum 不变。详见 [Token 与会话统计](Documentation/TokenStatistics.md)。

## Alpha.30 统一运行状态

- 新增 `BoneAgentStatus` / `BoneAgentStatusSink`，`BoneAgentConfiguration.statusSink` 默认空观察，`BoneAgent.currentStatus` 提供最近一次生成的状态快照并保留最后终态。涵盖普通 Run、实时流、buffered 和会话，带 Run ID、递增序号、步骤与并行工具列表。
- 新增 `BoneInferenceActivity` / `BoneInferenceActivitySink` / `BoneInferenceActivityReporting`，按 Task-local 作用域观察 Provider 和自定义 Engine 阶段，不改变请求 Codable 或既有必需协议方法。
- 思考阶段与正文披露独立；内置 Provider 隐藏正文仍可报告明确的流式推理信号，非流式不伪造阶段。旧事件 enum 保持不变，失败/取消与成功停止边界收口为唯一状态终态。
- 回调为串行 await 的非 throwing 观察，不是持久化、重试许可或外部 Workflow 提交证明。构造器追加默认参数，不承诺旧函数引用/预编译 ABI 兼容。详见 [运行状态](Documentation/AgentStatus.md)。

## Alpha.30 图片理解输入与预算

- 新增 `.imageInput`、`BoneInferenceInputContent`、不可变图片引用/元数据/PreparedImage、Host Resolver、可注入 Preprocessor 与 Apple ImageIO 实现。图片字节不进入消息 Codable。
- 新增精确模型 `BoneInferenceImageInputProfile/Configuration` 与 `BoneInferenceImageTokenProviding`；视觉 Token、文字、工具 Schema、来源标签与 continuation 一并计入输入预算，输出和安全余量先预留；Base64/body 单独限额。
- OpenAI/Anthropic/Gemini 构造器追加可选 `imageInputConfiguration`，所有普通/流式入口复用门禁与映射。Llama 当前拒绝图片。
- 新增 `BoneAgentContentTool`、`.multimodal` Tool Result、`executeContent`、Builder 内容工具重载与 Conversation `send(content:)`；普通 JSON 工具不自动解包。压缩保留完整配对并按视觉成本重新测量。
- enum 穷尽 switch 需接入新 case；追加参数保持普通带标签调用兼容，不承诺既有函数引用或 ABI 兼容。详见 [图片理解输入](Documentation/ImageUnderstanding.md)。

## Alpha.30 工具文本资源回读

- 新增 `BoneToolTextResourceReference`、`BoneToolTextResourcePreview`、`BoneToolTextResourceReadRequest` 与 `BoneToolTextResourcePage`：引用绑定不透明 ID/版本/UTF-8 总长；预览最多 4 KiB，分页请求上限参数为 4…65,536 字节、默认 4,096 字节，进展与结束字段解码复验。
- 新增 `BoneToolTextResourceSnapshot`、`BoneToolTextResourceReader<Context>`、`BoneToolTextResourceReadTool<Context>` 及固定错误 `BoneToolTextResourceError`。Snapshot 只提供内存前缀与分页辅助，Reader 注入可信 Context 且复验返回页，Tool 显式注册并要求本地私有只读 impact policy。
- 不提供存储、网络、缓存、授权实现或自动引用保留，不改动现有 Tool Result wire 与 Agent/压缩默认行为。Host 每次检查权限、scope、有效期和原版本；读取仍经过既有次数、时间及容量门禁。
- 详见 [工具文本资源预览与回读](Documentation/ToolTextResources.md)。

## Alpha.30 输出校验与有界修正

- 新增 `BoneInferenceOutputIssue`、`BoneInferenceOutputRejection<Feedback>` 与 `BoneInferenceOutputValidation<Value, Feedback>`，区分明确拒绝与操作性错误；私有输入和反馈不自动编码或记录。
- 新增 `BoneInferenceOutputCorrectionPolicy`，默认 0 次，显式上限为 `0...Int.max-1`；每个拒绝还须明确允许修正。
- 新增 `BoneInferenceValidatedOutputProcessor<Input, Value, Feedback>`、`BoneInferenceOutputProcessingResult` 与 `BoneInferenceOutputProcessingReceipt`；复用同一泛型校验器检查每份候选，修正闭包接收最新拒绝与 1 起始序号。回执仅含本次调用的计数和终态分类。
- 独立 opt-in 入口，不改变 Provider、Agent、Tool 或持久化语义。取消与闭包错误直接传播，未完成协议响应和未知副作用不能降级为普通修正。跨调用／跨重启限额、授权及费用由已有执行边界承担。
- 详见 [输出校验与有界修正](Documentation/OutputValidationAndCorrection.md)。

## Alpha.29 Agent 组装入口

- 新增 `BoneAgentProviderFactory`：按 Provider kind 选择内置 OpenAI 兼容、Anthropic Messages 或 Gemini Engine，不根据模型名称授予能力。
- 新增 `BoneAgentBuilder`：用 Engine 或 Provider configuration、Tool、Context 和默认配置组装 `BoneAgent`；低层 Engine、Transport、Host profile 与 Workflow 接入仍可显式使用。

## 模型列表与上游地址

- 新增 `BoneInferenceProviderModelList`：单 Provider 的只读模型列表，仅包含本次上游发现结果，按发现顺序去重，名称与能力以上游为准，来源为 `discovery`，并提供 `chatEndpoint`；不合并或回退本地目录、缓存。`discoveryOutcome` 披露 `notRequested` / `succeeded` / `transportFailure` / `failed`。
- 模型获取只有一个公开入口 `BoneInferenceService.modelList(forProvider:configuration:)`，未请求或失败时返回空列表并保留 `discoveryOutcome`；`BoneInferenceProviderModelListLoader`、`BoneInferenceModelDiscoveryClient`、`BoneInferenceModelDiscovering` 为 internal。旧 `BoneInferenceRawModelListRequest` 已移除，`discoverAgnesModels()`、`discover(using:)`、`fetchRaw(_:)` 不再公开。代理与自定义网络通过 `BoneInferenceService` 初始化器的 `transport` 注入。
- 新增 `BoneInferenceProviderCatalog.Entry.resolvedEndpoint(operation:modelID:overrideBaseURL:)` 与 `BoneInferenceEndpointSecurity.resolvedURL(baseURL:endpoint:)`：复用请求层同一套路径拼接、去重与 `{model}` 替换规则，只做只读投影，不校验传输安全策略、不发请求。
- 上游网络、HTTP 状态与解析失败不再从列表入口抛出，避免设置界面因离线无法展示；未知 Provider ident、基址或操作路径非法等调用方配置错误仍抛出。`manual` 目录始终返回空列表，不请求上游。
- 模型发现端点优先按当前 `baseURL` 解析 `apiPaths.models`，目录 `modelDiscovery.endpoint` 仅作绝对回退；未声明端点的渠道不猜测地址，兼容网关仍允许同站路径 fallback。`resolvedEndpoint` 新增 `{origin}` 占位符（仅取基址 scheme/host/port）。
- 兼容网关在 HTTP 200 内返回 `success: false` 时按业务错误码映射为 `invalidCredential` / `httpStatus`，避免把过期令牌误报为响应解析失败。
- 列表名称与能力只取上游声明；未提供的能力保持未知，不按名称或本地目录补齐。上游声明不等于执行验证；本地目录仍可为已选 ID 提供容量、协议元数据，但不提供候选模型。
- `BoneInferenceService` 聚合目录查询、模型列表与端点解析。公开构造器为 `init(catalog:transport:)`，随包目录入口为 `bundled(transport:)`；发现客户端与加载器由服务内部创建，不作为公开注入入口。服务不保存凭据、不缓存发现结果。

## 模型元数据与思考配置

- `BoneInferenceGenerationOptions` 增加可选 `reasoning`；未提供时保持现有 Provider 默认行为。
- `BoneInferenceReasoningProfile` 是 Host 注入的确切模型/协议契约。`providerDefault` 无需 profile，不发送覆盖字段；任何 `.level(...)` 均需 profile。Anthropic Messages/兼容协议允许无 profile 的 `.disabled`，映射为 `thinking.type = disabled`；OpenAI/Gemini 显式关闭仍需 profile。已有 profile、metadata 与能力校验继续适用。
- `BoneModelMetadata` 只保存外部目录声明和 provenance，不自动授予 Tool Calling、结构化输出、约束输出、温度或 token 限制；未知值保持 `nil`。
- OpenAI/Anthropic 的私有思考 continuation 是有界、不透明的 Provider payload，不属于稳定业务 Codable schema。它绑定模型、端点摘要、配置和 user/assistant turn；结构化输出冲突、历史修改或不完整流会 fail closed。
- Gemini 继续使用既有 `thoughtSignature` 机制；不与 OpenAI/Anthropic continuation 互换。
- 详见 [模型元数据与思考参数](Documentation/ModelMetadataAndReasoning.md)。

## Alpha.28 统一思考等级

- 新增 `BoneInferenceThinkingLevel`：`off`、`minimal`、`low`、`medium`、`high`、`xhigh`、`max`。
- 新增 `BoneInferenceReasoningSelection`：`providerDefault`、`disabled` 和 profile 驱动的 `level`；本次 clean break 移除旧的 `mode`、`effort`、`budgetTokens` 请求入口。
- `BoneInferenceReasoningProfile` 新增 `supportedLevels`、`levelMap` 与 `budgetByLevel`。非空支持集合中未命中的等级优先向上选择，没有更高等级才向下回退；集合为空时不调整请求等级，直接尝试映射。effort/level 协议使用 `levelMap` 或 `effortValues` 中匹配的等级原值，budget 协议使用 `budgetByLevel`；映射或协议校验失败时拒绝，不根据 Provider 名称或目录 `reasoning=true` 猜测。

## Alpha.22 失败诊断

- `BoneInferenceResponseDiagnostic` 新增归一化 `bodyKind` 与 `errorCategory`；仅白名单枚举，不含 Header、原始错误码或文案。
- `BoneInferenceDiagnosticEvent.failureStage` 区分传输、HTTP 状态、JSON 和结果校验；`BoneInferenceDiagnosticSink.logging(to:)` 可选转发安全摘要。
- `BoneInferenceFailureCapture` / `BoneInferenceFailureResponse` 为显式私有调试出口，不可 Codable、不能进入普通日志或 checkpoint；默认关闭，不改变稳定错误枚举。
- `BoneInferenceURLSessionTransport` 初始化器新增带默认值的 `failureCapture`，现有标记参数调用无需更改。默认普通 HTTP 与 SSE 支持有界失败采集；注入 streamLoader 没有原始正文，不能伪造采集。
- SSE 显式开启后非 2xx 可读取有界正文，仍无事件、无新增重试；关闭时保持响应头处立即拒绝。
- 详见 [Provider 接入](Documentation/ProviderIntegration.md#可选安全日志与受控失败采集)。

## Alpha.10 迁移提示

- Direct Enum/JSON Probe 现在使用明确唯一目标；本地验证身份使用必需的 `schemaVersion = 3` 与 `probeProtocolVersion = 2`。缺少/错误版本或含旧字段的历史身份严格拒绝，Alpha.9 Smoke 记录必须重新验证。

## Alpha.9 迁移提示

- 删除与 module 同名的 `BoneAgentKit` Facade；Agent 运行统一使用 `BoneAgent`。
- Workflow 公开术语统一为 `BoneWorkflow*`；Persistence、Run record、Checkpoint 与 Agent Step 不保留旧别名。
- 推理调用方式统一为 `BoneInferenceInvocationMode`；聚合式流传输统一使用 `BufferedStreaming`，逐事件入口仍为 `BoneInferenceEventStreaming`。
- Product/module/test target `BoneAgentLocalRuntime` 改为 `BoneAgentLocalModels`；Adapter abstraction 改称 `BoneLocalModelBackend*`。
- 本地验证身份改为 `BoneLocalExecutionVerificationIdentity`，并将 Grammar Parser 与 Grammar Sampler 身份分离；Alpha.9 编码使用必需的 `schemaVersion = 2`，缺少/错误版本或含旧字段的 Alpha.8 本地身份严格拒绝，不能静默映射。
- Constraint Runtime/control 改为 `BoneLlamaConstraintGenerationRuntime` 与 `BoneLlamaResolvedGenerationControl`。
- 删除旧 Prompt Encoder 与组合 Tool Calling 管线；统一使用 canonical Conversation Renderer + Tool Envelope。
- Alpha.9 是预发布 clean break，不提供旧 public typealias、Product 或 initializer；编译错误构成调用方迁移清单。

## 兼容承诺

- 1.0 前允许在 CHANGELOG 和迁移说明完整的前提下调整 API。
- 1.0 后遵循 SemVer；补丁版本不得删除公开符号或收紧合法输入。
- 保留聚合 Product 和现有 `import BoneAgentKit` 接入方式。
- 合法旧 assistant 文本消息继续读取；非法冲突 payload 不属于兼容输入。
- Package target 拆分前必须先通过旧客户端编译 fixture。

## 弃用周期

- 1.0 后公开 API 先标记 deprecated，并提供 renamed 或迁移说明。
- 1.0 后默认至少跨一个 minor 版本保留弃用入口；计划移除必须进入下一个 major 版本。
- Alpha 阶段可在 CHANGELOG 与迁移说明完整时执行 clean break；Alpha.9 明确不保留旧别名。
- 安全漏洞例外必须在 CHANGELOG 中说明影响、替代方案和紧急处理理由。

## 非承诺范围

- Provider 私有 wire DTO、Header、原始响应和内部 controller 不属于公开稳定接口。
- 模型具体能力由实例和请求解析，不按 Provider 名称永久承诺。
- llama.cpp 与 Foundation Models adapter 在独立 preview 版本稳定前不属于 1.0 必选依赖。

## 阶段一兼容差异

- 新增 `BoneWorkflowToolExecutionError.outcomeUnknown/recoveryRequired` 与 `BoneAgentError.toolOutcomeUnknown/toolRecoveryRequired`；Host 穷尽 switch 必须迁移，禁止按普通工具失败自动重试。
- `BoneLocalModelStore` 公开构造参数保持不变；测试用提交故障 seam 为 internal。安全例外：拒绝 `.` / `..` 模型 ID 、保留 staging 目录名、`.partial` 资产名和符号链接资产，不保留这些危险输入的旧行为。
- `BoneWorkflowAgentStepController.finish(.succeeded)` 在 waiting 状态拒绝；失败和取消清除授权 ticket，恢复成功路径不变。

## 阶段二安全兼容调整

- `BoneLlamaAdapterError.busy` 新增；同 Session 不排队，完整请求与卸载排空期间拒绝新 infer。
- 下载 Transport 方法签名不变，但完成 URL 必须等于 request.destinationURL，cancel 返回须停止写入；start 抛错不能留下后台 writer。
- Store/Catalog 保留 `.bone-download-staging` 及资产 `.partial.download` 大小写变体；下载磁盘预算为两份模型加 margin，溢出拒绝。
- Llama cancel 为协作控制，unload 等待在途调用退出；不承诺强制终止原生代码。

## 阶段三兼容调整

- BoneAgent initializer 追加默认 `monotonicClock: @Sendable () -> TimeInterval`；普通初始化源码兼容，不承诺函数引用/预编译二进制兼容。
- 原子 turn/tool execution reserve 为 internal；公开 Meter 方法与预算错误枚举不变。
- OpenAI 普通文本也必须单 choice、stop；流式另需 DONE。length → outputTruncated，过滤/拒绝/缺失/未知终态 → invalidResponse。保留 requiringSingleCompletedChoice 参数但不再允许宽松模式。
- SSE 未成帧 EOF 返回 invalidResponse；LF/CRLF 及逐字节 UTF-8 保留，未扩展 CR-only/BOM/Last-Event-ID。
- BoneAgent 两个 initializer 及 `run(modelID:messages:)`、`run(request:)`、`runUntilBoundary(request:boundary:)`、`runWorkflowStep(modelID:messages:controller:)` 追加默认 `snapshotContext:` 与 `modelSnapshotSink:`；带标签调用源码兼容。
- 追加默认参数后旧签名不再是协议 witness：把 `run(modelID:messages:)` 等签名抽成协议并要求 `BoneAgent` 满足的调用方需同步更新协议要求。
- 模型快照在返回值或错误抛出之前投递；能力门禁之前的拒绝不产出快照。


## Host 持久化契约测试 API

`BoneAgentTesting` 新增 `BoneWorkflowPersistenceContractSuite`、`BoneWorkflowPersistenceContractFixture`、`BoneWorkflowPersistenceContractFixtureFactory`、`BoneWorkflowPersistenceContractCase`、`BoneWorkflowPersistenceContractObservation`、`BoneWorkflowPersistenceContractOutcome`、`BoneWorkflowPersistenceContractFailure` 和 `BoneWorkflowPersistenceContractCapability`。

`run(factory:) async throws` 返回固定白名单 observations；fixture 提供 Store、cleanup 和可选的 reopen/独立连接回调。八个场景的 passed 仅代表相应行为探测通过，skipped 必须单独处理；取消抛出 CancellationError，原始 Host 错误不进入报告。Core Persistence API 与租约语义保持不变。

## 正确性修复兼容说明

- 新增 `BoneWorkflowAgentStepController.requireRecovery()` 与 `BoneWorkflowAgentStepEventKind.recoveryRequired`；事件穷尽 switch 需更新。
- Controller 提交异常/无效回执后禁止继续写入；直接调用保留 Store 错误，标准 progress sink 报 `toolRecoveryRequired`。Host 重读后重建，不把未确认提交当作普通业务失败。
- Gemini call ID 仍为 String，但 fallback 不再跨轮重复；opaque continuation 的累计格式为 Provider 私有实现，不构成稳定解码接口。

## P0 持久化契约澄清

- Core 协议签名及参考实现行为不变：payload 是合法 JSON 的业务 schema 不透明字节；create 接受并保存任意 UInt64 generation，acquireLease 是非幂等 CAS 换代。详细边界见 [Workflow 与恢复](Documentation/WorkflowAndRecovery.md)。
- `BoneWorkflowPersistenceContractCase` 新增 `opaqueCheckpointPayload` / `creationLeaseGeneration`，allCases 从 6 增至 8；工厂穷尽 switch 与固定数量断言需要更新。可选 capability 枚举不变，不提供 opaque payload 跳过能力。
- `BoneWorkflowPersistenceContractFailure` 新增 `seedCreateRejected` / `seedLoadFailed` / `opaquePayloadRejected` / `creationGenerationRejected`，穷尽 switch、报告消费者与差距守卫需要同步。它们按失败阶段分类，不宣称识别 Host 私有 schema 或底层故障根因。

## P1 Run 控制面

- 新增 `BoneWorkflowRunController`，以组合方式提供 create/bind/begin/pause/resume/recover/requestCancellation/stopRequestedExecution/reconcileTerminal；不改变既有 Persistence 协议、Run 状态表或 Effect Store 接口。
- 新增 `BoneWorkflowRunControllerContractSuite`、`BoneWorkflowRunControllerContractCase`、`BoneWorkflowRunControllerContractFailure`、`BoneWorkflowRunControllerContractObservation`，五项必需场景，无 skipped。factory 复用 `BoneWorkflowPersistenceContractFixture`，但场景枚举不同。
- 服务方法要求显式 expectedRevision，Worker 停止与终态协调还要求 leaseGeneration；begin/resume 必须换代，pause 也换代。Host 接入后必须使用返回 snapshot 的新 revision/generation 绑定 Worker 与 Effect，不能继续使用旧令牌。
- 请求取消返回 cancelling snapshot，而不是“执行已停止”的 Bool；Host 需要停止/对账后显式 reconcileTerminal。业务绑定、索引、扫描、授权、外部预算与 Worker 生命周期仍归 Host。

## P2 恢复扫描与索引边界

- 新增可选 `BoneWorkflowRecoveryScan` / `BoneWorkflowRecoveryScanResult`，内存参考实现新增 conformance；原 Persistence 四方法、Run Controller API 均不变。
- 新增 `BoneWorkflowRecoveryScanContractSuite`、`BoneWorkflowRecoveryScanContractFixture`、`BoneWorkflowRecoveryScanContractCase`、`BoneWorkflowRecoveryScanContractFailure`、`BoneWorkflowRecoveryScanContractCapability`、`BoneWorkflowRecoveryScanContractOutcome`、`BoneWorkflowRecoveryScanContractObservation`。
- 扫描为固定授权 scope 的完整一致快照，无分页和静默截断。包括 recoveryRequired 以支持人工调和，但不授权重新执行；隔离数为当前不可用记录计数，不是累计错误数。
- 业务实体反查、唯一非终态约束、生命周期与 Run＋实体原子创建留在 Host，推荐 seam 与事务要求见 [Workflow 与恢复](Documentation/WorkflowAndRecovery.md)。

## P3 取消安全判定

- 新增 `BoneWorkflowCancellationReadinessQuery`、`BoneWorkflowCancellationSnapshot`（嵌套 Session/Effect/Checks）、`BoneWorkflowCancellationReadiness`、`BoneWorkflowCancellationEvaluation`、`BoneWorkflowCancellationDecision`、`BoneWorkflowCancellationRejection`。
- 新增 `BoneWorkflowCancellationReadinessContractSuite`、`BoneWorkflowCancellationReadinessContractFixture`、`BoneWorkflowCancellationReadinessContractCase`、`BoneWorkflowCancellationReadinessContractFailure`、`BoneWorkflowCancellationReadinessContractObservation`；十一个必需场景无 skipped。
- 只读能力，无生产写入 API、无自动终态、无完整 session 存储。evaluation 绑定 Run revision/generation 与全事实 evidenceRevision，Host 必须在收口事务复核；不改变 RunController/Persistence/EffectStore 既有接口。

## P4 持久预算

- 新增 `BoneWorkflowRunBudget`（嵌套 Policy/Clock/Phase/Rejection/Decision/Reservation）、`BoneWorkflowRunBudgetError`、`BoneWorkflowRunBudgetStore`、`BoneInMemoryWorkflowRunBudgetStore`。
- 新增 `BoneWorkflowRunBudgetContractSuite` / Fixture / Case / Failure / Outcome / Observation 六个完整前缀类型，七场景，重开能力缺失明确 skippedReopen。
- 既有 `BoneRunBudget` 与 `BoneRunBudgetMeter` 不变。新持久预算以 Run 为键，open 不重置，reserve 是 revision CAS；used 库存与 attempted 失败尝试分别计数，final 保留不可被普通拒绝耗尽。
- durable 截止在达到任一 deadline 时拒绝（>=），时钟异常/截止永久阻塞。同Run policy/version必须完全一致；更换version不授权修改已有预算。预算编码 schemaVersion=1，解码执行验证，不承诺防恶意篡改。

## P5 工作单元账本

- 新增 `BoneWorkflowWorkLedger`（嵌套 Seed/Unit/Page/State/Preflight/Command）、`BoneWorkflowWorkLedgerError`、`BoneWorkflowWorkLedgerStore`、`BoneInMemoryWorkflowWorkLedgerStore`。
- 新增 `BoneWorkflowWorkLedgerContractSuite` / Fixture / Case / Failure / Observation 五个完整前缀类型，七场景无 skipped。
- Run 级 aggregate revision/generation CAS；page 是预留请求尝试序号而非成功结果页数，knownFailure 不回退页号；split 父与子原子保存。opaque Data 单项4MiB。
- 账本无任意状态 Codable 恢复入口；Seed/Command 编码后仍须验证重放，Host 负责版本化日志/存储。旧代在途页不自动转交/重放；显式恢复采用下述独立对账能力。既有 Run/Budget/Effect API 不变。

## P6 执行会话与 continuation

- 新增 `BoneWorkflowExecutionSession`、`BoneWorkflowExecutionSessionError`、`BoneWorkflowSessionLedger`、`BoneWorkflowExecutionSessionStore`、`BoneInMemoryWorkflowExecutionSessionStore`。
- 新增 `BoneWorkflowExecutionSessionContractSuite` / Fixture / Case / Failure / Observation 五个完整前缀类型，五场景无 skipped。
- admission 为有界不透明 Data，admissionHash 对原始字节SHA256；零基序列、一次性nonce、permit消费与session创建采用ledger CAS。prepare/consume/revoke 的nonce墓碑保留，Command不Codable，Ledger编码不含nonce原文。
- Hash/nonce不是业务授权或Run lease；Host需在消费事务复核可变化事实。不重置P4预算、不复活Run终态；P5跨代对账独立于session API。Session/Ledger schemaVersion=1，解码重验，不承诺抗存储回滚。

## P5 补齐：跨代工作页对账

- 新增可选 `BoneWorkflowWorkReconciliationStore`，不修改原 Store 的必需方法；内存参考增加 conformance。
- 新增嵌套 `BoneWorkflowWorkLedger.Reconciliation` / Outcome、纯 `reconciling` 和 Page.reconciliation 审计记录。精确目标+旧代/当前代+aggregate revision绑定；保留原页代、nextPage与计数。
- 新增 `BoneWorkflowWorkReconciliationContractSuite` / Fixture / Case / Failure / Observation，八场景必需，无 skipped。
- Host提交明确knownFailure/committed，不能用未知结果或缺Worker证明失败；已记录响应不可替换。证据引用不认证业务授权，不自动跨Store提交或重发请求。
