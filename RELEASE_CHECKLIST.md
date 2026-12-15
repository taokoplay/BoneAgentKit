# BoneAgentKit 发布检查清单

## 签发信息

- 签发角色：BoneAgentKit 维护者。这一版仅用于 App 集成测试，未签发生产版本。
- 验证提交 SHA：以 `git rev-parse '0.3.0-alpha.3^{commit}'` 解引用的提交为准，与远端标签、标签构建和下游 `Package.resolved` 核对。
- 本地环境：Xcode 27.1 / Apple Swift 6.4；不代表最低 Swift 5.9 工具链通过。
- 预发布版本与标签：`0.3.0-alpha.3`，2026-12-15。生产验收项未完成前保持未勾选。
- `0.3.0-alpha.2`（`1101f4f07`）的[标签构建](https://github.com/taokoplay/BoneAgentKit/actions/runs/49477761401)通过默认测试，但严格并发编译在取消测试中失败。仅修复测试的任务捕获，不降低并发检查等级。
- `0.3.0-alpha.1`（`e49c7b4e0`）的[标签构建](https://github.com/taokoplay/BoneAgentKit/actions/runs/49475636320)在 Swift 6.1.2 编译网页工具时失败，不推荐接入。保留原标签，修复版须重新验证标签构建和独立客户端。

## 版本列车

1. `0.x-hardening`：只关闭正确性、并发、安全和分发阻断，不拆 Module，不切换默认行为。
2. `0.x-modularization`：只调整 Package target 和兼容转发，不启用新上下文或本地 Runtime 默认行为。
3. `1.0.0`：前两列车验证完成后才建立稳定 API 承诺。

行为切换、Package 拆分和本地 Runtime 不得混入同一个发布提交。

## 必须通过的技术门禁

- [ ] SwiftPM 默认测试全部通过。
- [ ] Swift 6 strict concurrency 与 warnings-as-errors 全部通过。
- [ ] 至少一个真实 Host 的 Debug / Release 构建通过。
- [ ] 公开 API baseline 无意外删除。
- [ ] Host 兼容性、核心业务 Adapter 和任务专项通过。只依赖 `BoneAgentKit` 的[只读示例](Examples/ResourceReadingDemo/README.md)无须配置 Store，改变输入后实际回执与独立预期一致。
- [ ] 授权拒绝时未执行受限操作；未知写入结果不重放；已有确认回执只补交。SDK 的 CAS、快照、恢复决策和 [SQLite 独立宿主回归](Examples/SQLiteWorkflowHost/README.md) 均通过。
- [ ] 按[八项任务验收](Documentation/SDKResponsibilityAudit.md#八项验收与缺口)记录适用场景、证据与缺口。离线、真实模型、独立 UI 原用例和诊断结果分列；不得用其他组通过覆盖失败。
- [ ] `git diff --check` 通过且没有未审查生成物。

## 目标宿主的上线验收

这部分用于验收接入方实际启用的能力，不要求普通只读 App 建库。独立宿主回归不等于生产耐久性证明；未验证的能力不得声明生产可用。以下分工不豁免前述 SDK 门禁或已承诺的版本验收。

- [ ] 使用真实业务服务独立检查交付物、权限和实际操作次数。涉及外部写入时，验收幂等与回执丢失后的查询、核实和恢复。
- [ ] 启用跨重启恢复时，验证实际存储的联合提交、重开、崩溃、数据保护、迁移和备份恢复；多进程使用时再验证独立连接与租约接管、到期和续租。
- [ ] 使用持久资源时，验证原文引用、重新授权、保留期、配额和撤销回收。记录实际耗时、费用和目标设备开销。

## Provider Smoke

- [ ] dry-run 验证 OpenAI、Anthropic、Gemini 配置可构造且不发网。
- [ ] 签发环境使用独立低权限凭据完成最小非流式与流式请求。
- [ ] Smoke 输出只含 provider、model、status、latency，不含 Prompt、响应、Header 或密钥。
- [ ] 真实请求可能产生费用，只有签发负责人明确批准后执行。

## 隐私与安全

- [ ] 日志与产物中无 API key、Authorization、书籍正文、角色正文和 Tool Result 正文。
- [ ] 自定义 endpoint 通过安全策略检查。
- [ ] Provider/model/origin 改变后旧授权不会被复用。
- [ ] checkpoint 只保存允许的数据分类或 Host opaque reference。

## 许可证和资源

- [x] 自 `0.2.0-alpha.2` 起，源码和文档采用 `AGPL-3.0-only`；更早 tag 保持签发时的 proprietary 许可。
- [ ] `NOTICE.md` 中所有第三方实质代码和资产条目已核实。
- [ ] `BoneAgentKit` 内部资源 Target 的 42 个渠道 PNG 与 14 个 `iconID`、三档 scale 一致。
- [ ] Provider PNG 与第三方商标不属于 AGPL 授权范围；公开或再分发前逐项核实来源、权利状态和商标用途。
- [ ] 发布页面和 Package 元数据不得将 Provider PNG 错误表述为 AGPL 资产。
- [ ] 不声称任何 Provider 官方背书。

## 迁移

- [ ] `import BoneAgentKit` 与 `BoneAgentTesting` 兼容 fixture 通过。
- [ ] CHANGELOG 包含用户可见变化、弃用和迁移说明。
- [ ] 旧 checkpoint 的读取、重启或人工决策语义有明确说明。

## 回滚

1. 停止签发或撤回未发布 tag，不重写已经公开的 tag。
2. 回滚到最后一个完整通过发布门禁的提交。
3. 保持旧 checkpoint decoder 与兼容 Product；禁止用数据迁移掩盖代码回滚。
4. 真实 Provider 故障时关闭对应灰度入口，不删除用户任务或持久化记录。
5. 保存失败门禁名称、脱敏日志、提交 SHA 和处置结论。

## 本地硬化验证快照（2026-09-05）

本快照对应 `9e247440` 后尚未提交的第三、四阶段工作树，不是发布签发。Xcode 26.0 / Swift 6.2；未运行最低 Swift 5.9 工具链。

- 默认、完整严格并发与显式 Swift 6 严格模式均为 349 项测试通过。
- macOS Release 严格构建与三 Provider 无网络 dry-run 通过。
- 四个库 Product 的 iOS Simulator Release SDK 构建通过，保持 iOS 13 deployment 声明；不是 iOS 13 真机执行证据。
- README 版本与 `BoneAgentKitVersion.current` 一致性、公开文档与 diff 门禁通过。
- GitHub Actions 配置已建立，未推送、未远端运行，不能当作已绿的远端 CI。

签发前仍必须补：真实 Host Debug/Release、真实 Store lease expiry/事务/跨进程恢复、真机 Runtime/内存/取消、授权后的 Provider 非流式与流式测试、最低工具链、许可证和资产权利核验，以及最终已提交 SHA。以上未完成前不宣称生产验收或发布准入通过。


## Alpha.12 发布证据（2026-09-05）

本节追加新版本证据，不覆盖上方历史快照，也不将发布 tag 等同于生产准入。

- `ebb90a54`：Host 持久化契约验收套件与 20 项新增测试；全库 417 项显式 Swift 6 严格测试、Release 严格构建、文档/diff 检查通过。
- `ed9326e9c2b80c9193ad1268e809929274b42e6c`：Alpha.12 版本元数据提交；再次运行 417 项显式 Swift 6 严格测试、文档/diff 检查通过。未把父提交的 Release 结果声称为该版本提交的重新构建。
- `0.2.0-alpha.12` annotated tag 已推送并核验远端指向上述版本提交；只推送 tag，未合并远端 main，未单独创建 GitHub Release 页面。
- Xcode 26.0 / Swift 6.2 是本地验证环境；最低 Swift 5.9 仍未实测。四库 Simulator 构建证据属于此前整合阶段，Alpha.12 未重新做真机或四库 SDK 全量验收。
- 2026-09-05 约 19:55 查询 Alpha.11 提交及仓库最近 Actions 运行列表为空；该查询不是 Alpha.12 发布后的 CI 核验，Alpha.12 远端 CI 结果尚未核验。
- 契约套件尚无真实数据库 Adapter 的 reopen/独立连接正例；真实 Host、进程崩溃、lease expiry、真机 Runtime、Provider 与资产权利验收仍未关闭。原始测试日志保留本机，不包含在 tag 中。


## Unreleased Workflow 本地收敛快照（2026-09-21）

本节记录未提交工作树的本地证据，**不是发布签发，也不替代上方必须项**。当前运行时版本仍为 `0.2.0-alpha.17`，尚未选择下一版本、创建发布 tag 或更新 Host pin。最终签发必须在确定的提交 SHA 上重跑。

- P0–P6 及旧工作页跨代对账已实现；默认与显式 Swift 6 严格测试 660 项通过，macOS Release 严格构建通过。
- 工具链：Xcode 26.0（17A324）/ Apple Swift 6.2；最低 Swift 5.9 未实测。
- 独立 MinimalWorkflowHost 的授权消费缺 nonce 参数已修复；Debug/Release 显式 Swift 6 严格模式编译并运行通过。它不是生产 App 或真实数据库。
- OpenAI / Anthropic / Gemini 三 Provider dry-run 通过，不发网、不使用真实凭据；不等于真实流式/非流式请求验证。
- 四个库 Product（BoneAgentKit、BoneAgentTesting、BoneAgentLocalModels、BoneAgentLlama）iOS Simulator Release 构建通过，禁用签名；不是最低系统版本真机执行证据。
- CI 配置补充独立 Host fixture 编译运行门禁；未推送或核验远端 CI。
- 公开 API 顶层类型静态统计 405；数量与声明核对不是完整 API/ABI 兼容证明。
- 从 alpha.17 到候选版本的审查范围还包含此前 Workflow/Gemini 修复，不能只审查当前未提交差异。

Host 接入步骤、旧数据与回滚策略见 [Workflow Host 迁移与发布交接](Documentation/WorkflowHostMigration.md)。仍需签发负责人、最终版本/SHA、真实 Host Debug/Release 与持久层验收、最低工具链、授权后的真实 Provider 验证及许可证/资源权利核验。不能将本地全绿写成发布准入全部通过。


## Alpha.22 失败诊断版签发范围（2026-10-20）

维护者要求将安全失败诊断、可选日志适配和默认关闭的受控失败响应采集发布为新 annotated tag `0.2.0-alpha.22`。本次仅推送新 tag，不更新远端 main、不重写既有 tag，也不建立 GitHub Release 页面；最终发布 SHA 与远端状态以推送回执及 tag 解引用核验为准。

- 功能提交 `434972d5`：覆盖非流式安全摘要、失败阶段、普通 HTTP 与 SSE 非 2xx 私有采集；不新增重试，不改变稳定错误映射，原始响应不进入普通日志、事件或 checkpoint。
- 功能提交前：Swift 6 strict concurrency / warnings-as-errors 全量 760 项测试通过，文档与 diff 检查通过。此前实现验证还包含默认语言模式严格并发 760 项、Release 严格构建、BoneAgentKit iOS 13 Simulator/device SDK 编译、独立 Host fixture 与三 Provider 无网络 dry-run；最终版本文件另行复验，不将此前结果冒充版本提交的重新构建。
- 本次版本准备同步运行时版本、README、Package 接入与迁移说明、CHANGELOG 和公开 API baseline。版本准备工作树在 Xcode 26.0（17A324）/ Apple Swift 6.2 下完成默认与显式 Swift 6 严格测试各 760 项、Release 严格构建、四库 iOS 13 Simulator/device SDK 共八项 Release 编译、MinimalWorkflowHost Debug/Release、三 Provider 无网络 dry-run 和文档/diff 检查；不是生产 App、真机执行或远端 CI 证据。最终提交验证结果保留在发布回执中。
- 最低 Swift 5.9、真实 Provider、生产 Host Debug/Release、真实持久层、iOS 13 真机和资源权利验收仍未关闭；本 tag 是预发布，不代表生产准入。
- `.proma/`、验证日志和构建缓存不进入提交。独立只读审查子会话未返回结论并已停止，不计为独立审查通过。

## Alpha.21 模型元数据与思考续接版签发范围（2026-10-09）

维护者要求将 models.dev 模型元数据、显式 reasoning 配置和 OpenAI/Anthropic 思考续接发布为新 tag `0.2.0-alpha.21`；不重写既有 tag，不建立 GitHub Release 页面。最终发布 SHA 与远端状态以推送回执及 tag 解引用核验为准。

- 包含 33 条精确渠道—模型的 `BoneModelMetadata`、官方限制/状态核验、OpenAI/Anthropic/Gemini reasoning wire 映射，以及有界私有思考 continuation。
- 本地 `swift test` 744 项通过；strict concurrency build、公开文档检查、JSON 解析和 `git diff --check` 通过。
- Anthropic 流式工具参数 canonicalization、停止块后 delta、结构化输出冲突和模型/端点/历史绑定均有回归覆盖。
- 未调用真实付费模型；最低 Swift 5.9、真实 Provider、真实 Host Debug/Release、iOS 13 真机和生产准入仍需调用方独立验收。
- `.proma/`、验证日志和构建缓存不进入提交。

## Alpha.20 兼容修复版签发范围（2026-10-05）

维护者要求将 iOS 13.0 FileHandle 兼容修复发布为新 tag `0.2.0-alpha.20`；不重写 alpha.19，不建立 GitHub Release 页面。最终发布 SHA 与远端状态以推送回执及 tag 解引用核验为准，不从本文件预先推断推送成功。

- 本版仅修改内部文件 I/O 桥接、相关正式回归测试、CI 最低系统编译门禁及公开文档/版本镜像；Package 平台、依赖和推理算法保持不变。
- 版本更新前修复工作树：默认及 Swift 6 strict/warnings-as-errors 各 726 项测试通过；四库 Simulator/device SDK 共八项 Release 构建通过，实际目标包含 arm64/x86_64 iOS13.0 Simulator 与 arm64 iOS13.0。工具链为 Xcode 26.0（17A324）/ Swift 6.2；详细边界见 [Testing](Documentation/Testing.md#ios-130-文件读写回归)。最终版本提交在打 tag 前另行复验。
- iOS 13.0 部署兼容下限不是本地模型运行认证。具体后端最低系统、Metal/CPU 支持、可用内存、真实模型 load/smoke、长时间生成与取消必须由 Host 验证。
- 最低 Swift 5.9、iOS 13 真机、真实 GGUF/Provider、生产 Host 和第三方资源门禁仍未关闭；不将 SDK 编译通过视为 Host 第三方静态库链接通过。
- `.proma/`、验证日志与 DerivedData 不进入提交；签发不改变既有 alpha.19 指向。

## Alpha.19 测试版签发范围（2026-10-05）

本轮按维护者明确要求发布上下文管理、跨 Run 会话连续性与 Agent 实时事件流测试 tag；不是生产签发。版本为 `0.2.0-alpha.19`，tag 采用相同名称；本次同时推送 `main` 与 tag，不建立 GitHub Release 页面。最终 SHA 以远端 tag 解引用为准，发布回执另行核验。

- 包含跨本地与在线模型的可选上下文预算、完整 Turn 裁剪、Tool Result UTF-8 限长、摘要计量与安全回退。
- 包含 `BoneAgentConversation` 跨 Run 私有会话容器及 `BoneAgent.runEvents` 真实 Provider 增量事件流；当前 Llama 整段 Runtime 不伪造实时支持。
- 包含 Provider usage、SSE、同源重定向、Workflow recovery、Run budget 溢出和本地模型安装取消边界修复。
- 本地 722 项测试、严格并发/Swift 6、Release 构建、MinimalWorkflowHost、Provider dry-run、公开文档和 diff 检查均已通过。
- 最低 Swift 5.9、真实 Provider/GGUF、真机、真实 Host Debug/Release、生产持久层、许可证/资源权利仍未完成，不将本 tag 表述为生产准入。
- `.proma/` 等未跟踪本地 Agent 工作区目录未纳入提交；要求干净源码的 Host 应使用 tag 的独立检出。

## Alpha.18 测试版签发范围（2026-09-21）

本轮按维护者明确要求先发布测试 tag，供 Host 更新后执行验收；不是生产签发。版本镜像为 `0.2.0-alpha.18`，tag 采用相同名称；仅推送 tag，不更新远端 main 或建立 Release 页面。最终 SHA 以远端 tag 解引用为准，发布回执另行核验。

- 包含 alpha.17 后的 Workflow/Gemini 正确性修复、通用 Workflow/持久恢复能力及独立 Host 示例/迁移交接。
- 本地 SDK 已完成 660 项默认与严格测试，四库 Simulator Release、独立 fixture 和无网络 Provider dry-run；详细环境与证据边界见上节。
- Host 的真实 Debug/Release、持久层冻结基线由调用方在更新后执行；最低 Swift 5.9、真实 Provider、资源权利与生产签发门禁继续保留未完成状态。
- 不将未跟踪本地目录和构建缓存纳入提交。要求完全干净源码的 Host 应使用 tag 的独立检出，不复用含本地产物的开发目录。

## Alpha.27 Anthropic 流式截断修复版签发范围（2026-11-01）

本轮准备预发布 tag `0.2.0-alpha.27`，版本准备提交为 `9bffff2`；不创建 GitHub Release，不自动推送远端。最终 tag 解引用以本地创建后的核验结果为准。

- Anthropic 普通文本真实流式响应在 `max_tokens` / `max_output_tokens` 时保留已生成文本并标记 `BoneInferenceFinishReason.length`；非流式、Tool Call、结构化输出和 thinking continuation 继续严格拒绝不完整终态。
- `assistantTurn` Provider usage 继续进入 Agent 模型快照，避免用量丢失。
- 全量 `swift test`：796 项通过；Swift strict concurrency + warnings-as-errors 构建通过；公开文档检查和 `git diff --check` 通过。
- 未调用真实付费 Provider；真实 Anthropic/OpenAI/Gemini Smoke、生产 Host Debug/Release、最低 Swift 5.9、真机和许可证/资源权利验收仍由调用方完成。
- `.proma/`、验证日志和构建缓存不进入提交。

## Alpha.28 selection-only reasoning 版签发范围（2026-11-01）

本轮准备预发布 tag `0.2.0-alpha.28`，版本准备提交为 `9b00da0`；不创建 GitHub Release，不自动推送远端。最终 tag 解引用以本地创建后的核验结果为准。

- 本版移除 `BoneInferenceReasoningOptions` 的公开 `mode`、`effort`、`budgetTokens` 请求字段，统一使用 `BoneInferenceReasoningSelection` 与 Host profile 映射；Provider 内部使用 private resolved type。
- 全量 `swift test`：799 项通过；Swift strict concurrency + warnings-as-errors 构建通过；`BoneAgentKitVersionTests`、公开文档检查和 `git diff --check` 通过。
- 未调用真实付费 Provider；真实 Anthropic/OpenAI/Gemini Smoke、生产 Host Debug/Release、最低 Swift 5.9、真机和许可证/资源权利验收仍由调用方完成。
- `.proma/`、验证日志和构建缓存不进入提交。

## Alpha.30 多模态与有界观测版签发范围（2026-11-06）

维护者明确要求发布新预发布标签，本轮版本为 `0.2.0-alpha.30`。签发负责人角色为仓库维护者；本地准备分支为 `main`，只推送该 annotated tag 到 `origin`，不更新远端 `main` 或创建 GitHub Release 页面。最终版本提交 SHA 由标签 `0.2.0-alpha.30^{commit}` 和推送后远端解引用共同核验，不预先把候选树当作已发布。

- 功能基线为 `b9eac7e68`，相对既有 `alpha.29` 的 `37b39a40d` 包含 `38b663109` 输出校验/有界修正、`4be180233` 版本化文本资源回读、`b9eac7e68` 图片输入及统一状态/Token/会话统计和长期观测性能优化。
- 原 `alpha.29` 已在远端，其运行时镜像仍为 `alpha.28`；本轮同步版本常量、README、CHANGELOG 和迁移说明，不改写既有标签。
- 验证环境为 Xcode 27.1（27A9275）/ Apple Swift 6.4，macOS arm64。491 个公开顶层类型声明静态基线保持一致；数量检查不等同于完整 ABI 兼容证明。
- 本地候选版本的默认、strict concurrency / warnings-as-errors 与 Swift 6 全库测试各 1023 项通过，Swift 6 构建和 SDK strict Release 构建通过；四个公开 Product 的 `arm64-apple-ios13.0-simulator` 直接模块编译通过。此处 iOS 证据为 SDK 编译，不是真机执行或生产 Host 链接证据。
- 独立 `MinimalWorkflowHost` fixture 的 Debug/Release 恢复与授权检查均通过；OpenAI、Anthropic、Gemini 三个 Provider 的无网络 dry-run、公开文档检查与 `git diff --check` 均通过。原始日志保留在本地临时验证目录，不纳入 Git。
- 最低 Swift 5.9 工具链、真实 Provider、生产 Host Debug/Release、生产持久层、iOS 真机长期驻留及资源权利验收仍未关闭。本 tag 是预发布，不声明生产准入；不因本地检查通过而授予 Provider 商标/图片的再分发权利，遵循 `NOTICE.md` 既有范围。
- `.pi/`、`.proma/`、`bone-media/` 与验证日志/构建缓存不纳入发布提交。

## 0.3.0-alpha.1 集成测试范围（2026-12-15）

在干净的标签提交上执行 `bash Scripts/check-public-documentation.sh --verify-release`，核对运行时版本、README、CHANGELOG、远端附注标签解引用和 HEAD；标签 CI 还检查触发标签。仅在这些检查及标签构建都通过后，才向下游推荐精确版本。不要改写既有标签。

- 独立 QA 原九项的历史结果为 1 通过、8 失败，生产结论仍为 NO-GO；单项复测、命令行和示例构建不能覆盖该结果。
- 2026-11-28 的 [SDK gates](https://github.com/taokoplay/BoneAgentKit/actions/runs/46126534007) 在流控测试探针推断同名变量时编译失败。本版明确区分成员与回调快照，修复效果以本版标签构建为准。

- 纳入 Provider-compatible 模型发现、OpenAI/Anthropic 兼容目录解析、同站模型路径 fallback 和匿名列表读取。候选仅来自本次上游、按发现顺序去重，名称与能力以上游为准；未请求或失败时为空并保留 `discoveryOutcome`，不合并或回退本地目录、缓存。
- 纳入 `BoneAgent.runObservedEvents`、有界事件队列、FIFO 背压、取消唤醒、完成结果独立收口，以及 OpenAI、Anthropic、Gemini 的统一流控接入。
- WorkflowRunnerDemo 已接入模型列表、`--bounded-stream` 离线契约验证、资源工具装配和可恢复 Agent Session。iOS Demo 模型列表在所有渠道新建或切换时不预选，打开有效列表自动请求，失败清空候选，可手填或保留已保存的 ID；未声明发现端点时不猜测地址。本地目录仅提供 Provider 配置及已选 ID 的容量、协议元数据。文件预览、PDF 布局、OCR、Office、二进制入口保留。
- 2026-11-25 的本地历史记录为 SDK 全量测试 838 项通过，WorkflowRunnerDemo 全量测试 243 项通过，Provider/Streaming 定向测试 58 项通过。远端 `ed488b3` 的 [SDK gates](https://github.com/taokoplay/BoneAgentKit/actions/runs/45528685983) 在 Swift 6.1.2 编译阶段失败。历史通过数不代表当前候选提交通过，须重新执行门禁。
- 真实 Provider、生产 Host 持久层、跨进程和重启恢复、最低 Swift 5.9、iOS 真机、长响应并发 RSS、旧式 Office 和密码解密仍未关闭。本 tag 是预发布，不声明生产准入。
- `.pi/`、`.proma/`、`bone-media/`、`.omx/`、`.bone-project-wiki/`、嵌套 Xcode 工程和其他未跟踪工作区产物不纳入发布提交。
