# MyNet 1.0 Beta 在线壳补包

首批原生发行以 86f7498 的原生锁、签名包与清单为准，不重签或覆盖。桌面索引 18、托盘索引 10 的首发包只有身份信息。旧的三个 +online.1 候选不能升级，也缺少 Lite 托盘。不要复用该 stage 或按旧提示词重跑首批。

## 准备升级包

- 仅壳组件使用 1.0.0-beta.1.1。产品、Agent、移动端和原生安装包仍是 MyNet 1.0 Beta · 32c8cca8。修订后的发行工具提交和在线锁哈希另记，不能改写原生发行清单。
- 本机从 mynet_desktop 运行 `python3 -B scripts/prepare-online-shell.py "$NEW_DIR"`，输出目录须不存在。该目录由锁定的 Desktop 源码导出，并在编译前同步 Tauri、Cargo 和 Cargo.lock 版本。运行 `sh scripts/verify-release-versions.sh --repo-root "$NEW_DIR" --version v1.0.0-beta.1.1`。将导出的 app 和 assets 用于独立构建。Windows 仅在 100.20 的隔离目录构建，禁止远端编辑。
- 从锁定 Agent 编译 mynet_tray，用 Go 链接参数 `-X main.version=1.0.0-beta.1.1` 保留原构建短号。两种壳均先核对 --version 和 macOS Info.plist，再签完整 .app。用 mynet-pack 的 -online-shell 和 -shell-source 传入实际程序，保留 macOS 文件传输面板。逐一核对 darwin amd64、darwin arm64、windows amd64 共六包。禁止只改候选版本或用身份包替代程序。
- 两个索引分别读取最新签名基线作为 previous_indexes，核对未被并发更改。若仍为 18 和 10，新序列分别为 19 和 11。使用独立 build_id、空 stage 和本目录的 release-lock.json。仅包含这两个产品，不带 bundle、安装器和其他组件。用 scripts/package-release-v2.py 的 build 与 verify-stage 检查后，在隔离源验证旧版、首发版都能更新到补丁，重启后再次检查无重复更新。Desktop 与 Lite 各只更新自己托管的壳。
- 发布需另行执行。使用 scripts/publish-v2-10020.sh 的 online-beta1 参数。仅回读不代表用户设备升级通过。

## 其他渠道

Android 在 CTL 使用 POST /api/v2/releases，权限 release:upload，multipart 字段 product=mynet、platform=android、arch=arm64、version=v1.0.0-beta.1、channel=beta、is_stable=0、file 为已验签的 10809 原始 APK。先用 GET /api/v2/releases?product=mynet 排查已占用记录，排除 history_only。禁止用仅稳定版的 latest 判定 Beta 是否存在。回读 /d/mynet/mynet_android_arm64_v1.0.0-beta.1.apk，比较散列、证书、包名、versionCode。该路径提供整包下载，不代表应用内自动升级。

iOS Ad Hoc 需要 Apple Distribution 和同时覆盖正式应用、隧道扩展、设备与相应权限的分发描述文件。不可公开上传私测 IPA。macOS 已发未签外壳的 pkg 不能原址替换。补签后须使用更高原生版本、新文件名和新签名索引，并核验 Developer ID Installer 签名与公证。
