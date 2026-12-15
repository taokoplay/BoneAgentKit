# SQLiteWorkflowHost

这是一个只使用公开 SDK 接口、系统 SQLite、CryptoKit 和合成数据的 macOS 13+ 验收程序。根包不依赖 SQLite。它没有输入文件或真实 Provider 选项，不要用来保存用户数据。

在仓库根目录运行：

```bash
swift run --package-path Examples/SQLiteWorkflowHost SQLiteWorkflowHost
swift run --package-path Examples/SQLiteWorkflowHost -c release SQLiteWorkflowHost
```

## 验收场景

每次在独立临时目录建库，结束后移除本次目录。父进程检查七个子进程的退出原因和退出码，再从新连接核验持久记录。十三组检查全部通过才返回 0。

| 场景 | 重开后必须满足的事实 |
| --- | --- |
| SQLite 格式升级和坏行 | 原始 JSON 字节与标量保留；版本或表结构未知、迁移中遇坏行时不重建。新版逐行拒绝错键、同长度替换和损坏摘要，拒绝覆盖坏行。 |
| 私有会话保护 | 错钥、错库、错会话、未知格式、错行、密文或标签变更、明文降级均拒绝；8 MiB 私有状态和上下文引用可完整回读。 |
| 两个连接竞争换钥 | 推理中拒绝轮换；中途遇坏行整笔回滚；只有一个新钥胜出。旧连接不能调度或接管，历史回执仍防止重复推理。 |
| 首轮归档调和 | 未审核或审核过期不解锁，两个连接只有一个胜出。重新打开后，同一审核不能再消费，原请求不重做，新请求只推理一次且沿用历史。 |
| 两个连接从同一 revision 竞争 | 只有一个获胜。旧版本、旧代次、不同 Conversation 和终态接管都被拒绝。 |
| 已标记开始、尚未写业务（75） | 查无记录或命中其他 Tool Call 时，即使结果摘要相同也不能补录回执，仍需 `reconcile`。 |
| 独立业务库已写、尚无 Effect 回执（74） | 计数为 1，Planner 要求 `reconcile`。不能直接补交、重做或自行认定失败。 |
| 在 74 的现场竞争接管并对账 | 未到期不能抢占，到期后两个连接只有一个获胜。第二代查到结果后失去租约，第三代重查并补录第一代回执。重开、反复补交及重投同一授权后，仍只有一次业务写入。 |
| Effect 回执已写、业务 checkpoint 未交（73） | Planner 给出 `commitReceipt`。恢复只补交 checkpoint 与 committed 标记，重复恢复和相同授权重投后计数仍为 1。 |
| 首轮联合提交中退出（71） | 新快照和请求完成标记均回滚。`running`、在途请求和初始快照保留，拒绝重发或继续。 |
| 联合提交成功但调用者未收到确认（72） | `active`、新快照、Step 和请求回执均可读。原 ID 重投不调用模型；不同 ID 重复同一句话只发一次并带上上一轮历史。 |
| 轮换中已重写一条快照（76） | 只有旧钥可重开；历史快照、归档和原请求回执均保留，下一轮沿用历史。 |
| 轮换提交后未返回确认（77） | 只有新钥可重开；历史与原请求去重不变，不因退出重复推理。 |

## 会话保护和换钥

[SessionVault](Sources/SQLiteWorkflowHost/SessionVault.swift) 限定一库一个 Session。宿主在库外指定库 ID、会话 ID、密钥 ID 和 256 位密钥。每条业务记录的值使用二进制 plist 编码后由 CryptoKit AES-GCM 密封；完整快照引用、上下文引用和私有正文都在密文内。格式、库、会话、密钥标识和实际行键参与认证。密文只做一层 Base64 封装，沿用通用表 16 MiB 的 JSON 上限。Session、Step、请求摘要、归档和审核记录也走同一层。**行键、密钥标识、大小和数量仍可见**，独立的合成 Effect 控制库和业务库不走这一层。

1. **初始化与升级**：仅空库可创建密钥标记。加密入口不会迁移旧双列表，也不会给无标记的明文记录补签。通用表的 v0 → v1 迁移只校验格式，不能证明旧数据真实。生产迁移要先独立核验来源、保留备份，再导入新库，不能在认证失败时尝试明文读取。
2. **轮换**：调用方先保管同一库的新钥与新标识，再调用 `SQLiteSessionStore.rotate(to:)`。每个写事务取得写锁后验证密钥标记。`running` 或请求数与完成轮数不符时拒绝轮换，不取消推理。轮换在同一事务中逐行认证、重新加密并切换标记，不改请求身份、快照引用、租约、业务版本或审核结果。旧连接不自动升级，成功后必须用新钥重开。
3. **确认丢失**：先停止调度并保留两把钥，独立重开核对有效密钥、已发布边界和回执，再决定何时退役旧钥。不可从换钥错误推断业务未执行。示例父进程只在内存保存随机钥，通过[匿名管道](Sources/SQLiteWorkflowHost/RestartVerification.swift)给 Session 子进程传递；不提供跨父进程生命周期的密钥保管或找回。

正常读写按记录执行认证加解密；轮换逐条处理，不把全部历史装入内存，但全程占用写锁，WAL 可能随重写量增长。行认证不检测所有删除、同位置历史密文回放或整库回退。备份、旧 WAL 和历史密钥的保留与销毁、防回退和访问授权仍是生产宿主的责任。参见[篡改与容量验收](Sources/SQLiteWorkflowHost/SessionProtectionVerification.swift)和[换钥竞争验收](Sources/SQLiteWorkflowHost/KeyRotationVerification.swift)。

## 如何读代码

- [SQLiteSchema](Sources/SQLiteWorkflowHost/SQLiteSchema.swift) 只识别空库、原示例的双列 `records` 表和 `user_version=1` 格式。首次迁移在写事务内逐行检查 UTF-8 键、JSON 和 16 MiB 正文上限，保留原始字节。迁移需要临时磁盘空间；发生错误时回滚，保留原库排查，不能删除再建。旧写入程序不支持新格式，不要混用。
- [SQLiteIntegrityVerification](Sources/SQLiteWorkflowHost/SQLiteIntegrityVerification.swift) 验证迁移、重开、失败回滚、损坏文件头和逐行校验。新版重开不扫全库，每行增加 32 字节摘要和读写散列成本。SHA-256 绑定键与正文，发现的是读取目标行的字节变化，不证明迁移前的真实性，也不能发现整行删除、整库回退或同时改写数据和摘要。
- [SessionReactivationVerification](Sources/SQLiteWorkflowHost/SessionReactivationVerification.swift) 只验证一个 Session、一个请求、一次本地归档的合成业务。首轮归档和快照同时发布；测试单独注入历史回执复核锁和独立审批记录，事务内复核原请求、步骤、快照、归档与审核版本，并原子记录唯一消费。它不是模型工具调用；真实 Effect 锁定入口由 SDK 单测覆盖。旧库无归档、额外请求或中断轮次不能据此重新启用。
- [SQLiteSessionStore](Sources/SQLiteWorkflowHost/SQLiteSessionStore.swift) 在 `running` 时登记 `(sessionID, requestID)`，用摘要拒绝同 ID 换输入。调用者必须在重试前保留原 ID。任务局部值只传递本次请求，恢复依据来自数据库。`pending` 不是重试许可。
- [SQLiteDatabase](Sources/SQLiteWorkflowHost/SQLiteDatabase.swift) 用 `BEGIN IMMEDIATE` 串行化读取旧版本和写入，事务不跨 `await`。运行脚本模型时不持有写锁。Session、Step、快照与回执是同一库的不同键，业务提交只插入快照，不覆盖历史。每轮一个文本响应，因此 Step 计数可以直接从会话轮数投影。
- [EffectVerification](Sources/SQLiteWorkflowHost/EffectVerification.swift) 独立执行公开 Tool pipeline。控制库保存固定测试授权、Intent、回执和租约。写入检查所有者、当前代次及逻辑截止时间，原执行代次不变。只有业务 checkpoint 和 committed 标记在同一事务内发布。
- [EffectBusinessLedger](Sources/SQLiteWorkflowHost/EffectBusinessLedger.swift) 在另一个 SQLite 文件中提交计数及合成调用标识。每次执行都会累加，不能靠幂等桩掩盖重复执行。查询不持有控制库写锁，只有唯一写入、完整 Intent 和结果摘要相符时才能补录 `reconciledSucceeded`。这里假定业务证据稳定，不能替代远端认证和防重。
- [EffectReconciliationVerification](Sources/SQLiteWorkflowHost/EffectReconciliationVerification.swift) 用数据库内共享的逻辑时钟触发到期，不依赖真实等待。所有者标识为测试常量，不是凭据。Effect 实验与文本 Session 的租约独立，不涵盖续租、未执行 Intent 接管、真实失败或补偿流程。

`_exit` 跳过正常清理，只验证进程退出，不模拟断电、介质故障或多机故障。这个宿主保留所有历史快照；真实接入还需生产密钥管理、迁移与备份恢复、配额和清理、可信时钟与所有权管理，以及远端副作用的独立查询和对账。不要据此承诺跨服务仅执行一次。详见 [Workflow 与恢复](../../Documentation/WorkflowAndRecovery.md)。
