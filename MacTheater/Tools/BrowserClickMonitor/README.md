# MacTheater 点击截图监控

不改变 MacTheater、启动项、手柄设置或 NAS。该工具读取 `~/Library/Logs/MacTheater/` 中的 `browser.click`，仅在 MacTheater 影院窗口处于前台时打开 ScreenCaptureKit 单窗口流。平时至多保留约 2.25 秒内存帧；无连续视频、无麦克风、无系统音频、无全桌面截取。

## 使用

在 MacTheater 仓库目录执行（先编译一次）：

```bash
mkdir -p .build/BrowserClickMonitor
swiftc -O -parse-as-library -module-cache-path "$PWD/.build/BrowserClickMonitor/ModuleCache" \
  Tools/BrowserClickMonitor/main.swift -o .build/BrowserClickMonitor/BrowserClickMonitor
umask 077
.build/BrowserClickMonitor/BrowserClickMonitor "$PWD/../验证记录/浏览器点击监控"
```

如果 macOS 要求权限，请在该 Terminal 窗口可见时完成，必要时关闭并重开监控。进入影院的内置浏览器按平时方式操作。退出用 Terminal 中的 `Ctrl-C`；这不是登录启动项，关闭监控不会关闭影院。

## 报告格式与限制

每组包含目标 `−100 / 0 / +20 / +40 / +1000 ms` 最接近的 JPEG 和 `timing.json`，写入实际时间、与目标偏差、读日志延迟、帧间隔、缩放、应用版本、PID、窗口几何及附近允许列出的日志事件。超过 150 毫秒无可用帧则明确缺帧；同一显示帧可能对应两个相邻时间点。最多保留最近 120 组由本工具生成的截图，目录与文件仅当前用户可读写。截图可能含你打开的内容，留在本机，不会自动发送。

`0 ms` 指 `browser.click` 日志时间，不是实体 A 的硬件触发时间。当前生产日志没有发送的坐标、实际 DOM 目标、触发失败前的 A，或者鼠标进入原生输入框但没有写 `browser.click` 的事件。监控不会从页面提取表单内容或账号数据，也不将缺失的遥测写成推测值。若需要定位丢键或偏移的根因，下一步优先批准一个专用诊断构建：在手柄事件进入路由、绘制白环、派发尝试、DOM 命中这四处用同一序号和单调时间戳关联记录，默认不记录 URL、DOM 文本或输入内容。
