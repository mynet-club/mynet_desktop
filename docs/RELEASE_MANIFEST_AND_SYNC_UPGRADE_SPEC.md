# RC13 版本映射与全组件同步更新架构方案（Rev 3）

> 状态：**待确认草案（Design Proposal Rev 3）**  
> 适用范围：`mynet_desktop`、`mynet_agent`、`mynet_gui`、`mynet_gnb`、`mynet_utc`、`tips-kb`、`ctl.mynet.club`  
> 核心原则：**一次更新、全链原子、全部拉齐、禁止半套。** 桌面壳（Tauri）、Agent（`mynetd` + `mynet`）、嵌入页面（`mynet_gui`）、托盘（`tray`）、`gnb`、`utc`（`utcd`）、MCP 工具层、BYO 离线知识库（`tips-kb`）更新后必须全部命中目标产品版本对应的同一份 `release-manifest.json`。

---

## 1. 版本映射 SSOT 与发布流水线门禁

### 1.1 双层结构：`release-lock.json`（构建输入）→ `release-manifest.json`（发布输出）

1. **构建输入锁定：`mynet_desktop/release-lock.json`（schema 2）**
   - 所有跨仓依赖**全部显式 pin**，纳入 `release-lock.json`：
     - `product_version`：如 `v0.5.0-rc.13`
     - `agent`：`commit`（40 位 SHA）
     - `gui`：`commit`（40 位 SHA）
     - `gnb`：`version`（SemVer，如 `1.6.9`）+ `commit`（40 位 SHA）
     - `utcd`：`commit`（40 位 SHA）+ 分平台 `sha256`（`darwin_arm64` / `windows_amd64` / `linux_amd64` / `linux_arm64`）
     - `tips_kb`：`version`（如 `v20261216.1`）+ `sha256`（64 位小写 hex）+ `source_path`（`/d/kb/tips-kb.json`）
2. **发布流水线硬门禁（`mynet_desktop/.github/workflows/release.yml`）**：
   - **Tag 发布禁止任何隐式 `main` 漂移与未记录 override**：`push.tags` 触发时，`release.yml` 强制从 `release-lock.json` 读取 `agent.commit`、`gui.commit`、`gnb.commit`、`utcd.commit`、`tips_kb.version/sha256`；拉取源码后立即校验各仓 `git rev-parse HEAD` 与 `release-lock.json` **100% 相等**，任一不一致立即 `exit 1` 阻断发布。
   - `workflow_dispatch` 如显式传入覆盖 ref，仅允许用于非正式演练渠道（`dev`），且必须先通过门禁校验并把实际解析后的 SHA 写入产物清单；`beta`/`stable` 正式 tag 禁止覆盖 `release-lock.json`。
3. **发布输出真相源：`release-manifest.json`（不可变 + Ed25519 签名）**：
   - 由流水线在全部平台产物编译、打包、打包后验签完成后统一生成，包含**所有可安装资产的每平台真实 `sha256`**（不再只写 version/commit）。
   - 随安装包落盘至 `/opt/mynet/share/release-manifest.json`（Windows 为 `<InstallDir>\share\release-manifest.json`）及其签名文件 `release-manifest.json.sig`，并同步发布到 CTL 与 GitHub Release。

### 1.2 `release-manifest.json` 完整 Schema（每平台全资产 sha256）

```json
{
  "schema": 2,
  "product_version": "v0.5.0-rc.13",
  "semver": "0.5.0-rc.13",
  "channel": "beta",
  "released_at": "2026-12-17T00:00:00Z",
  "sources": {
    "desktop": { "commit": "<40-hex>", "version": "0.5.0-rc.13" },
    "agent":   { "commit": "<40-hex>", "version": "v0.5.0-rc.13" },
    "gui":     { "commit": "<40-hex>", "gui_tree_sha256": "<64-hex>" },
    "gnb":     { "commit": "cd2e97748273ca2d2eaf96cac3e3f09557a5be2e", "version": "1.6.9" },
    "utcd":    { "commit": "be30a6c7232f90909dc37728f4417a92d42685ba" },
    "tips_kb": { "version": "v20261216.1", "sha256": "<64-hex>" }
  },
  "components": {
    "desktop_shell": {
      "version_mode": "product",
      "version": "0.5.0-rc.13",
      "delivery": "installer_bundle",
      "platforms": {
        "darwin_arm64": {
          "installer_file": "mynet_darwin_arm64_v0.5.0-rc.13.pkg",
          "installer_sha256": "<64-hex>",
          "executable_relpath": "/Applications/MyNet Desktop.app/Contents/MacOS/mynet-desktop",
          "executable_sha256": "<64-hex>"
        },
        "windows_amd64": {
          "installer_file": "mynet_windows_amd64_v0.5.0-rc.13.exe",
          "installer_sha256": "<64-hex>",
          "executable_relpath": "mynet-desktop.exe",
          "executable_sha256": "<64-hex>"
        }
      }
    },
    "agent": {
      "version_mode": "product",
      "version": "v0.5.0-rc.13",
      "commit": "<40-hex>",
      "delivery": "installer_bundle_and_archive",
      "platforms": {
        "darwin_arm64": {
          "mynetd_embed_sha256": "<64-hex>",
          "mynetd_slim_sha256": "<64-hex>",
          "mynet_sha256": "<64-hex>"
        },
        "windows_amd64": {
          "mynetd_embed_sha256": "<64-hex>",
          "mynetd_slim_sha256": "<64-hex>",
          "mynet_sha256": "<64-hex>"
        },
        "linux_amd64": {
          "mynetd_embed_sha256": "<64-hex>",
          "mynetd_slim_sha256": "<64-hex>",
          "mynet_sha256": "<64-hex>"
        },
        "linux_arm64": {
          "mynetd_embed_sha256": "<64-hex>",
          "mynetd_slim_sha256": "<64-hex>",
          "mynet_sha256": "<64-hex>"
        }
      }
    },
    "embedded_gui": {
      "version_mode": "product",
      "version": "v0.5.0-rc.13",
      "commit": "<40-hex>",
      "gui_tree_sha256": "<64-hex>",
      "delivery": "embedded_in_mynetd"
    },
    "tray": {
      "version_mode": "product",
      "version": "v0.5.0-rc.13",
      "desktop_delivery": "bundled_in_desktop_shell",
      "lite_delivery": "mynet_tray_binary",
      "lite_platforms": {
        "darwin_arm64":  { "binary": "mynet_tray",     "sha256": "<64-hex>" },
        "windows_amd64": { "binary": "mynet_tray.exe", "sha256": "<64-hex>" }
      }
    },
    "gnb": {
      "version_mode": "semver",
      "version": "1.6.9",
      "commit": "cd2e97748273ca2d2eaf96cac3e3f09557a5be2e",
      "delivery": "installer_bundle_and_archive",
      "platforms": {
        "darwin_arm64": {
          "gnb": "<64-hex>",
          "gnb_ctl": "<64-hex>",
          "gnb_crypto": "<64-hex>",
          "gnb_es": "<64-hex>"
        },
        "windows_amd64": {
          "gnb.exe": "<64-hex>",
          "gnb_ctl.exe": "<64-hex>",
          "gnb_crypto.exe": "<64-hex>",
          "gnb_es.exe": "<64-hex>"
        },
        "linux_amd64": {
          "gnb": "<64-hex>",
          "gnb_ctl": "<64-hex>",
          "gnb_crypto": "<64-hex>",
          "gnb_es": "<64-hex>"
        },
        "linux_arm64": {
          "gnb": "<64-hex>",
          "gnb_ctl": "<64-hex>",
          "gnb_crypto": "<64-hex>",
          "gnb_es": "<64-hex>"
        }
      }
    },
    "utc": {
      "version_mode": "commit",
      "version": "be30a6c",
      "commit": "be30a6c7232f90909dc37728f4417a92d42685ba",
      "delivery": "installer_bundle_and_archive",
      "platforms": {
        "darwin_arm64":  { "binary": "utcd",     "sha256": "<64-hex>" },
        "windows_amd64": { "binary": "utcd.exe", "sha256": "<64-hex>" }
      }
    },
    "mcp": {
      "version_mode": "derived_from_agent",
      "protocol_version": "2024-11-05",
      "tools_digest": "<64-hex>",
      "agent_commit": "<40-hex>",
      "delivery": "embedded_in_mynetd"
    },
    "tips_kb": {
      "version_mode": "content_version",
      "version": "v20261216.1",
      "sha256": "<64-hex>",
      "delivery": "bundled_baseline_plus_ctl_sync",
      "bundled_relpath": "share/tips-kb.json",
      "runtime_relpath": "conf/local/tips_kb.json",
      "ctl_path": "/d/kb/tips-kb.json"
    }
  }
}
```

---

## 2. 指纹定义、版本号规范与 Ed25519 签名体系

### 2.1 确定性指纹定义
1. **`gui_tree_sha256`（产物资产树摘要，非 Git tree）**：
   - 沿用并固化现有 `mynet_agent/scripts/build-sources.sh` 算法：进入编译产物目录 `mynet_gui/dist/spa`，对目录下所有普通文件按相对路径计算 `sha256sum`，经 `LC_ALL=C sort` 排序得到清单文本，再对该清单文本计算一次 `sha256sum`（64 位小写 hex）。
   - 该摘要与本机路径无关、精确反映嵌入 `mynetd` 的前端构建字节，通过 `ldflags` 注入 `mynetd` 的 `utils.GUITreeSHA256`。
2. **`mcp.tools_digest`（确定性工具契约摘要）**：
   - 来源：`mynetd/localapi` 的 MCP 工具注册表（与 `tools/list` 同源）。
   - 算法：提取全部已注册工具，按 `name` 字段 ASCII 升序排列；对每个工具仅保留 `{name, description, inputSchema}`，使用递归键排序的规范 JSON（无多余空格、不转义 HTML）编码为单行；以 `protocolVersion + "\n" + strings.Join(lines, "\n") + "\n"` 作为输入计算 SHA-256（64 位小写 hex）。
   - 构建期由 `mynet_agent` 校验脚本/测试导出并写入 `release-manifest.json`，运行时 `mynetd` 启动直接动态计算并与 manifest 核对。

### 2.2 版本号字符串统一规范
- **产品版本号**：
  - Git Tag、`release-manifest.json` 的 `product_version`、Agent CLI/Daemon（`mynet`/`mynetd`）统一带 `v` 前缀：`v0.5.0-rc.13`。
  - Tauri `tauri.conf.json` / `Cargo.toml` / macOS `CFBundleShortVersionString` / Windows 安装器属性受 SemVer 规范约束不带 `v` 前缀：`0.5.0-rc.13`（在 manifest 中记为 `semver`）。
  - 客户端比对统一做 `strings.TrimPrefix(v, "v")` 归一化。
- **独立版本组件**：
  - `gnb`：独立 SemVer（如 `1.6.9`）+ `commit` + 四件套 `sha256`。
  - `utc`：独立 commit 短码（`be30a6c`）+ 40 位 `commit` + 分平台 `sha256`。
  - `tips_kb`：实际知识库版本格式（如 `v20261216.1`）+ 原始文件字节 `sha256`。

### 2.3 `release-manifest.json` 的 Ed25519 签名与发布路径
- **签名私钥**：复用现有发布私钥 `192.168.100.20:/opt/secrets/mynet-release-signing/ed25519.key`（仅在构建机安全目录与离线冷备，绝不入 Git）。
- **待签字节规范**：复用 `mynet_agent/mynet/upgrade/sign.go` 的 `SignFileBytes` / `VerifyFileBytesSignature`：
  - 域隔离前缀：`mynet-release-file-v1`
  - 待签内容：`mynet-release-file-v1\nsize=<len(raw_manifest_bytes)>\nsha256=<hex(sha256(raw_manifest_bytes))>\n`
  - 签名输出格式：`v1:<key_id>:<base64(64B_ed25519_sig)>`（当前主公钥 `key_id=7785d077`），保存为伴生文件 `release-manifest.json.sig`。
- **公钥嵌入位置**：
  - `mynet_agent`：`mynet/upgrade/pubkeys.go`（`TrustedReleasePublicKeys`）。
  - `mynet_desktop`：`app/src-tauri/src/updater.rs` 内嵌同一组受信任 Ed25519 公钥，支持 Tauri 壳在 `mynetd` 未就绪或旧版时也能独立验签 `release-manifest.json`。
- **发布路径**：
  - **CTL**：
    - 版本固定路径：`ctl.mynet.club/d/mynet/releases/<version>/release-manifest.json` 与 `.sig`
    - 渠道最新指针：`ctl.mynet.club/d/mynet/release-manifest.json?channel=<stable|beta|dev>`（返回内容及响应头/伴生 `.sig`）
  - **GitHub Release**：作为 Release 资产上传 `release-manifest.json` 与 `release-manifest.json.sig`（并纳入 `checksums.txt`）。
- **客户端验签流程**：下载 `release-manifest.json` 原始字节与 `.sig` → 用内嵌公钥执行 `VerifyFileBytesSignature` → 校验 `product_version` 与目标渠道匹配 → 验签通过后才解析其中各组件 `sha256`。

---

## 3. BYO 离线知识库（`tips-kb`）随包基线与断网可用设计

为保证安装即用、断网可查且可验哈希，不再仅依赖联网从 CTL 拉取：
1. **构建与打包期内置基线**：
   - `release.yml` 在构建前按 `release-lock.json` 的 `tips_kb.version` + `tips_kb.sha256` 拉取并校验 `tips-kb.json`（不匹配直接阻断出包）。
   - macOS `.pkg`、Windows `.exe`、Lite/CLI 归档包均随包携带 `/opt/mynet/share/tips-kb.json`（Windows 为 `<InstallDir>\share\tips-kb.json`）。
2. **安装与首次启动落盘**：
   - 安装器 `postinstall`（或 `mynetd` 首次启动检测）若 `$MYNET_HOME/conf/local/tips_kb.json` 不存在、损坏或版本低于随包基线，则直接将 `share/tips-kb.json` 原子复制到 `$MYNET_HOME/conf/local/tips_kb.json`，保证**完全断网也能命中匹配当前版本的离线知识库**。
3. **校验与更新**：
   - 本地 `tipskb.VerifyFileSHA256()` 对 `$MYNET_HOME/conf/local/tips_kb.json` 原始字节计算 `sha256`，与 `release-manifest.json` 中的 `components.tips_kb.sha256` 比对。
   - 若用户联网触发热更新或安装新版，更新器先用新包内置的 `share/tips-kb.json` 覆盖基线并校验 `sha256`；前端公共 KB 缓存（`publicKbSync`）在版本切换完成后自动 `syncPublicKb({ force: true })` 对齐。

---

## 4. 安装态版本记录、`mynetd` 感知壳/托盘与 `manifest_aligned` 校验

### 4.1 `mynetd` 如何得知 Desktop 壳与托盘的真实版本
仅靠 `mynetd` 自身无法感知外置进程状态，因此采用**磁盘实测 + 客户端握手上报双源核验**：
1. **磁盘实测（静态真相）**：
   - **Desktop 模式**：`mynetd` 根据产品类型检查本机安装位可执行文件 `sha256`（macOS 校验 `/Applications/MyNet Desktop.app/Contents/MacOS/mynet-desktop` 的 `sha256` 与 `Info.plist` 版本；Windows 校验 `<InstallDir>\mynet-desktop.exe` 的 `sha256`）。
   - **Lite 模式**：校验 `/opt/mynet/bin/mynet_tray`（Windows `mynet_tray.exe`）的 `sha256`。
2. **客户端运行态握手（动态真相）**：
   - `MyNet Desktop.app`（及 `mynet_tray`）启动与重连时向本机 `mynetd` 发送 `POST /api/v1/upgrade/client-hello`：
     `{ "client_type": "desktop_shell" | "lite_tray", "version": "0.5.0-rc.13", "executable_sha256": "<64-hex>", "pid": 12345 }`。
   - `mynetd` 比对“运行中进程上报的 `executable_sha256`”与“磁盘安装位 `executable_sha256`”以及“目标 `release-manifest.json` 的 `executable_sha256`”——三者全部一致才记为 `desktop_shell.aligned = true`（若磁盘已换新但旧壳进程未重启，直接标为 `restart_required`、`aligned = false`）。

### 4.2 全组件 `manifest_aligned` 判定矩阵（`GET /api/v1/upgrade/status`）

`GET /api/v1/upgrade/status` 返回：
- `install_mode`: `"desktop"` | `"lite"` | `"cli"`
- `installed_product_version` / `target_product_version`
- `manifest_aligned`: `bool`（当前 `install_mode` 下**所有适用组件**的 `aligned` 全部为 `true` 时才为 `true`）
- `components`: 每项包含 `component`, `expected_version`, `actual_version`, `expected_sha256`, `actual_sha256`, `aligned`, `detail`。

| 组件 | Desktop 模式校验项 | Lite 模式校验项 | CLI 模式校验项 |
|---|---|---|---|
| `desktop_shell` | 可执行文件 `sha256` + 运行态 `client-hello` | 不适用（跳过） | 不适用（跳过） |
| `agent` | `mynetd` + `mynet` 文件 `sha256` & 版本 | 同左 | 同左（`slim` 变体 `sha256`） |
| `embedded_gui` | `mynetd` 内嵌 `gui_tree_sha256` | 同左 | 不适用（无嵌入 GUI） |
| `tray` | 随 `desktop_shell` 一同校验 | `mynet_tray` 文件 `sha256` | 不适用 |
| `gnb` | `gnb`/`gnb_ctl`/`gnb_crypto`/`gnb_es` `sha256` | 同左 | 同左 |
| `utc` | `utcd` `sha256`（当前平台支持时） | 同左 | 同左 |
| `mcp` | `mynetd` 运行时 `protocol_version` + `tools_digest` | 同左 | 同左 |
| `tips_kb` | `conf/local/tips_kb.json` `sha256` + `version` | 同左 | 同左 |

---

## 5. 全链原子更新编排（彻底消除半套状态）

### 5.1 两套产品更新路径边界

| 路径 | 适用产品 | 纳入拉齐的组件 | 更新载体 |
|---|---|---|---|
| **Desktop 路径** | `MyNet Desktop`（macOS / Windows） | `desktop_shell` + `tray`(内置) + `agent` + `embedded_gui` + `gnb` + `utc` + `mcp` + `tips_kb` + `release-manifest.json` | **整包签名安装器（macOS `.pkg` / Windows `.exe`）** 作为唯一主路径，一次装齐 |
| **Lite / 浏览器路径** | `MyNet Lite`（托盘+WebUI）与 `MyNet CLI` | `agent` + `embedded_gui`(Lite) + `tray`(`mynet_tray`) + `gnb` + `utc` + `mcp` + `tips_kb` + `release-manifest.json` | `mynet update --component all`（归档包验签 + 事务快照 + 看门狗原子切换） |

### 5.2 Desktop 主路径：整包签名安装器 + 跨全组件事务回滚

**废除“阶段 1 提交 Agent 后再单独调用 Tauri Updater 升壳”的两段割裂提交模式**；Desktop 统一更新改为**单事务整包安装 + 全组件快照回滚**：

1. **前置检查与下载验签**：
   - 用户点击 `UpdateEntry.vue` 唯一主按钮「立即更新」。
   - `mynetd`（系统服务态：macOS `LaunchDaemon` root / Windows `SCM` SYSTEM）委托 `mynet` 下载目标渠道 `release-manifest.json` + `.sig` 并完成 Ed25519 验签。
   - 按当前平台下载整包安装器（macOS `mynet_darwin_<arch>_<ver>.pkg` / Windows `mynet_windows_amd64_<ver>.exe`），执行**双重校验**：`sha256` 匹配 manifest + Ed25519 产物签名校验（`VerifyArtifactSignature`）。
2. **全量备份快照（Transaction Begin）**：
   - detached helper（独立于 `mynetd` 服务组的进程）写入 `upgrade_pending.json`（`mode: "desktop_bundle"`），将以下**全部现存组件**备份至 `$MYNET_HOME/var/upgrade_backup/<txn_id>/`：
     - `/opt/mynet/bin/{mynet,mynetd,gnb,gnb_ctl,gnb_crypto,gnb_es,utcd}`
     - `/opt/mynet/share/{release-manifest.json,release-manifest.json.sig,tips-kb.json,SOURCES.txt}`
     - `$MYNET_HOME/conf/local/tips_kb.json`
     - macOS `/Applications/MyNet Desktop.app`（或 Windows `<InstallDir>\mynet-desktop.exe` 及相关资源）
3. **单步静默整包安装（无需重复弹窗）**：
   - **macOS**：detached helper 已继承 `LaunchDaemon` 的 `root` 权限，优雅退出正在运行的 `MyNet Desktop.app`，执行 `installer -pkg <verified.pkg> -target /` 一次性落地新版 `.app`、`mynet`、`mynetd`（含新嵌入 GUI 与 MCP）、`gnb*`、`utcd`、`tips-kb.json`、`release-manifest.json` 并由 `postinstall` 装配重启 `club.mynet.mynetd`。
   - **Windows**：detached helper 已继承 `LocalSystem` 权限，优雅退出 `mynet-desktop.exe`，执行 `<verified.exe> /S` 静默整包覆盖安装并拉起服务。
   - **权限降级兜底**：若用户环境并非系统服务态（无提权），则直接通过系统打开已验签的 `.pkg` / `.exe` 图形安装向导（由系统一次性完成管理员授权并装齐全部组件），同时标记 `pending_installer_verify` 等待安装完成后校验，**绝不单独升级壳体或单独升级服务**。
4. **重启后全组件终验与全量回滚**：
   - 安装器退出后，detached helper 拉起新版 `MyNet Desktop.app`（macOS 通过控制台用户 `launchctl asuser <uid> open -a "/Applications/MyNet Desktop.app"`；Windows 在交互会话拉起），进入 90s 观察窗：
   - 持续轮询 `GET /api/v1/upgrade/status`：
     - 要求 `mynetd` 连续健康满 15s **且** `manifest_aligned === true`（全部 8 类组件 `sha256`/`digest` 与目标 manifest 一致，包含新版 Desktop 壳完成 `client-hello` 握手）。
   - **全部通过**：执行 `CommitPending` 并清理备份快照；前端收到对齐事件后触发 `syncPublicKb({ force: true })`。
   - **任一环节失败 / 超时 / 安装器非零退出 / 用户取消**：
     - detached helper 立即执行 **Full Rollback**：停服 → 从 `upgrade_backup/<txn_id>/` **一次性还原全部组件（含 `desktop_shell`、`mynet`、`mynetd`、`gnb*`、`utcd`、`tips-kb.json`、`release-manifest.json`）** → 重启旧版 `mynetd` 与旧版 `MyNet Desktop.app` → 写入 `last_result = "rolled_back"` 与明确恢复指引（含手动安装已验签整包的命令/链接）。

### 5.3 Lite / 浏览器路径：事务化多组件同步
- Lite / CLI 机器无 `desktop_shell`，由 `UpdateEntry.vue`（或 `mynet update --component all`）执行：
  - 下载并验签 `release-manifest.json` 与目标归档包；
  - 备份 `mynet`、`mynetd`、`mynet_tray`（Lite）、`gnb*`、`utcd`、`tips_kb.json`、`release-manifest.json`；
  - 一次性替换全部运行件与知识库基线，重启服务与托盘；
  - 15s 看门狗 + `manifest_aligned === true` 才 `CommitPending`，否则全量回滚全部组件（包括 `gnb`/`utcd`/`tips_kb`/`mynet_tray`）。

---

## 6. 老客户端迁移与防半套保护（以 Desktop 壳版本为准）

### 6.1 实测事实与壳版本分界
- **判定基准必须是 Desktop 壳版本，而非 `mynetd` Agent 版本**：本机实测 `MyNet Desktop.app` 壳版本已是 `0.5.0-rc.12`，仅 `/opt/mynet/bin/mynetd` 停留在 `v0.5.0-rc.11-byo.202612161008.3`；不能把 Agent 的 `rc.11-byo` 等同于 Desktop 壳版本。
- **`.pkg` 识别逻辑的真实引入点**：经核查 `mynet_desktop` 提交历史，`.pkg` 识别逻辑在提交 `6960653`（2026-12-13）引入，`git tag --contains 6960653` 包含 `v0.5.0-rc.4`、`v0.5.0-rc.6`、`v0.5.0-rc.7`、`v0.5.0-rc.8`、`v0.5.0-rc.10`、`v0.5.0-rc.12`；**不含 `6960653` 的已发布标签仅有 `v0.5.0-rc.1`**。

### 6.2 `tauri-plugin-updater`（2.14.1）+ RC12 壳实测代码验证
核查 `mynet_desktop/app/src-tauri/Cargo.lock`（`tauri-plugin-updater 2.14.1`）、其源码 `updater.rs` 与 RC12 `mynet_desktop/app/src-tauri/src/updater.rs`：
1. **`updater.check()` 阶段**：
   - 拉取 `latest.json` 并反序列化为 `RemoteRelease`，其中平台项定义为 `ReleaseManifestPlatform { url: Url, signature: String }`。
   - `check()` **不检查 `url` 后缀**（`.pkg` 与 `.app.tar.gz` 均能正常解析），也**不解码或校验 `signature` 的密码学合法性**（`verify_signature()` 仅在后续 `update.download()` / `update.verify()` / `update.install()` 才调用）。
   - 但 `signature` 是 JSON **必填字符串字段**（缺失或 `null` 会导致反序列化失败）；因此 CTL `latest.json` 返回 `.pkg` 时**必须提供非空 `signature` 字符串**——由发布脚本用 `cargo-tauri signer sign`（`tauri.key`）对 `.pkg` 生成真实的 minisign base64 签名（严禁填 `v1:` 签名）。
2. **RC4–RC12 壳（含本机 `0.5.0-rc.12`）命中 `.pkg` 后的实际行为**：
   - `updater.check()` 返回 `Some(update)` 后，RC4–RC12 `updater.rs` L184-198 立即命中：
     `if cfg!(target_os = "macos") && update.download_url.path().ends_with(".pkg")`。
   - 校验官方源（`https` + `ctl.mynet.club` + `/d/mynet/` 前缀）通过后，**直接返回 `UpdatePhase::InstallerAvailable` 与 `installer_url`**，**绝不调用 `update.download()` / `update.install()`**。
   - 用户在托盘或界面点击更新时，调用 `app.opener().open_url(installer_url)` 打开/下载签名 `.pkg` 整包，一次性装齐全部 8 类组件升级到 RC13（连带将本机停留在 `rc.11-byo` 的 `mynetd` 与 `tips-kb` 一并拉齐）。
3. **真正不支持 `.pkg` 的极早期壳（仅 `< 0.5.0-rc.4`，即 `v0.5.0-rc.1`）**：
   - 这些早期壳没有 `6960653` 的 `.pkg` 分支，且其旧版前端 `UpdateEntry` **不会自动显示任何新文案或引导提示**。
   - 若该早期壳访问指向 `.pkg` 的 `latest.json`，即便下载后也会在 `Update::install_inner()` 解压 `GzDecoder`（期望 `.app.tar.gz`）时因非 gzip 魔数直接报错中止，不会破坏现存 `/Applications/MyNet Desktop.app`。
   - **迁移路径（明确手动整包路径）**：对 `< 0.5.0-rc.4`（`v0.5.0-rc.1`）旧壳用户，通过发布说明与下载页（`ctl.mynet.club/downloads` 或 GitHub Release）提供**手动下载并运行整包签名安装器（`.pkg` / `.exe`）**的升级指引，不依赖旧壳自动更新或旧版 `UpdateEntry` 提示。
4. **RC13 新壳启动防半套兜底**：
   - 若因任何异常途径出现“RC13 壳已启动，但 `mynetd` 仍停留在旧版（如 `rc.11-byo`）或 `manifest_aligned === false`”，RC13 壳在加载主界面前展示不可绕过的「组件版本未对齐」阻断恢复页，列出差异组件并提供一键运行整包安装器拉齐全部组件，禁止在半套状态下继续使用。

---

## 7. 分仓实施拆分与校验清单（待确认后执行）

### 7.1 保留的现有未提交改动（继续纳入 RC13）
- `mynet_api`：`node_shares` 迁移与模型、`/api/v1/peer-sessions/share/status`、`/api/v1/node/share-status`、`/api/v1/peer-sessions/share/available`、心跳同步与 Feature Tests（已通过）。
- `mynet_agent`：`MyNetShare` 默认目录统一、`ShareStatusWriteback`、`heartbeat.go` 共享状态快照与单测。
- `mynet_gui`：`UpdateEntry.vue` + `updateEntryLogic.ts` 单入口初稿、`ExtremePage.vue` 共享目录双 Tab 准备。

### 7.2 `mynet_ctl` 实施拆分（脚本 vs PHP 边界、端点、改动与用例）

#### A. 职责边界评估：哪些在发布脚本完成，哪些必须改 PHP
| 职责 | 归属 | 说明 |
|---|---|---|
| 生成 `release-manifest.json`、收集全平台二进制/安装器 `sha256` | **发布脚本（`mynet_desktop`）** | 构建产物只在构建机产生，由 `build-release-manifest.py` 汇总 |
| 用 `ed25519.key` 签 `release-manifest.json`（生成 `.sig`） | **发布脚本（`mynet_desktop`）** | 私钥仅在构建机 `/opt/secrets/mynet-release-signing/` |
| 用 `tauri.key`（minisign）对 macOS `.pkg` 签名（生成 `.pkg.sig`） | **发布脚本（`mynet_desktop`）** | `sign-release.sh tauri-sign` 签 `.pkg`，供 `publish-ctl-release.sh` 上传 `tauri_updater_signature` |
| 打包前校验 `tips-kb.json` 与 `release-lock.json` 一致并随包内置 | **发布脚本（`mynet_desktop`）** | 防止构建阶段打包错版本 KB |
| macOS `latest.json` 改为指向整包 `.pkg` 并接受 `.pkg` 的 minisign 签名 | **必须改 PHP（`mynet_ctl`）** | 当前 `ReleaseService` 拒收 `.pkg` 且强制传独立 `tauri_updater_file`，`ManifestService::isAllowedTauriUpdaterArchive()` 仅放行 `.tar.gz`/`.tgz` |
| 接收、验签、落库与按渠道/版本分发 `release-manifest.json` + `.sig` | **必须改 PHP（`mynet_ctl`）** | 当前 CTL 无任何 `release-manifest` 路由、表结构与上传接口 |
| 发布门禁：manifest 产物完整性核对 + `tips-kb` 版本/SHA256 门禁 | **必须改 PHP（`mynet_ctl`）** | 服务端需确保 `release-manifest.json` 引用的全部平台产物已入 `releases` 且 `tips_kb` 与 CTL 现役/归档 KB 一致，否则拒收（422） |
| `tips-kb` 按版本归档与按版本查询支持 | **必须改 PHP（`mynet_ctl`）** | 当前 `KbController` 仅读工作树单一 `scripts/tips-kb/tips-kb.json`，无法按 release 绑定历史版本查询 |

#### B. `mynet_ctl` 具体端点设计
1. **现有端点改造**：
   - `POST /api/v2/releases`（`ReleaseController::store` → `ReleaseService::upload`）：
     - 对 `product=mynet`、`platform=darwin`、主文件为 `.pkg` 的上传：允许**仅传 `tauri_updater_signature`（对 `.pkg` 的 minisign 签名）而不传重复的 `tauri_updater_file`**，服务端自动将主文件 `filename`/`file_path`/`sha256` 复用写入 `tauri_updater_*` 列（避免 50MB `.pkg` 双份落盘）；仍严禁 `v1:` 签名写入 `tauri_updater_signature`。
     - Windows（`.exe` + `_updater.zip`）保持现有双文件上传契约不变。
   - `GET /d/{product}/latest.json?channel=stable|beta|dev`（`ManifestController::tauriLatest` → `ManifestService::getTauriUpdaterManifest`）：
     - `isAllowedTauriUpdaterArchive('darwin', $filename)` 放行 `.pkg`（对 `mynet` 优先/仅输出 `.pkg` 整包 URL `/d/mynet/mynet_darwin_<arch>_<ver>.pkg` 与对应 minisign `signature`），确保 RC4–RC12 与 RC13 均命中 `.pkg` 整包而非单壳 `.app.tar.gz`。
     - 继续严格过滤 `paused=true`、渠道越权、磁盘缺失或 `sha256` 篡改记录。
2. **新增 `release-manifest` 端点**：
   - `POST /api/v2/release-manifests`（`auth.token:release:upload`）：
     - 入参：`product`（默认 `mynet`）、`version`、`channel`（`stable|beta|dev`）、`is_stable`、`manifest`（`release-manifest.json` 文件）、`signature`（`.sig` 文件或 `v1:<key_id>:<b64>` 字符串）。
     - 校验门禁：① 预发布版本禁止发 `stable`；② schema=2 且 `product_version === version`、`channel` 一致；③ `signature` 满足 `v1:<key_id>:<b64>` 且通过内置 Ed25519 公钥（`ext-sodium`）验签；④ manifest 内各平台 `installer_file` / `sha256` 在 `releases` 表全部存在且哈希一致；⑤ `components.tips_kb.version` 与 `sha256` 命中 CTL 现役或已归档 `tips-kb.json`（不匹配返回 `422`）；⑥ 同 `(product, version)` 哈希与签名一致则幂等返回 `200`，否则 `409 Conflict`。
   - `GET /d/{product}/release-manifest.json?channel=stable|beta|dev`：返回渠道最新未熔断 manifest 原文（`application/json`，`Cache-Control: no-cache`，响应头附 `X-Manifest-Version`、`X-Manifest-SHA256`、`X-Manifest-Signature`）。
   - `GET /d/{product}/release-manifest.json.sig?channel=stable|beta|dev`：返回同版本对应 `.sig` 原文（`text/plain`）。
   - `GET /d/{product}/releases/{version}/release-manifest.json` 与 `.sig`：不可变版本固定路径。
3. **`tips-kb` 端点增强（`KbController`）**：
   - 保留 `GET /d/kb/tips-kb.json` 与 `.sha256` 向后兼容。
   - 新增 `GET /d/kb/releases/{version}/tips-kb.json`（及 `.sha256`）或在 `GET /d/kb/tips-kb.json?version=<ver>` 支持按版本查询归档快照，供版本门禁与指定版本回源校验。

#### C. `mynet_ctl` 数据与代码改动清单
- 新增迁移：`database/migrations/2026_12_17_000001_create_release_manifests_table.php`（表 `release_manifests`：`product`, `version`, `channel`, `is_stable`, `paused`, `manifest_sha256`, `signature`, `tips_kb_version`, `tips_kb_sha256`, `file_path`, `sig_path`, `uploaded_by`, `status`）。
- 新增模型与服务：`app/Models/ReleaseManifest.php`、`app/Services/Manifest/ReleaseManifestService.php`、`app/Http/Controllers/Api/V1/ReleaseManifestController.php`。
- 修改现有文件：`app/Services/Release/ReleaseService.php`、`app/Services/Manifest/ManifestService.php`、`app/Http/Controllers/Api/V1/KbController.php`、`routes/api.php`、`routes/web.php`。

#### D. `mynet_ctl` 测试用例（PHPUnit）
- 更新 `tests/Feature/TauriUpdaterContractTest.php`：
  - macOS `mynet` 上传 `.pkg` + minisign `tauri_updater_signature`（无独立 `tauri_updater_file`）成功，且 `/d/mynet/latest.json?channel=beta` 返回 `.pkg` URL 与 minisign `signature`、`/d/mynet/<pkg>` 可下载；
  - 仍拒收 `v1:` 签名填入 `tauri_updater_signature`、拒收 `paused` / 篡改 sha256 / 磁盘缺失 / 渠道越权。
- 新增 `tests/Feature/ReleaseManifestContractTest.php`：
  - 正常上传 `release-manifest.json` + Ed25519 `.sig` 并通过 `/d/mynet/release-manifest.json?channel=beta`、`.sig` 及 `/d/mynet/releases/{version}/release-manifest.json[.sig]` 读取一致；
  - 篡改 manifest 字节或伪造签名返回 `422`；
  - manifest 引用缺失或 sha256 不匹配的 release 产物返回 `422`；
  - `tips_kb.version` 或 `tips_kb.sha256` 与 CTL KB 不一致返回 `422`（门禁生效）；
  - 预发布版本发 `stable` 拒收；重复提交同哈希幂等 `200`、改内容冲突 `409`；`paused=true` 自动回退或 `404`。
- 扩展 `tests/Feature/TipsKbEndpointTest.php`：验证按版本查询 `tips-kb` 与 `X-KB-Version`/`X-KB-Checksum` 一致性。

### 7.3 其余三仓实施拆分
1. **`mynet_desktop`**：
   - 升级 `release-lock.json` 到 schema 2（显式 pin `agent`、`gui`、`gnb`、`utcd`、`tips_kb`）。
   - 新增 `scripts/build-release-manifest.py`（收集全平台二进制与安装器 `sha256`、输出 `release-manifest.json` 并调用 `mynet release-sign sign-file` 生成 `.sig`）。
   - 改造 `scripts/publish-ctl-release.sh`、`scripts/release_contract.py`、`scripts/sign-release.sh`、`.github/workflows/release.yml` & `scripts/verify-release-versions.sh`：严格校验各仓 `HEAD == release-lock.json`、tag 禁止 override、对 macOS `.pkg` 生成 minisign 签名并随 `POST /api/v2/releases` 提交（不再上传单壳 `.app.tar.gz`）、随后调用 `POST /api/v2/release-manifests` 发布并回读确认、同步上传到 GitHub Release。
   - 更新 `macos/build-pkg.sh`、`nsis/build-nsis.sh`、`macos/scripts/postinstall`：随包落 `share/tips-kb.json` 与 `share/release-manifest.json` + `.sig`，首次安装初始化 `conf/local/tips_kb.json`。
   - 更新 `app/src-tauri/src/updater.rs` & `lib.rs`：内嵌 Ed25519 公钥、启动发送 `client-hello`、将 Desktop 更新切换为整包安装器主路径、启动时检测 `manifest_aligned === false` 触发强制拉齐恢复页。
2. **`mynet_agent`**：
   - `Makefile` / `scripts/build-sources.sh`：注入 `GUICommit`、`GUITreeSHA256`、`MCPToolsDigest`；新增导出 `mcp tools-digest` 的确定性函数与单测。
   - `shared/tipskb`：新增 `VerifyFileSHA256()` 与离线基线初始化加载逻辑（断网从 `share/tips-kb.json` 兜底）。
   - `mynet/upgrade/`：实现 `release-manifest.json` 验签解析、全组件（含 `gnb`/`utcd`/`tips_kb`/`mynet_tray`/`desktop_shell`）备份与全量回滚、Desktop 整包安装事务（`ApplyDesktopBundle`）、`VerifyManifestAlignment()` 门禁。
   - `mynetd/localapi/upgrade_api.go` & `cmd/mynetd/upgrade_loop.go`：新增 `POST /api/v1/upgrade/client-hello`，扩展 `GET /api/v1/upgrade/status` 输出 `install_mode`、`manifest_aligned` 与全组件明细。
3. **`mynet_gui`**：
   - `UpdateEntry.vue` / `updateEntryLogic.ts`：接入 `manifest_aligned`、单入口主按钮、真实渠道、折叠只读全组件清单、升级完成后 `syncPublicKb({ force: true })` 与未对齐阻断提示。
   - 完成 `SHARED_FOLDER_TODO_20261216.md`（`listAvailablePeerShares()` 真实数据源 + 分页 + Vitest 单测）。

### 7.4 测试与发布验证清单
- **单元测试与契约测试**：
  - `mynet_ctl`：`php artisan test --filter='TauriUpdaterContractTest|ReleaseManifestContractTest|TipsKbEndpointTest'`。
  - `mynet_agent`：`release-manifest` Ed25519 验签/篡改拒收、`mcp tools_digest` 确定性、`tips-kb` 离线基线与 sha256 校验、全组件备份/失败全量回滚（模拟 `desktop_shell`/`gnb`/`utcd`/`tips_kb` 任一项失败）、`client-hello` 与 `manifest_aligned` 判定、`make check`。
  - `mynet_desktop`：`cargo test`（`updater.rs` 验签/整包路径/阻断恢复态）、`build-release-manifest.py` 单测、`verify-release-versions.sh`（模拟 lock 与 ref 漂移必须失败）。
  - `mynet_gui`：`updateEntryLogic.test.ts`（Desktop/Lite/未对齐阻断/真实渠道/全组件展示）、`peerSessionService.test.ts`、`vitest run` + `check:types` + `check:consistency` + `check:i18n` + `check:env`。
- **迁移与演练校验**：
  - 模拟 RC12 壳（配 `rc.11-byo` 旧 `mynetd`）访问 CTL `latest.json`：验证 `updater.check()` 解析 `.pkg` + minisign 成功并进入 `InstallerAvailable`，运行整包后 `/api/v1/upgrade/status` 返回 `manifest_aligned: true` 且 8 类组件 `sha256` 全部命中；
  - 模拟 `< 0.5.0-rc.4`（`v0.5.0-rc.1`）旧壳：验证手动下载整包安装路径可一次性拉齐，不会因自动更新损坏旧壳；
  - 模拟断网首次安装 RC13：验证 `GET /api/v1/kb/tips-kb.json` 返回预置 `v20261216.1` 且 sha256 校验通过；
  - 模拟安装中途取消/失败：验证回滚后全部 8 类组件均恢复到旧版，无半套残留。
