# 5 分钟快速开始

> **目标：** 只链接 `BoneAgentKit`，让离线模型替身请求一次工具调用，再从实际回执生成答案。不需要 API Key、数据库或 Workflow。

从仓库根目录可以先跑一个只依赖核心库的[读取任务](../Examples/ResourceReadingDemo/README.md)。下面这组输入的合计应为 `5`：

```bash
swift run --package-path Examples/ResourceReadingDemo ResourceReadingDemo --scenario preview --values '3,4,-2'
```

自己接入时，在 [SwiftPM 可执行目标](PackageIntegration.md) 的 `QuickStart.swift` 中依次放入下列 **Model、Tool、Agent** 三段代码。目标只保留这一个 `@main` 入口，不要另留 `main.swift`。

[返回文档地图](INDEX.md) · [查看架构说明](Architecture.md#agent-harness-架构定位)

## Model

`BoneInferenceEngine` 决定下一步。这里用确定性的两轮脚本演示数据流，不代表真实模型已学会选工具。

```swift
import Foundation
import BoneAgentKit

struct ExistingModelAdapter: BoneInferenceEngine {
    // 脚本只支持文本和工具调用，不生成图片。
    let nonImageCapabilities: Set<BoneInferenceCapability> = [.text, .toolCalling]
    let imageGenerator: (any BoneInferenceImageGenerating)? = nil

    /// 首轮根据用户文本请求工具，次轮只接受本次调用的成功回执。
    func infer(request: BoneInferenceRequest) async throws -> BoneInferenceResponse {
        if let message = request.messages.last, message.role == .user, let text = message.content {
            // 使用真实输入生成参数，不直接调用工具实现。
            let call = BoneInferenceToolCall(id: "echo-1", toolID: EchoTool.definition.id,
                arguments: try JSONEncoder().encode(EchoTool.Input(text: text)))
            return .assistantTurn(turn: try .init(content: [.toolCall(call)]),
                finishReason: .toolCalls, usage: nil, refusal: nil, providerContinuation: nil)
        }
        guard let result = request.messages.last?.toolResults?.results.first,
              result.callID == "echo-1", result.toolID == EchoTool.definition.id,
              !result.isError, case .json(let data) = result.content else {
            throw QuickStartError.invalidResult
        }
        return try BoneInferenceResponse(text: JSONDecoder().decode(EchoTool.Output.self, from: data).text)
    }
}
```

## Tool

本例只处理公开示例文本。模型可见的工具要声明 `wireName`、参数 Schema 和实际影响；注册到 Registry 不表示可以执行。读取私有数据、联网或写入时必须按真实风险配置[授权](ToolCalling.md#授权)。

```swift
struct EchoTool: BoneAgentTool {
    struct Input: Codable, Sendable { let text: String }
    struct Output: Codable, Sendable { let text: String }
    typealias Context = BoneAgentEmptyContext

    static let definition = BoneAgentToolDefinition(
        id: "example.echo", version: "1", title: "Echo", summary: "给示例文本加上前缀",
        wireName: "example_echo", schemaVersion: 1,
        inputSchema: .object(properties: ["text": .string(enumValues: [], minimumLength: 1, maximumLength: 256)],
                             required: ["text"], additionalProperties: false),
        impact: .ordinaryPublicRead
    )

    /// 把输入变成可独立核对的工具输出，不读写外部数据。
    func execute(input: Input, context: Context) async throws -> Output {
        Output(text: "Echo: \(input.text)")
    }
}
```

## Agent

```swift
@main
struct QuickStartExample {
    static func main() async throws {
        // 使用默认上下文，只装配本次任务需要的工具。
        let agent = try BoneAgentBuilder(inferenceEngine: ExistingModelAdapter())
            .withTool(EchoTool())
            .build()

        // 用独立预期检查结果；仅有运行成功事件不算交付。
        let result = try await agent.run(
            modelID: "offline-example",
            messages: [.init(role: .user, content: "hello")]
        )
        guard result.steps == 2, result.output == .text("Echo: hello") else {
            throw QuickStartError.invalidResult
        }
        print("工具回执校验通过")
    }
}

enum QuickStartError: Error {
    case invalidResult
}
```

看到 `工具回执校验通过` 表示完成两轮推理、一次本地执行和结果核对。把输入改成 `world` 时，预期也应改成 `Echo: world`。真实模型的步骤数并不固定，不要把示例的两步断言作为业务验收规则。

该最短路径只完成进程内的一次 Agent Run，不会自动创建 Workflow、保存检查点或在重启后续跑。需要跨重启任务恢复时，另行接入 [Host Persistence Adapter](CharacterHostIntegration.md#persistence-adapter)；短期只读助手不必为此保存对话。

## 接入真实模型与服务

用已有的 Engine 替换 `ExistingModelAdapter()`，或用 `BoneAgentBuilder(providerConfiguration:)`。业务角色和规则可通过 `run` 的 [promptProfile](PromptProfiles.md) 传入；真实业务服务用 `withContext` 注入。Builder 只负责装配，不为模型授予能力，也不替宿主授权。

### Provider 与模型列表

需要选择模型时再调用 [BoneInferenceService.modelList](ProviderIntegration.md#模型列表与上游地址)。仅返回本次上游发现结果，不合并或回退本地目录、缓存。未请求或失败时列表为空，通过 `discoveryOutcome` 区分原因；未声明发现端点时不猜测地址。

## 日志与 Debug 模式

默认关闭 Debug 日志。调试时可用 `withConfiguration` 注入以下配置；把 `minimumLevel` 换成 `.warning` 可减少输出。

```swift
let configuration = try BoneAgentConfiguration(
    maximumSteps: 4,
    logging: .init(isDebugEnabled: true, minimumLevel: .debug)
)
```

不要在生产环境常开 `includesSensitivePayloads`，它可能记录用户消息与工具参数。`inference.result.validated` 只表示 Engine 返回有效结果，并非收到 HTTP 响应的证据。详见[非流式安全响应诊断](ProviderIntegration.md#非流式安全响应诊断)。

最短路径完成。下一步按顺序阅读：

1. **5 分钟快速开始**（本页）
2. **接入已有模型 SDK**：见 [Provider 接入与扩展](ProviderIntegration.md#接入新的文本-provider)
3. **创建第一个 Tool**：复制 [MinimalTool 模板](Templates/MinimalTool.swift.txt)
4. **注入项目 Service**：复制 [ProjectTool 模板](Templates/ProjectTool.swift.txt)
5. **测试 Tool 与 Agent**：见 [Testing](Testing.md)
6. **观察运行事件**：见 [运行状态](AgentStatus.md)
7. **排查失败**：见 [Testing](Testing.md#事件和-checkpoint)
8. **接入 Package**：见 [Package 接入](PackageIntegration.md)

---

[返回文档地图](INDEX.md) · [下一篇：Provider 与 Tool 扩展](ProviderIntegration.md)
