# SDK 职责审计与八项任务验收

2026-12-15 · 本地候选工作树，含未提交文件。依据 FishBone《SDK 核心目的、职责边界与验收标准》、[包清单](../Package.swift) 和[公开 API 基线](../API_BASELINE.md)。这是按职责和调用路径做的审计，不是逐个方法的正确性认证或发布签发。

**普通任务不建库，长期任务按需接入已有存储。** SDK 让多个 Swift App 复用同一套推理、工具调度、授权检查和恢复逻辑。App 决定能读写什么、如何保存、怎样算交付成功。每项投入先回答：能少做哪一步接入工作，或避免哪一种用户任务失败？

## 优先处理的发现

| 优先级 | 发现与影响 | 处置 |
| --- | --- | --- |
| P0 | 原快速开始只让模型返回固定文本。照搬工具定义会遇到 `missingInputSchema` 和 `undeclaredImpact`，注册成功不能证明可执行。 | [快速开始](GettingStarted.md) 改为实际调用并检查回执；同步修正两个工具模板，不放宽 SDK 校验。 |
| P0 | 原路线图把新建 JSONL Store、生产库运维与 Agent 能力混排，容易让接入方误以为必须先建库。 | 从核心计划移除，区分 [SDK 发布回归和宿主上线责任](../RELEASE_CHECKLIST.md)。保留防重、恢复与独立数据库故障回归。 |
| P0 | 脚本模型能验证工具调用顺序、参数传递和产物，不能证明真实模型会自主选择工具。 | 下一个验收对象是一个可独立核验的真实 App 任务，见下文。 |
| P0 | 本次审计时 `BoneAgentToolExecutor.swift`、`BoneFileResourceStorage.swift` 和 `Examples/SQLiteWorkflowHost/` 尚未纳入 Git 跟踪。若提交遗漏，其他接入方无法复现本地构建或回归。 | 发布前核对候选提交中的文件清单，在该提交的干净检出中重跑构建和回归。 |
| P1 | 公开 API 基线只列四个库，漏掉 `BoneAgentTools`。渠道图片却随核心目标引入，即使宿主不用渠道选择界面。 | 补齐基线。品牌资源只列为拆分候选，先测包体、验证调用方和资源授权，不直接移除。 |

## 模块和公开接口去留

`swift package describe --type json` 显示根包有 5 个库产品、1 个可执行产品、1 个内部资源目标、6 个测试目标。独立示例反向消费根包。**运行时按需启用不等于编译时已拆包**，例如 Workflow 仍在 `BoneAgentKit` 内。

| 判定 | 模块、公开入口或资产 | 依据与边界 |
| --- | --- | --- |
| 核心保留 | `Inference/Core`、`Providers`、`Transport`、`Diagnostics`、`Images` | 统一模型协议、能力预检、端点安全、流式取消和多模态预算。保留可注入的默认网络实现，避免每个 App 重写。凭据、图片来源和外传许可归宿主。 |
| 核心保留 | `Inference/Prompt`、`Context`、`Validation` 和 `Agent/Conversation`、`Resources` | 角色配置、上下文压缩、历史导入导出、版本化原文引用、输出校验与有限修正。保留引用不继承访问权；业务规则与历史保留期限由宿主定义。 |
| 核心保留 | `Agent/Core`、`Tools`、`Schema`、`Scheduling`、`Policies`、`Events`、`Diagnostics` | [Builder](../Sources/BoneAgentKit/Agent/Core/BoneAgentBuilder.swift) 装配；[运行入口](../Sources/BoneAgentKit/Agent/Core/BoneAgent.swift) 管理循环；[工具执行器](../Sources/BoneAgentKit/Agent/Tools/BoneAgentToolExecutor.swift) 校验参数、影响与预算。事件、耗时和 Token 用于控制执行，不是业务写入凭证。 |
| 核心保留 | `Workflow/Authorization`、`Effects`、`Execution`、`Recovery` | [执行管线](../Sources/BoneAgentKit/Workflow/Execution/BoneWorkflowToolExecutionPipeline.swift) 也用于普通 Run。私有本地读取需策略许可；有外部影响的工具需要相应授权与回执。结果未知先核实，已有确认回执只补交，不擅自重做。 |
| 简化接入 | `Workflow/Core`、`Steps`、`Sessions`、`Work`、`Budget`、`Persistence` 与长期 Session 协调器 | 仅在需要持久任务、审批等待或跨进程恢复时介绍对应接口。保留[原子提交与版本检查](../Sources/BoneAgentKit/Workflow/Persistence/BoneWorkflowPersistence.swift)、快照绑定和接管代次。内存实现方便演示，不能承诺重启耐久性。 |
| 简化接入 | `Inference/Catalog`、`Discovery`、`Smoke` | 保留 `BoneInferenceService` 和兼容网关规则，模型发现与能力探测不作为普通 Run 前置步骤。账号候选只来自当次上游；本地元数据不回填候选或授予能力。 |
| 独立可选 | `BoneAgentTools` → `BoneAgentKit` | 计算、时间、提问、网页、搜索、Apple 工具契约与[文件存储](../Sources/BoneAgentTools/Resources/BoneFileResourceStore.swift)。文件快照支持跨次回读，按需占用磁盘；这是工具资源，不是业务库。宿主决定权限、目录、配额、撤销与回收时机。 |
| 独立可选 | `BoneAgentLocalModels` → `BoneAgentKit`；`BoneAgentLlama` → 两者 | 模型下载、校验、文件存储、运行规划和推理适配只服务本地模型。保留独立产品，不让云模型调用方承担模型文件和运行时成本。 |
| 独立可选 | `BoneAgentTesting`、`BoneAgentLiveProviderSmoke` 各自依赖核心库 | 前者提供脚本引擎、故障注入和契约套件；后者是独立命令行程序。生产库不依赖它们。离线检查不等于真实网络或业务验收。 |
| 移交宿主 | 业务服务、用户身份、权限策略、数据库与正式 UI | App 负责实际写入、按请求 ID 查询结果、幂等、事务、租约所有者与续租、密钥、迁移、备份和历史清理。SDK 不判断某条业务记录是否存在。 |
| 停止开发 | 内置通用 JSONL Store、生产 SQLite 引擎和业务库运维工具 | 前者没有待删实现；SQLite 只在独立验收包，停止把示例扩建为生产产品。既有故障测试继续维护。 |
| 建议删除 | 容易让接入方误以为普通任务要先建库的表述、重复的存储产品交付目标 | 普通任务原本就不强制建库。没有证据支持直接删除当前公开符号、`Compatibility` 的旧别名、测试或资源。 |

### 真正随核心引入的资源

`BoneAgentKit` 直接依赖内部 `BoneAgentProviderAssets`，并携带默认目录。源文件中 42 张 PNG 共 186,266 字节，目录 JSON 为 82,838 字节，不能据此推算安装包增量或常驻内存。[目录入口](../Sources/BoneAgentKit/Inference/Catalog/BoneInferenceProviderCatalog.swift) 的 `bundled()` 和 `iconData` 已是公开行为。优先评估展示资源能否单独选择，保留协议、端点与凭据安全逻辑。只有实际收益明确、旧客户端编译及资源加载测试通过、迁移与回滚可行时再拆分。

## Demo 与回归资产

| 入口 | 保留理由 | 不能证明 |
| --- | --- | --- |
| [ResourceReadingDemo](../Examples/ResourceReadingDemo/Package.swift) | 只依赖核心库；可变输入、原文回读、权限撤销、独立答案检查 | 真实模型选工具、全文覆盖或真实费用 |
| [WorkflowRunnerDemo](../Examples/WorkflowRunnerDemo/README.md) 与 iOS Agent Lab | 调试授权、追问、会话、工具调用与界面；脚本、模拟 HTTP、UI 和联网结果分组记录 | 正式应用 UI、真实系统权限或用户任务完成率 |
| [MinimalWorkflowHost](../Examples/MinimalWorkflowHost/Package.swift) | 独立客户端编译 Workflow 契约，依赖核心库和测试库 | 普通 App 的最少依赖或生产数据库 |
| [SQLiteWorkflowHost](../Examples/SQLiteWorkflowHost/README.md) | 独立临时库覆盖并发、进程退出、回执对账等；保留本地 [CI 配置](../.github/workflows/ci.yml) 中的回归，远端执行结果另验 | 生产密钥管理、掉电耐久性或远端服务恰好一次写入 |
| [根包测试](../Tests/) | 六个目标分别覆盖核心、可选工具、契约测试库、本地模型、Llama、渠道资产 | 任一组合成测试通过均不能覆盖其他组的失败 |

## 八项验收与缺口

下表为现有证据能回答的问题，不以“有测试”判定生产通过。

| 编号与问题 | 已有证据 | 下一次验收应取得的事实 |
| --- | --- | --- |
| 1. 新 App 首次接入 | [快速开始](GettingStarted.md) 无需 Store；读取 Demo 只链接一个产品 | 空白 App 从加包到第一个有用结果的步骤、耗时、依赖与阻塞点 |
| 2. 能否替换工具 | [业务服务模板](Templates/ProjectTool.swift.txt) 通过 Context 注入；[自定义步骤](../Examples/WorkflowRunnerDemo/Tests/WorkflowRunnerDemoTests/WorkflowRunnerTests.swift) 可替换执行器 | 在同一真实任务替换服务或工具，不改 SDK 内核；确认实际调用对象、权限和结果随之变化 |
| 3. 多步工具选择 | [三组不同输入](../Tests/BoneAgentKitTests/AgentTaskAcceptanceTests.swift) 中读取结果直接成为求和参数，步骤由脚本决定 | 不预排调用，改变上一步返回值，核对真实模型选用的工具、参数与最终答案 |
| 4. 信息和权限 | [追问与回复](../Examples/WorkflowRunnerDemo/Tests/WorkflowRunnerDemoTests/BuiltInToolIntegrationTests.swift)、[联网确认](../Examples/WorkflowRunnerDemo/Tests/WorkflowRunnerDemoTests/RunConsentTests.swift) | 省略必要条件，补答后参数正确；拒绝后受限操作为零，无越权读取或外传 |
| 5. 失败与重复写入 | [写入和丢回执](../Tests/BoneAgentKitTests/WorkflowEffectExecutionTests.swift)、[会话调和](../Tests/BoneAgentKitTests/AgentExecutionSessionCoordinatorTests.swift) | 在隔离业务环境区分明确失败和结果未知；用业务记录核对次数，未核实前不重发 |
| 6. 长任务连续性 | [压缩回读](../Tests/BoneAgentKitTests/ModelRequestedContextCompactionTests.swift) 及资源 Demo 的过期、拒绝和丢引用场景 | 在真实长任务中核对早期限制、已完成步骤、引用版本与原文；重启后撤权仍生效 |
| 7. 交付是否正确 | [任务验收](AgentTaskAcceptance.md) 检查产物、缺项与修正；[计算器验证](../Examples/WorkflowRunnerDemo/Tests/WorkflowRunnerDemoTests/LiveValidationTests.swift) 拒绝仅答对数字 | 用独立业务数据逐条核验；完整、部分、失败、拒绝分别计数，不能仅看模型回复 |
| 8. 可控性和成本 | [进度与取消](../Tests/BoneAgentKitTests/AgentStatusTests.swift)、[用量](../Tests/BoneAgentKitTests/AgentTokenStatisticsTests.swift) | 记录实际取消时点、后续调用数、耗时、费用、设备峰值内存和磁盘。缺失用量记未知，不填零 |

## 离线复核

在仓库根执行。按套件保留失败和跳过项，不把预期拒绝记成任务交付。

```bash
swift test -j 4 -Xswiftc -swift-version -Xswiftc 6 -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors \
  --filter 'BoneAgentBuilderTests|AgentTaskAcceptanceTests|WorkflowEffectExecutionTests|AgentExecutionSessionCoordinatorTests|ModelRequestedContextCompactionTests|AgentStatusTests|AgentTokenStatisticsTests|BoneAgentKitVersionTests|AuthorizationContractTests|WorkflowRecoveryTests'
swift test --package-path Examples/WorkflowRunnerDemo -j 4 \
  --filter 'WorkflowRunnerTests|LiveValidationTests|BuiltInToolIntegrationTests|RunConsentTests'
bash Scripts/check-resource-demo.sh
```

## 下一项业务验收

选用只读任务“整理前三章人物并标明出处”。宿主提供章节列表、按授权读取的工具及独立标注答案。固定模型、提示、数据版本和费用上限，保存脱敏的调用次序与结果判定。先验证三个变体：正常读取时逐条匹配人物和出处；替换第二章后引用与答案同步变化；第三章不可读时只交付前两章并明确缺口。另用隔离写入任务验收第 5 项，不以只读成功推断写入安全。

开发顺序见[路线图](SDKStatusAndRoadmap.md#后续开发计划)。新增公开依赖或移除接口前，先核对旧客户端、跨版本数据和对应失败场景。不能用删测试、减少统计范围或更改发布措辞消除失败结果。
