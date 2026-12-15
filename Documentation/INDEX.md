# BoneAgentKit 文档地图

按阅读目标选择入口。首次接入建议从“开始使用”依次阅读；历史基线和实施计划仅供维护者追溯，不是调用方的必读内容。

## 开始使用

| 文档 | 适用场景 |
| --- | --- |
| [5 分钟快速开始](GettingStarted.md) | 只链接核心库，离线执行工具并核验回执，无需建库 |
| [Swift Package 接入](PackageIntegration.md) | 固定版本、0.2.0-alpha.31 → 0.3.0-alpha.3 迁移及历史兼容说明、选择 Product、验证依赖方向 |
| [Provider 与 Tool 扩展](ProviderIntegration.md) | 接入模型 SDK、Provider、Tool 和业务 Service |
| [模型元数据与思考参数](ModelMetadataAndReasoning.md) | models.dev 来源边界、Host profile、思考参数映射与私有续接 |
| [ResourceReadingDemo](../Examples/ResourceReadingDemo/README.md) | 一条命令演示预览、压缩、回读和验收；另附六场景自动核验脚本 |
| [SDK 状态与路线图](SDKStatusAndRoadmap.md) | 已实现能力、测试和 Demo 接入状态、生产验收缺口与后续计划 |

## 核心概念

| 文档 | 内容 |
| --- | --- |
| [架构与模块边界](Architecture.md) | Agent Harness、模块职责和依赖方向 |
| [Tool Calling](ToolCalling.md) | 统一事实模型、Provider wire、调度与授权 |
| [可选内置工具](BuiltInTools.md) | BoneAgentTools 内置工具、Apple 系统能力、前台交互、资源检索、网页/搜索与用户询问的 Host 授权接入 |
| [Workflow 与恢复](WorkflowAndRecovery.md) | 状态机、CAS、lease、Effect 和恢复语义 |
| [跨 Run 会话连续性](ConversationContinuity.md) | 私有 Conversation Session、导出/恢复、revision 和失败锁定 |
| [Agent 实时事件流](AgentStreaming.md) | 显式实时 delta、Tool 生命周期、终态与 Llama 能力边界 |
| [Agent 统一运行状态](AgentStatus.md) | 普通/流式/会话共用状态、压缩与思考阶段、并行工具及终态 |
| [Token 与会话统计](TokenStatistics.md) | 实时累计用量、上下文占用/压缩阈值、轮次步骤、耗时和 TTFT/TPS |
| [输出校验与有界修正](OutputValidationAndCorrection.md) | 泛型校验、显式修正次数、取消、预算组合与持久责任 |
| [工具文本资源预览与回读](ToolTextResources.md) | 固定版本引用、有界 UTF-8 分页、资源权限与压缩后回读 |
| [图片理解输入与预算](ImageUnderstanding.md) | 用户/工具图片、预处理、视觉 Token、Provider 映射与压缩 |
| [上下文压缩](ContextCompaction.md) | 总输入预算、完整轮次裁剪、工具配对与可选摘要 |
| [App Host 集成边界](CharacterHostIntegration.md) | 不透明引用、Persistence Adapter 和产品职责 |
| [Workflow Host 迁移与发布交接](WorkflowHostMigration.md) | alpha.17 → alpha.18 Workflow 接入、旧数据策略、事务责任与验收清单 |

## 本地模型

| 文档 | 内容 |
| --- | --- |
| [本地模型基础设施](LocalModels.md) | Catalog、下载、存储、规划、Probe 和状态流 |
| [llama Adapter 设计](Plans/2026-09-01-bone-agent-llama-design.md) | 不绑定二进制的 Runtime seam |
| [llama.cpp Binary 设计](Plans/2026-09-01-bone-agent-llama-cpp-binary-design.md) | 独立 Binary Package 和 provenance 边界 |

## 运行与治理

| 文档 | 内容 |
| --- | --- |
| [SDK 职责审计与八项任务验收](SDKResponsibilityAudit.md) | 核心、可选与宿主职责，现有证据和真实业务缺口 |
| [WorkflowRunnerDemo](../Examples/WorkflowRunnerDemo/README.md) | 可选工作流、规划权限、Prompt 组装与回执丢失的可运行原型 |
| [MinimalWorkflowHost](../Examples/MinimalWorkflowHost/README.md) | 独立 Workflow 接口兼容测试，不是普通任务的最小依赖 |
| [SQLiteWorkflowHost](../Examples/SQLiteWorkflowHost/README.md) | 独立合成库的事务、进程退出和回执对账回归，不是生产数据库产品 |
| [Testing 与 Harness](Testing.md) | Product 隔离、Host 持久化契约验收、测试矩阵、事件和排错 |
| [Agent 多场景任务验收](AgentTaskAcceptance.md) | 真实工具执行、独立交付验收、预期拒绝与脚本模型边界 |
| [安全与隐私](SecurityAndPrivacy.md) | 数据边界、日志、Endpoint 和真实 Smoke |
| [公开 API 基线](../API_BASELINE.md) | 稳定范围、关键入口和兼容承诺 |
| [发布检查清单](../RELEASE_CHECKLIST.md) | 技术、安全、许可、迁移和回滚门禁 |
| [变更记录](../CHANGELOG.md) | 版本变化和版本列车 |
| [来源与许可](LicensingAndProvenance.md) | clean-room 证据、逐文件来源和审查状态 |
| [第三方参考来源](ThirdPartySources.md) | 思想参考和第三方材料登记 |

## 维护者资料

以下材料记录历史决策和实施过程，可能包含已经完成的阶段性约束：

- [现代化基线](ModernizationBaseline.md)
- [Provider 迁移契约](LegacyProviderMigration.md)
- [Agent Workflow Runner 设计（草案）](Plans/2026-11-12-bone-agent-workflow-runner-design.md)：默认流程、Run 模式、能力范围与受限恢复。
- [Agent Prompt 组装器设计（草案）](Plans/2026-11-12-bone-agent-prompt-compositor-design.md)：分节、基础替换、追加、运行数据与容量校验。
- [实施计划目录](Plans/)

## 文档约定

- README 维护对外入口，不承载完整历史；
- 本索引维护正式文档地图；
- 设计和实施计划进入 `Documentation/Plans/`；
- 公开说明不得包含调用项目名称、Host 专有实现或本机绝对路径；
- 相对链接和标题层级由 `Scripts/check-public-documentation.sh` 验证。
