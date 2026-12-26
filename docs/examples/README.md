# 示例：仅为 example.org 放大字号

1. 阅读 [manifest.json](bigfont/manifest.json) 和 [site.css](bigfont/styles/site.css)。不提供 JS 或宿主操作。
2. 在本目录执行 `python3 build.py`，或直接使用已构建的 [example.bigfont-1.0.0.mtmod](example.bigfont-1.0.0.mtmod)。示例包 SHA-256：`e91a0114e3e2db5d7b1253bf417241a3c038c4b629dee15622e242fd2b56486b`。
3. 隔离自检：`bash smoke.sh`。脚本在临时目录构建并运行 M14 源码；不安装 App，不打开正式模块库、不要求管理员密码。可用 `MT_TEST_TMPDIR` 指定已有可写的专用临时父目录。
4. **仅当用户决定在自己运行的应用中安装时**：模块管理 → 授权包含示例包的本地目录 → 刷新 → 选择包 → 核对站点、能力 `siteStyles` 和完整摘要 → 安装。默认禁用；显式启用后浏览 `https://example.org/`。禁用停止贡献；卸载撤销信任，保留数据。不要把别人的包或同名文件当成本例。
5. 下一版：修改 manifest 的版本为 `1.1.0`、修改样式、重新打包并核对新摘要。安装更新并单独确认权限；回滚切换到已验证的历史版本，保持禁用直至重新启用。

`fixtures.py` 创建安全拒绝测试样本，所有样本仅位于自检临时目录中；隔离 smoke 只验证 M14，不代表实际影院截图或 NAS 联调结果。
