# 稳定的 NAS 凭据身份：发布方案（未部署）

**选择：不增加常驻 helper，不部署 root 服务。** 正式路径是让每版 M05（同一个 MacTheater 可执行文件的私有角色）以同一受信 Team、固定 identifier 与明确的 Developer ID Application designated requirement（DR）签发。系统文件型登录钥匙串继续使用 `SecTrustedApplicationCreateFromPath(nil)` 对该程序创建专属 ACL；数据库、凭据命名和原 `.login` 协议不变。版本间 SHA/CDHash 应变化，但受信 DR 必须仍相同，并通过真实跨版本探针。不把名称相同、路径固定、同用户或同一份二进制的多进程验证当作跨发行授权。

**当前限制。** 本机本轮只读 `security find-identity -v -p codesigning` 返回 0 个可用签发身份。不会用 ad-hoc 签名冒充发行签名，不自动申请证书、安装证书、要求 sudo 或变更现有部署。现有 ad-hoc 条目的 ACL 仍属于当时的应用副本。**本轮优先在同一账号/同一引用上由 macOS 向持有人请求精确授权/迁移，沿用 M05 私有授权流程；不要重新索要 NAS 密码**。不自动枚举或删除旧凭据。若系统拒绝，保留旧项和既有授权状态，明确告知用户，不写明文兜底。

## 为什么不让旧安装品当通用 helper

旧版私有 M05 接口允许符合来源验证的同产品父进程，不能当作任意新版的解密工具；程序不导出明文秘密给 UI。用户可写路径/plist/manifest 或在参数传一个“当前发布指纹”都不是发行者授权。放宽旧版入口会变成同用户密码读取代理。固定 helper 若要采纳也必须有独立可信的签发/发布与运行时来源验证链；没有公钥信任锚时不使用这条捷径。

## 未来有正式签发身份后（由发布人员明确执行）

工作区根目录下，先用项目的既有 **release** 构建命令生成与已验收源对应的 `MacTheater`，再显式指定自己的 10 位 Team ID、`security find-identity` 中的 40 位证书指纹，和下述输入/输出路径。`stage` 只在一个不存在的目录中复制并签发候选，不修改源产物、不更新登录项。需要可用的 Developer ID Application 证书与时间戳服务。标识固定为 `org.mactheater.cinema`；不拷贝调试 entitlements。

```bash
PY=MacTheater/Tools/NASKeychainHelper/release.py
python3 "$PY" --team "$TEAM_ID" stage --identity "$CERT_SHA1" "$BUILT_RELEASE" "$NEW_STAGE_DIR"
python3 "$PY" --team "$TEAM_ID" verify "$NEW_STAGE_DIR/MacTheater"
# 第二版之后，必须是两个实际不同的受信产物：
python3 "$PY" --team "$TEAM_ID" compare "$PREVIOUS_SIGNED" "$NEW_STAGE_DIR/MacTheater"
```

默认测试只编译两份不同的无关键合成程序、验证 ad-hoc 不能冒充受信 Team，不触碰钥匙串。可选的 `--signed-canary` 需要真实身份；它使用**独立于生产的 code identifier + 独立的 service + UUID**，由 A 创建只允许自身签名读取的一个一次性合成条目，在不同文件/不同代码的 B 中无提示读取、验证并删除；不读、写、列举任何用户 NAS 条目，也不会把合成值打印到日志。

```bash
PYTHONDONTWRITEBYTECODE=1 python3 MacTheater/Tests/T13PersistentNASIdentity/check.py
PYTHONDONTWRITEBYTECODE=1 python3 MacTheater/Tests/T13PersistentNASIdentity/check.py --signed-canary --team "$TEAM_ID" --identity "$CERT_SHA1"
```

**发布门**：`compare` 验证两版签名满足固定受信策略及彼此 DR，不能替代真实 ACL 读测；canary 也不能代签实际影院。以新签发的实际产物通过 `--role probe --runtime`、影院现有动态库加载/XPC 或私有管道、共享门禁和已批准的单片回归，再在获准登录会话用 `--role probe --nas-login-vault` 验精确临时条目、不涉及用户数据。需独立测已有 ad-hoc 条目的一次迁移和后续两版同 DR 无提示复用。升级证据/签名任一不符，**停止发布，保持旧产物和旧凭据**。当前 Homebrew libmpv 及依赖可能不满足 hardened runtime 的库验证；不能为了让测试过而开启禁用库验证、签发调试 entitlement、放宽钥匙串 ACL。须按项目另行批准的依赖签发/分发路径验证后再用既有 `hdmi-lid-agent.py enable` 明确部署。无需也不应让安装器随每版要求 sudo。
