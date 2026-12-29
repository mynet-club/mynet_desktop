# MyNet 0.5.0-rc.23 Beta 测试基线

2026-12-29 冻结。完整提交和桌面 UTC 二进制摘要见 [release-lock.json](../release-lock.json)。本轮仅测试。Android 和 iOS 均归入 MyNet。锁中保留已发布的应用标签及对应提交，打包脚本后续变更不追溯到旧包。

| 产品 | 系统与架构 | Agent | GNB 1.7.0-beta 源码 | UTC 1.3.0 |
| --- | --- | --- | --- | --- |
| Desktop | macOS arm64、amd64 | 0.5.0-rc.23 | 0023ba6 | rc.17.1 |
| Desktop | Windows amd64 | 0.5.0-rc.23 | 0023ba6 | rc.17 |
| Lite | macOS arm64、amd64 | 0.5.0-rc.23 | 0023ba6 | rc.17.1 |
| Lite | Windows amd64、Linux amd64、arm64 | 0.5.0-rc.23 | 0023ba6 | rc.17 |
| CLI | Linux amd64、arm64 | 0.5.0-rc.23 | 0023ba6 | rc.17 |
| LuCI 2.2.3-r261229012 | OpenWrt 23.05、24.10、25.12，各 amd64、arm64 | 0.5.1-rc.23 | c3a7cc7 | rc.17 |

Updater 使用 Agent main 的 1.1.5。已有可兼容的 1.1.6 在原地升级时保留。UTC 均来自 a9d1be4。Windows 托管 UTC 和 UTC V2 不在范围内。Xfer 小包构建沿用 main 历史提交 3c47b25，排除后续照片备份改动。

## MyNet 移动应用

| 平台 | 应用版本 | 构建号 | 应用提交 | 内置 GNB | 协议 |
| --- | --- | --- | --- | --- | --- |
| [Android arm64](https://github.com/mynet-club/mynet_android/releases/tag/v1.7.0-beta) | 1.7.0-beta | 10774 | 6b67a4c | Dev 1.7.0 | 1.7.0 |
| [iOS arm64](https://github.com/mynet-club/mynet_ios/releases/tag/v1.7.0-beta) | 1.7.0 | 26 | c42242c | Dev 1.7.0 | 1.7.0 |

两端发布标签均为 v1.7.0-beta，应用标识均为 club.mynet.gnb。原 APK、IPA 的 SHA-256 均匹配 GitHub 发布附件，见发行锁。Android 用 aapt 和 apksigner 核验，iOS 用 codesign 校验主应用和 PacketTunnel，二者版本及构建号一致。iOS 使用开发签名，限描述文件登记设备。两端 gnb.revision 均为 feb157b，libgnb.so 和 PacketTunnel 的版本字符串与该提交一致。历史登记仅引用原发布页，不改变下载渠道和更新推荐。

## 复核入口

- 在干净的同级工作区按锁准备源代码。Desktop 的 GNB 工具检出 d6bac5c，委派给 OpenWrt 时用 MYNET_OPENWRT_GNB_ROOT 指向独立的 98ec5d7 检出。单独运行 OpenWrt 脚本时使用 MYNET_GNB_ROOT。两套工具分别核对各自源码提交。
- 执行 `python3 -B scripts/test_frozen_inputs.py`、`sh scripts/test-release-manifest.sh`、`python3 -B scripts/test-package-release-v2.py`。最后一项使用本地 HTTP 测试服务。
- 两个矩阵脚本均支持 `--plan`。macOS 更新时保留 rc.17.1。Windows 使用 rc.17。编译机上的独立产物集位于 `/opt/mynet-club/artifacts/utcd/a9d1be42385159b4ca3988a07576b555e690a81b/desktop-rc23`。
- 本轮用临时测试签名封装四类实际二进制，旧环境用公开 Beta 版本号和模拟文件构造。验证隔离目录中的新装、原地升级、版本选择和事务提交。服务管理使用测试替身。完整系统安装器、生产签名、系统服务切换及设备重启仍需独立验收。
- 知识库 v20261229.2 以 CTL main 文件校验。正式构建依赖的两个下载入口在测试时均返回 404。
