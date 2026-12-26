# 05 · `.mtmod` 格式与信任

V1.0 只支持声明式 Web 扩展。不是原生插件 ABI；不会调用安装脚本、动态链接库、宿主文件操作、NAS 或电源接口。

## 如何制作

从[示例清单](../examples/bigfont/manifest.json)复制，修改 ID、显示名、版本和站点。保持 `manifest.json` 在 ZIP **根**，不要把外层目录一起打包。[可重建脚本](../examples/build.py) 用 Python 标准库按确定顺序生成示例。不要添加 `.DS_Store`、`__MACOSX`、README、未声明资源、原生代码或链接。打包时文件权限用 0644（不设执行位）。

| 字段 | v1 约束 |
|---|---|
| `format` / `formatVersion` / `kind` | 固定 `mactheater.module` / 整数 `1` / `web-extension` |
| `id` / `name` | ID 1–80 个字符，小写字母或数字起首，后续可含 `.`、`-`，不以点结尾；展示名非空，≤80 个字符 |
| `version` / `minHostVersion` | 三段非负十进制整数，单段至多 9 位、无多余前导零，不接受预发行/构建后缀。宿主版本为 `1.0.0`。升级必须严格递增。 |
| `capabilities` | 非空且不重复，仅 `siteStyles`、`siteScripts`、`siteProfile`、`pageHints` |
| `sitePatterns` | 1–32 个对象；`hosts` 为 1–32 个小写 ASCII DNS 名称（无 `*`、协议、端口或用户信息），命中主机及其子域；可选 `pathPrefix` 以 `/` 开头。 |
| `entry` | 可选数组 `styles` → `styles/*.css`、`scripts` → `scripts/*.js`、`profiles` → `profiles/*.json`、`hints` → `hints/*.txt`；声明一项能力就应提供相应非空数组。每个文件仅声明一次，全部为 UTF-8。 |
| `signature` / `dependencies` | v1 不实现签名验证或外部依赖，出现即拒绝；不能写假签名来降低告警。 |

档案为 `{id,name,enabled,patterns,actions}`。`patterns` 须与清单数组完全一致（较“子集”更严格）；`actions` 只允许 `zoomPercent`（50–200）、`readingMode`、`focusNavigation`。CSS/JS 必须走独立能力与资源，不可嵌入档案。提示是只读文本，不提供任意 UI、原生调用或额外日志通道。

## ZIP 子集及预算

仅 ZIP32、无加密、无多卷/数据描述符/包注释；方法 STORE 或 DEFLATE；空文件应使用 STORE。资源相对路径限定 ASCII 字母数字、`_-.`、`/`，分段首字符不得为 `.`。拒绝反斜线、绝对路径、链接、可执行位、大小写重复、ZIP 本地与中心头不一致、目录外夹带的数据以及未声明文件。仅在内存中解码，**不使用包路径做磁盘解压**。单包 ≤50 MiB、条目 ≤1000、清单 ≤64 KiB、每份资源 ≤256 KiB、全部贡献 ≤1 MiB、安装模块 ≤100。扫描并发 1、深度 4。运行时日志限频由 M08 执行，M14 不允许模块自行写日志。超限拒绝而不截断执行。

## 选用的信任策略

选择需求 §6.6.7 方案 2。**不提供全局开发者模式开关，也不信任 ad-hoc 宿主身份**（与 D03 推荐的全局开发者模式门槛不同）。逐包展示来源文件名、版本、站点、能力、完整 SHA-256 和未签名风险。`siteScripts` 必须显著标为高风险；摘要不是签名，也不能证明作者身份。重新预览和批准每个新摘要，安装默认禁用。禁用是暂时停用；**卸载才撤销信任**；已留存的归档不能自行重新启用。格式不支持有效开发者签名/公证包，不得将“未验证签名”当作“已验证”。

`WKContentWorld` 不是操作系统级恶意代码沙箱；脚本仍可访问匹配页面的 DOM 并可能使用网络、CPU 和内存。生产环境只批准亲自审查、来源可信的资源。异常和权限边界的 WKWebView 实际行为应由浏览器专项验收，不以静态包校验替代。
