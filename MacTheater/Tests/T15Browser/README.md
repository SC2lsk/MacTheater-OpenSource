# 浏览器网站快捷入口测试

本测试不修改冻结的包清单。在 `MacTheater` 目录运行隔离脚本（不同任务各自创建 `.build/t15-m08.*`），再把本目录用例加入脚本生成的隔离测试目标：

```bash
bash Tests/ContractTests/M08IsolatedCheck.sh
# 将 WORK 设为上一条命令输出中的 ARTIFACTS 值。
cp Tests/T15Browser/WebsiteShortcutsCheck.swift "$WORK/Tests/M08Checks/"
MT_CONFIG_FILE="$WORK/probe-config/config.json" swift test --disable-sandbox \
  --package-path "$WORK" --disable-xctest --no-parallel --filter cinema
```

覆盖左边缘不再展开 Dock（1003 已删除）且确认键直达网页、面板键位、收藏/固定分离与持久化、初始 URL 无多余后退历史、快捷菜单后退在无历史时不动作，以及关闭单页时替换网页视图。无需打开应用窗口。
