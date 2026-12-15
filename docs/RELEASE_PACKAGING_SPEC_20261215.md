# MyNet 发布打包、命名与版本规范（SSOT）

- **生效日期**：2026-12-15
- **适用范围**：`mynet_ctl`、`mynet_desktop`、`mynet_agent`（及独立组件仓 `mynet_gnb`、`mynet_utc`、`mynet_openwrt` 的边界约束）
- **定位**：本规范为 MyNet 发行产物命名、平台矩阵、扩展名、预发布通道、验签与自升级/卸载契约的单一事实来源（SSOT）。

## 1. 两层边界：主产品族 vs. 独立组件仓

### 1.1 主产品族（`mynet` Package 系列）
由 `mynet_desktop` 统一编排发布，共享同一套语义化版本号（`vX.Y.Z`）：

| 产品名（CTL `product`） | 定位与形态 | 组成内容 | 历史旧名（已迁入退役表，仅保留历史下载解析） |
| --- | --- | --- | --- |
| `mynet` | **完整桌面版**（Desktop） | Tauri 桌面壳 + 内嵌 WebUI + 托盘 + `mynet`/`mynetd`/`gnb*`/`utcd` | `mynet_desktop` |
| `mynet-lite` | **轻量版**（Lite） | `darwin`/`windows`：托盘 + 内嵌 `127.0.0.1:8096` WebUI；`linux`：无托盘，内嵌 `127.0.0.1:8096` WebUI | `mynet_lite` |
| `mynet-cli` | **纯命令行版**（CLI / Headless） | 瘦版 `mynetd`（无 `-tags embed`）+ `mynet` + `gnb*`（不含托盘与桌面壳） | `mynet_agent` |

### 1.2 独立组件仓（各自独立版本与节奏）
通过 `release-lock.json` 锁版本或由主包随包打入，不强行并入主产品族版本号：

- **`mynet_gnb`**（CTL `product=gnb`）：已对齐 `gnb_{platform}_{arch}_{ver}.{ext}`。
- **`mynet_utc`**（CTL `product=utc`）：独立构建与发布节奏，客户端需要时随包集成 `utcd`。
- **`mynet_openwrt`**（CTL `product=luci` + OpenWrt feed）：维护 `.ipk`/`.apk` 包树与 `versions.mk`，不进入桌面发布矩阵。

## 2. 产物命名与分隔符铁律

### 2.1 标准格式
```text
{product}_{platform}_{arch}_{ver}.{ext}
```

### 2.2 分隔符分工（防解析歧义）
- **字段之间**一律使用 **下划线 `_`**（`product` / `platform` / `arch` / `ver` 严格四段）。
- **字段内部**（如多词产品名 `mynet-lite`、`mynet-cli` 及 SemVer 预发布标签 `-beta.1`、`-rc.8`、`-dev.abc1234`）一律使用 **连字符 `-`**。
- **`{ver}` 严禁包含下划线 `_`**，确保 `parseFilename` 按 `_` 切分确定无歧义。

### 2.3 平台、架构与扩展名约束
- **`platform`**：`darwin` | `linux` | `windows` | `openwrt`
- **`arch`**（当前支持范围）：`amd64` | `arm64`
- **压缩归档扩展名**：
  - 非 Windows 平台（`darwin` / `linux` / `openwrt`）统一使用 **`.tgz`**（废弃 `.tar.gz` 混用）。
  - Windows 平台统一使用 **`.zip`**。
- **原生安装器扩展名**：
  - macOS：**`.pkg`**（如 `mynet_darwin_arm64_v0.5.0.pkg`、`mynet-lite_darwin_arm64_v0.5.0.pkg`）
  - Windows：**`.exe`**（NSIS 安装器，如 `mynet_windows_amd64_v0.5.0.exe`、`mynet-lite_windows_amd64_v0.5.0.exe`）
- **Tauri Updater 载荷**：独立存放于 `updater/` 子目录，不与主安装器混名：
  - macOS：`updater/mynet_darwin_{arch}_{ver}.pkg.app.tar.gz` + `.sig`
  - Windows：`updater/mynet_windows_{arch}_{ver}.exe.zip` + `.sig`

## 3. 平台 × 产品交付矩阵

`linux` 与 `openwrt` **不构建** `mynet`（Tauri Desktop）；`openwrt` **不构建** `mynet-lite`。

| 平台 | 架构 | `mynet`（Desktop） | `mynet-lite`（Lite） | `mynet-cli`（CLI） |
| --- | --- | --- | --- | --- |
| `darwin` | `arm64`, `amd64` | `.pkg`（+ `updater/*.app.tar.gz`） | `.pkg`, `.tgz` | `.tgz` |
| `windows` | `amd64`, `arm64` | `.exe`（+ `updater/*.exe.zip`） | `.exe`, `.zip` | `.zip` |
| `linux` | `amd64`, `arm64` | —（不构建） | `.tgz`（无托盘，内嵌 WebUI） | `.tgz`（瘦版无 WebUI） |
| `openwrt` | `amd64`, `arm64` | —（不构建） | —（不构建） | `.tgz`（或独立 SDK `.ipk`） |

## 4. 版本号与预发布通道（Channel）

- **严禁将 `beta` / `preview` / `rc` 写入 `{product}`**。
- 统一通过 **SemVer 预发布后缀** + **CTL `channel` / `is_stable`** 表达：

| 版本类型 | `{ver}` 格式示例 | CTL `channel` | CTL `is_stable` | 说明 |
| --- | --- | --- | --- | --- |
| 开发版 | `v0.5.0-dev.a1b2c3d` | `dev` | `0` | 非 tag 构建或内部联调 |
| 预览 / 候测版 | `v0.5.0-beta.1` / `v0.5.0-rc.8` | `beta` | `0` | GitHub prerelease + `beta.yml` |
| 正式稳定版 | `v0.5.0` | `stable` | `1` | 正式 tag + `release.yml` |

## 5. 签名、CTL 管理与客户端升级/卸载契约

1. **双层签名校验**：
   - 所有主产品产物（`mynet`、`mynet-lite`、`mynet-cli`）均由 `mynet release-sign` 生成 Ed25519 签名写入 `signatures.txt`，并随上传写入 CTL manifest；`product` 字段严格使用新名（参与签名载荷）。
   - Tauri Desktop 更新包额外使用 minisign 生成 `.sig`，发布到 CTL `/d/mynet/latest.json`。
2. **CTL 服务端兼容**：
   - `mynet_ctl` `ReleaseDomainService::PRODUCTS` 仅保留新名（`mynet`、`mynet-lite`、`mynet-cli` + `gnb`、`utc`、`proxy`、`luci`）；旧名（`mynet_desktop`、`mynet_lite`、`mynet_agent`、`tui`、`lua`）归入 `RETIRED_PRODUCTS`，历史下载 URL 仍可解析但不再作为活跃产品展示。
   - `/d/mynet/latest.json` 作为 Tauri Desktop 唯一默认更新端点（已移除旧 `mynet → tui` 别名冲突）。
3. **程序升级契约**：
   - **`mynet`（Desktop）**：通过 Tauri Updater 拉取 `/d/mynet/latest.json`，校验源路径前缀 `/d/mynet/` 与 minisign 签名。
   - **`mynet-lite` / `mynet-cli`**：`mynet update` 通过读取 `mynetd` Go buildinfo `-tags=embed` 自动识别本机形态（有 `embed` → `mynet-lite`，无 `embed` → `mynet-cli`），严禁跨形态混升；远端 MCP 运维与部署默认拉取 `mynet-cli`。
4. **程序安装与卸载契约**：
   - 统一由安装器/脚本委托 `mynet install` / `mynet uninstall` 管理系统服务（单一 owner）。
   - macOS 停服与卸载同时兼容清理旧 `com.mynet.mynetd` 与新 `club.mynet.mynetd` launchd 标签。
   - CLI 卸载同时清理 `mynet`、`mynetd`、`gnb*`、`utcd`（Windows 含 `wintun.dll`），保留 `conf/` 节点密钥与配置。
