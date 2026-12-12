# MyNet 全组件静默安全升级与正式发行规划（2026-12-12）

> **定位**：统一规划 `mynetd / mynet / gnb / utcd / mynet_tray (Lite) / mynet-desktop (Desktop)` 全链路**自动检测、静默安全升级、失败自动回滚**机制，以及**版本号体系、产物签名公证、多平台发布流水线**。
>
> **铁律约束**：
> - **源码唯一 SSOT**：本机 macOS（`/Users/arthur/Devel/WorkSpaceAI/mynet-club`）是唯一源码编辑与 Git 提交权威。
> - **构建机只构建不编码**：`root@192.168.100.20`（`/opt/mynet-club`）仅用于接收 `rsync` 源码、执行编译、打包、签名与产物归档，**严禁在构建机改代码或提交 Git**。
> - **运维边界**：服务器侧 Nginx / DNS / 生产 `.env` / 证书采购与部署动作以「运维清单」形式列出，由用户执行确认。

---

## 一、现状盘点与核心缺口

基于对 `mynet_agent`、`mynet_desktop`、`mynet_openwrt`、`mynet_ctl` 及 `192.168.100.20` 工具链的现状核查：

| 维度 | 已有基础 | 核心缺口（本次重点补齐） |
|---|---|---|
| **升级客户端** | `mynet_agent/mynet/upgrade/` 已有手动 `mynet update` 与 `mynet driver upgrade`，支持 `ctl.mynet.club/d/apps.json` 两步拉取、SHA-256 校验、`.bak` 备份、原子 rename、`mynet version` 探针 | 1. **无签名校验**（仅靠同源 HTTPS 的 SHA-256，源站或链路被篡改即失守）<br>2. **`mynetd` 无后台自动巡检与静默升级循环**<br>3. **`utcd` 被列在 `ignoredProducts`**，`mynet_tray` 与 `mynet-desktop` 未纳入升级链路<br>4. **无服务停启编排与 Windows 占用替换处理**<br>5. **无重启后健康看门狗（Watchdog）与启动失败自动回滚** |
| **桌面端更新** | Tauri v2（`mynet_desktop/app/`）尚未引入 `tauri-plugin-updater` | 缺桌面端自更新闭环，以及与底层 `mynetd/gnb/utcd` 的版本协同 |
| **版本号治理** | `release.sh` 默认回退 `v0.0.0-<sha>`，`tauri.conf.json` 硬编码 `0.1.0`，`upload-to-ctl.sh` 默认拦截 `v0.0.0-*` | 缺统一的 SemVer 发布列车、渠道分层（`dev` / `beta` / `stable`）、跨仓版本 BOM 锁定 |
| **签名与公证** | `192.168.100.20` 已装 `osxcross`、`xar`/`mkbom`、`/usr/local/bin/rcodesign`、`/opt/secrets/apple-signing`、`makensis`、`cargo-xwin` | 1. 缺 **MyNet 内部 Ed25519 签名体系**（供所有端静默升级离线验签）<br>2. macOS `.pkg` 当前仅做 ad-hoc 签名，未接入 `rcodesign` 正式签名与 Apple Notarization<br>3. Windows NSIS/EXE 尚未接入 Authenticode 签名<br>4. OpenWrt 缺 `usign`/APK 源签名 |

---

## 二、任务 1：全组件自动检测与安全静默升级架构

### 2.1 升级对象与责任边界（单一编排者原则）

为避免多组件各自升级产生竞态、版本错配或把 VPN 自己升断，全端统一由 **`mynetd` 作为升级调度器（Orchestrator）**，**`mynet upgrade-apply` 作为提权/原子落盘执行器（Executor）**：

| 组件 | 二进制清单 | 升级归属 | 说明 |
|---|---|---|---|
| **Agent 核心** | `mynet`、`mynetd`、`mynet_gateway` | `mynetd` 调度 → `mynet` 执行 | 配套同目录替换（`mynetd` 含内置 WebUI 的为 Lite/Desktop 版，瘦版为 Agent/OpenWrt） |
| **GNB 驱动** | `gnb`、`gnb_ctl`、`gnb_es`、`gnb_crypto` | `mynetd` 调度 → `mynet` 执行 | 强制四件套齐全才安装（`suiteComplete`），OpenWrt 下通过 `/etc/init.d/mynet restart` 由 `procd` 重启 |
| **UTC 客户端** | `utcd` | `mynetd` 调度 → `mynet` 执行 | 从 `ignoredProducts` 移出，新增 `ComponentUTC`；替换前利用既有 Fail-Open 机制切回直连，避免断网 |
| **Lite 托盘** | `mynet_tray` / `MyNet.app` | `mynetd` 调度 → `mynet` 执行 | 用户态进程，退出旧托盘 → 替换 → 由 LaunchAgent/登录项拉起 |
| **Desktop 壳** | `MyNet Desktop.app` / `mynet-desktop.exe` | **方案 A（推荐）**：Tauri `tauri-plugin-updater` 读同一签名清单静默下载，退出/重启时生效；**底层服务仍由 `mynetd` 独立静默升级** | 原因：macOS `/Applications/MyNet Desktop.app` 含完整 Bundle 签名结构，用 Tauri 原生 updater 验签替换最稳，不破坏 macOS 公证签名；底层 `mynetd/gnb/utcd` 拥有 root/SYSTEM 权限，静默升级无需弹窗要密码 |

> **关键解耦**：Desktop 壳（纯 Rust + 静态 `ui/index.html`）只是 `127.0.0.1:8096/gui/` 的宿主容器，**真正的界面随 `mynetd` 内嵌 `/gui/` 一起更新**。因此 90% 的日常功能更新只需 `mynetd` 静默自升级即可完成，Desktop 壳只需在 Tauri/托盘原生能力变更时低频更新。

### 2.2 安全纵深防线（TUF-Lite 模型，确保「绝不升坏、绝不中招」）

1. **离线 Ed25519 双重验签（防供应链投毒）**
   - 构建机 `192.168.100.20` 在发布阶段用离线私钥对每个发布的 `manifest.json` 签名，输出 `manifest.json.sig`（或内嵌 `signatures[]`）。
   - 客户端（`mynet` / `mynetd` / `MyNet Desktop`）编译时**硬编码至少 2 把 Ed25519 公钥**（主钥 + 轮换备用钥），支持无缝密钥轮换。
   - 验签顺序：**先验 manifest 签名 + 有效期（`expires_at`，防冻结攻击）+ 单调版本号/防降级检查（`min_version`）→ 再下载产物 → 验 SHA-256 + 文件大小 → 解包前验路径防穿越**。
2. **VPN 防自断保护（Pre-Stage First）**
   - **全部下载并验签完成后**，才进入停服替换阶段；下载阶段任何网络抖动直接中止，不影响当前运行的隧道。
   - **磁盘空间预检**：落盘前校验临时目录与安装目录可用空间 ≥ 产物解压体积 × 2.5（对 OpenWrt 路由器尤为关键，防止写满 overlay 变砖）。
   - **依赖顺序替换**：`utcd`（先触发 Fail-Open）→ `gnb` 四件套 → `mynet` → `mynetd`（最后重启自己）。
3. **跨平台安全替换机制**
   - **Linux / macOS / OpenWrt**：同分区写入 `.name.new` → `fsync` → 保留旧文件为 `.name.bak` → 原子 `rename` → 通知服务管理器重启（`systemd` / `launchd` / `procd`）。
   - **Windows 占用文件处理**：Windows 禁止覆盖运行中的 `.exe`，但**允许对运行中的 `.exe` 执行 `Rename`**。流程：`mynetd.exe` → 重命名为 `mynetd.exe.old` → 将新的 `.new` 重命名为 `mynetd.exe` → 由 Windows Service / helper 重启服务 → 新进程启动成功后清理 `*.old`。
4. **重启后健康看门狗（Pending-Commit + 自动回滚，最核心安全保障）**
   - 替换前写入状态文件 `$MYNET_HOME/state/upgrade_pending.json`：
     ```json
     {
       "component": "mynet_agent",
       "from_version": "v0.5.0",
       "to_version": "v0.5.1",
       "backup_dir": "/opt/mynet/state/rollback/mynet_agent-v0.5.0",
       "started_at": 1797060000,
       "deadline_sec": 90,
       "boot_attempts": 0
     }
     ```
   - **两阶段验证**：
     - **阶段 A（冷探针，替换瞬间）**：执行 `mynet version` / `gnb --version` / `utcd --version`，确认二进制可执行、架构匹配、无动态库缺失（特别是 OpenWrt musl/OpenSSL）。失败则当场回滚，根本不重启服务。
     - **阶段 B（热看门狗，重启后 90s 内）**：新 `mynetd` 启动后必须同时满足：① 进程稳定存活 ≥ 15s；② 本地 API `127.0.0.1:8096/api/v1/health` 正常；③ 若节点已配置云端网关，能维持控制面连接或正常启动数据面。全部通过后删除 `upgrade_pending.json` 并标记 `committed`。
   - **自动回滚触发**：若新版本在 90s 内崩溃重启超过 3 次，或超时未提交 `committed`，守护封装层（`mynet upgrade-guard` / 启动前检查）自动从 `backup_dir` 恢复旧版二进制、重启旧版，并将 `to_version` 写入 `$MYNET_HOME/state/upgrade_blocklist.json`，**彻底杜绝升级死循环**。
5. **灰度放量与紧急熔断（服务端控制）**
   - `manifest.json` 增加字段：`channel`（`dev`/`beta`/`stable`）、`rollout_percent`（0–100）、`min_compatible_version`、`paused`（true 时全网立刻停止静默升级）。
   - 客户端用 `hash(node_id + target_version) % 100 < rollout_percent` 做确定性灰度分桶，支持按 `10% → 50% → 100%` 放量；发现异常直接将 `paused: true` 即可秒级止血。
   - 客户端轮询策略：启动后随机延迟 3–10 分钟首次检查，之后每 **6 小时 + 随机抖动（±30m）** 检查一次；支持云端 WS 下发 `upgrade.check` 指令即时触发。

### 2.3 静默升级策略配置（`$MYNET_HOME/conf/upgrade.json`）

```json
{
  "enabled": true,
  "channel": "stable",
  "mode": "silent",
  "check_interval_hours": 6,
  "maintenance_window": "02:00-05:00",
  "allow_immediate_when_idle": true,
  "pinned_version": ""
}
```
- 普通客户端默认 `mode: "silent"` + `allow_immediate_when_idle: true`（无大流量传输时静默升级）。
- 路由器 / 网关节点（OpenWrt / Linux Server）可配置 `maintenance_window`（凌晨低峰期自动升级），或在 WebUI/LuCI 中一键切换「自动静默 / 仅提醒 / 锁定版本」。

---

## 三、任务 2：版本规范、签名体系与正式发行流水线

### 3.1 是否需要在本机安装 Xcode？（明确结论）

**结论：当前阶段（桌面端 / Agent / GNB / UTC / Android 正式发行）不需要安装完整 Xcode。**

理由如下：
1. **签名与公证已在 `192.168.100.20` 具备 Linux 原生方案**：构建机已安装 `/usr/local/bin/rcodesign` 且已有 `/opt/secrets/apple-signing`。`rcodesign` 可在 Linux 上直接完成 **macOS 二进制与 `.app` 签名（含 Hardened Runtime + 时间戳）**、**`.pkg` Installer 签名**、以及 **Apple Notary Service 公证提交与票据装订（`rcodesign notary-submit --staple`）**，完全无需 Xcode。
2. **本机已有 Xcode Command Line Tools**：已核实本机 `/Library/Developer/CommandLineTools` 已装好（含 `codesign`、`pkgbuild`、`productbuild`）。
3. **唯一需要区分的边界**：
   - **macOS Tauri `.app` 编译**：Tauri v2 依赖 macOS `WebKit.framework`/`AppKit`，在 Linux `osxcross` 下交叉编译 Rust Tauri 链路较脆弱。如果 `192.168.100.20` 验证无法稳定交叉编译 `mynet-desktop` 的 Darwin 二进制，仅需在本机用现有的 **Command Line Tools + Rust** 编译产出 `.app`（仍无需 12GB 完整 Xcode），再上传到 `192.168.100.20` 统一打 `.pkg` 与 `rcodesign` 签名公证。
   - **何时才真正需要装完整 Xcode**：仅当进入 **`mynet_ios`（iOS App + `NEPacketTunnelProvider`）** 的真机调试、IPA 归档与 TestFlight/App Store 提审阶段时，才需要本机安装完整 Xcode。

### 3.2 统一版本号与渠道规范

彻底告别所有产物都叫 `v0.0.0-<sha>` 的开发版状态，建立三渠道 SemVer：

| 渠道 | 版本格式示例 | 触发方式 | 目标受众 | 自动静默升级 |
|---|---|---|---|---|
| `dev` | `v0.5.0-dev.20261212.1` | 手动或主干测试构建 | 仅开发机与测试机 | 仅手动指定 `channel=dev` 的节点 |
| `beta` | `v0.5.0-rc.1` | 发版前打 `-rc.N` tag | 内部灰度节点（本机 Mac、`n182`、Win 测试机） | 是（`channel=beta`） |
| `stable` | `v0.5.0` | 验证通过后打正式 tag | 全量生产用户 | 是（分批灰度 `10% → 50% → 100%`） |

**版本号单一来源（Version SSOT）**：
- 发版时由统一版本号（如 `v0.5.0`）驱动全部构建脚本，自动注入：
  - Go 编译 `-ldflags "-s -w -X main.version=v0.5.0 -X main.commit=... -X main.buildTime=..."`
  - Tauri `tauri.conf.json` / `Cargo.toml` 版本同步（构建机临时副本注入或本机发布前 bump commit）
  - macOS `Info.plist` (`CFBundleShortVersionString` / `CFBundleVersion`) 与 `.pkg` version
  - Windows NSIS `VIProductVersion` 与安装器文件名
  - OpenWrt `PKG_VERSION` + 单调递增 `PKG_RELEASE`
  - 跨仓清单 `SOURCES.txt` + `release-bom.json`（精确记录 `mynet_agent` / `mynet_gui` / `mynet_gnb` / `mynet_utc` / `mynet_desktop` / `mynet_openwrt` 六仓 commit SHA）。

### 3.3 全平台签名与公证矩阵

| 签名层 | 作用对象 | 执行工具（全部跑在 `192.168.100.20`） | 所需凭据（存 `/opt/secrets/`） | 优先级 |
|---|---|---|---|---|
| **L1：MyNet Ed25519 内部签名** | `manifest.json`、所有归档 `.tgz/.zip`、Tauri updater 包 | 自研小工具 `mynet-sign`（Go，50行）或 `minisign` | `/opt/secrets/mynet-release-signing/ed25519.key`（私钥离线备份；公钥写进代码） | **P0（必须先做）** |
| **L2：macOS Apple 签名 + 公证** | Mach-O 二进制、`MyNet.app`、`MyNet Desktop.app`、`.pkg` / `.dmg` | `/usr/local/bin/rcodesign` | `/opt/secrets/apple-signing/`：`Developer ID Application (.p12)`、`Developer ID Installer (.p12)`、App Store Connect API Key (`.p8`) | **P0（公开发行必备）** |
| **L3：Windows Authenticode 签名** | `mynet*.exe`、`gnb*.exe`、`utcd.exe`、`mynet-desktop.exe`、NSIS 安装器 `.exe` | `osslsigncode`（Linux 原生）+ RFC3161 时间戳 | 代码签名证书（EV/OV `.pfx` 或 Azure Trusted Signing 凭据） | **P1（Beta 可暂缓，GA 正式版必备）** |
| **L4：OpenWrt 包签名** | `.ipk` 索引 `Packages.sig`（23.05/24.10）、`.apk`（25.12+） | `usign` / `openssl` | `/opt/secrets/openwrt-signing/` 密钥对 | **P1（随路由器正式源上线）** |

### 3.4 标准化发布流水线（严格遵守「本机编码 → .20 构建签名 → 上传分发」）

```text
[本机 Mac (SSOT)]
  1. 确认各仓测试通过（make check），更新版本号 & CHANGELOG
  2. 打 Git Tag（如 v0.5.0-rc.1 或 v0.5.0）并 push
  3. 单向 rsync 源码到 192.168.100.20:/opt/mynet-club/work/release-v0.5.0/

[构建机 192.168.100.20 (只构建不编码)]
  4. 编译全矩阵产物：
     - mynet_gui (SPA) → embed 进 mynetd
     - mynet_agent (mynet, mynetd, mynetd-slim, mynet_tray):
       linux/{amd64,arm64}, openwrt/{amd64,arm64,mipsel}, darwin/{arm64,amd64}, windows/amd64
     - mynet_gnb (四件套): 同全平台矩阵
     - mynet_utc (utcd): openwrt(SDK musl), linux, darwin, windows
     - mynet_desktop (Tauri): windows/amd64 (cargo-xwin) + darwin/{arm64,amd64}
  5. 平台签名与公证：
     - macOS: rcodesign sign (二进制 + .app) → 组 .pkg → rcodesign sign (.pkg) → rcodesign notary-submit --staple
     - Windows: osslsigncode sign (二进制 + NSIS .exe)（若已配证书）
  6. 生成归档包 + 安装包 + checksums.txt + release-bom.json
  7. 使用 L1 Ed25519 私钥对 manifest 摘要与每个产物签名（生成 .sig）
  8. 上传到分发源（ctl.mynet.club /api/v2/releases，dry-run 核对后 --upload）

[灰度验证与放量]
  9. 先发 beta 渠道 → 内部节点（n182 / 本机 Mac / Win VM）自动检测并静默升级验证
 10. 确认 24h 无回滚/异常 → 切 stable 渠道按 10% → 50% → 100% 放量
```

---

## 四、分阶段实施路线图（建议 4 个里程碑）

### Milestone 1：签名基建与版本规范落地（1–2 天）
- [ ] **密钥与签名工具**：在本机编写 `mynet_agent/cmd/mynet-sign`（Ed25519 密钥生成、签名、验签），在 `192.168.100.20:/opt/secrets/mynet-release-signing/` 生成生产密钥对，公钥合入 `mynet_agent` 与 `mynet_desktop`。
- [ ] **验证 `192.168.100.20` 现有 Apple 签名凭据**：检查 `/opt/secrets/apple-signing` 中是否齐备 `Developer ID Application`、`Developer ID Installer` 与 Notary API `.p8`，跑通一次 `rcodesign sign` + `notary-submit --staple` 端到端实测。
- [ ] **版本注入改造**：改造 `mynet_desktop/scripts/release.sh` 与 `mynet_agent/Makefile`，保证 `-ldflags`、`tauri.conf.json`、`Info.plist`、NSIS 版本全部由 `--version vX.Y.Z` 统一驱动。
- [ ] **发布服务端适配（`mynet_ctl`）**：`releases` 表与 `ManifestService` 增加 `signature`（Ed25519 签名）、`channel`（`dev`/`beta`/`stable`）、`rollout_percent`、`min_version`、`paused` 字段，并将 `utc` 纳入正式产品白名单。

### Milestone 2：核心静默安全升级引擎（3–4 天）
- [ ] **扩展 `mynet_agent/mynet/upgrade/`**：
  - 接入离线 Ed25519 验签（签名不通过一律拒装）；
  - 纳入 `ComponentUTC`（`utcd`）与 `ComponentTray`（`mynet_tray`）；
  - 实现 Windows `.exe` 改名替换逻辑（`.old` 延迟清理）；
  - 实现磁盘空间预检与全量 Pre-Stage 下载。
- [ ] **实现 Pending-Commit 看门狗与自动回滚**：
  - 新增 `mynet upgrade-apply` 与启动自检逻辑（90s 健康确认窗口、3 次崩溃自动回滚、失败版本拉黑防循环）；
  - 集成各平台服务管理器安全重启（`systemd` / `launchd` / Windows Service / OpenWrt `procd`）。
- [ ] **`mynetd` 后台静默巡检循环**：
  - 6h + 随机抖动轮询 manifest，结合灰度分桶与空闲/维护窗口自动触发 `mynet upgrade-apply`；
  - 暴露 Local API 状态（`/api/v1/upgrade/status`、`check`、`apply`、`config`），供 WebUI / Desktop / LuCI 展示升级状态与切换渠道。

### Milestone 3：Desktop 端升级闭环与全平台验证（2–3 天）
- [ ] **Tauri v2 Updater 接入**：在 `mynet_desktop/app/src-tauri/` 接入 `tauri-plugin-updater`，对接统一签名清单（`latest.json` 由发布脚本自动生成并签名），实现 Desktop 壳静默下载、下次启动或托盘确认重启生效。
- [ ] **全平台演练（含故意注入坏包测试回滚）**：
  - **测试 1（正常静默升级）**：`v0.5.0-rc.1` → `v0.5.0-rc.2` 在 OpenWrt（`n182`）、macOS（本机）、Windows（`192.168.3.144`）全自动完成，验证 `mynetd/mynet/gnb/utcd/desktop` 版本全更新且隧道无人工干预自动恢复。
  - **测试 2（恶意篡改拦截）**：改 1 字节产物或伪造签名，验证客户端拒绝替换且原服务零中断。
  - **测试 3（坏包自动回滚）**：发布一个启动即退出/无法连健康接口的故意损坏版本，验证 90s 内自动回滚到 `rc.1` 并拉黑坏版本。

### Milestone 4：正式版（GA）发行与运维收口（1–2 天）
- [ ] 打首个正式版 Tag（如 `v0.5.0`），在 `192.168.100.20` 跑通一键全平台编译、签名、公证、上传。
- [ ] `beta` 观察 24 小时无异常后，切 `stable` 按 `10% → 50% → 100%` 放量。
- [ ] （可选 / 后续 GA 增强）采购 Windows 代码签名证书（Azure Trusted Signing 或 OV/EV）并接入 `osslsigncode` 消除 SmartScreen 弹窗；开启 OpenWrt `usign`/APK 软件源签名。

---

## 五、需要用户配合确认的运维与凭据清单

按运维边界约定，以下事项需由你确认或准备，不越权直接操作：

1. **Apple 签名与公证凭据**：确认 `192.168.100.20:/opt/secrets/apple-signing` 内当前已有证书类型（是否同时包含 `Developer ID Application`、`Developer ID Installer` 以及 App Store Connect API Key `.p8`）。
2. **Windows 代码签名策略**：首发正式版是先接受 SmartScreen 提示（仅靠 MyNet Ed25519 保证静默升级安全），还是同步申请 **Azure Trusted Signing** / OV 证书做 Authenticode 签名？
3. **分发源归属**：确认升级索引与产物分发继续走现有 **`ctl.mynet.club`**（`mynet_ctl` 的 `/d/apps.json` + `/api/v2/releases`），还是计划迁移到 `mynet_api`（`api.mynet.club` / `dl.mynet.club`）？
4. **首个正式版本号**：确认本次发行的起始正式版本号（例如 `v0.5.0` 或 `v1.0.0`）。
