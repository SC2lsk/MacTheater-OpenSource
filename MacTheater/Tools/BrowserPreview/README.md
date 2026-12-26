# 浏览器试用与手柄记录

从 `MacTheater` 目录执行：

```sh
bash Tools/BrowserPreview/run.sh .build/browser-integration/out/Products/Debug
```

参数应指向用当前源码编译的 SwiftPM Debug 产物目录。试用工具不启动正式影院 UI、不连接 NAS，也不写正式配置。每次启动建立独立的 `.build/browser-window.*` 目录，关闭窗口即结束记录。

`input.tsv` 的列是相对时间（毫秒）、输入、预期动作、实际结果、处理耗时。A 按下/释放、点击分发、LT/RT、摇杆进入/离开死区和页面加载状态均可对照。`click-dispatched` 表示浏览器已向页面派发点击，不等于视频已加载或播放；请同时看后续加载事件。摇杆事件只记录开始与回中，不逐样本写盘。记录不含 URL、标题、点击坐标或输入文字；浏览器自身的最近访问另存在同一隔离目录，不属于按键记录。

建议先进入 B 站首页或搜索结果，用左摇杆慢推、斜推、快速反向后松手，再对准视频封面短按 A。记录若显示 `click-dispatched`，但页面无变化或显示错误，请告诉我对应的卡片类型和当时的可见提示。
