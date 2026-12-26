# 本地文件与 BT 下载

## 本地文件

本地文件不会自动扫描全盘。只有用户明确授权的目录才会进入浏览和媒体地图。

- 授权记录位于 `~/Library/Application Support/MacTheater/LocalFileAccess/`。
- 授权时和访问时都会规范化路径，拒绝通过符号链接、大小写别名或悬空链接逃逸到授权外。
- 多条授权按最长路径优先；子目录只读时，父目录的写授权不会覆盖它。
- 应用级授权不替代 macOS TCC；桌面、文稿、下载和外置磁盘仍可能触发系统询问。
- 撤销授权后，文件浏览、播放和地图扫描应立即拒绝。

## BT 下载

- 支持 `.torrent`、hex/base32 磁力链接、HTTP(S) tracker、TCP peer、下载、做种、暂停、续传和状态持久化。
- 无 tracker 的磁力链接会明确报错。
- 当前未实现 DHT、UDP tracker、WebSeed、MSE/PE、uTP 和全局限速。
- 默认暂存目录为 `Application Support/MacTheater/Downloads`；更改目录前需要授予该目录读写权限。
- 删除任务默认保留文件；只有显式选择才会删除任务与文件。

## 安全取舍

为支持普通 HTTP tracker 和网页，`Info.plist` 开启了 `NSAllowsArbitraryLoads`。这会放宽应用内明文 HTTP 限制，是本地影院的取舍，不应视为通用安全默认值。
