# 构建产物说明

本目录保留 1.5.1 的两种构建结果：

- `base/`：依赖 Homebrew 动态库的基础 `.app`，用于开发调试和重新生成独立包。
- `standalone/`：把非系统动态库打包进 `.app` 的自包含版本，以及可分发 DMG。

这些文件不提交到 Git。GitHub Release 附件使用：

- `standalone/MacTheater-1.5.1-arm64.dmg`
- `standalone/SHA256SUMS`
- `../release/MacTheater-1.5.1-source.zip`

当前包为 ad-hoc 签名，未经过 Apple 公证。
