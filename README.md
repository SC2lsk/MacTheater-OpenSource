# MacTheater

MacTheater 是一个运行在 macOS 上的原生家庭影院终端，面向 Apple 芯片 Mac。它把本地/NAS 媒体、内置浏览器、手柄与手机遥控、BT 下载、本地语音和 AI 助手整合到一个大屏界面中。

当前发布版本：**1.5.1**（arm64，macOS 14+）。

> 本项目是基于 Xbox 手柄设计和开发的，为保证最好的体验，建议使用 Xbox 手柄，并将长按西瓜键改为唤醒 MacTheater。

## 功能

- 本地媒体与 NAS 媒体地图、本地优先播放、媒体摘要与断点重试。
- 内置浏览器、B 站全屏与键盘路径、网站固定项。
- 手柄、键盘和手机遥控；手机支持扫码配对、触控板与全屏投射。
- 本地 T9 拼音屏幕键盘。
- BT 种子/磁力下载、暂停续传和做种。
- 本机 Whisper 语音转写；AI 助手支持 29 个工具，可逐项停用。
- AI 手柄按键模拟、主屏链接卡片固定。
- 首次启动管理页、权限自检、可选常驻后台。

## 快速开始

普通用户请从 GitHub Releases 下载：

```text
MacTheater-1.5.1-arm64.dmg
```

然后按照[安装与首次使用图解](docs/user-guide/59-1.5.1-新机安装与首次使用说明.md)操作。

> 当前包采用 ad-hoc 签名，未使用 Developer ID，也未经过 Apple 公证。macOS 首次打开可能提示「仍要打开」。只放行你确认来源可信的文件。

## 从源码构建

需要 macOS 14+、Apple Silicon、Swift 6 工具链和 Homebrew。完整步骤见[构建说明](docs/BUILD.md)。

简要流程：

```bash
brew install mpv samba
bash scripts/download-speech-model.sh
cd MacTheater
swift build -c release
swift test
bash Scripts/package-v1.sh
```

默认基础包输出到 `build/base/`，自包含安装包输出到 `build/standalone/`。

## 仓库结构

```text
MacTheater/             Swift 源码、测试、资源与构建脚本
build/                  本地构建产物（不提交 Git）
docs/                   用户、开发、架构与安全文档
scripts/                模型下载、whisper 重建、发布校验与源码打包
licenses/               项目及第三方许可证
release/                源码压缩包（不提交 Git）
```

## 文档

- [安装与首次使用](docs/user-guide/59-1.5.1-新机安装与首次使用说明.md)
- [小白版：数据、密码和退出说明](docs/小白版-数据、密码和退出说明.md)
- [构建说明](docs/BUILD.md)
- [架构总览](docs/ARCHITECTURE.md)
- [安全说明](docs/SECURITY.md)
- [模块开发指南](docs/03-模块开发指南.md)
- [贡献指南](CONTRIBUTING.md)
- [1.5.1 变更说明](docs/release-notes/1.5.1.md)

## 安全与权限

MacTheater 会请求屏幕录制、设备控制、本地网络、麦克风、网络卷和用户授权目录等权限。AI 助手默认提供本机工具，可能执行命令、读写工作区、模拟鼠标键盘或截屏；不使用的工具应在管理页停用。

更多边界见[安全说明](docs/SECURITY.md)。

## 许可证

项目源码采用 **GPL-3.0-or-later**，见 [LICENSE](LICENSE)。

第三方组件与模型保留各自许可证，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 和 [licenses/](licenses/)。

本项目不包含任何受版权保护的电影、音乐、图片或其他媒体内容。
