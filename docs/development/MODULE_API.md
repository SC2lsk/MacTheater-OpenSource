# 04 · 模块导入接口（V1.0）

`M14Ops.MTModuleLibrary` 是 `MTModuleImportService` 的 actor 实现。构造只记录根 URL；第一次调用在该位置创建本地独立存储。验收程序必须注入**全新临时目录**，不能用正式的 Application Support 路径。M14 不依赖 M08，也不使用系统状态 journal 或 ConfigStore。

## 从发现到激活

```swift
let library = MTModuleLibrary(root: extensionsURL)
try await library.authorizeDirectory(userSelectedLocalDirectory)
let candidates = try await library.scan()       // 不安装
let candidate = candidates[selectedIndex]
let preview = try await library.inspect(candidate)
// 此处展示 manifest.name/version/capabilities/sitePatterns、签名状态、来源、完整 SHA-256 和 warnings。
// 只有用户明确批准这个摘要，才允许构造 approval。不要把下列代码放在扫描回调中。
let approval = MTModuleApproval(sha256: candidate.sha256, enable: userChoseInstallAndEnable)
let installed = try await library.install(candidate, approval: approval, operationID: requestID)
```

| API（跨 actor 使用 await） | 契约 |
|---|---|
| `authorizedDirectories()`、`authorizeDirectory(_:)`、`revokeDirectory(_:)` | 默认仅 inbox。持久化本地目录，不授权整个磁盘、不跟随链接，不以 SMB 挂载路径替代 M05 的凭证/授权。撤销阻止新的预览和导入。已安装包是独立副本，不读取来源目录。 |
| `scan()` | 串行扫描 `.mtmod`，返回来源 URL、大小、SHA-256。最多 4 层、20000 个遍历条目，离线或读取失败不返回假空结果；调用任务可取消。无后台全盘监听。 |
| `inspect(_:)` | 按授权重新打开并核对摘要，再解析清单和全部资源。返回中性预览、权限、告警。未确认不可安装。 |
| `install` / `update` | 接受 package、approval 及可选 UUID 幂等键。默认禁用；每个新版本重新确认完整内容，即使权限无变化。仅严格更高版本可升级，同 ID 同版本不同摘要拒绝。 |
| `list()` | 安装记录按 ID 排序。可复核 `sha256`、来源文件名、版本、`enabled`、`lastError`。 |
| `setEnabled(_:id:)` | 启用前再验证不可变包。禁用不撤销已有信任。 |
| `rollback(id:)` | 回到上次已验证的不可变版本，默认禁用。格式 v1 没有脚本迁移或数据 schema；不运行任何降级程序。首次安装没有可回滚版本。 |
| `uninstall(id:removeData:)` | **撤销包信任**、移除安装及可回滚记录，不再返回贡献。默认不删数据；删除模块私有数据必须另行确认。磁盘上的不可变归档不是信任凭据，重新安装仍要确认；不做自动归档 GC。 |
| `contributions()` | 仅返回已启用且摘要/资源均重新验证的模块。受损单项禁用并记录 `MT-14-209`，不挤掉其他健康贡献。包含 manifest、styles、scripts、profiles（Data）、hints。 |
| `events()` | `AsyncStream<MTModuleEvent>`：kind、id，不包含文件路径或脚本。订阅后读取快照作为初始状态。缓冲最新 64 项；事件是重新读取状态的提示，不是完整审计流。 |

事件：`authorized/revoked/scanned/validated/installed/updated/enabled/disabled/rolledBack/uninstalled/activationFailed/failed`。浏览器只在贡献变化事件重同步，不能因 scanned、validated 或 failed 而无限重试。M08 的注册/运行时错误与包校验的错误不同。取消发生在扫描、读取或暂存等安全点；原子切换一旦开始，不做半提交取消。

### NAS 受信任宿主适配器

本地目录 API 不接受挂载路径：授权同时绑定设备号、目录 inode；读取以 `openat` 逐级 `O_NOFOLLOW`，校验设备号。宿主 NAS 桥若能通过 M05 授权身份取得有界字节，可用 `try MTModuleSnapshot(data: bytes, sourceName: displayName)` 再调用同名 `inspect` / `install` / `update` 重载。快照 ≤50 MiB、只有展示名称、不可当成授权票据。**每次预览和提交都须重新查验当前 grant、mount generation 与文件身份，并在读后复核；确认摘要仍是上次预览时用户明确批准的摘要**。适配器不能保证这些条件时应拒绝；不要让 M14 去解析任意 SMB URL，不能把临时本地路径加入授权列表。快照接口本身不执行 SMB I/O，其隔离单测不证明 NAS 实机验收。

M08 拒绝注册时由可信装配层调用 `reportActivationFailure(id:sha256:)`。仅相同摘要会被禁用，记录 `lastError=MT-14-209`，发 `activationFailed`，不返回脚本正文。

## 存储与恢复

根下 `inbox/` 为默认来源，`packages/<id>/<version>/module.mtmod` 为不可变包，`data/<id>/` 为保留的私有数据位置。`journal.sqlite` 使用系统 SQLite（FULL synchronous），状态与审计独立于系统设置。**当前指针与历史版本索引保存在同一 SQLite catalog，而不是另建 `current` 指针文件和复制 `backups`**，避免跨两套指针的提交窗口。写操作取得非阻塞排它文件锁 → 写 pending → 暂存并同步文件 → 同卷目录原子移动 → 回读 SHA/校验 → 单次数据库事务切换 catalog 和 done。失败写 failed，未提交的旧指针仍有效。可只读检查审计摘要（`subject` 是 UTF-8 BLOB）：

```sql
SELECT CAST(token AS TEXT), CAST(subject AS TEXT), status FROM ops ORDER BY rowid;
```

模块登记不会记录来源的完整路径，只保存显示文件名；对授权目录的审计意图使用路径摘要。授权目录路径本身保存在私有 catalog，用于后续扫描，不应进入诊断包。相同 UUID + 操作意图可重试，复用 UUID 改意图拒绝；回滚的重试必须沿用原 UUID。幂等返回当前记录而不是历史快照。

退出时残留 pending：保留现场、允许列出记录、拒绝所有写入和运行时贡献；不要手改 journal 强行启用。离线备份整个 extensions 根，然后从已知良好的**整根备份**恢复。数据库完整性检查失败也拒绝写入，未承诺能读取损坏目录；没有自动修复程序。磁盘故障、掉电、手动恢复仍须实机故障注入验收。

## 错误处理

捕获 `MTModuleError`，用 `code` 分支，在 UI 展示 `reason`；取消由 `CancellationError` 表达。201 格式/包损坏，202 版本不支持，203 路径/文件类型，204 摘要/签名/信任，205 越权/预算，206 不支持依赖，207 版本/幂等冲突，208 存储/锁/安全模式，209 已安装包激活验证失败，210 未授权/撤销/离线。不要在日志中输出 Error 的任意原始路径、脚本或页面数据。

## 自检

见 [格式规范](MODULE_FORMAT.md) 和 [示例](../examples/README.md)。隔离 smoke 覆盖存储及校验，不代替手柄、WKWebView、系统文件关联或 NAS 真机验收。
