# mynet_desktop-V2

MyNet 非 OpenWrt 平台适配层：安装 · 系统服务 · 打包。

与 **`mynet_openwrt`** 对等，一平台一份。

| 做 | 不做 |
|---|---|
| systemd / launchd / Windows 计划任务 | 业务逻辑（归 mynetd / mynet） |
| 二进制布局与 PATH、conf 模板、logrotate | WebUI 业务（归 mynet_web） |
| 安装器：tgz 布局 / macOS .pkg+.dmg / Windows NSIS .exe | 长期保留 Node 客户端 |

产物命名：**`mynet_agent_*`**（不是 `agent_*`）。

## 三种客户端形态

| 形态 | 组件 | 交互方式 | 适用场景 |
|---|---|---|---|
| **MyNet Desktop**（桌面完整版） | `app/`（Tauri v2） + `mynetd` | 独立应用窗口 + 系统托盘，所有页面在 App 内响应 | 常规 macOS / Windows 桌面用户 |
| **MyNet Lite**（轻量托盘版） | `mynet_tray` + `mynetd` | 无独立 WebView 窗口、低内存驻留托盘，按需在浏览器打开面板 | 开发者、低资源桌面环境 |
| **MyNet Agent**（无头服务版） | `mynet` + `mynetd` | 无图形依赖，配合 Nginx 反代 WebUI 或 OpenWrt LuCI 管理 | Linux 服务器、OpenWrt 路由器 |

## 三平台安装器

| 平台 | 产物 | 入口 |
|---|---|---|
| Linux（Agent） | `.tgz`（`mynet_agent make dist`） | 解压 + `sudo ./mynet install` |
| macOS（Agent + Lite） | `.dmg` → `.pkg` | `make pack-dmg` |
| Windows（Agent + Lite） | `.exe`（NSIS） | `make pack-nsis` |
| macOS / Windows（Desktop） | Tauri `.app` / `.dmg` / `.msi` | `make app-build` |

完整安装/卸载/排障见 **[docs/INSTALL.md](docs/INSTALL.md)**。

```bash
# 前置：先出二进制
cd ../mynet_agent && make dist

# 打 Agent / Lite 安装器
cd ../mynet_desktop
make pack-linux   # 校验 tgz
make pack-pkg     # macOS .pkg
make pack-dmg     # macOS .dmg
make pack-nsis    # Windows .exe

# 打 Desktop 完整版（Tauri v2）
make app-check    # Rust 单元测试
make app-build    # 构建 MyNet Desktop 应用包
```

**CI 自动发版**：push tag `v*` 或手动跑 `Release Installers` workflow
（`.github/workflows/release.yml`）—— 编二进制 → 打三平台安装器 → GitHub Release。

## 目录

```
app/              MyNet Desktop（Tauri v2 桌面完整版：窗口 + App 内响应托盘）
nsis/             Windows 安装向导（mynet-agent.nsi；服务登记委托 mynet install）
macos/            pkg/dmg 构建脚本 + postinstall
scripts/          install-linux.sh · check.sh
docs/INSTALL.md   安装指南（三平台）
.github/workflows/  CI 门禁 + 发版流水线
```

## 开发

```bash
make check          # guard + lint + test
make install-hooks
```

## 文档

`mynet_ctl/docs/knowledge-base/repo-migration.md`（§2 各项目决策）· `dev-plan.md`（E-7）
