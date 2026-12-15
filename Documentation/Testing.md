# Testing 与 Harness

## Product 隔离

Package 提供独立 `BoneAgentTesting` Product，生产 `BoneAgentKit` Target 不依赖它。正式可复用实现位于 Testing Product；旧 Host runner 路径不属于本仓库验证入口。App Release 不应链接 Synthetic Fixture、Scripted Engine、Recorder、Scenario 或 Crash Harness。Package graph 回归持续验证此边界。

## 测试能力

- `BoneScriptedInferenceEngine`：按顺序消费强类型响应，记录请求，脚本耗尽稳定失败；
- `BoneAgentEventRecorder`：只记录不含正文的安全 Agent 事件；
- `BoneSyntheticProviderFixture`：仅接受 `https://synthetic.invalid`，在内存提供 HTTP/SSE；
- `BoneSafeHTTPRecorder`：只保存 method、scheme、host、path、白名单 Header 名、字节数、状态码和 streaming 标记；
- `BoneTestAssertion` 与 privacy canary：框架无关断言及敏感标记检测；
- `BoneAgentTestReport`：固定白名单 Codable 报告；
- `BoneAgentTestScenario`：只驻留内存、刻意不 Codable；
- `BoneCrashBoundaryHarness`：遍历 persistence commit 前、commit 后事件前、事件后下一工作前三个崩溃边界。

Fixture 不提供 cassette recorder，不自动落盘，不记录 URL query、Header 值、请求/响应 body 或 SSE data。

## 输出校验与修正测试

`InferenceOutputValidationTests` 验证泛型输入/输出/反馈、合法空值、固定报告与默认关闭；`InferenceOutputCorrectionTests` 验证次数、最新反馈、错误、协作取消及并发隔离；`InferenceOutputValidationIntegrationTests` 使用本地文本修正和 `BoneScriptedInferenceEngine` 结构化响应验证组合，并检查预算拒绝不触发推理。

这些离线用例不联网、不接入业务数据库，不证明真实模型质量或跨重启幂等。调用方自定义执行器内部的重试也不在计数保证中。详见 [输出校验与有界修正](OutputValidationAndCorrection.md)。

## Agent 多场景任务验收

`AgentTaskAcceptanceTests` 通过真实 Agent 和工具完成多步计算、双来源汇总、漏项修正与文件回读；同时验证可选工具失败、错误答案、非法参数、未授权写入和预算停止。成功结果按独立输入预期核对，拒绝/停止不算业务交付成功。模型由确定性请求驱动替身提供，不能据此声称真实模型具备自主规划能力。场景、观测结果及复现命令见 [Agent 多场景任务验收](AgentTaskAcceptance.md)。

## 工具文本资源测试

`ToolTextResourceTests` 验证版本引用、严格 Codable、真实 UTF-8 分页、返回页复验、资源级授权与有效期变化、取消和序列化容量。`ToolTextResourceTaskTests` 让真实 Agent 先读预览，再回读超过 1 MiB 合成资源的末尾数据；另在压缩移除旧交换后由摘要引用找回原版本并通过独立数值验收。它同时检查引用丢失/失效、权限拒绝、分页预算及错误答案不能假报通过。

模型与摘要均为确定性替身，不能据此声称真实模型会保留引用或实际费用下降。详见 [工具文本资源预览与回读](ToolTextResources.md)。

需要可直接操作的演示时，运行独立 [ResourceReadingDemo](../Examples/ResourceReadingDemo/README.md)。`bash Scripts/check-resource-demo.sh` 会运行六个离线场景，独立核对 JSON 报告，并检查自定义输入、预期拒绝退出码、报告回读和答案篡改检测；不需要真实模型凭据。

## 图片理解输入测试

`VisionInputTests`、`VisionProviderTests`、`ImagePreprocessingTests` 与 `LlamaVisionInputTests` 共 64 项：覆盖图片引用/解析完整性、真实 Apple 编解码、总视觉 Token 与字节预算、图片触发压缩、当前内容超限零解析/零发送、普通及流式 wire、图片用户锚点的思考续接、连续工具结果配对、Agent 工具循环和私有会话恢复。Provider 和 Agent 使用离线响应，不证明真实模型 OCR/识图质量。接入方式见 [图片理解输入与预算](ImageUnderstanding.md)。

2026-11-06 本地工作树在 Swift 6.4 / Xcode 27.1 下，默认语言模式、strict concurrency + warnings-as-errors、显式 Swift 6 + warnings-as-errors 均为 948 项通过；Release 构建、四个公开 Product 的 `arm64-apple-ios13.0-simulator` 直接模块编译、iOS 15 Simulator Product 构建、文档示例 Swift 5/6 类型检查和资源回读 Demo 回归通过。iOS 13 检查使用显式 swiftc target，不能用 SwiftPM 自动抬高后的部署版本代替。此记录不代表最低 Swift 5.9 工具链、真机运行、Linux 或真实付费 Provider 验收。

## 统一运行状态测试

`AgentStatusTests` 新增 20 项，`InferenceActivityTests` 新增 11 项，覆盖普通/聚合流/实时流/会话、压缩和摘要前通知、隐藏思考阶段、图片读取、并行工具保留、有序回调、重入拒绝、取消、单终态和迟到报告隔离。全部使用离线 Engine/Transport，接入方式见 [Agent 统一运行状态](AgentStatus.md)。

2026-11-06 状态功能完成后的本地工作树：默认、strict concurrency + warnings-as-errors、Swift 6 + warnings-as-errors 各 979 项通过；Release 严格并发构建、四个公开 Product 的 iOS 13 Simulator 目标直接模块编译、文档示例 Swift 5/6 类型检查和文档/差异检查通过。工具链为 Swift 6.4 / Xcode 27.1，未运行最低 Swift 5.9 工具链、真机或真实 Provider。

## Token 与会话统计测试

`AgentTokenStatisticsTests` 新增 21 项，`ProviderTelemetryTests` 新增 10 项，使用可控时钟、合成 HTTP/SSE 和真实 Agent/Conversation 流程，覆盖累计快照去重、最终用量覆盖度、摘要隔离、图片压缩阈值、并行工具耗时并集、三轮会话、活动耗时查询、TTFT/TPS、缓冲回放门禁、取消与观察器时序。接口及截图字段映射见 [Token 与会话统计](TokenStatistics.md)。

2026-11-06 在 Swift 6.4 / Xcode 27.1 的本地工作树验证：默认、strict concurrency + warnings-as-errors、Swift 6 + warnings-as-errors 各 1010 项通过；Release 严格并发构建、四个公开 Product 的 iOS 13 Simulator 目标直接模块编译、文档示例 Swift 5/6 类型检查及文档/差异检查通过。默认模式最后一次因磁盘紧张使用 `--disable-index-store -j 2`；仅清理本会话临时构建产物后完成。未运行真实 Provider、最低 Swift 5.9 工具链或真机验收。TTFT/TPS 为客户端流式观测，仍受网络分块和观察回调影响，不代表服务端性能基准。

## 长会话观测性能测试

`AgentObservationPerformanceTests` 新增 13 项，验证有界请求/工具/模型明细、完整累计与未知值保留、极端时间溢出、环形缓存不改写旧快照、10000 次突发 usage 合并、1600 次并行工具通知有序、对象释放及配置贯通。压力场景包括 128 份会话统计各 1000 轮，以及 64 个真实 Agent/Conversation 对象各 100 轮（离线引擎、启用上下文管理，结束后全部释放）。

固定 2000 次请求逐次产生/读取统计的本机 Debug 微基准：优化前约 5.19 秒并保留 2000 条明细，优化后约 0.017 秒并保留 64 条；累计 200000 输入 Token 一致。测试不以耗时阈值判定通过，避免不同机器的速度造成误报；明细保留上限和累计正确性为硬断言。真实多会话场景测试进程峰值约 37.5 MiB，包含测试框架；此数不代表真实模型/图片/业务缓存或 iOS 真机内存上限。运行 `swift test --filter AgentObservationPerformanceTests` 可复现，测试只输出计数和时间，不输出模型内容。

2026-11-06 最终工作树以 Swift 6.4 / Xcode 27.1 验证：strict concurrency + warnings-as-errors（Swift 5 模式）及显式 Swift 6 各 1023 项通过，Release 严格并发构建、四个公开 Product 的 `arm64-apple-ios13.0-simulator` 直接模块编译、示例 Swift 5/6 类型检查和文档/差异检查通过。构建关闭代码索引并限制并行数以减少临时磁盘占用；未进行真机长期驻留、真实付费 Provider 或最低 Swift 5.9 工具链测试。

## 离线资源基线

macOS 下运行 `bash Scripts/check-resource-baseline.sh`。脚本一次构建 Debug 测试，然后独立启动两个 XCTest 进程，打印 JSON 指标，并在临时目录保留 `summary.json` 和日志。常规 `swift test` 跳过这两个基线入口；手动触发 SDK gates 才单独执行。运行前构建卷与临时卷须各有至少 8 GiB 可用，运行时低于 3 GiB 停止。脚本按断言和指标完整性判定，不用机器耗时当作合格阈值。

- 文件：顺序写入 100 MiB 合成 UTF-8 文件，分开计时生成、真实 `BoneFileResourceStore` 导入、新实例首次尾读及 256 个 4 KiB 热页。核对首中尾、页游标与删除来源后的可读性。源文件和 Store 分开计量，分配字节数不是 APFS 独占块数。首次尾读包含完整性校验，不代表系统冷缓存，也不表示模型已理解全文。
- 会话：16 个并发会话各执行 500 轮，启用上下文管理并核对统计、导出大小和释放。取消从确定进入可取消的离线引擎后计时，到 `send` 抛出取消结束；不代表网络或文件导入取消延迟。
- `peak_rss_bytes` 是各测试进程的峰值，含运行器、夹具和断言，不是 SDK 增量内存或 iOS 真机上限。长会话只导出到内存，不测数据库吞吐。

2026-12-14 本机样本（macOS arm64、Swift 6.4、Debug），来源为 100 MiB 无 BOM 的 UTF-8 合成文件，不计入 Store：

| 存储方式 | Store 逻辑字节 | 导入 | 新实例首次尾读 | 256 页热读 | 进程峰值 RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| 原文与视图分开 | 209,715,659 | 0.510 秒 | 0.072 秒 | 0.058 秒 | 29.2 MiB |
| 复用原文 | 104,858,063 | 0.313 秒 | 0.075 秒 | 0.044 秒 | 28.6 MiB |

复用后保留一份原文和 463 字节元数据，逻辑占用约减半。基线独立遍历并核对 `storageUsage()`，要求无额外视图、无孤儿，且总量小于来源加 64 KiB。此空间约束不适用于带 BOM、转码或历史双份存档。同轮 8,000 轮会话耗时 2.00 秒，进程峰值 RSS 32.8 MiB。表中耗时和 RSS 是单次观测，不能据此承诺延迟或内存上限。

## 推荐矩阵

```bash
# 在仓库根运行；无需关闭 sandbox
swift test
swift test -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
swift test -Xswiftc -swift-version -Xswiftc 6 -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
swift test --filter WorkflowStepControllerTests
swift test --filter WorkflowRecoveryTests
swift test --filter PersistenceContractTests
swift test --filter AuthorizationContractTests
swift run --package-path Examples/SQLiteWorkflowHost SQLiteWorkflowHost
swift run BoneAgentLiveProviderSmoke --dry-run
bash Scripts/check-public-documentation.sh
git diff --check
```

上述门禁分别验证默认语言模式与显式 Swift 6 严格模式。Package 声明最低 Swift 5.9；仅在较新编译器通过不等于最低工具链实测。Tool 参数和结果单项上限为 1 MiB。随机延迟测试必须固定 seed，并按 ordinal 断言结果，不能按完成时间。初始 Fixture 建立的使用成本目标是 1 小时内，一次 Tool 失败应能在 10 分钟内定位。

## 事件和 Checkpoint

`BoneAgentEvent` 的兼容观察序列是 `runStarted → toolCallStarted → toolCallFinished → runFinished`，它不是持久事实源。Workflow Agent Step 在 inference response 和 Tool result 后先 persistence commit，再发布 Workflow 安全事件。取消测试需同时断言：cancel 意图已持久化、迟到结果未提交、终态不可复活。

`swift test --filter AgentExecutionSessionCoordinatorTests` 覆盖联合提交前失败、写入成功但回执丢失、旧版 `running` 与新快照并存、暂停和完成。macOS 用独立 XCTest 进程写入一份合成记录并退出，父进程重新加载、核对首轮消息与下一轮请求次数；其他平台仅重建 Store。该用例不模拟掉电或强杀，也不验证生产数据库的事务隔离。

`AgentExecutionSessionTests` 和 `AgentExecutionSessionCoordinatorTests` 还覆盖快照解码、跨分支非法提交、缺失或重复 Effect、错误步骤、业务版本冲突、调和写后丢失确认和旧 Store 写后抛错。普通提交不享有调和接口的明确拒绝语义。

[独立 SQLite 测试宿主](../Examples/SQLiteWorkflowHost/README.md) 另行运行十三组检查，覆盖两个连接竞争同一版本和七个子进程直接退出点。格式检查验证旧库事务迁移、回滚、坏表、坏行及 16 MiB 边界。会话保护检查以库外随机钥验证 8 MiB 快照、重算外层摘要后的篡改拒绝、明文降级、在途拒绝换钥、并发换钥及轮换提交前后退出。首轮归档验收检查双连接调和、重开去重和新输入的推理次数。独立业务库另查唯一写入、缺失与错绑证据、逻辑时钟到期竞争、查询期间换代、拒绝迟到写入和重复补交。常规 CI 在 Swift 6 严格模式运行；它不是接入方的生产数据库、密钥托管或远端服务测试。

## 真实 Provider

真实 OpenAI、Anthropic、Gemini Tool Calling 和角色 Agent Smoke 必须在 App 沙箱由用户显式 opt-in 并确认联网与费用。通用命令行 Harness 不扫描环境、Keychain、凭据存储或用户文件，也不导出真实响应。专用 `BoneAgentLiveProviderSmoke` 仅在同时给出 `--live`、`--confirm-network-and-costs`、Provider、精确模型 ID 和次数时读取所选 Provider 的单个固定凭据变量；`--dry-run` 不读取凭据且 Transport 永不发送。报告只允许 Provider、精确模型 ID、稳定执行身份、调用模式、次数、失败分类、聚合耗时和日期，不含 Prompt、Schema、候选值、Header、完整 URL 或模型正文。自动 Contract、Synthetic Fixture 和 Simulator build 不能替代真机验收。

```bash
swift run BoneAgentLiveProviderSmoke --dry-run

# 真实模式会联网并可能产生费用；只在明确授权的签发环境运行。
swift run BoneAgentLiveProviderSmoke --live --confirm-network-and-costs \
  --provider openai --model '<exact-model-id>' --iterations 100 \
  --invocation non-streaming
```

凭据变量固定为 `OPENAI_API_KEY`、`ANTHROPIC_API_KEY` 或 `GEMINI_API_KEY`；Runner 不枚举其它环境变量。真实报告仍只是候选证据，只有满足发布阈值并经审核后才能写入 bundled model Profile。

## CI 与 iOS SDK

`.github/workflows/ci.yml` 运行默认、严格并发、显式 Swift 6、Release、文档和无网络 smoke 门禁。配置存在不等于远端运行通过；不使用真实 Provider 凭据。

下列工程构建须使用支持 iOS 13 部署目标的 Xcode。本机 Xcode 27.1 的模拟器工程构建最低接受 iOS 15；在该环境应分开记录 iOS 15 的产品构建和 `swiftc -target arm64-apple-ios13.0-simulator` 的直接模块编译。两者都不能替代 iOS 13 的完整工程构建或真机运行。

```bash
set -euo pipefail
for destination in 'generic/platform=iOS Simulator' 'generic/platform=iOS'; do
  for scheme in BoneAgentKit BoneAgentTools BoneAgentTesting BoneAgentLocalModels BoneAgentLlama; do
    xcodebuild -scheme "$scheme" -destination "$destination" \
      -configuration Release IPHONEOS_DEPLOYMENT_TARGET=13.0 \
      ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build
  done
done
```

2026-09-05 在 Xcode 26.0 / Swift 6.2 完成当时的四库 Simulator 构建；这一历史记录未覆盖后来 alpha.19 引入的 FileHandle 回归，不作为当前最低系统版本兼容证据。Simulator SDK 编译不代表 iOS 13 真机执行或真实 Runtime 通过。真实 Host 必须另外运行 Debug/Release、数据库事务/lease expiry/崩溃恢复和设备资源测试；本仓库没有可代替这些验证的 Host runner。最低 Swift 5.9 工具链仍待独立验证。

### iOS 13.0 文件读写回归

alpha.19 在分块复制和校验中使用了要求 iOS 13.4 的 Swift `FileHandle.read(upToCount:)` / `write(contentsOf:)`，与 Package 声明的 iOS 13.0 不符。alpha.20 源码修复使用内部 `BoneLocalModelFileIO` 封装 iOS 13.0 的 Foundation NSError 桥接入口；仍保留 Swift `throws`，不退回可能抛 Objective-C 异常的旧式读写方法。

门禁必须显式固定 deployment target，不能用宿主 App 的更高系统版本或仅 macOS 单测替代。`BoneLocalModelFileIOTests` 检查分块字节保真、EOF 与 I/O 错误，`BoneLocalModelStoreTests` 检查超过两个 1 MiB 块的复制/校验及既有取消/发布边界。修复归档于 alpha.20，已发布的 alpha.19 tag 不变；使用方需将依赖更新至含修复的版本，不修改 Xcode 下载缓存。

2026-10-05 在 alpha.19 基础上的修复工作树，以 Xcode 26.0 / Swift 6.2 完成四库八组 Release 构建；实际编译目标为 `arm64-apple-ios13.0-simulator`、`x86_64-apple-ios13.0-simulator`、`arm64-apple-ios13.0`。默认与显式 Swift 6 strict/warnings-as-errors 均为 726 项测试通过。此记录不是已发布 alpha.19 的验证结果，也不是远端 CI、最低 Swift 5.9 或 iOS 13 真机执行证明。

第三方静态库的 Simulator slice 与本 SDK 的 API availability 是不同验收项。arm64 真机二进制不等于 arm64 Simulator 二进制；SDK 编译通过不能证明任意 Host App 可链接，更不能替代 iOS 13 真机执行证据。

## 本地 Constraint Runtime

自动测试分三层：Canonical/Compiler 单测证明稳定身份与受支持 GBNF 方言；Engine/Probe Contract 测试证明请求级 Constraint、精确终止证据和能力门禁；真实 GGUF Smoke 才能证明具体 Runtime 的 Grammar Sampler、Tokenizer、Native Template 与 Stop Matcher 组合可用。前两层不能自动更新 bundled model Profile。

真实本地验收必须绑定精确 GGUF SHA-256、Runtime/Tokenizer/Template/Compiler/Grammar Parser/Grammar Sampler/Stop Matcher 版本、Context/Batch/最大输出配置，并在 iOS 真机覆盖直接 Enum、JSON Schema、受约束 Tool Call 与 Tool Result continuation。报告不得保存 Prompt、Schema/Grammar 正文、Stop String、模型输出或绝对路径。任一身份字段变化后必须重新验收。


## Host 持久化契约验收

`BoneAgentTesting` 提供 `BoneWorkflowPersistenceContractSuite().run(factory:)`，每个场景要求工厂创建隔离测试命名空间。以下仅是内存接入示例，不是磁盘验收：

```swift
import BoneAgentKit
import BoneAgentTesting

let observations = try await BoneWorkflowPersistenceContractSuite().run { _ in
    BoneWorkflowPersistenceContractFixture(
        persistence: BoneInMemoryWorkflowPersistence(),
        cleanup: {}
    )
}
for observation in observations {
    switch observation.outcome {
    case .passed: break
    case .skipped(let capability): print("Missing capability: \(capability.rawValue)")
    case .failed(let failures): print(failures.map(\.rawValue))
    }
}
```

八个场景覆盖创建/读取/成功提交、拒绝非法 bundle 后无部分更新、并发 CAS、generation fencing、关闭后重新打开读取、独立连接的 CAS/fencing 一致性，以及业务 schema 不透明的 payload、初始 generation 契约。内存示例预期六项通过、两项 skipped；不能把 skipped 统计为通过。

两个新增场景是必需能力，不可 skipped：

- `opaqueCheckpointPayload`：以 generation 0 隔离 payload 行为，覆盖合法 JSON 对象、数组与标量、两种允许的 classification 和 retention，验证 create/load/commit 的字节与元数据保真。不能要求 Host typed schema，也不能解码再重编码。
- `creationLeaseGeneration`：覆盖 0、1、7、`UInt64.max` 的原样创建；验证正常换代、旧 revision 重放拒绝和 generation 溢出时的原子拒绝。它依旧需要合法通用 payload；如果 payload 探针失败，不能仅凭本项失败就断言 generation 实现错误。

初始化 create 抛错报告 `seedCreateRejected`，初始化 load 抛错报告 `seedLoadFailed`，不再把它们与目标 CAS/fencing 行为的失败混在一起。专用 payload 探针的 create/commit 抛错报告 `opaquePayloadRejected`，专用 generation 探针的 create 抛错报告 `creationGenerationRejected`；成功返回错误快照仍报告 `snapshotMismatch`。其他未归类操作异常保持 `operationFailed`。

这些是**失败阶段分类，不是底层根因诊断**：同一个 `corruptedCheckpoint` 或未知 Error 不能证明“Host schema 拒绝”，I/O 错误也可能出现在这些阶段。应联合两个独立探针与 Host 受控日志定位；套件不暴露原始错误，也不把 schema 更严格视为合法跳过理由。

真实 Host 工厂须提供自己的 `persistence`，并按能力注入：

- `reopenAfterClosingPrimary`：显式关闭主连接，再返回指向同一底层存储的新连接；suite 仍持有 persistence 引用，不能依赖 actor deinit 触发关闭。返回同一个 actor 不满足声明。
- `openIndependentConnection`：返回可与主连接并行工作的独立连接，不能只是同一 actor 的包装。
- `cleanup`：关闭所有连接并清理本场景拥有的测试资源；不得删除生产数据。成功、失败、跳过和取消均等待此回调。工厂返回之前失败，资源仍由工厂自行清理。

suite 在未取消的独立 Task 中执行 cleanup，之后传播取消；不要依赖调用任务的 Task-local 状态。Host 操作与 cleanup 都须合作退出，不提供强制超时。报告仅含固定场景、结果、失败分类和缺失能力，不包含原始 Error、路径、Run ID 或 payload。Host 自己的日志不在这一脱敏保证内。

这是行为探测，不是完整的线性化证明或进程崩溃/断电持久性认证。双任务 CAS 不保证触发数据库内部每种危险交错。重新打开与连接独立性由 Host 真实实现并声明，suite 无法验证物理存储拓扑。当前未提供真实 Adapter，跨连接和重开尚无真实持久层正例。

2026-09-05 核验 `alpha.11` 提交及仓库最近 Actions 运行列表均为空；Actions 已启用，但没有远端通过证据。最低 Swift 5.9 工具链仍未实测。

## 离线 SDK 环境模拟矩阵

`SDKEnvironmentMatrixTests` 是正式回归测试，不使用 API Key 或真实网络。它在注入 Transport
的边界模拟 OpenAI 兼容、Anthropic、Gemini 三种协议，覆盖：

| 环境 | 验证内容 |
| --- | --- |
| 正常响应 | 单次发送、完整响应、有效结果、同一关联 ID |
| HTTP 401/403/402/404/429/503 | 原错误映射、无隐式重试、失败响应仍有诊断 |
| 长度终态 | outputTruncated 保留，不交付部分正文 |
| 空响应/非法 JSON/数组根 | 诊断开启关闭不改变失败语义 |
| 超时/断网/连接中断 | 无 HTTP 摘要，不补造用量 |
| 执行中取消 | 先确认进入请求再取消，无重试 |
| 敏感 canary | 请求、正文、凭据、Header 值不进入诊断事件 |

矩阵由 6 个 XCTest 方法展开 52 个组合场景，不应把组合数量写成 XCTest 测试数量。

```bash
swift test --filter SDKEnvironmentMatrixTests
swift test --filter EventStreamTransportTests
swift test --filter AgentStreamingModeTests
swift test --filter ServerReasoningTests
swift test -Xswiftc -swift-version -Xswiftc 6 -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
```

流式连接和截止时间另由 `EventStreamTransportTests` 使用 URLProtocol 模拟；Agent 模式选择、
失败无回退和 Run 预算传递由 `AgentStreamingModeTests` 验证；Thinking 字段与预检由
`ServerReasoningTests` 验证。模拟 Transport 的网络错误不等同于真实 DNS/TLS/网关故障复现，
URLProtocol 也不能代替实际网络或供应商在线验收。生产准入仍需真实 Host 与最小线上 Smoke。

## Run 控制面契约验收

`BoneWorkflowRunControllerContractSuite` 使用同一 Persistence fixture 资源模型，但 factory 的入参是 `BoneWorkflowRunControllerContractCase`。每个场景创建隔离命名空间，同一场景可创建多个 Run；它不调用 reopen/独立连接能力，也没有 skipped 场景。

```swift
let observations = try await BoneWorkflowRunControllerContractSuite().run { _ in
    BoneWorkflowPersistenceContractFixture(
        persistence: BoneInMemoryWorkflowPersistence(),
        cleanup: {}
    )
}
for observation in observations {
    assert(observation.passed, "Control contract failed: \(observation.failures)")
}
```

五项必需场景：pending 起步、pause/resume 双 generation fencing、四类终态不可复活、cancelling 落盘早于停止闭包且不自动收口、恢复不改变 checkpoint 内容。fencing 探针直接向 Store 提交旧 generation＋新 revision，而不是仅验证 Controller 自己的前置检查。恢复场景证明的是不改动 checkpoint，不是对外部预算表的验证。

结果只有固定场景和失败枚举；`passed` 是 `failures.isEmpty` 的派生值。原始 Error、payload 与标识不进入报告。每项成功/失败/取消都等待未取消 Task 中的 cleanup，factory 抛错之前的资源仍由 factory 负责。操作须合作退出，不提供硬超时。

2026-09-21 本地回归在 `BoneInMemoryWorkflowPersistence` 与独立 `SerializedTestHost` 上执行两套契约。后者使用自有 Codable 存储信封与 CAS 实现，不包装内存参考实现，但仍只是 actor 内存测试适配器，**不等于外部第二 App、数据库、跨进程或磁盘持久性验收**。真实第二 Host 需用自己的工厂重新运行；停止闭包测试不证明真实 Worker 或未知 Effect 已停止。

```bash
swift test --filter WorkflowRunController
```

## 恢复扫描契约验收

`BoneWorkflowRecoveryScanContractSuite` 验证四项：空 scope、完整恢复候选集、扫描只读、混合坏行隔离计数。工厂提供 `BoneWorkflowRecoveryScanContractFixture`；其中 persistence 和 recoveryScan 必须是同一底层隔离 scope，fixture 初始为空。

```swift
let observations = try await BoneWorkflowRecoveryScanContractSuite().run { _ in
    let store = BoneInMemoryWorkflowPersistence()
    return BoneWorkflowRecoveryScanContractFixture(
        persistence: store,
        recoveryScan: store,
        cleanup: {}
    )
}
```

内存参考实现预期 3 passed、1 skipped(`injectQuarantinedRecord`)。这是**测试故障注入能力**缺失，不是生产协议可以不隔离坏行。真实 Host 应通过测试专用入口注入：每次新增一条独立的不可用存储记录（不能只是伪造扫描输出），不改动已有数据、不触碰生产命名空间。

注入场景在有效 Run 中混入第一条和第二条坏记录，逐次重复扫描，验证计数为 1、2 且不因读取累计；有效 Run 和被排除的正常终态均不得被修改。套件不依赖结果顺序，精确比较可信快照集合；snapshot 对象包含 payload，但输出报告只有固定场景、失败类型和 capability，不输出正文/ID/原始 Error。

取消与资源清理沿同一规则：fixture 返回后无论成功、失败、跳过或取消均等待未取消任务中的 cleanup；factory 返回前失败自己清理。无硬超时或自动修复。

2026-09-21 本地独立序列化测试 Host 已通过四项场景，故障注入覆盖不可解码字节与 Run/Checkpoint revision 不一致；负例覆盖漏计、累计计数、漏候选、扫描改写、坏行导致整批失败、取消与清理。基础设施错误传播测试只证明测试适配器的异常路径，不证明真实数据库把 I/O 错误正确区分为行级损坏。真实数据库隔离、scope 权限、完整性与物理坏行保留仍由 Host 验收。

```bash
swift test --filter WorkflowRecoveryScan
```

## 取消安全判定契约验收

`BoneWorkflowCancellationReadinessContractSuite` 有十一个必需场景：完整的未启动续执行、历史 unknown Effect、缺少 session 证据、历史 Effect 查询不完整、当前 session 存在 stage 活动、已有 observation、当前 session Effect、历史未提交 Effect、仅有 Receipt 未提交、preflight 拒绝、首次执行（零基序号 0）。工厂按 `BoneWorkflowCancellationReadinessContractCase` 在隔离测试数据中建立真实事实，返回 runID、只读 query、`verifyUnchanged` 与 cleanup。除场景注明差异外，其他 ready 条件须满足。

`verifyUnchanged` 必须从同一 backing 读取并核对 Run/session/Effect/stage/**已应用结果**与初始化事实一致，不能固定返回 true。套件重复读取并比较完整快照（Effect 行顺序除外），防止版本未变但投影漂移，再判定并核对源数据不变。十一个场景无 skipped；fixture 返回后的失败/取消仍等待 cleanup，factory 返回前失败由自身清理。报告仅包含固定场景和失败枚举，不包含标识、数据或原始 Error。

2026-09-21 独立内存事实 Host 覆盖上述十一个场景：所有场景都没有 Worker，只有持久事实决定 ready/rejected；unknown 故障场景保留已应用结果。负例验证隐藏 unknown/observation、误把仅 Receipt 当 committed、查询删除结果、证据版本或投影漂移会被契约拒绝。测试 Host 独立保存 Receipt 存在性与提交确认，并将一基 session 编号转换为零基；这仍不证明生产查询没有遗漏。该测试 Host 不是完整 session 存储，不证明实际 App 的 SQL 查询、跨表事务或外部副作用停止。

```bash
swift test --filter WorkflowCancellationReadiness
```

Host 仍需测试“检查后新增 Effect”的竞态：同一 Run revision 未变化时，完整证据版本也必须推进，原收口请求应被事务拒绝。SDK 单测验证改变证据重新评估会拒绝，不提供一个能原子控制任意 Host 表的写入协议。

## 持久预算契约验收

`BoneWorkflowRunBudgetContractSuite` 验证七项：requestLimit、finalReserve、deadline、clockFencing、reopenPreservesBudget、policyDrift、concurrentCAS。每项 factory 提供空隔离的 `BoneWorkflowRunBudgetContractFixture(store:reopen:cleanup:)`。

内存参考实现六项 passed、一项 skippedReopen；只有重开测试能力可跳过。独立序列化测试 Host 使用自有编码行、事务 actor 及显式连接关闭/新建，七项通过，但仅是 API 层重开模拟，不证明真实文件、跨进程、数据库隔离或设备 boot 身份可靠。

套件使用注入的固定时钟，不等待真实时间；决策按场景独立断言，完整状态与公共纯推进函数核对，再回读存储。并发同 revision 恰有一个赢家；额度拒绝后 attemptedRequests 必须持久递增，不能伪造返回快照但不保存。Host cleanup 关闭全部测试资源，取消仍等待 cleanup，factory 返回前异常由自身清理。

```swift
let observations = try await BoneWorkflowRunBudgetContractSuite().run { _ in
    BoneWorkflowRunBudgetContractFixture(
        store: BoneInMemoryWorkflowRunBudgetStore(),
        cleanup: {}
    )
}
```

```bash
swift test --filter WorkflowRunBudget
```

真实 Host 还需验证数据库写入后抛错/取消的未知提交窗口、跨连接事务、持久化失败时不误发请求、Run lease 与预算协同。套件报告只有固定场景/失败分类，无原始 Error、时钟值、Run ID 或数据库路径；预算快照本身不是安全诊断报告。

## 工作单元账本契约验收

`BoneWorkflowWorkLedgerContractSuite` 提供 pageCAS、generationFencing、knownFailure、splitStopsParent、preflightInFlight、aggregateCAS、concurrentCAS 七项必需场景，无 skipped。每场景 factory 返回空隔离的 `BoneWorkflowWorkLedgerContractFixture(store:cleanup:)`。

套件验证重复 revision/页号拒绝、旧 lease（即便使用当前 revision）拒绝、新 lease 不能冒认旧在途页、knownFailure 仍 partial 且占用页号、split 父不能再出页、非法 split 零写入、preflight 显示在途。成功回执完整回读，拒绝后快照不变，open 不重置工作进度。报告只有固定失败枚举，不包含 payload、ID 或原始异常。

2026-09-21 内存参考与独立编码命令日志测试 Host 均通过七项。后者每次 load 从自有日志重新重放合法转换，不包装内存参考 Store；仍是 actor 内存，不证明数据库唯一键、跨进程持久性或大规模日志性能。故障适配器覆盖伪造保存回执、漏 revision 校验、换代忽略旧 revision；便携契约验证跨单元共享 aggregate CAS 与同 revision 并发竞争；单测另覆盖提交顺序、旧代所有回写、终态不复活和 opaque 非 JSON 字节。

```swift
let observations = try await BoneWorkflowWorkLedgerContractSuite().run { _ in
    BoneWorkflowWorkLedgerContractFixture(
        store: BoneInMemoryWorkflowWorkLedgerStore(),
        cleanup: {}
    )
}
```

```bash
swift test --filter WorkflowWorkLedger
```

Host 必须补真实事务中父 split 与子创建的失败窗口、页唯一约束、同 Run 多连接竞争、预算与页准入协调，以及真实 Effect 结果未知时不错误标记 knownFailure。测试通过不授权自动重试或删除旧在途记录。

## 执行会话与续执行契约验收

`BoneWorkflowExecutionSessionContractSuite` 提供 admissionIntegrity、sequenceContinuity、nonceSingleUse、bindingMismatch、concurrentConsumption 五项必需场景，无 skipped。工厂提供空隔离的 `BoneWorkflowExecutionSessionContractFixture(store:cleanup:)`。

检查原始 admission 字节保真、改内容拒绝、零基序列严格连续、未 prepare 不可 consume、撤销/消费过 nonce 不复用、operation/effect/binding/nonce逐字段不匹配拒绝，以及并发消费仅一个赢家。拒绝后读回完整 ledger 不变；open 不重置历史。只有固定失败报告，不输出nonce、payload、标识或原始 Error。

```swift
let observations = try await BoneWorkflowExecutionSessionContractSuite().run { _ in
    BoneWorkflowExecutionSessionContractFixture(
        store: BoneInMemoryWorkflowExecutionSessionStore(),
        cleanup: {}
    )
}
```

```bash
swift test --filter WorkflowExecutionSession
```

2026-09-21 内存参考和自有编码行测试 Host 验证上述契约；Core 测试复用两种 payload 类型，并覆盖 hash已知向量、编码内容篡改、序列/许可/nonce墓碑损坏拒绝及原nonce不落盘。模拟消费前/后提交异常分别保留整个旧/新ledger。真实Host仍需验证多连接事务、一次性nonce消费与业务安全检查同一线性化点、提交回执丢失恢复、身份隔离和实际存储耐久性，不能仅凭内存契约通过声称接入完成。

## 旧工作页跨代对账契约

`BoneWorkflowWorkReconciliationContractSuite` 接收 `BoneWorkflowWorkReconciliationContractFixture`（store 必须支持独立对账协议、每场景空隔离 scope）。八项必需场景：committedRecovery、knownFailureRetention、targetFencing、responseIntegrity、concurrentCAS、concurrentUnits、concurrentLease、phaseCoverage。无 skipped；不支持恢复能力的原 Store 继续使用原工作账本套件，不能宣称通过本套件。

验证原进度保留、旧页 generation 和对账引用不丢失、页号/计数不回退、结果写回后当前代下一页可用，且旧 Worker 仍被拒。拒绝 stale revision、错误 Run/Unit/page/源代/当前代、替换已保存响应、成功降级失败、重复对账。并发仅一赢家；每次拒绝后读取完整原账本不变。

```swift
let results = try await BoneWorkflowWorkReconciliationContractSuite().run { _ in
    .init(store: BoneInMemoryWorkflowWorkLedgerStore(), cleanup: {})
}
```

```bash
swift test --filter WorkflowWork
```

2026-09-21 在内存参考及独立 Codable 命令日志 Host 验证；日志每次读取重放原命令/lease/对账事件，而不是包装参考 Store。模拟对账写入前/后丢失回执，确保重读得到完整旧/新状态；忽略CAS和伪造保存回执的故障适配器必须被检出。Host 上线前仍需证明真实数据库原子性、接管权限与对账事实同一校验边界、证据与原页的业务关联、旧请求不再产生副作用及业务结果不会重复应用。

## 跨运行时上下文压缩回归

定向运行 `swift test --filter Context` 覆盖预算、完整 Turn/Tool 配对、UTF-8 限长、摘要独立计费/取消/回退、三类在线协议、本地真实 Token 预检 Fixture 及 Gemini 续接。定向运行 `swift test --filter ConversationContinuityTests` 覆盖跨 Agent 导出/恢复、revision/ID/model/binding/tools 校验、Tool 不重放、Gemini 签名、摘要复用、每轮新预算、并发导出/发送和失败锁定。定向运行 `swift test --filter BoneAgentStreamingTests` 覆盖首个 delta 早于 completed、Tool 只在正式响应后执行、原始参数隔离、缺少 completed 的 fail-closed、实时流运行占用和 buffered-only 拒绝。全部为离线测试，不能替代真实云模型、GGUF 与 Host 持久存储验收。限制见 [ContextCompaction](ContextCompaction.md)、[ConversationContinuity](ConversationContinuity.md) 与 [AgentStreaming](AgentStreaming.md)。


## 边界修复回归

`WorkflowEffectExecutionTests` 覆盖 Intent/执行标记已提交但回执丢失的 legacy/batch wrapper；`WorkflowStepControllerTests` 覆盖终态迁移矩阵。`InferenceRedirectTests` 使用本机合成端点验证跨源重定向不会转发 body/认证，未访问外部 Provider。`ProviderUsageRetentionTests` 覆盖三类 Provider 的非流式/缓冲流/事件流及 Run 快照；预算极值、安装提交前取消、CR-only SSE、当前 Turn 已完成交换压缩也有专项回归。
