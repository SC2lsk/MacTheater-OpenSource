# 贡献指南

1. 先阅读 [架构总览](docs/ARCHITECTURE.md) 和 [安全说明](docs/SECURITY.md)。
2. 在 issue 中说明问题、复现步骤、macOS 版本和 MacTheater 版本。
3. 不要提交 API Key、NAS 凭据、配对令牌、用户媒体路径、完整应用数据目录或未脱敏截图。
4. 修改源码后运行相关 target 的构建与测试；涉及打包时运行 `bash scripts/verify-release.sh`。
5. 涉及新模块、依赖、权限或公开 API 的改动，请先提交设计说明。
6. 提交信息使用清晰的动作 + 对象，例如 `Fix NAS map retry`。

模块扩展开发见 [模块开发指南](docs/03-模块开发指南.md)。
