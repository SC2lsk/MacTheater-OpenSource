# M08 · 浏览器

内置浏览器模块：`WKWebView` 封装、虚拟光标、页面缩放、阅读模式、HTML5 全屏、DRM 降级提示、
两级返回与最近访问记录。阶段一由 T15 交付，需求范围为 FR-BRW-01/02/03/06。

## V1.0 生命周期与模块边界

- 外壳在移除视图前同步调用 `stopMedia()`；M08 重置本地全屏、请求 WebKit 暂停全部媒体并关闭所有媒体展示，停止加载。`onMediaPlaybackChanged` 使用所有 frame 的媒体事件触发 WebKit 状态查询；日志中的 `media.stop` 代表发出请求，不代替音频回环测量。
- B、菜单和路由退出不等待页面脚本。主动打开新网页时允许站点自行播放；待机恢复保持暂停，已退出的网页文档不会复用。物理鼠标/键盘由 WebKit 原生处理；手柄点击网页编辑框或 Unity 画布输入框获得焦点时弹出屏幕键盘。
- 普通网页 alert、弹窗拦截和自动恢复成功静默。confirm/prompt 在原页显示，等待明确操作；导航/关闭负责结束已失效请求。网络/HTTP 失败可按 A 重试。
- `replaceResourceModules` 接收 M14 已验证、已批准且启用的模块快照，不加载原生包代码。单模块 CSS/JS 在其命名 `WKContentWorld` 中运行，仅允许主框架 HTTP(S) 声明范围；模块移除/变化可重建当前 WebView，撤销已有 DOM、定时器和历史缓存，但不删除登录态。独立 world 不是恶意脚本安全沙箱。
- 可运行 `bash Tests/M08BrowserTests/check.sh` 做隔离的内存状态机回归。真实非静音视频、跨域 iframe、原生全屏与 48kHz 声音停止计时需要另行验收。

## 职责

- 为外壳提供唯一的浏览器入口 `BrowserController`（实现冻结协议 `MTBrowserControlling`）。
- 把外壳的语义输入（方向、确认、返回、缩放、文本）落到网页上：移动/点击虚拟光标、页面滚动、
  整页缩放、阅读模式、屏幕键盘文本写入与回车。
- 维护最近访问记录（本机 JSON，最多 50 条），不记录密码或页面内容。
- 做 DRM 检测与降级提示：已知 Widevine/PlayReady 站点提前解释；网页出现加密媒体或媒体
  `NotSupportedError` 时给出覆盖层提示与返回路径，不白屏、不弹系统模态。
- 不实现：输入法（M09/T17）、广告/弹窗拦截规则（FR-BRW-04 留给 T22-OPT，仅内置系统级弹窗屏蔽）、
  资源站配置保存（FR-BRW-05 推迟）、下载、外部应用跳转。

## 公开 API

| 符号 | 用途 |
|---|---|
| `MTBrowserControlling` / `MTBrowserState` | 冻结进程内协议与对外状态（URL/标题/历史/加载/错误） |
| `BrowserController` | 唯一实现；`open/zoom/goBack/reload/updates` 为协议方法 |
| `BrowserController.openHome()` | 回到内建或配置的浏览器起始页；保留当前会话历史 |
| `BrowserController(config:initialURL:)` | 直接加载合法的 HTTP(S) 初始地址，不先加载浏览器起始页；非法地址回退 |
| `CinemaWebLinks.shared`（CoreKit） | 可观察的 `favorites` / `pinnedSites`；通过 `setFavorite` / `setPinned` 保存或移除 |
| `BrowserController.handle(_:)` | 外壳投递 `MTBrowserInputEvent`，返回是否消费 |
| `BrowserController.currentState()` | 同步取状态快照 |
| `BrowserController.checks()` | 模块自检项（预检面板用） |
| `BrowserController.shutdown()` | 释放网页引擎与广播流；离开浏览器路由时调用 |
| `BrowserController.onVideoFullscreenChanged` | 网页视频进入/退出全屏回调；外壳据此隐藏底部按键导航条等自己的浮层 |
| `BrowserController.canGoForward` / `goForwardInHistory()` | 快捷菜单「下一页」：只走网页历史，无下一页时不动作、不请求退出浏览器 |
| `BrowserController.currentPageLink` / `webLinks` | 当前 http(s) 网页与收藏/固定数据；供 M13 快捷菜单「网站与收藏」渲染（数据仍在 `CinemaWebLinks`） |
| `BrowserController.canSummonKeyboard` / `summonKeyboard()` / `typeText(_:)` | 屏幕键盘入口：任意 http(s) 网页（视频全屏/DRM 提示除外）可呼出，不要求页面有输入框；提交文本经真实按键通道送入页面 |
| `BrowserCacheMaintenance` | HTTP 磁盘缓存一致性维护：异常退出兜底清理、干净退出标记、中断自愈；只清 WebKit NetworkCache。1005.7 起区分严重程度：预期中断只清当前站点，异常终止才整盘清 |
| `MTBrowserNotice` / `BrowserController.currentNotice` | 加载慢/自动恢复/导航失败/网页弹窗等需要让用户看见的状态（视图渲染成顶部横幅） |
| `MTBrowserTelemetry` / `BrowserController.telemetry` | 运行遥测：导航数/失败数/错误率/挂起次数/恢复次数/进程崩溃/弹窗拦截/点击/焦点跳转/JS 错误/平均加载耗时 |
| `MTBrowserSiteProfile` / `siteProfiles` / `setSiteProfile` 等 | 专属网站优化操作接口：站点匹配 + 缩放/阅读模式/焦点导航/CSS/JS/hideSelectors；持久化到 `m08.browser.siteProfiles` |
| `MTBrowserPlugin` / `MTBrowserPluginManifest` / `BrowserController.plugins` | 未来 web 插件预留接口：清单/能力声明/生命周期/注册表/错误隔离/站点贡献；1005.7 不动态加载外部代码 |
| `BrowserView` | SwiftUI/AppKit 页面视图；参数 `textInput` 适配屏幕键盘、`onExit` 退出路由 |
| `MTBrowserInputEvent` / `MTBrowserDirection` / `MTBrowserInputOutcome` | 输入语义与处理结果 |

外壳输入映射建议（由 M13/T16 完成）：

| 外壳事件 | 浏览器输入 |
|---|---|
| `MTInputEvent.move(dir)`（D-pad/方向键） | `.focus(dir)`：跳到该方向最近的可交互元素，光标同步到元素中心；无目标时回退 `.move(dir)` |
| `MTInputEvent.playPause`（Start） | `.toggleVideoPlayback`：切换页面可见视频播放/暂停 |
| `MTBrowserInputEvent.move(dir)` | 旧接口：移动光标一步（保留兼容） |
| `MTInputEvent.confirm` | `.confirm` |
| `MTInputEvent.back` | `.back` |
| `MTInputEvent.textInput(s)` | `.text(s)` 或 `.search(s)`（地址栏场景） |
| `X` / `Y`（浏览器路由内） | `.zoomIn` / `.zoomOut` |
| `LT` / `RT`（浏览器路由内） | `.scroll(.up)` / `.scroll(.down)` |
| `R3`（按下右摇杆） | `.toggleVideoFullscreen`：B 站播放器全屏或通用视频控制器全屏 |
| 手柄菜单键（浏览器路由内） | 打开 M13 快捷菜单（不再进任何浏览器面板） |

1003 删除了网页左边缘的半透明 Dock；1005 又删除了浏览器顶部「网站管理」按钮和独立网站管理面板。
浏览器不再有自己的菜单：上一页/刷新/下一页/呼出键盘/返回起始页/关闭网页/网站收藏/阅读模式全部由
设置键快捷菜单（M13 `CinemaQuickPanel`，只在浏览器打开时出现）驱动。外壳通过 `MTBrowserPage.command`
调用 `BrowserController.goBackInHistory()`（只走网页历史）、`goForwardInHistory()`、`reload()`、
`openHome()`、`closePage()`、`summonKeyboard()`；网站与收藏通过 `MTBrowserPage.sites/toggleFavorite/
togglePinned/openLink` 闭包读写 `CinemaWebLinks`。关闭当前网页会重建网页视图、丢弃本次前后导航记录，
但不清除登录 Cookie / 最近访问、不清 HTTP 缓存。

菜单键不再打开任何浏览器内面板；`BrowserController.toggleSitePanel()` 与
`MTBrowserInputEvent.toggleSitePanel` 只是 1004.1 迁移期无副作用兼容入口（正式 UI 不再使用）。

屏幕键盘：`textInput` 适配 `M13Shell.MTTextInputPresenting`，参数是网页输入框提示语
（placeholder/aria-label），返回文本后 M08 写入焦点元素并按 `submitOnInsert` 决定是否回车。
没有可编辑 DOM 元素的页面（Unity WebGL/画布）走另一条链路：快捷菜单「呼出键盘」→
`BrowserController.summonKeyboard()` → `BrowserView` 屏幕键盘取字 → `typeText()` →
`WKWebEngine.typeText(_:)`：先保存 first responder、把焦点交给网页视图，再逐字符构造 `NSEvent`
走 `webView.keyDown/keyUp` 的真实按键通道（页面得到 keydown/keypress/keyup 与正确
`keyCode`/`charCode`，Unity 的 `Input.inputString` 依赖 `keypress.charCode`）；非 ASCII 字符再补页面内
`KeyboardEvent`。屏幕键盘是否可用只看当前是否为 http(s) 网页（视频全屏/DRM 提示除外），不要求页面有输入框。

1006.15 起，Unity 页面在画布容器上创建并聚焦的输入框（`input`/`textarea` 位于包含画布的元素内、
绝对定位且与画布相交）会通过页面内 `focusin` 自动呼出同一画布键盘，不再要求另按 L3；只发送
`kind:canvasFocus`，不读取或回写字段内容，普通网页输入框仍由手柄显式点按。画布键盘的「删除」在
编辑缓冲为空时按当前选区退格：画布派发 `Backspace` 语义事件；焦点在真实 `input`/`textarea` 上时按
当前选区改写值并派发 `input`，因此雀魂登录页已有的账号/密码文字也能删除，且不把明文带出页面。

雀魂登录页的账号/密码由 Unity 画布绘制，页面没有可聚焦的 DOM 输入框（截图里的账号/密码是游戏绘制
的占位文本）。内置 `builtin.majsoul` 档案因此按画布相对坐标识别两个字段的点击并派发
`mth-canvas-focus`：账号区 y 0.250–0.340、密码区 y 0.392–0.482，x 均为 0.625–0.855；字段为空时
同样能自动呼出。只转发点击，不读取或回写字段；坐标基于雀魂 4.0.51 登录页，游戏改版不命中时仍可
按 L3 手动呼出。屏幕键盘提交后先恢复网页 key window/first responder 与页面焦点，等待 80ms 再逐字
发送真实 `NSEvent`，避免窗口切换吞掉第一个字符；画布 Backspace 的 keyup 延后 90ms，让 Unity 按帧
轮询到这次按键。

## HTTP 缓存一致性维护（1005）

**根因**：1004.1 排查发现雀魂在影院浏览器里卡死是残留的 HTTP 网页缓存导致。在“卡住的缓存副本”里，
`Build/chs_t-WebGL-release-4.0.51(51).framework.js.gz` 这条记录的元数据写的是 gzip
（`Content-Encoding: gzip`、`Content-Length: 98066`），实际 blob 却是已解压的 JS（485785 字节，
开头 `\nvar uni…`）；重新下载成 98066 字节的 gzip 后游戏即可进入。说明损坏只在“缓存写入被中断”
时产生：响应头与 body 落盘不一致。因此**不做内容启发式扫描**（不同资源合法地会存已解码 body，
扫描会误删正常缓存并拖慢启动），只按“中断”维护一致性：

- 进程内第一次创建网页引擎、创建 WKWebView 之前：检查
  `Application Support/MacTheater/browser/cache-clean-shutdown` 标记。标记存在 = 上次干净退出，
  消费标记不清理；标记不存在 = 上次异常退出/崩溃/被杀，同步清空 WebKit NetworkCache 并记日志
  （只记文件数/字节数，不记网址）。
- 浏览中途关闭页面/退出浏览器（`tearDown` 时仍在加载）、网页内容进程崩溃、主框架导航失败、
  显式中途停止加载时：会话标记为“缓存可能不完整”，立即异步清掉当前网站的 HTTP 缓存，
  并让下次启动做整体清理兜底。
- 只有没发生上述事件的会话，`NSApplication.willTerminateNotification` 时才写干净退出标记。
- **只清 HTTP 磁盘/内存缓存**：`~/Library/Caches/<应用身份>/WebKit/NetworkCache`
  （打包版身份 `com.mactheater.cinema`，裸二进制安装版进程名 `MacTheater`，两者都维护）。
  Cookie/localStorage/IndexedDB/Service Worker 在 `~/Library/WebKit/<应用身份>/WebsiteData`，永不触碰，
  所以自动清理后登录态保留。

用户不再需要“清除本站缓存”；`BrowserController.canClearSiteCache/clearSiteCacheAndReload()` 与
`MTBrowserCommand.clearSiteCache` 只是 1004.1 迁移期兼容入口，正式 UI 不再显示。

## 1005.7 浏览器打磨（加载状态、恢复、交互与接口）

### 加载状态与自动恢复
- **可见状态横幅**（`MTBrowserNotice`）：加载较慢 / 自动恢复中 / 已恢复 / 导航失败 / 网页进程异常 / 被拦截的弹窗 / 网页 alert。文案只从 `BrowserStrings` 取，不把底层错误码塞给用户。
- **加载看门狗**：默认 8s 未完成提示“加载较慢”；15s 仍未完成自动 `reloadFromOrigin()` 一次（绕过 HTTP 缓存）；再次超时则停止加载并给出明确失败提示。阈值可用配置键 `m08.browser.loadSlowSec` / `m08.browser.loadStallSec` 调整（测试台注入更短值）。
- **静默挂起检测**：`isLoading=false` 却没有 `finished/failed` 时，1.5s 后按挂起处理，避免“卡在进度条前”永远无提示。
- **WebContent 崩溃恢复**：自动重载最多 2 次（带导航代际校验，不会打断用户新导航）；用户主动刷新/导航会复位计数。恢复成功显示“页面已自动恢复”。
- **无效化恢复计数修复**：自动恢复产生的内部重载不再重置“只恢复一次”计数，杜绝每 15s 无限重载。
- **输入不再被 WebKit IPC 拖死**：单次脚本求值有超时（`evaluate` 1.2s / 异步 3.0s），B 键退出全屏先同步生效再后台执行页面 JS，页面卡死时手柄仍可退出。
- 结构化日志：`browser.load.slow/stalled/finished/failed`、`browser.recovery.stall/process`、`browser.js.error`、`browser.telemetry`。

### 手柄交互
- **方向键焦点导航**：D-pad/方向键在可交互元素间按空间方向跳转，橙色高亮环 + 光标同步；无可跳元素时回退为移光标一步；左摇杆仍是自由精细光标。开关 `m08.browser.focusNavigation`（默认开，站点档案可覆盖）。
- **Start 键**：切换当前可见视频播放/暂停（不再是无反馈死键）。
- **R3**：B 站播放器全屏；其它站点对可见面积最大的 `<video>` 做控制器级全屏（不依赖站点自身全屏按钮），B 键先同步退出。退出全屏不再等待页面 JS。
- **select 元素**：点击循环切换选项并派发 `input/change`（WebKit 合成点击弹不出原生下拉）。
- **首次光标位置**：首次离散移动与摇杆一致从视口中心出现，不再固定左上角。
- **自动回车策略**：屏幕键盘提交只在搜索框 / 密码框 / 页面只有一个输入框时自动回车，避免多字段登录在账号框被提前提交。

### 可观测性与浏览器数据
- **JS 错误采集**：监听脚本上报 `error` / `unhandledrejection` 计数（只报次数，不含内容），进入遥测与 `browser.js.error` 日志。
- **iframe 事件**：监听脚本改为注入所有子框架，跨域 iframe 里的焦点/全屏/媒体错误/JS 错误可回报。
- **守卫**：已知 DRM 提示随当前 URL 重新计算，不再跨导航残留；网页 alert 以只读横幅展示，confirm/prompt 保持拒绝并提示。
- **缓存维护分级**：预期中断（加载中导航/刷新/关页面、主框架网络失败）只清当前站点 HTTP 缓存，不再把整会话标脏、下次启动整盘清空（避免“清一次 271MB/2282 文件”的性能代价）；只有 WebContent 崩溃、带加载退出等真正异常终止才整体清 NetworkCache。登录 WebsiteData 始终不动。

### 专属网站优化 / web 插件预留
- 详见 `1005.7版本/浏览器插件与站点优化接口.md`。
- `MTBrowserSiteProfile` + `BrowserController.setSiteProfile/removeSiteProfile/setSiteProfileEnabled/applySiteOptimization/siteProfiles/activeSiteProfile`。
- `MTBrowserPluginManifest` / `MTBrowserPlugin` / `MTBrowserPluginContext` / `BrowserController.plugins`（能力边界、错误隔离、启用状态持久化、站点贡献聚合）。

### 测试台
- `Tests/BrowserLab/`：本地夹具服务器 + 25 个场景（加载/导航/多缩放点击/滚动/表单/画布键盘/弹窗/错误/挂起/崩溃/缓存/焦点/视频/iframe/JS 错误/登录提交/站点档案/插件）+ B 站/雀魂真站多轮；多轮结果落 JSON 并生成报告。见 `Tests/BrowserLab/README.md`。

## 1006.17 虚拟光标空闲自动隐藏

- **普通网页 13 秒**：最后一次光标相关输入（摇杆 `advanceCursor`、方向键 `moveCursor`、焦点跳转 `focusJump`、A/点击、左摇杆停止等）后约 13 秒（1006.29 起在 5 秒基础上按用户要求加 8 秒），虚拟光标（`BrowserCursorOverlayView` 圆环）自动隐藏；任一上述输入立即重新显示并重新计时。隐藏只停止绘制，**位置保持不变**：再次推杆/按方向键从隐藏位置继续移动，而不是跳回视口中心。
- **视频全屏仍为 2.5 秒**：进入视频全屏从 2.5 秒起算，保持 1006.16 行为；退出全屏回到普通页按 13 秒重新计时。
- **只认光标输入**：页面加载、导航进度、标题/媒体状态、尺寸变化等非用户活动不刷新计时；只按 B/返回不显示隐藏的光标（返回语义不变）。
- **会话保护**：屏幕键盘/网页输入框会话期间不自动隐藏；关闭（`shutdown`）、待机（`setStandby(true)`）、手动隐藏光标时取消计时。实现用 `Task.sleep + cancel`（`cursorIdleHide`），不引入 `Timer`，控制器释放后任务不持有强引用。
- **可观测**：隐藏时写 `browser.cursor.idleHidden` 调试日志；`presentation().cursor` 经既有 `cursorRevision`/`publishPresentation` 路径送达视图。
- **测试**：`Tests/ContractTests/M08CursorIdleTests.swift` 覆盖普通页空闲隐藏、隐藏后从原位置继续移动、移动/焦点跳转/A 键唤醒、B 键不唤醒、页面事件不刷新计时、文本输入暂停与视频全屏 2.5 秒保留；普通页时长通过 DEBUG 钩子 `debugSetCursorIdleSeconds` 缩短，不等待真实 13 秒。

## 依赖

- 只依赖 `ContractKit`、`CoreKit`（`ConfigClient` 配置客户端、`MTLog`、`MTConfigPath`）。
- 不依赖 M13/M09/M07；不写系统设置，不申请权限，不联网（由网页自身决定）。
- 配置键（只读，均可缺省）：
  - `m08.browser.homeUrl`（契约表；默认 `about:blank` = 内建首页）
  - `m08.browser.zoomPct`（契约表；默认 100，写入时本模块持久化）
  - `m08.browser.searchTemplate`（新增；默认 `https://www.bing.com/search?q={query}`）
  - `m08.browser.cursorStepPoints`（新增；默认 28，范围 8…96）
  - `m08.browser.readingMode`（新增；默认 false，切换时本模块持久化）
- 最近访问文件：`~/Library/Application Support/MacTheater/browser/recents.json`（可注入路径）。

## 运行方式

共享包内构建（`Package.swift` 冻结，未把 M08 加进测试目标依赖）：

```bash
swift build --target M08Browser --disable-sandbox -Xcc -I/opt/homebrew/include -Xlinker -L/opt/homebrew/lib
```

隔离契约测试与真实 WKWebView 无头验证（不启动窗口、不写系统设置）：

```bash
bash Tests/ContractTests/M08IsolatedCheck.sh          # 单元 + 无头用例，输出 xUnit
bash Tests/ContractTests/M08IsolatedCheck.sh --probe  # 额外运行 RSS/日志探针
```

正式接入后由 `swift run MacTheater --role ui` 进入浏览器路由；当前 MTApp 尚未接线（见交付清单），
不得把隔离演示当成 T15 整步验收。

## 已知限制

- **阅读模式**是注入 CSS 的近似实现：放大字号/行高、限宽、反色。不改写 DOM，对强排版站点效果有限。
- **DRM**：WKWebView 不支持 Widevine/PlayReady；已知名单与加密事件只能给提示与返回路径，
  不能播放受保护内容。Apple FairPlay 的站点也不在本阶段支持范围。
- **点击**通过页面内合成指针/鼠标事件实现（不使用 CGEvent）；依赖页面自身的 click 监听。
  原生控件（如 `<select>` 下拉、文件选择）不保证可用。
- **新窗口**：页面用 `window.open` 打开的新标签没有承载处。用户刚按确认的那次点击所触发的
  http/https 新窗口会在当前页打开（一次点击只放行一次）；其余程序性弹窗仍被拦截。
- **B 站控制器全屏**：M08 自己把播放器容器扩到整屏，并隐藏属于播放器的弹幕发送栏
  （`.bpx-player-sending-area` 等）；退出全屏后恢复。
- **键盘兜底**（`keyboardFallback`）只用于隔离演示；正式外壳必须由 M13/T16 注入输入，
  否则会与外壳键盘监听重复消费。
- **HTML5 全屏**依赖 `WKPreferences.isElementFullscreenEnabled`；进入全屏后 WebKit 会接管
  窗口层级，外壳需在收到展示状态变化时隐藏自己的 chrome。
- 网页视频硬解由系统 WebKit/VideoToolbox 决定；M08 不设置解码参数，1080p CPU 指标需在
  正式接线后的真机验收中测量。
- **网站数据持久化**：Cookie/localStorage/IndexedDB/Service Worker 保留在
  `~/Library/WebKit/<应用身份>/WebsiteData/`（打包版 `com.mactheater.cinema`、裸二进制安装版 `MacTheater`），
  重启后登录态不丢；HTTP 缓存自动维护不会动这些数据。
- **HTTP 缓存维护**（1005.7 调整）：预期中断只清当前站点，异常终止才让下次启动整体清 NetworkCache；
  不按内容判断坏条目。清理失败只记日志、不阻塞启动。独立复核（`1005.7版本/验证记录/子代理/雀魂缓存/`）
  表明 1004 的“gzip 元数据 + 明文 body”证据在 WebKit 里可能是正常缓存形态，1005 的缓存清理应视为
  防御性兜底而非已精确证明的根因；能稳定复现卡死的是“自洽但截断”的 body（人为伪造可复现）。
- **插件**只是接口预留：不动态加载外部代码/插件市场/任意 UI 注入；插件由宿主运行时注册。
- 最近访问只按 URL 去重，不区分标题；`about:blank`/内建页不记录。
