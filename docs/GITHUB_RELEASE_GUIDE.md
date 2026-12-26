# GitHub 发布操作指导书

本指南假设仓库目录名为 `MacTheater-OpenSource`，发布版本为 `v1.5.1`。把 `<your-account>` 和 `<repo-url>` 替换成实际值。

## 1. 发布前检查

- [ ] `MacTheater/Resources/AppIcon/Info.plist` 中版本为 `1.5.1`，显示名为 `MacTheater 1.5.1`。
- [ ] `CFBundleIdentifier` 为 `com.mactheater.cinema`。
- [ ] README、变更说明、tag 和 Release 标题版本一致。
- [ ] 已运行 `swift build -c release` 和 `swift test`。
- [ ] 已运行 `bash scripts/verify-release.sh`。
- [ ] 已运行 `python3 scripts/scan-sensitive.py`。
- [ ] 已扫描源码、文档和二进制，确认无用户主目录、真实 NAS、API Key、证书私钥、设备 UUID、用户媒体路径。
- [ ] 用户指南图片已逐张视觉复核。
- [ ] `LICENSE`、`THIRD_PARTY_NOTICES.md` 和 `licenses/` 已包含。
- [ ] 语音模型未纳入 Git。

## 2. 初始化仓库

```bash
cd /path/to/MacTheater-OpenSource

git init
git add .
git status
git commit -m "Initial open source release: MacTheater 1.5.1"
git branch -M main
git remote add origin <repo-url>
git push -u origin main
```

`.gitignore` 已排除 `build/`、`release/`、`.build/` 和语音模型。提交前务必检查 `git status`，不要把本地构建产物或用户数据加入暂存区。

## 3. 创建标签

```bash
git tag -a v1.5.1 -m "MacTheater 1.5.1"
git push origin v1.5.1
```

## 4. 生成发布附件

```bash
bash scripts/make-source-zip.sh
bash scripts/verify-release.sh
```

需要上传到 GitHub Release 的文件：

```text
build/standalone/MacTheater-1.5.1-arm64.dmg
build/standalone/SHA256SUMS
release/MacTheater-1.5.1-source.zip
release/SHA256SUMS
docs/user-guide/59-1.5.1-新机安装与首次使用说明.html
```

不要上传：

- API Key、NAS 密码、配对令牌、证书私钥。
- `~/Library/Application Support/MacTheater/` 用户数据。
- 媒体地图、浏览记录、AI 对话、审计数据库。
- 内部验证记录、后台 plist、本机日志。
- 语音模型原始文件（由用户按需下载）。

## 5. 创建 GitHub Release

网页方式：

1. 打开仓库页面 → **Releases** → **Draft a new release**。
2. 选择标签 `v1.5.1`。
3. 标题填写 `MacTheater 1.5.1`。
4. 正文粘贴 `docs/release-notes/1.5.1.md` 的内容。
5. 上传上一步的附件。
6. 明确说明：ad-hoc 签名、未公证、仅 arm64/macOS 14+。
7. 点击 **Publish release**。

GitHub CLI 方式（安装并登录 `gh` 后）：

```bash
gh release create v1.5.1 \
  'build/standalone/MacTheater-1.5.1-arm64.dmg' \
  'build/standalone/SHA256SUMS' \
  'release/MacTheater-1.5.1-source.zip' \
  'release/SHA256SUMS' \
  'docs/user-guide/59-1.5.1-新机安装与首次使用说明.html' \
  --title 'MacTheater 1.5.1' \
  --notes-file docs/release-notes/1.5.1.md
```

## 6. 发布后复核

- [ ] Release 页面可下载全部附件。
- [ ] 下载 DMG 后重新运行 `shasum -a 256 -c SHA256SUMS`。
- [ ] 源码压缩包可解压并按 `docs/BUILD.md` 构建。
- [ ] README 相对链接全部有效。
- [ ] Issue 模板已提醒不要提交密钥和用户数据。

## 7. GPL 分发提醒

项目采用 GPL-3.0-or-later。发布二进制时，应同时提供对应源码、构建脚本和第三方许可证。GitHub Release 的源码压缩包和仓库源码应保持与发布二进制一致。

## 8. 回退与数据保留

发布新版本前保留上一版 DMG 和源码包。MacTheater 的日常升级不会自动删除用户配置、授权、AI 设置或媒体地图；需要彻底重置时单独备份并删除应用数据目录。
