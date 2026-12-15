<div align="center">

# BoneAgentKit

**面向 Swift 应用的可控 Agent Runtime。**

让 Swift App 复用已有业务服务，在授权范围内执行多步任务，交付可核验的结果。

[![Swift 5.9+](https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white)](https://www.swift.org)
[![iOS 13+](https://img.shields.io/badge/iOS-13%2B-111111?logo=apple)](https://developer.apple.com/ios/)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-111111?logo=apple)](https://developer.apple.com/macos/)
[![License: AGPL-3.0-only](https://img.shields.io/badge/License-AGPL--3.0--only-663399)](LICENSE)

</div>

配置模型、定义角色与规则、注册工具和权限，即可提交任务。SDK 负责上下文、工具调度和执行控制；App 负责业务数据、权限策略、结果验收和界面。短期只读任务不要求数据库或 Workflow；跨重启恢复才需额外接入宿主存储。

## Products

| Product | 用途 | 二进制依赖 |
| --- | --- | --- |
| `BoneAgentKit` | 推理、Tool Calling、Agent Runtime、Workflow、授权和恢复契约 | 无 |
| `BoneAgentTesting` | Synthetic Provider、Scripted Engine、Recorder、Scenario、Crash Harness 与 Host 持久化契约验收套件 | 无，仅测试使用 |
| `BoneAgentTools` | 可选计算、日期时间、资料检索读取、静态网页、联网搜索与用户询问；由宿主显式注册和授权 | 无 |
| `BoneAgentLocalModels` | 本地模型 Catalog、下载、校验、存储、环境规划和 Runtime Probe | 无 |
| `BoneAgentLlama` | llama Runtime seam、Conversation Renderer、受限 GBNF、UTF-8 Stop、Probe 与默认 text-only、可验证 Constraint/Tool Calling Engine | 无，不包含 llama.cpp |

Provider 渠道图片由 `BoneAgentKit` 内部资源 Target 管理，不作为独立 Product 暴露。

## 安装

`0.3.0-alpha.3` 用于 App 集成测试，不代表生产验收通过。核对标签构建与源码提交后，在 Xcode 选择 **Exact Version** 或在宿主的 `Package.swift` 中固定版本。`0.3.0-alpha.1` 和 `0.3.0-alpha.2` 未通过 Swift 6.1.2 的完整构建检查，旧版 `0.2.0-alpha.31` 不包含 `BoneAgentTools`。

```swift
dependencies: [
    .package(
        url: "https://github.com/taokoplay/BoneAgentKit.git",
        exact: "0.3.0-alpha.3"
    )
]
```

若只在本地联调相邻目录中的 SDK 源码，可将上述依赖替换为 `.package(path: "../BoneAgentKit")`。验证远端版本时不要保留本地覆盖。

基础运行目标只需要 `BoneAgentKit`；使用内置工具时再按需添加 `BoneAgentTools`：

```swift
.target(
    name: "AppCore",
    dependencies: [
        .product(name: "BoneAgentKit", package: "BoneAgentKit")
    ]
)
```

测试目标可按需增加：

```swift
.product(name: "BoneAgentTesting", package: "BoneAgentKit")
```

本地模型能力是独立 Product，只有显式依赖时才会进入调用方的依赖图。

> [!IMPORTANT]
> 当前为预发布版本。生产项目应精确固定版本或 revision，不要自动跟随 `main`。

## 五分钟开始

想先看一次真实的工具执行？在仓库根运行下方[离线示例](Examples/ResourceReadingDemo/README.md)。脚本模型请求预览和回读，工具返回的数据由独立验收器核对，预期合计为 `5`。不需要密钥或建库。

```bash
swift run --package-path Examples/ResourceReadingDemo ResourceReadingDemo --scenario preview --values '3,4,-2'
```

已有 `engine` 和 `EchoTool` 时，以下是直接装配方式；可独立编译的示例见[快速开始](Documentation/GettingStarted.md)。

```swift
import BoneAgentKit

let registry = try BoneAgentToolRegistry(
    tools: [BoneAnyAgentTool(EchoTool())]
)

let agent = BoneAgent(
    inferenceEngine: engine,
    toolRegistry: registry,
    toolContext: BoneAgentEmptyContext(),
    configuration: try BoneAgentConfiguration(maximumSteps: 4)
)

let result = try await agent.run(
    modelID: "model-id",
    messages: [
        BoneInferenceMessage(role: .user, content: "Say hello")
    ]
)
```

如果已有 `BoneInferenceEngine`，也可以用 Builder 减少常见装配代码：

```swift
let agent = try BoneAgentBuilder(inferenceEngine: engine)
    .withTool(EchoTool())
    .build()
```

需要使用内置 OpenAI、Anthropic 或 Gemini 协议 Engine 时，可直接传入
`BoneInferenceProviderConfiguration`；Provider kind 只选择协议适配器，不会替模型授予未经验证的能力：

```swift
let agent = try BoneAgentBuilder(
    providerConfiguration: providerConfiguration
)
    .withTool(EchoTool())
    .build()
```

`BoneAgentProviderFactory` 和 `BoneAgentBuilder` 不替代低层 Engine、Transport 或 Host profile 注入；它们只提供常见的组合入口。

需要查看某个渠道当前可用的模型与上游地址时，使用 `BoneInferenceService`：

```swift
let service = try BoneInferenceService.bundled()
let entry = service.provider(ident: "OpenAI")!
let configuration = BoneInferenceProviderConfiguration(
    kind: .openAI,
    apiKey: apiKey,
    baseURL: entry.defaultBaseURL!
)

let list = try await service.modelList(
    forProvider: "OpenAI",
    configuration: configuration
)
```

模型列表仅包含本次上游发现结果，按上游顺序去重，名称与能力以上游为准；不合并或回退本地目录、缓存。未请求或失败时返回空列表，并通过 `discoveryOutcome` 区分状态；
详见 [Provider 接入](Documentation/ProviderIntegration.md#模型列表与上游地址)。

完整的 Engine 与 Tool 定义见 [5 分钟快速开始](Documentation/GettingStarted.md)。

## 核心能力

### 推理与 Tool Calling

- 供应商无关的文本、Streaming、Tool Calling 与结构化输出契约；
- 渠道配置与模型列表：`BoneInferenceService` 统一查询本次上游候选与端点；本地目录仅提供 Provider 配置及已选 ID 的容量、协议元数据，不作为候选来源；
- 云端与本地目录共用带证据来源的可选模型能力 Profile，已知能力与 Engine/Runtime 实现取交集，unknown 保持兼容且不冒充模型级验证；
- OpenAI、Anthropic、Gemini 请求和事件聚合，并为经过真实 Smoke 绑定身份的精确模型提供原生 Output Constraint seam；
- 请求级 Capability 推导与 Output Constraint：云端使用官方 JSON Schema 字段，本地由受信任 Compiler 将精确 Enum 或受支持的 `BoneToolSchema` 子集编译为 GBNF，并交给真实 Grammar Sampler；未实现、未验证或身份漂移时在联网或本地生成前 fail closed；
- 强类型、`Codable & Sendable` 的 Tool Schema 和结果模型；
- 默认串行、显式只读并行的确定性调度；
- Run 终态模型使用快照：模型身份、能力与证据来源、上下文限制、参数回显、终态与用量，只回传不落盘；
- 可选跨 Provider 上下文管理：按完整 User Turn 裁剪、工具结果 UTF-8 限长、可选 Host 摘要与失败回退，默认关闭；
- `BoneAgent.runEvents` 提供真实 Provider 增量事件、Tool 生命周期和唯一正式终态；不会把 buffered 响应或 Llama 整段生成伪装成实时 delta；
- 可选 `BoneAgent.runObservedEvents` 关联实时事件与状态/Token 的运行身份，提供本流序号和端到端有界队列；慢消费可背压，原生回调溢出明确失败，正式 UI 由接入方负责；
- `BoneAgentConversation` 提供跨成功 User Turn 的显式私有会话状态，不替代 Workflow checkpoint，也不自动落盘。

### Workflow 与恢复

- 冻结 Workflow Plan 和 Run / Step / Attempt 状态机；
- 原子 Run + Checkpoint、CAS 和 lease generation fencing；
- Effect Intent / Receipt 与 reconcile-first 恢复；
- 可选 Host-owned Agent execution snapshot reference，将会话恢复正文留在 Host Store，并与 Step checkpoint 的 revision、lease 和执行身份绑定；
- 对不可确认副作用使用 `outcomeUnknown / recoveryRequired`，不伪造 exactly-once；
- 安全事件、状态投影和可注入 Persistence seam。

### Host 持久化契约验收

- `BoneAgentTesting` 的 `BoneWorkflowPersistenceContractSuite` 接受每场景隔离的 Host Store 工厂；
- 验证快照提交、拒绝后的原子性、CAS 单赢家、generation fencing，以及可选的重新打开与独立连接一致性；
- 返回固定白名单报告；缺能力明确 skipped，不计为通过；
- 不包含数据库实现，不认证真实进程崩溃、断电持久性或 lease 到期。见 [接入说明](Documentation/Testing.md#host-持久化契约验收)。

### 本地模型基础设施

- 版本化 Catalog、可信下载源、SHA-256 和原子安装；
- 设备环境快照、确定性运行预算和两阶段 Probe；
- 不链接 llama.cpp 的 Runtime seam、真实 Token 容量规划、模板无关 Conversation 与 GGUF Native Template Renderer seam；
- Tool Envelope 与会话模板解耦，并提供受约束的严格 JSON Tool Envelope；
- 当前状态快照与 `AsyncStream` 实时通知。

## 执行模型

```text
User Intent
    ↓
Agent Runtime / Context Planning
    ↓
Model Inference
    ↓
Tool Scheduling / Authorization
    ↓
Tool Execution / Effect Receipt
    ↓
Persistence / Recovery
    ↓
Next Step or Final Result
```

上图是包含 Workflow 的完整接入路径，不是每次 Agent 调用都会自动执行的持久化流程。仅做推理或短期查询时，可以直接使用 `BoneAgent.run`，无需创建 Workflow 数据库。

Kit 负责执行控制面；App Host 负责业务 Intent、数据来源、UI、用户设置、凭据注入和持久化实现。两者只通过公开协议、类型化 Adapter 和不透明引用连接。

详见 [架构与模块边界](Documentation/Architecture.md) 和 [App Host 集成边界](Documentation/CharacterHostIntegration.md)。

## 文档

### 开始使用

- [5 分钟快速开始](Documentation/GettingStarted.md)
- [Swift Package 接入](Documentation/PackageIntegration.md)
- [Provider 与 Tool 扩展](Documentation/ProviderIntegration.md)

### 核心概念

- [SDK 状态与路线图](Documentation/SDKStatusAndRoadmap.md)
- [SDK 职责审计与八项任务验收](Documentation/SDKResponsibilityAudit.md)
- [架构与模块边界](Documentation/Architecture.md)
- [Tool Calling](Documentation/ToolCalling.md)
- [可选内置工具 · BoneAgentTools](Documentation/BuiltInTools.md)
- [Workflow 与恢复](Documentation/WorkflowAndRecovery.md)
- [跨 Run 会话连续性](Documentation/ConversationContinuity.md)
- [业务提示词 Profile](Documentation/PromptProfiles.md)
- [上下文压缩](Documentation/ContextCompaction.md)
- [Agent 实时事件流](Documentation/AgentStreaming.md)
- [本地模型基础设施](Documentation/LocalModels.md)

### 运行与治理

- [Testing 与 Harness](Documentation/Testing.md)
- [安全与隐私](Documentation/SecurityAndPrivacy.md)
- [来源与许可](Documentation/LicensingAndProvenance.md)
- [完整文档地图](Documentation/INDEX.md)

## 验证

```bash
swift package resolve
swift test
swift test \
  -Xswiftc -strict-concurrency=complete \
  -Xswiftc -warnings-as-errors
swift run BoneAgentLiveProviderSmoke --dry-run
```

## 当前限制

- 当前提供确定性 Workflow + 局部 Agent Step，不支持任意 DAG；
- 不保证 exactly-once；不可查询的外部副作用可能需要人工恢复；
- App 被系统终止后不会永久后台运行；仅在 Host 接入 Workflow、持久层及接管策略后，才可基于保存的检查点恢复。直接 `BoneAgent.run` 不会自动落盘或重启恢复；
- Synthetic Fixture 和 Simulator 不能替代真机及真实 Provider 验收；
- `BoneAgentLlama` 默认只承诺文本能力；Native Template、受约束输出和 Tool Calling 都需具体 Runtime 显式实现并通过绑定完整执行身份的真实 Smoke。GBNF 只支持文档列出的 sound 子集，且 Grammar 后仍执行 SDK 复验；当前不提供 Agent 级实时 Token Streaming 或可靠加载百分比；
- Agent 实时事件流只接受真实 Provider event stream；delta 是未完成草稿，只有 `completed` 才是正式结果，原始 Tool arguments 不会进入事件；
- 上下文摘要、跨 Run 会话私有状态、Provider continuation 和 Host 持久化数据不由 SDK 自动加密、认证、落盘或跨进程恢复，需由 Host 实现相应 CAS、所有权与未知操作对账；Agent Step 的 execution snapshot 目前只提供 Host-owned 引用和联合提交协议，不包含默认持久化实现。
- 未核验的 Model 级能力保持 unknown，不按模型名称猜测；当前 bundled 云模型尚未写入 Provider Smoke 身份，因此云端 Constraint seam 默认不自动启用。

## 许可证

从 `0.2.0-alpha.2` 起，源码和文档采用 [GNU AGPL v3.0 only](LICENSE)（`AGPL-3.0-only`）。`0.2.0-alpha.1` 及更早 tag 保持签发时的 proprietary 许可。

> [!NOTE]
> `Sources/BoneAgentProviderAssets/Resources/ProviderIcons/` 下的 Provider PNG 及其中涉及的第三方商标不在 AGPL 授权范围内。分发前请阅读 [NOTICE.md](NOTICE.md)。
