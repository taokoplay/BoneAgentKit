# Swift Package 接入

## 当前形态

BoneAgentKit 通过独立 Git 仓库中的 Swift Package 分发。调用方应使用明确版本或精确 revision，并只链接实际需要的 Product。

```swift
.package(
    url: "https://github.com/taokoplay/BoneAgentKit.git",
    exact: "0.3.0-alpha.3"
)
```

基础调用方只需依赖 `BoneAgentKit`；本地模型基础设施和 Adapter 是独立 Product，不会因基础依赖自动启用。

Git Tag 是 SwiftPM 依赖解析的版本事实源。`BoneAgentKitVersion.current` 是供日志、诊断和兼容检查使用的运行时镜像。`0.3.0-alpha.3` 仅供集成测试。核对 `Package.resolved` 中的版本和 revision 与标签指向的源码提交一致。`.package(path: "../BoneAgentKit")` 仅用于本地联调，不能证明标签可解析。

## 从 0.2.0-alpha.31 迁移到 0.3.0-alpha.3

确认标签构建通过并审核提交后，再将 SwiftPM 精确版本更新为 `0.3.0-alpha.3` 并重新解析依赖。`0.3.0-alpha.1` 的网页工具和 `0.3.0-alpha.2` 的严格并发测试在 Swift 6.1.2 下编译失败，从这两版升级无需迁移数据。相比 `0.2.0-alpha.31`，本版新增可选的 `BoneAgentTools`、兼容网关模型发现和有界 Agent 观察流。普通 `BoneAgent.run` 不需要建库。使用持久化能力时，请额外检查下列迁移边界。

- 使用[持久文件存储](BuiltInTools.md#持久文件容量管理)的开发版宿主可读取旧存档。新导入的无 BOM UTF-8 文件可以复用原文，旧实现无法读取新布局；同目录写入方应统一升级，回滚前先核对存档兼容性。

- 使用长期 Session 的宿主在暂停后须先调用 `resume` 再调用 `run`；未来调度不能隐式恢复。每轮成功时 `active` 与新快照通过一次联合提交写入，宿主应读取 Store 返回的 revision，不应按历史提交次数推算版本。

- `BoneInferenceService.modelList(forProvider:configuration:)` 覆盖 OpenAI-compatible 和 Anthropic-compatible 模型列表，支持当前基址下的声明路径、匿名读取及兼容网关同站路径 fallback。候选仅来自本次上游、按发现顺序去重，名称与能力以上游为准；未请求或失败时为空并保留 `discoveryOutcome`，不合并或回退本地目录、缓存。未声明发现端点的渠道不猜测地址；本地目录仍可为 Provider 配置及已选 ID 提供容量、协议元数据，执行能力仍需 Host 证据验证。
- `BoneAgent.runObservedEvents` 提供带 `runID` 和本流 `sequence` 的观察信封。使用有界流控 Engine 时，队列、单事件载荷和取消均有明确预算。自定义 Engine 需要实现对应的流控协议才能获得端到端背压。
- 真实 Provider、生产 Host、跨进程持久化、最低 Swift 5.9 工具链、iOS 真机和 RSS 性能仍需接入方单独验收。

从 `0.2.0-alpha.5` 升级时，使用方的 `BoneLlamaRuntime` 实现必须适配新的真实 Token 容量契约：增加 `tokenize(prompt:)`，并将旧 `generate(prompt:options:)` 改为 `generate(prompt:executionPlan:options:)`。Runtime 必须按 `executionPlan.prefillRanges` 对完整 Prompt 的 Token IDs 分批 prefill；完整迁移要求见 [LocalModels.md](LocalModels.md#从-alpha5-迁移到-alpha6)。只使用云 Provider 或未链接 `BoneAgentLlama` 的调用方不受该协议变更影响。

当前预发布开发线提供完整的本地 Constraint Runtime 闭环。Alpha.9 已删除 `promptEncoder` / `toolCalling` 旧初始化入口；调用方必须使用 `conversationRenderer` + `toolEnvelope`。Native Template Runtime 必须通过 `nativeTemplateCapabilities()` 声明 reasoning mode 与 add-generation-prompt 支持。Stop-only 可继续实现 `BoneLlamaControlledGenerationRuntime`；请求级 Constraint 和受约束 Tool Envelope 必须实现 `BoneLlamaConstraintGenerationRuntime`，并把 SDK 的 compiled artifact 接入实际 Grammar Sampler。用于高级 Smoke 身份时还应实现 `BoneLlamaRuntimeVerificationIdentifying`。未实现对应协议时必须失败关闭，不会静默降级。

同一开发线也为官方 OpenAI、Gemini 和 Anthropic 增加请求级原生 Output Constraint seam。调用方只设置 `BoneInferenceRequest.outputConstraint`，不得同时设置 structured `responseFormat` 或非空 Tools。Engine 只有在精确模型的 `.providerSmoke` Profile 包含与当前 Provider、Endpoint 摘要、API、Mapper/Decoder、Constraint 方言和调用模式完全匹配的 `BoneProviderCapabilityVerificationIdentity` 时才启用；Bundled Catalog 当前没有此类真实 Smoke 身份，因此默认不会自动授权。普通云调用方无需接入 Llama Renderer、Tokenizer 或 Runtime 身份。

## Alpha.12 测试能力

需要验收 Host Persistence Adapter 时，在测试目标显式链接 `BoneAgentTesting`，调用 `BoneWorkflowPersistenceContractSuite`；无需修改生产目标依赖。此套件不随基础 Agent 自动运行，也不提供数据库。只使用 Agent 推理或本地只读查询的 App 不必为此新增任务持久化。示例及缺能力处理见 [Testing](Testing.md#host-持久化契约验收)。

## 从 alpha.29 迁移到 alpha.30

将 SwiftPM 精确版本更新为 `0.2.0-alpha.30` 并重新解析依赖。本版包含可选输出验收与有界修正、文本资源预览/分页回读、原生图片理解输入，以及统一运行状态、Token 和长期会话统计。保持 Swift 5.9 / iOS 13 / macOS 13 的声明下限，没有新增外部 Package 或二进制依赖。

- `BoneInferenceCapability.imageInput` 与 `BoneToolResultContent.multimodal` 是新增 enum case，调用方穷尽 switch 需适配。图片需显式配置精确模型视觉估算器、容量和授权解析器；现有字符串/JSON 工具不自动变成图片输入。详见 [图片理解输入](ImageUnderstanding.md)。
- `statusSink` / `tokenSink` 是 nonthrowing、有序 await 的观察入口。默认高频统计更新按 100 ms 合并，阶段与终态立即投递；通过 `await agent.currentTokens` 可读取尚未通知的最新统计，`currentStatus.tokens` 则保留最近一次生成状态快照时的值。`requests` / `toolTimings` 为有界诊断明细，完整累计请读取 totals/statistics，并检查 omitted/coverage 字段。详见 [运行状态](AgentStatus.md) 与 [Token/会话统计](TokenStatistics.md)。
- 普通 Tool JSON、Workflow checkpoint 和私有会话版本保持原有契约；新观测统计不会自动持久化。跨重启恢复后的历史耗时/用量明确未知。输出校验、修正、资源读取及图片存储的业务规则仍由 Host 注入。
- 既有 `alpha.29` 标签指向 `37b39a40d`，其中运行时版本镜像仍为 `alpha.28`；本版统一镜像、README 与 tag，不改写旧标签。不得只凭旧运行时镜像判断是否已经接入 `alpha.29` 的功能。

本 tag 为预发布。真实 Provider/生产 Host/真机、最低 Swift 5.9 工具链及资源权利验收仍需各自完成；本地回归通过不等于生产准入。

## 从 alpha.27 迁移到 alpha.28

将 SwiftPM 精确版本更新为 `0.2.0-alpha.28` 并重新解析依赖。本版移除 `BoneInferenceReasoningOptions` 的旧 `mode`、`effort` 和 `budgetTokens` 请求字段，统一使用 `BoneInferenceReasoningSelection` 和 Host profile 映射。`providerDefault` 保留 Provider 默认行为，`disabled` 明确关闭，`level` 由 profile 映射到 Provider effort 或 thinking budget；旧 reasoning JSON 不会静默迁移。现有接入方应在升级前改用 selection API。本版未完成真实 Provider 或生产 Host 验收，不代表生产准入。

Profile 可通过非空 `supportedLevels` 限定并调整请求等级；未命中时优先选择更高支持等级，没有更高等级才向下回退，集合为空则直接尝试映射。effort/level 协议使用 `levelMap` 或 `effortValues` 中匹配的等级原值，budget 协议使用 `budgetByLevel`；映射及协议校验失败时拒绝请求。旧 reasoning JSON 不会静默迁移，需由调用方在升级前转换为 selection。本节描述 `0.2.0-alpha.28` 的 clean break；`alpha.29` 另增加 Anthropic 无 profile 时显式 `.disabled` 的支持，详见 [思考配置](ModelMetadataAndReasoning.md#校验与错误边界)。

## 从 alpha.26 迁移到 alpha.27

将 SwiftPM 精确版本更新为 `0.2.0-alpha.27` 并重新解析依赖。本版修复 Anthropic 普通文本真实流式响应在 `max_tokens` / `max_output_tokens` 下的展示语义：保留已生成文本并标记 `BoneInferenceFinishReason.length`；非流式调用、Tool Call、结构化输出和 thinking continuation 继续保持严格截断拒绝。另修复 `assistantTurn` Provider usage 在 Agent 快照路径中的保留。现有请求格式与持久化格式不变。本版未完成真实 Provider 或生产 Host 验收，不代表生产准入。

## 从 alpha.25 迁移到 alpha.26

将 SwiftPM 精确版本更新为 `0.2.0-alpha.26` 并重新解析依赖。本版只补充可读错误文案与模型列表诊断日志：
`BoneInferenceProviderCatalog.Error` 实现 `LocalizedError`，`localizedDescription` 直接说明供应商与字段
（例如“供应商 KimiCodingPlan 的 modelDiscovery.endpoint 不是合法的 https 地址。”），Host 不再需要按 case
序号自行映射；错误枚举的 case 与序号未变。模型列表上游失败时新增一行安全控制台日志，不含 URL、Header、
凭据或响应正文。推理请求、凭据边界与持久化格式不变。完整用法见
[Provider 接入](ProviderIntegration.md#模型列表与上游地址)。本版未完成真实 Provider 或生产 Host
验收，不代表生产准入。

## 从 alpha.24 迁移到 alpha.25

将 SwiftPM 精确版本更新为 `0.2.0-alpha.25` 并重新解析依赖。本版仅修正模型列表诊断：
兼容网关返回 HTTP 200 + `success: false` 时按业务错误码映射为 `invalidCredential` 或
`httpStatus`，Host 可区分令牌过期与端点错误；模型列表仍在上游失败时回退内置，不改变请求、
凭据与持久化格式。另补充 MiniMax 与通义千问 Anthropic 渠道的模型列表路径实测，确认分别使用
`{origin}/v1/models` 与 `{origin}/compatible-mode/v1/models`。完整用法见
[Provider 接入](ProviderIntegration.md#模型列表与上游地址)。本版未完成真实 Provider 或生产 Host
验收，不代表生产准入。

## 从 alpha.23 迁移到 alpha.24

将 SwiftPM 精确版本更新为 `0.2.0-alpha.24` 并重新解析依赖。本版收敛模型获取入口：统一使用
`BoneInferenceService.modelList(forProvider:configuration:)`；`BoneInferenceProviderModelListLoader`、
`BoneInferenceModelDiscoveryClient`、`BoneInferenceModelDiscovering`、`BoneInferenceRawModelListRequest`
改为 internal，`discoverAgnesModels()`、`discover(using:)`、`fetchRaw(_:)` 不再公开。需要代理或自定义
网络时，通过 `BoneInferenceService` 初始化器注入 `BoneInferenceHTTPTransport`。模型列表端点改为优先按
当前 `baseURL` 解析目录 `apiPaths.models`，支持 `{origin}`，内置目录版本为 10；既有推理请求、凭据边界
和持久化格式不变。完整用法见 [Provider 接入](ProviderIntegration.md#模型列表与上游地址)。本版未完成
真实 Provider 或生产 Host 验收，不代表生产准入。

## 从 alpha.22 迁移到 alpha.23

将 SwiftPM 精确版本更新为 `0.2.0-alpha.23` 并重新解析依赖。本版新增 Provider 与模型目录的统一入口：`BoneInferenceService` 聚合目录查询、模型列表与上游端点解析；`modelList(forProvider:configuration:)` 先请求上游模型列表，失败或不可请求时回退内置目录，并通过 `discoveryOutcome` 披露状态。`Entry.ident` 仍为字符串，既有目录查询和引擎调用不需要迁移；发现客户端已内部化，获取模型统一走 `BoneInferenceService.modelList(forProvider:configuration:)`。模型列表属于新增只读入口，不改变推理请求、凭据边界或持久化格式。完整用法见 [Provider 接入](ProviderIntegration.md#模型列表与上游地址)。本版未完成真实 Provider 或生产 Host 验收，不代表生产准入。

## 从 alpha.21 迁移到 alpha.22

将 SwiftPM 精确版本更新为 `0.2.0-alpha.22` 并重新解析依赖。本版扩展安全失败诊断，新增可选日志适配和默认关闭的受控失败响应采集；现有调用不自动开启任何日志或原始响应采集，无需数据库或 checkpoint 迁移，也不新增重试或改变稳定错误枚举。

需要排查 HTTP 拒绝时，Host 必须分别显式接入安全日志和私有采集回调；后者可能含服务端回显的用户内容或凭据，不得写入普通 Logger、错误映射或持久化。默认 SSE 非 2xx 采集有独立容量与固定时限，不产生 SSE 事件；注入的 `streamLoader` 没有原始错误正文，不提供该采集能力。完整代码与边界见 [Provider 接入](ProviderIntegration.md#可选安全日志与受控失败采集)。本版未完成真实 Provider 或生产 Host 验收，不代表生产准入。

## 从 alpha.20 迁移到 alpha.21

将 SwiftPM 精确版本更新为 `0.2.0-alpha.21` 并重新解析依赖。本版增加模型目录元数据、显式 reasoning 配置和 OpenAI/Anthropic 思考续接；默认行为保持兼容，未配置 reasoning profile 时仍不会自动开启思考参数。Host 必须根据实际渠道、模型和端点注入并验证 `BoneInferenceReasoningProfile`。本版未完成真实付费 Provider Smoke，不代表生产准入。

## 从 alpha.19 迁移到 alpha.20

将 SwiftPM 精确版本更新为 `0.2.0-alpha.20` 并重新解析依赖。此版修复 SDK 分块文件读写误用 iOS 13.4 Swift API 导致的 iOS 13.0 构建失败，不改变公开 API、最低系统版本、模型配置或安装数据格式，不需要数据库/模型数据迁移。不要修改 Xcode 下载缓存，也不需要通过提高 Host 的 deployment target 掩盖错误。

较低的 SDK 部署下限不会降低较新系统上的模型能力；真实后端 Binary 的最低系统、设备资源和 load/smoke 仍需单独核验，见 [最低系统版本与实际推理条件](LocalModels.md#最低系统版本与实际推理条件)。本次修复不补齐 Host 第三方库缺少的 Simulator 架构，也不等于完整 App 的模拟器链接已通过。已发布 alpha.19 tag 保持不变。

## 从 alpha.18 迁移到 alpha.19

从 alpha.18 升级到 alpha.19 前，请阅读 [上下文压缩](ContextCompaction.md)、[跨 Run 会话连续性](ConversationContinuity.md) 与 [Agent 实时事件流](AgentStreaming.md)。新能力均为显式 opt-in：上下文管理默认关闭，Conversation 需要 Host 自行加密/认证/CAS，实时流只接受真实 Provider event stream；不会自动迁移 Host 数据库、启用摘要、替换 Workflow checkpoint 或将 Llama 整段生成伪装成实时 delta。alpha.19 用于 Host 更新测试；请核对 tag 解引用的精确 SHA，再执行兼容与持久层验收，不将预发布等同于生产准入。

从 alpha.17 迁移到 alpha.18 的 Workflow Host 要求仍见 [Workflow Host 迁移与发布交接](WorkflowHostMigration.md)。

## 依赖方向

```text
UI ───────────────→ Business Service
Agent Adapter ────→ Business Service
Package ✕────────→ App Business Service
```

Package 不引用 Host 数据库、UI 框架、凭据存储或业务 Service。Provider Catalog JSON 与渠道图片是 Package 静态资源；用户密钥、自定义 Provider 和运行结果不进入 Resources。

正确的可退出性是：删除 Adapter 后，业务 Service 不受影响。如果删除 Adapter 会迫使数据库或业务领域重写，说明 Host 逻辑已经泄漏进 Package，必须先移回项目层。

## 接入门禁

1. 固定已审核版本，不跟随不稳定分支自动更新；
2. 在干净环境验证网络解析、构建和资源加载；
3. 保持公共 API baseline 和兼容策略；
4. 测试不得依赖任一 Host 的业务类型或本地目录；
5. 对新增第三方代码、资源、模型或 Binary 执行许可、来源和安全审计。

## 从 alpha.14 升级到 alpha.15

本版新增 API 均保留原初始化默认值，但需检查以下行为变化：

1. 默认 Debug 不再记录请求正文。若确需敏感载荷，应额外启用 `includesSensitivePayloads`，
   并限制日志留存与访问权限。安全响应诊断不需要开启 Debug。
2. 日志事件 `inference.response.received` 更名为 `inference.result.validated`。
   原名称并不能证明 HTTP 到达；新诊断 sink 的 httpResponseReceived 才表示完整响应返回。
3. 默认 Agent 仍为非流式。显式 bufferedStreaming 必须具有 totalTimeout、Host deadline
   或 Run 墙钟预算之一，且 Engine 实现 BoneInferenceBufferedStreaming。
4. Host deadline 必须基于 ProcessInfo.processInfo.systemUptime；不要传 Date/Unix 时间。
5. serverReasoning 与 reasoningDisclosure 独立；默认不发送扩展字段，不能把 hidden 解释为关闭 Thinking。

接入示例见 [ProviderIntegration](ProviderIntegration.md)，离线场景验证见 [Testing](Testing.md)。
SDK 不迁移 Host 的数据库、旧日志收集规则或既有任务预算，不自动修改用户模型参数。

## 从 alpha.15 升级到 alpha.16

本版为定向修复，无新增启用选项。拒绝 OpenAI/Anthropic 语义终态后的 Tool 参数追加，
保留 Agent 用户取消语义，并修正非法诊断字段与 max_output_tokens 摘要。
正常协议序列保持兼容；非法序列会失败且不执行 Tool，不能通过放宽校验恢复旧行为。
Host 应复跑既有非法序列和真实取消用例，再评估启用角色提取流式；不代表 Agnes 超时原因已解决。
