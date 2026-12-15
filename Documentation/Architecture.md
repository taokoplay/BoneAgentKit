# BoneAgentKit 架构

## Agent Harness 架构定位

BoneAgentKit 是采用 **Agent Harness 架构**的面向生产场景、仍处于预发布阶段的 Swift Agent Runtime SDK。这里的 Agent Harness 指围绕基础模型建立的受控执行环境，而不是某个名为 `Harness` 的类或目录。它将一次 Agent Run 所需的模型适配、上下文规划、Agent Loop、Tool 调度、策略与授权、状态提交、副作用对账和失败恢复组织成同一套控制面。

```text
User Intent
→ Agent Runtime / Agent Loop
→ Context Window Planning
→ Model Inference
→ Tool Scheduling / Authorization
→ Tool Execution (Effect Receipt for side effects)
→ Next Agent Step or Final Result
→ Host Acceptance
```

| Agent Harness 职责 | BoneAgentKit 实现 |
| --- | --- |
| Model / Provider abstraction | `Inference/Core`、`Inference/Providers` |
| Transport 与端点安全 | `Inference/Transport` |
| Model Catalog 与能力发现 | `Inference/Catalog`、`Inference/Discovery` |
| Context Window 管理 | `Inference/Context` |
| Agent Loop 与运行配置 | `Agent/Core` |
| Tool Registry 与强类型 Context | `Agent/Tools` |
| Tool Schema、策略与调度 | `Agent/Schema`、`Agent/Policies`、`Agent/Scheduling` |
| Run 事件 | `Agent/Events` |
| 授权和稳定 Tool Call 身份 | `Workflow/Authorization` |
| Tool 执行和副作用控制 | `Workflow/Execution`、`Workflow/Effects` |
| Checkpoint、持久化和恢复 | `Workflow/Persistence`、`Workflow/Recovery` |
| 可恢复步骤 | `Workflow/Steps` |
| Synthetic Test Harness | 独立 Product `BoneAgentTesting` |

因此，BoneAgentKit **保留可控 Agent Runtime 的架构能力，但不再用 Harness 作为生产 SDK 的品牌或领域目录**。`BoneAgentKit` 表示 Package/Product/module；`BoneAgent` 是唯一 Agent 运行入口；`BoneAgentTesting` 提供测试支持，崩溃边界遍历由 `BoneCrashBoundaryHarness` 承担。Alpha.9 不保留旧 Facade 或迁移 typealias。

## 分层与命名

BoneAgentKit 以独立 Swift Package 交付，依赖方向为 `App Host → BoneAgentKit`，Kit 不反向引用 Host 模型、数据库或 UI。

- `BoneInference*`：供应商无关的推理请求、响应、Provider 与 Transport 契约。
- `BoneAgent*`：Agent Runtime、Tool、Context、Registry、事件与确定性调度。
- `BoneWorkflow*` / `BoneEffect*`：持久 Workflow、授权、副作用与恢复契约。
- `BoneAgentTesting`：独立测试 Product，承载 Synthetic Fixture、Scripted Engine、Recorder、Scenario、Assertions、Crash Test Harness 与安全报告；生产 Product 不依赖它。

项目通过小协议和强类型 Context 做**协议组合**，不采用 `BaseAgent`，也不建立大型继承树。业务 Service 可由 UI、Tool 或测试直接调用，不能反向依赖 Agent Runtime。

## Provider 基础设施与退役终态边界

```text
App Host Provider/目录模型
→ App Host 显式映射
→ BoneInferenceProviderConfiguration
→ BoneInference Provider
→ BoneInferenceHTTPTransport
→ BoneInferenceURLSessionTransport
```

`BoneInferenceHTTPTransport` 统一承载非流式 HTTP、模型发现有限重试和 SSE 事件请求。最终 URL 解析后执行 HTTPS/私网 HTTP 门禁，自定义 Header 不能覆盖认证、Cookie、Host 或消息边界字段；Transport 的错误和指标不携带 Prompt、正文、凭据、响应正文或 URL query。

Host 的 Catalog、模型发现、Provider 连通性、图片和文本执行均可使用这条链路。设置 UI、持久化与用户配置保留在 App Host，只映射到 BoneInference 公开类型；BoneAgentKit 不依赖 Host 的业务模块。

旧 Kit 删除前的 `111 tests, 0 failures` 历史基线按行为类别接管，不复制旧源码或旧 API。完整映射与删除门禁见 [LegacyProviderMigration.md](LegacyProviderMigration.md)。

## 当前运行链路

```text
BoneAgent.run（actor，同一实例不能并发执行两个 Run）
→ BoneInferenceEngine.infer
→ 完整 Assistant Turn（text / structured / 0...N Tool Calls）
→ BoneToolCallScheduler（默认串行，显式安全时有界并行）
→ BoneAgentToolRegistry + 参数与影响校验 + 按需授权
→ 实际工具结果进入下一轮推理，直至交付或停止
```

没有工具调用时可直接返回模型结果。普通只读任务不需要 Workflow 或存储实现。每次 `infer` 消耗一步；Tool 参数和结果有容量门禁。事件用于观察执行，不代替业务验收。

需要记录步骤时显式使用 `BoneAgent.runWorkflowStep` 并绑定控制器。Workflow 使用冻结 Plan、Run/Step/Attempt 状态机、组合 Persistence、CAS revision 与 lease generation fencing。有外部影响的调用即使从普通 Run 发起也必须通过相应授权与 Effect 管线，不能因不启用长期会话而绕过。SDK 提供恢复决策，业务结果由宿主核实。见[职责审计](SDKResponsibilityAudit.md)。

## Capability 与实现事实

`text`、`structuredOutput`、`constrainedOutput`、`toolCalling`、`streaming` 已从声明性 metadata 升级为 **Engine / Provider 级调用前运行时契约**。`BoneInferenceRequirements` 从 `BoneInferenceRequest` 自动推导需求，`BoneInferenceCapabilityValidator` 在 Provider Transport 或本地 Runtime 生成前校验；`BoneAgent` 还会在发布 `runStarted` 前预检并在后续轮次保留 Output Constraint。明确不支持的请求不会发送 Prompt、执行 Tool 或产生 Provider/Runtime 调用。

结构化输出采用显式协商：`requireNative` 必须具备原生 `.structuredOutput`；`nativeOrToolCall` 在原生能力不可用但 `.toolCalling` 可用时允许内部强制 Tool fallback。两种能力都不可用时联网前失败。Streaming 调用额外强制 `.streaming`，不静默退化为非流式。

图片生成继续由实现推导：最终 `capabilities` 会从 `nonImageCapabilities` 移除 `.imageGeneration`，仅当 `imageGenerator` 非 `nil` 时加入；`generateImages` 是统一入口强制执行组件存在性与响应资源复验。

模型级目录声明通过可选 `BoneModelMetadata` 表达，记录 models.dev/官方来源、思考声明、工具/结构化输出声明、模态、限制、价格和状态；它只用于来源可追溯及已选 ID 的容量、协议元数据，不作为上游模型候选来源，也不等同于执行验证。模型级能力通过可选 `BoneModelCapabilityProfile` 表达，记录能力集合、`official` / `runtimeSmoke` / `providerSmoke` / `hostVerified` 证据来源及验证日期。显式思考参数另需 Host 注入 `BoneInferenceReasoningProfile`，再由 Provider 在请求发送前映射并校验。本地 Runtime Smoke 对 Tool Calling 或受约束输出必须绑定 `BoneLocalExecutionVerificationIdentity`，Engine 构造时还必须提供当前执行身份并与 Profile 精确匹配；未提供或不匹配即撤销高级能力。Artifact、Runtime、Tokenizer、Template、Renderer、Reasoning mode、Generation Prompt、Generation Control、Tool Envelope、Grammar Parser/Sampler、Context/Batch 或 Smoke 输出容量任一变化，历史证据即不匹配。云 Provider Smoke 使用独立的 `BoneProviderCapabilityVerificationIdentity`，绑定 Provider kind、协议方言、Endpoint 身份摘要、API 版本、精确模型、Mapper/Decoder、Constraint 方言和 Streaming 模式；任一字段变化同样使证据失效。两类身份互不替代，也都不保存 Prompt、Schema、输出、凭据或完整路径/URL。

Profile 为 nil 表示 unknown，为兼容既有 Host，普通能力继续采用 Engine 级实现；但云端 `.constrainedOutput` 是更严格的例外：OpenAI、Gemini 和 Anthropic Engine 会先移除该能力，只有官方 Provider kind、当前 Constraint 方言可编译且匹配 `.providerSmoke` 身份时才为本次请求加回。`official` 文档证据和兼容协议名称不能单独授权。`BoneAgent` 在发布 `runStarted` 前使用请求级 resolved snapshot 预检。

| 能力 | Capability 状态 | 当前执行事实 |
| --- | --- | --- |
| 文本推理 | Engine 级强制 | `infer` 和 Agent Run 均要求 `.text`；缺失时联网和 `runStarted` 前失败 |
| 结构化输出 | Engine 级强制 + 显式 fallback | 原生输出要求 `.structuredOutput`；允许时可使用 `.toolCalling` fallback，结果仍需 JSON/Schema 验证 |
| 受约束输出 | 请求级强制 + 执行身份 | `outputConstraint` 要求 `.constrainedOutput`；云端映射官方 JSON Schema 协议，本地由受信任 Compiler 生成 GBNF 并要求 `BoneLlamaConstraintGenerationRuntime` 接入真实 Sampler，返回后继续本地复验；首版禁止与 structured `responseFormat` 或 Tools 混用，Prompt 指令不算能力 |
| Tool Calling | Engine + 模型证据交集 | 请求含 Tools 或 Agent Registry 非空时要求 `.toolCalling`；本地模型由唯一模板 Renderer、Tool Envelope 与两轮 synthetic Tool Smoke 共同验收，校验完成前不执行真实 Tool |
| Streaming | Engine 级强制 | `inferUsingStream` 额外要求 `.streaming`；只在协议完整终态后交付，不静默退化为非流式 |
| 图片生成 | 由实现推导 | `.imageGeneration` 只由 `imageGenerator` 推导，且由 `generateImages` 统一入口强制 |
| 图片编辑 | 后续 | 当前没有 Capability、请求 DTO 或 Runtime API，不得假设已实现 |

Capability metadata 不替代 Provider 自身的模型目录、鉴权、额度和参数校验。

## 事件与事实源

`BoneAgentEvent` 提供 `runStarted → toolCallStarted → toolCallFinished → runFinished` 四类生命周期事件。另有 `BoneAgentProgressSink` 接收准备检查点、工具校验和白名单失败诊断等进度；Inference Streaming 使用自己的事件协议。它们用于单次 Run 的观察，不是持久事实源；数据库状态、用户确认票据和恢复依据仍由 App 管理。

`BoneAgentModelSnapshotSink` 单独交付 Run 级模型使用快照（`BoneAgentRunModelSnapshot`）。投递发生在终态确定之后、返回值或错误抛出之前且只发生一次，只含白名单字段；它是给 Host 会话记录用的输入，同样不是事实源，也不由 Kit 落盘或跨 Run 聚合。

## Developer Experience Targets

| 使用动作 | 目标 |
| --- | --- |
| 看懂 Quick Start | 10 分钟 |
| 新项目完成接入 | 15 分钟 |
| 写出第一个 Tool | 30 分钟 |
| 建立第一个 Fixture 回归 | 1 小时 |
| 定位一次 Tool 调用失败 | 10 分钟以内 |

若公共抽象尚无第二真实调用方，应先留在项目 Adapter 层。退出框架应只需删除 Adapter，业务 Service 不受影响。

## 可选上下文压缩

公共 `BoneAgent` Loop 可配置 `BoneContextManagementConfiguration`：预算解析 → Tool Result 限长/完整 Turn 裁剪 → 可选摘要 → 候选校验与 Run-local 提交 → Provider 渲染/推理。本地 Runtime 与在线模型共用该路径，详见 [ContextCompaction](ContextCompaction.md)。需要跨多个成功用户 Turn 的 Host 可使用 `BoneAgentConversation`；它是显式私有会话容器，不是 Workflow checkpoint，私有 prompt、Tool payload、摘要和 Provider continuation 必须由 Host 单独保护，详见 [ConversationContinuity](ConversationContinuity.md)。需要实时 UI 草稿时使用显式 `BoneAgent.runEvents`；它只消费真实 provider event stream，不改变普通 Run 或 Llama 整段生成语义，详见 [AgentStreaming](AgentStreaming.md)。

## 可选输出校验与修正

`Inference/Validation` 提供独立的 `BoneInferenceValidatedOutputProcessor<Input, Value, Feedback>`，在调用方取得完整响应后组合校验与显式有界修正。它不改变 Engine、Agent 或 Tool 的默认执行链，也不改写 Run 的成功语义。合格条件和修正执行器由调用方注入，修正次数默认 0；闭包错误和取消直接传播。

处理器无共享状态、不持有数据库或模型；其回执仅统计单次调用。预算、授权、持久请求身份与恢复继续使用已有执行边界，不能把本地计数当作跨重启额度。详见 [输出校验与有界修正](OutputValidationAndCorrection.md)。

## 长期 Agent 执行

短期调用继续使用 `BoneAgent.run` 和 `BoneAgentConversation`。需要跨进程、暂停、授权等待或重启恢复时，Host 显式装配 `BoneAgentExecutionSessionCoordinator`。该协调器组合 Session 控制面、Conversation 私有快照、Workflow lease 和已有 Effect 恢复合同。

当前 SDK 已提供可恢复 Session 的控制面、恢复前校验、已确认 Receipt 提交和未知副作用的恢复决策。WorkflowRunnerDemo 已提供进程内 Host 适配器和 iOS 实验入口，用于展示创建、等待用户、恢复、续跑和状态检查。跨进程、重启、数据库事务、快照加密以及真实外部副作用对账仍属于 Host 的生产验收范围。内存 Store 和测试故障注入不能证明这些能力已经具备生产耐久性。

长期 Session 的控制面只保存可验证身份、版本摘要、状态、Attention、revision、lease generation 和快照引用。私有消息、Tool 结果、Provider continuation 由 Host-owned Snapshot Store 保护。Session Store 必须支持 Session 与快照的联合 CAS 提交，提交结果未知时由 Host 重读并调和。普通 `BoneAgent.run` 不增加强制持久化，因此现有短请求的性能路径保持不变。长期 Session 每轮会增加一次快照编码和一次控制面提交，成本随消息历史增长，Host 应结合 Context Compaction 和资源 opaque reference 控制快照大小。

高风险 Tool 的 Session 路径还会绑定 `BoneWorkflowExecutionScope`。协调器注入的 scope 必须与 Tool Context 中的 Session、Run、Step、Attempt 和 lease generation 逐项一致，Effect Intent 与 Receipt 恢复也会校验对应归属。Scope 是并发与恢复围栏，授权、资源版本、撤销和业务事务仍由 Host 负责。旧 Workflow 可以继续使用没有 Session scope 的 Context，因此新增检查不会改变既有短期调用的输入合同。
