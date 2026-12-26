# M07 播放器 · T12

## 职责

使用 libmpv 打开本地普通文件或经 M05 单次解析的只读 NAS 文件。Swift actor 管理句柄、命令与事件；C 唤醒只向 Dispatch 发信号。只将本机文件路径交给 mpv，不缓存或持久化 NAS 本机路径。首播仍使用 `gpu-next`、VideoToolbox 和当前默认音频设备，不设 `audio-device`。

## 公开 API

[PlayerService](PlayerService.swift) 实现 T09 的播放协议；`open` 提交加载，实际状态与解码错误由 `updates()` 推送。`receiveNasEvent` 供宿主转发 M05 事件；断开停止，重连不自动重播。`pauseAndCapture` / `stopAndCapture` 返回原子绑定旧会话 ID 与实际位置的快照。通过 [PlaybackLibraryClient](PlaybackLibraryClient.swift) resolve、读回并按 ID 保存；98% 归零由 M06 处理。

## 依赖

CoreKit 本地客户端、ContractKit、T09 M13Shell 协议、AppKit 和 [CMpv 模块](../../Vendor/CMpv/module.modulemap)。NAS 和媒体库只经回环 HTTP；不访问凭据、不安装依赖、不写系统设置。

## 运行

正式 `--role ui --play-file` 入口保持原有行为；当前维护入口见[架构总览](../../../docs/ARCHITECTURE.md)。

## 已知限制

本片不把 M05 SSE 接入正式 T13 页面，不验真 NAS。按设备音量、TrueHD 降级、HDR/字幕质量、资源和长播另验。宿主需顺序消费 M05 事件并在 SSE 断流后重新确认连接；顺序等待媒体位置写入。当前 Homebrew dylib 的部署版本警告不代表旧系统兼容，项目最低版本未提高。
