# macOS Desktop 0.5.0-rc.32.2

2026-12-31 18:57 的本机更新同时切换了 Desktop 和 Agent。随后 Agent 和独立 GUI 分批更新到了 rc.34。此目录的 installed-components.json 记录 2027-01-01 当前代次六份 MANIFEST.json 中的版本和源码提交，逐份核过清单摘要。在线 Desktop 的 +online.1 标记仅用于组件包，应用本身的版本为 0.5.0-rc.32.2。Agent 内嵌 GUI 与后来安装的独立 GUI 分别保留源码标识。

根 release-lock.json 供原生安装包构建使用。原生 Agent 使用产品版本，源码取已包含在线更新的主线。独立 GUI 使用 GUI 版本。源码中的 Updater 为 1.1.9，本机在线版本为 1.1.8。历史 rc.25 构建输入见 ../darwin-rc25/release-lock.json。

在 Desktop 仓库运行以下检查，核对开发工作区保留的提交及其后续改动。

```sh
python3 -B scripts/verify-platform-pins.py --workspace .. --development
```

开发源码检查只验证 Git 历史。发布仍须验证实际驱动能力和组件升级路径。现有 GNB 公测锁早于好友局域网和来源绑定出口实现，不能用它交付这些功能。原生 Agent 的版本号低于已在线安装的 rc.34，不能用这份安装包覆盖该在线代次。后续发版需使用递增版本并核验匹配的驱动和 UTC 产物。
