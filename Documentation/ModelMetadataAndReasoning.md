# 模型元数据与思考参数接入

本文说明 BoneAgentKit 如何读取 `models.dev` 的模型声明、如何把 Host 已核验的思考配置映射到 Provider wire，以及 OpenAI/Anthropic 思考内容如何在工具多轮中安全续接。

## 先区分三类事实

1. **外部目录声明**：`BoneModelMetadata` 保存模型名称、推理声明、工具/结构化输出声明、温度、模态、上下文/输入/输出限制、价格、状态和来源。它来自 `models.dev/api.json` 的已展开发布结果，并记录 GitHub 源提交 `c849cd11adf999db2203b20d3ab1fa8e58852e63`。
2. **Host 执行 profile**：`BoneModelCapabilityProfile` 和 `BoneInferenceReasoningProfile` 由 Host 针对确切渠道、模型、协议、端点和已验证 mapper 注入。外部目录的 `reasoning=true`、`tool_call=true` 或 `structured_output=true` 不会自动授予 SDK 的运行能力。
3. **本次请求**：`BoneInferenceGenerationOptions.reasoning` 通过 `selection` 表达沿用 Provider 默认、关闭思考或选择统一等级；具体 effort/budget 由 profile 映射。`nil` 保持 Provider 默认行为；显式非法组合在 Transport 之前失败。

因此，本地目录用于 Provider 配置和已选模型 ID 的容量、协议元数据，不作为 `BoneInferenceService.modelList` 或 Demo 的候选来源，也不能替代供应商文档、网关契约、Provider Smoke 或真实端点验证。候选仅来自本次上游发现，名称与能力不由本地目录补齐。

## 模型目录来源与展开规则

项目对照时同时使用：

- 发布 API：<https://models.dev/api.json>
- 源库：<https://github.com/anomalyco/models.dev>

两者是同一发布管线的源代码与生成结果，不是两份独立执行证据。比较前必须按源库的生成规则展开 provider/model 继承、覆盖、`base_model_omit`、tier 和类型过滤，再逐字段比较。当前固定源提交和审计结果见 `.context/models-dev-audit/2026-10-09-cross-check.md`。

本地目录继续保留官方已核验的 `tokenLimits` 和执行 profile；只有取得对应厂商、对应渠道的明确证据才更新。近期确认的安全更新包括 DeepSeek V4 的 `1048576/393216`、Kimi K2.6 的 `262144` 上下文、GLM-5.2/5.1 的 `131072` API 输出上限、MiMo V2 Omni 的 `262144` 上下文以及 OpenAI `gpt-image-1` 的已公告弃用标志。Qwen Coder Plus 的阿里云官方页面仍为 `1000000/997952/65536`，不能为了匹配目录推断改成 `1048576`。MiMo Token Plan 与 MiMo 主 API 也不能互相套用。

## Host 注入 profile

下面是一个最小的、只用于请求校验和 wire 映射的例子。示例中的档位和预算必须来自 Host 对实际端点的官方核验，不应根据模型名称猜测。

```swift
let reasoningProfiles: [String: BoneInferenceReasoningProfile] = [
    "deepseek-v4-pro": .init(
        wireFormat: .thinkingType,
        modes: [.enabled, .disabled],
        effortValues: ["low", "medium", "high"],
        allowsTemperature: false,
        continuation: .reasoningContent
    ),
    "claude-with-thinking": .init(
        wireFormat: .anthropicBudget,
        modes: [.enabled, .disabled],
        budgetRange: 1_024 ... 64_000,
        allowsTemperature: false,
        continuation: .anthropicThinking
    ),
    "gemini-thinking": .init(
        wireFormat: .geminiBudget,
        modes: [.enabled, .disabled],
        budgetRange: 0 ... 32_768,
        allowsTemperature: true,
        continuation: .none
    )
]

let engine = BoneOpenAIInferenceEngine(
    configuration: providerConfiguration,
    transport: transport,
    modelReasoningProfiles: reasoningProfiles
)

let request = BoneInferenceRequest(
    modelID: "deepseek-v4-pro",
    messages: [.init(role: .user, content: "请检查这条记录")],
    generationOptions: .init(
        maximumOutputTokens: 4_096,
        reasoning: .init(selection: .level(.high))
    )
)
```

实际初始化器还需要传入与 Host 已验证结果对应的 `modelCapabilityProfiles`、上下文限制和可选 `modelMetadata`。示例 profile 不是对供应商成功率的承诺，也不包含凭据。

## 统一思考等级与 Provider 映射

Host 可以使用 `BoneInferenceReasoningSelection` 表达用户层意图，而不直接把 Provider 字符串暴露给 UI：

```swift
let request = BoneInferenceRequest(
    modelID: "deepseek-v4-pro",
    messages: [.init(role: .user, content: "请检查这条记录")],
    generationOptions: .init(
        reasoning: .init(selection: .level(.high))
    )
)
```

统一等级为 `off`、`minimal`、`low`、`medium`、`high`、`xhigh`、`max`。Host 通过 `BoneInferenceReasoningProfile` 提供支持集合及 effort/thinking budget 映射：

```swift
let profile = BoneInferenceReasoningProfile(
    wireFormat: .anthropicBudget,
    modes: [.enabled, .disabled],
    budgetRange: 1_024 ... 32_000,
    continuation: .anthropicThinking,
    supportedLevels: [.low, .medium, .high],
    budgetByLevel: [.low: 2_048, .medium: 8_192, .high: 16_384]
)
```

`providerDefault` 不发送思考覆盖字段；`disabled` 请求明确关闭，是否可发送由协议和 profile 校验决定；`level` 按 profile 映射。统一 selection 是当前唯一公开的请求入口，具体 effort/budget 不作为请求字段直接传入。

当 `supportedLevels` 非空且未包含请求等级时，SDK 按上述等级顺序优先选择第一个更高的支持等级；只有没有更高等级时，才选择最近的较低等级。例如支持 `[.low, .max]` 时，请求 `.medium` 会选 `.max`。集合为空时不调整请求等级，直接尝试映射。effort/level 协议优先读取 `levelMap`，缺项时仅接受已列入 `effortValues` 的等级原值；budget 协议读取 `budgetByLevel`。映射缺失或不符合 profile 的模式、预算范围及协议限制时 fail closed。

统一等级只描述用户意图，不授予 Provider 能力。profile 仍必须绑定确切模型、协议和端点；模型目录的 `reasoning=true` 不会自动生成 profile，也不会自动发送字段。

## wire 映射矩阵

| profile wireFormat | 目标协议 | 请求字段 | 续接 | 说明 |
| --- | --- | --- | --- | --- |
| `openAIChat` | OpenAI Chat | `reasoning_effort` | 无/按 profile | 使用 `max_completion_tokens`；`nil` 保持默认 |
| `thinkingType` | OpenAI-compatible | `thinking.type`、可选 `reasoning_effort` | `reasoning_content` | 仅按 Host 注入 profile 开启 |
| `enableThinking` | OpenAI-compatible | `enable_thinking`、`thinking_budget` | 无/按 profile | 预算和开关组合由 profile 限制 |
| `anthropicBudget` | Anthropic Messages | `thinking.type=enabled`、`budget_tokens` | `thinking` / `redacted_thinking` 完整块 | budget 必须至少 1024 且小于本次 `max_tokens`；强制 Tool fallback 不与 thinking budget 混用 |
| `anthropicAdaptive` | Anthropic Messages | `thinking.type=adaptive`、`output_config.effort` | 依 profile | 不再同时传固定 budget |
| `anthropicCompatible` | Anthropic-compatible | 兼容端点声明的 `thinking` / `output_config` | 仅 profile 声明的格式 | 兼容协议不会自动升级为官方能力 |
| `geminiBudget` | Gemini | `generationConfig.thinkingConfig.thinkingBudget` | 保持现有 `thoughtSignature` 机制 | 不把 Gemini signature 转成 OpenAI/Anthropic envelope |
| `geminiLevel` | Gemini | `thinkingConfig.thinkingLevel` | 保持现有机制 | 使用官方枚举的大小写形式 |

OpenAI Responses API、`reasoning_details`、Anthropic beta header 和 Gemini 非公开字段不在本次实现范围。不要把 `models.dev` 的 `interleaved` 字段直接转成请求 header。

## 校验与错误边界

- `providerDefault` 无需 reasoning profile，不发送覆盖字段。任何 `.level(...)`（包括 `.level(.off)`）都需要 profile。Anthropic Messages/兼容协议允许在没有 profile 时将 `.disabled` 映射为 `thinking.type = disabled`；OpenAI/Gemini 的显式关闭仍需要 profile。提供了 profile 时，关闭请求也必须通过其模式与协议校验；既有 metadata 和能力门禁继续适用，不按模型名称推断协议。
- `selection`、`temperature` 和协议格式在构造 URLRequest 前检查；非法组合抛出 `BoneInferenceReasoningConfigurationError`，不静默删除参数。
- metadata 的 `false` 只能收紧能力；metadata 的 `true` 或缺省值不能授予 Tool Calling、结构化输出、约束输出或固定 token 限制。
- `serverReasoning` 与显式 `selection` 不能同时配置；冲突会在发送前失败。
- Llama 和其它没有实现该 wire 的引擎对显式 reasoning fail closed。

## OpenAI / Anthropic continuation

只有 profile 明确声明对应 continuation 时，SDK 才把供应商私有思考 payload 放入有界 `BoneInferenceProviderContinuation`：

- OpenAI 保存 `reasoning_content` 的完整拼接内容。
- Anthropic 保存 thinking、signature、redacted thinking、text 和 tool_use 的完整原始块顺序。
- continuation 绑定 provider kind、端点配置摘要、模型、wire format、continuation 类型和 reasoning options；绑定失败时不重放。
- assistant turn 还绑定前置 user anchor。上下文压缩只允许完整删除 user turn 并安全重索引，不能保留已改写或缺失签名 assistant turn。
- stream 只有在严格终态聚合通过后才保存；块停止后的 delta、缺失终态、重复 block、非法工具参数和大小超限都会失败。
- Anthropic 流式工具参数和非流式参数都规范化为 sorted-key JSON，避免合法空白/键顺序差异导致下一轮误拒绝；思考 signature 本身不做伪造的本地密码学验证。
- structured response 或 `outputConstraint` 与既有 continuation 冲突时，在 transport 前失败，不发送会被丢弃的请求。
- 私有思考不进入 `BoneInferenceAssistantTurn`、普通事件、日志、业务 Tool 参数或普通 Codable checkpoint。`reasoningDisclosure` 仅决定内存中可读结果是否向调用方交付。

这不是防篡改存储：Host 仍需把 continuation 当作敏感、不透明、可信存储对象，并在跨 Run 恢复时保留绑定字段。

## 官方依据与执行验证边界

实现依据和测试 fixture 使用了公开资料：

- OpenAI Chat Completions 的 `reasoning_effort` 和 `max_completion_tokens`；
- Anthropic extended thinking / tool workflow 的 budget、完整 thinking block 回传与工具循环；
- Gemini `ThinkingConfig` 的 `thinkingBudget`、`thinkingLevel` 和 `includeThoughts`；
- DeepSeek thinking mode 的 `thinking.type`、`reasoning_effort` 和 `reasoning_content`；
- 各厂商模型页对本地目录限制的逐渠道核验。

本地测试只验证请求映射、失败边界、响应形态、续接身份和合成 SSE；没有调用真实付费模型，不代表任意 Provider、兼容网关或模型 ID 已在线验收。上线前 Host 应使用无敏感数据完成自己的 Provider Smoke，并把确切端点/mapper 身份写入 profile。
