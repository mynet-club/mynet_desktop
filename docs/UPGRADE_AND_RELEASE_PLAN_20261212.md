# MyNet 全组件静默安全升级与正式发行规划（2026-12-13 修订）

> **定位**：统一规划 `mynetd / mynet / gnb / utcd / mynet_tray (Lite) / mynet-desktop (Desktop)` 全链路**自动检测、静默安全升级、失败自动回滚**机制，以及**版本号体系、产物签名公证、多平台发布流水线**。
>
> **铁律约束**：
> - **源码唯一 SSOT**：本机 macOS（`/Users/arthur/Devel/WorkSpaceAI/mynet-club`）是唯一源码编辑与 Git 提交权威。
> - **构建机只构建不编码**：`root@192.168.100.20`（`/opt/mynet-club`）仅用于接收 `rsync` 源码、执行编译、打包、签名与产物归档，**严禁在构建机改代码或提交 Git**。
> - **运维边界**：服务器侧 Nginx / DNS / 生产 `.env` / 证书采购与部署动作以「运维清单」形式列出，由用户执行确认。

---

## 一、升级单元和恢复责任

Agent 由常驻的 `mynetd` 与按需运行的无状态命令 `mynet` 组成。两个程序使用同一发行版本，必须同时准备、验证和恢复。调度与执行保留进程边界。即使守护进程无法启动，操作员仍可直接调用 CLI 查看升级状态和处理待恢复事务。

| 升级单元 | 调度与执行 | 提交依据 |
|---|---|---|
| Agent | MCP / Local API / 定时巡检 → mynetd → mynet update，或直接运行 CLI | 配套二进制与 Local API 返回目标版本。MCP 单独验收 |
| GNB | mynet update --component gnb | 四件套齐全且版本探针通过。进程重载和隧道恢复待验收 |
| UTC Client | mynet update --component utc | 只替换 utcd。目前验证可执行性，租约与中继恢复另行验证 |
| Desktop | Tauri Updater | 壳使用专用签名和更新包，底层服务走 Agent 渠道 |
| Lite Tray | 独立用户态更新计划 | 尚未开放 CLI 或 MCP 升级入口 |
| Gateway、UTC Core / Edge / Backbone | 服务端运维 | 不随客户端 Agent 归档替换 |

初装包可以携带多个组件。更新 Agent 时只提取同一目录的 `mynet` 和 `mynetd`。Slim 选择 `mynet_agent` 归档，带内嵌 WebUI 的 Lite 和 Desktop 选择 `mynet_lite` 归档。根据已安装 mynetd 的 Go 构建标签识别类型，并在切换前复核。禁止因缺包退回另一种构建。

## 二、Agent 升级与恢复协议

### 2.1 操作入口

| 操作 | 语义 |
|---|---|
| `mynet update --status` | 离线读取 CLI 版本、上次结果和待处理快照。MCP 不可达时仍能使用 |
| `mynet update --check --component all` | 只读列出候选，退出码 10 表示可更新 |
| `mynet update --dry-run --component agent` | 查看候选计划，不下载或替换 |
| `mynet update --component agent` | 提交配套更新。兼容原来的 `--component mynet` |
| `mynet update --component all` | 优先处理 Agent。有 Agent 更新时本轮排队后返回，其余组件留到下次。没有 Agent 更新时依次检查 UTC 和 GNB |
| `mynet update --rollback` | 仅恢复未提交快照并拉黑目标版本。操作前确认执行器已退出，恢复文件后按平台检查和重启服务 |
| MCP | `get_upgrade_status`、`check_upgrade`、`set_upgrade_config`、`run_upgrade`。执行需要显式 `confirm=true`，组件填 `agent` |

首次迁移要先通过可信安装包部署支持此协议的 Agent。老版本没有升级工具时不能依赖 MCP 完成自身引导。自动巡检由 `conf/upgrade.json` 控制，保留 stable、beta、dev 渠道和 silent、notify、manual 模式。当前代码默认 stable、silent、6 小时，建议未完成平台验收前试点配置为 beta，生产节点显式配置 notify。

### 2.2 状态、并发和恢复

1. CLI 获取状态目录中的跨进程锁。存在未处理的 `upgrade_pending.json` 时拒绝新写入。检查渠道、灰度、暂停和版本锁定后下载归档，校验 SHA-256 与 Ed25519 产物签名。Agent 和静默更新强制验签。
2. 在安装目录下准备新文件，执行 `mynet version` 与 `mynetd --version`。校验通过后，复制本次调用的 CLI 为临时执行器（兼容旧版 CLI 不支持 upgrade-apply 的首次迁移），备份旧文件，并持久化待确认事务。临时执行器只为该次升级运行。
3. CLI 返回排队结果。MCP 的 `agent_queued` 只说明请求已提交。执行器获取锁、停止服务、逐文件原子替换并再次检查版本。两文件之间依靠快照恢复一致性。
4. 启动服务后开始 90 秒观察窗口。每秒请求本机 8096 的 `/api/v1/upgrade/status`，连续返回目标版本至少 15 秒才提交。CLI 不调用 MCP。提交后可独立核对 MCP 工具和状态，MCP 不可用不会触发回滚。切换期间 MCP 暂时断开，调用方应重连查询结果。新守护进程的旧版启动定时器不能代替临时执行器提交。
5. 版本不符、启动失败或超时触发整对恢复、拉黑和旧服务启动。成功提交记为 `committed`，恢复文件且旧服务启动请求成功记为 `rolled_back`，仍需复核旧服务。其他异常记为 `apply_failed`。缺失必需备份时保留未决记录，避免部分恢复。
6. 若执行器本身被终止或机器断电，先运行离线状态检查。确认没有活动执行器后用原 CLI 或可信的同版本 CLI 执行待提交回滚。已提交版本没有长期快照，需另行使用已验证的安装包。无人值守断电恢复仍需平台级引导和专项演练。

### 2.3 平台与验收

| 平台 | 当前路径 | 放量前必验 |
|---|---|---|
| Linux | systemd-run 独立任务，systemctl 停启 mynetd | 父服务退出后任务仍存活，服务指向被替换的安装目录 |
| macOS | 显式 bootstrap system 一次性任务，系统 LaunchDaemon bootout / bootstrap | launchd 域、签名、公证、内嵌 WebUI 和托盘重连 |
| Windows | 独立 CLI 副本，SCM 等待停止后切换 | 文件占用、服务恢复策略、临时文件回收 |
| OpenWrt | 缺少 systemd 时拒绝通用 Agent 切换 | procd 与 opkg / apk 专项、剩余空间、远程失联恢复 |

此次实现只以管理面可用作为 Agent 提交依据。GNB、UTC 的安装记录不代表现有进程已切换。发布 BOM 需要固定经过验证的版本组合和最低兼容版本，跨版本协议变化须在联调后决定联合发布顺序。当前 all 不提供跨产品原子事务。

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

### Milestone 1 · 构建与签名

- [x] Go 发布脚本统一注入 CLI 与守护进程版本，生成 Slim 和 Embed 归档。
- [x] 接入产物签名及验签，使用现有 `mynet release-sign`。
- [ ] 实际发布验证 CTL 返回的产品名、文件名、签名、渠道和灰度与签发输入一致。补齐签名 BOM 和清单有效期。
- [ ] 贯通 Tauri 更新包及其专用签名，区分首次安装包。验证操作系统签名、公证。

### Milestone 2 · 配套切换

- [x] 完成独立 CLI 调用、配套校验、暂存、互斥、恢复和 MCP 状态查询代码。
- [x] 隔离测试覆盖缺件、版本错误、启动失败、健康失败、备份缺失、并发与提交权。
- [ ] 在真实服务管理器上验证停启、执行器异常退出和断电恢复。准备每个平台的离线恢复包。

### Milestone 3 · 灰度演练

- [ ] 在各平台由已安装的 beta 版本切换至新 beta。验证版本、MCP 工具清单和执行 CLI 的只读检查，记录断连时长。
- [ ] 模拟签名错误、启动即退出、MCP 无响应和失败版本重复下发，验证旧服务恢复及拉黑。
- [ ] 分别验证 GNB 四件套切换后隧道可用、UTC 恢复租约、Desktop 壳更新后仍可管理 Agent。
- [ ] OpenWrt 独立验收，未通过前不参与通用静默升级。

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

## 六、2026-12-13 本机系统域 CLI 升级验证

在 macOS arm64 的正式安装目录进行了一次本地开发版升级。原安装为 Embed 构建 eefaea2，旧版命令没有 upgrade-apply。先备份两个程序和 LaunchDaemon 配置，再由同目录的一次性新版 CLI 执行 `update --channel dev --component agent`。仅引导程序使用临时验签公钥，目标程序保留正式发布公钥。

首次排队时发现 sudo 运行的 launchctl submit 继承了登录用户域，无法运行系统任务。撤销任务并核对原文件未变，改为显式 bootstrap system 一次性 plist 后重新执行。目标版本 v0.5.0-dev.20261213.1（Agent 1bf7a40）已提交，服务由系统域拉起，两个二进制与目标包一致，未决快照和临时任务均已清理。升级执行和健康检查未请求 MCP。

提交后单独检查了 WebUI、MCP 四个升级工具、get_upgrade_status 和 GNB 四个文件的校验值。未执行真实 CTL 稳定版签发、系统域故障注入或 VPN 端到端连通性验收。
