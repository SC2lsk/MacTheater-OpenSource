# 构建说明

## 1. 环境要求

- Apple 芯片 Mac（arm64）
- macOS 14 或更高版本
- Swift 6 / Xcode Command Line Tools
- Python 3（标准库即可）
- Homebrew
- `mpv`、`samba`
- 可选：`cmake`（仅重新构建 `whisper-cli` 时需要）

当前验证工具链：Swift 6.4.2，macOS 27.0，arm64。

## 2. 安装依赖

```bash
brew install mpv samba
```

`mpv` 会带入 FFmpeg 等动态库；`samba` 用于编译 `mt-samba-catalog`。

## 3. 下载语音模型

语音模型约 574 MB，不纳入 Git。构建前运行：

```bash
bash scripts/download-speech-model.sh
```

脚本会下载并校验：

```text
SHA-256 394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2
```

## 4. 编译与测试

```bash
cd MacTheater
swift build -c release
swift test
```

只构建单个模块：

```bash
swift build --target M08Browser
swift build --target M11AI
swift build --target M13Shell
```

模块扩展示例只需 Python 3 标准库：

```bash
python3 docs/examples/build.py
bash docs/examples/smoke.sh
```

## 5. 生成基础 `.app`

```bash
cd MacTheater
bash Scripts/package-v1.sh
```

默认输出：

```text
build/base/MacTheater 1.5.1.app
build/base/SHA256SUMS
```

脚本拒绝覆盖同名应用；重新构建前请使用新的输出目录或备份旧目录。

## 6. 生成自包含安装包

基础 `.app` 依赖 Homebrew 动态库。自包含脚本会收集非系统依赖、改写 `@loader_path`、重新 ad-hoc 签名并生成 DMG：

```bash
python3 MacTheater/Scripts/standalone_package.py build
```

默认输出：

```text
build/standalone/MacTheater 1.5.1.app
build/standalone/MacTheater-1.5.1-arm64.dmg
build/standalone/SHA256SUMS
```

## 7. 校验

```bash
bash scripts/verify-release.sh
python3 scripts/scan-sensitive.py
```

或执行完整只读审计：

```bash
python3 MacTheater/Scripts/standalone_verify.py
```

校验包括 SHA-256、codesign、bundle ID、版本、arm64 架构、依赖闭包和 DMG。

## 8. 重新构建 `whisper-cli`

仓库中的 `whisper-cli` 已用路径前缀映射重新构建，避免嵌入个人目录。需要重建时运行：

```bash
bash scripts/build-whisper-cli.sh
```

脚本固定 whisper.cpp commit `c331e9ca30b539cb5104150cabd654b6d6cd011c`，关闭 Metal/CoreML，并检查二进制中不含用户主目录路径。

## 9. 生成源码压缩包

```bash
bash scripts/make-source-zip.sh
```

输出：

```text
release/MacTheater-1.5.1-source.zip
```

源码包不包含 `build/`、`.build/` 和语音模型。

## 10. 签名说明

当前脚本只做 ad-hoc 签名。ad-hoc 签名只能证明包内完整性，不能证明开发者身份，也不等于 Apple 公证。正式分发应使用 Developer ID 签名并完成 notarization。
