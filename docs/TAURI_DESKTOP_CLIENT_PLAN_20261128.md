# MyNet Desktop — Tauri v2 桌面客户端三阶段技术方案

- **日期**：2026-11-28
- **适用仓库**：`mynet_desktop`（旁路目录 `mynet_desktop/app/`）
- **定位**：在不干扰现有 `mynet_agent`、`mynet_gui` 与 `mynet_desktop` 安装器/打包流水线的前提下，落地基于 Tauri v2 的原生桌面壳 + 融合系统托盘客户端。

---

## 1. 背景与目标

当前桌面形态由系统常驻守护进程 `mynetd`（监听本机 `127.0.0.1:8096`，内置 `mynet_gui` Quasar SPA `/gui/`）与独立托盘程序 `mynet_tray` 构成。用户访问管理界面需跳转外部浏览器，存在标签页分散、入口割裂与窗口体验不一致的问题。

引入 Tauri v2 桌面客户端的目标：
1. **原生窗口承载 `/gui/`**：复用 `mynetd` 本机 `8096` 同源 SPA，零重复开发前端业务页面。
2. **融合系统托盘**：托盘菜单与原生主窗口合二为一，点击托盘入口直接唤起/切换主窗口路由（`/gui/`、`/gui/diagnostics`、`/gui/acceleration`）。
3. **零 Node.js 依赖**：仅维护极简静态启动页 `app/ui/index.html` + 纯 Rust 壳代码，避免在 `mynet_desktop` 引入第二套前端构建链。
4. **严格零打扰红线**：阶段 1 完全旁路，不动现有 `mynet_agent`、`mynet_gui`、`macos/`、`nsis/`、`scripts/check.sh`、`.github/workflows/` 及 `pack-*` 目标；独立 Bundle ID（`club.mynet.desktop`）与产品名（`MyNet Desktop`），与现有 `MyNet.app`（`club.mynet.tray`）和平共存。

---

## 2. 本机 8096 契约对齐（SSOT）

客户端严格对齐 `mynet_agent/cmd/mynet_tray` 与 `mynetd` 的本机 API 契约：

| 契约项 | 规范 |
| :--- | :--- |
| 默认地址 | `127.0.0.1:8096`，支持 `MYNET_LOCAL_API` 环境变量覆盖 |
| Origin 头 | 所有发往本机 API 的 HTTP 请求必须携带 `Origin: http://<base>` |
| 节点状态探针 | `GET /api/v1/node-status`（读上限 4MB），严格做**三态判定**：<br>1. **服务未起**（连接失败/超时）<br>2. **响应异常**（非 200 / 非法 JSON / `success != true` / 缺 `data`）<br>3. **节点事实**（`RUNNING` / `DEGRADED` / `FAILED` / `STOPPED` + `process_up` + `overlay_ip` + `one_line`） |
| 隧道启停 | 固定 `POST /api/v1/command`，请求体 `{"argv": ["service", "start"]}` 或 `{"argv": ["service", "stop"]}`；**不打** `/api/v1/config/connect`，**不写死驱动名** |
| 面板路由 | 主面板 `/gui/`、诊断 `/gui/diagnostics`、网络加速 `/gui/acceleration` |
| 退出语义（阶段 1） | 托盘「退出客户端」仅执行 `app.exit(0)`，**绝不停止后台 `mynetd` 服务** |

---

## 3. 三阶段演进路线

### 阶段 1：旁路 MVP（本次落地）

**范围与交付**：
- 新增独立目录 `mynet_desktop/app/`（`ui/index.html` + `src-tauri/`），零 Node.js 依赖。
- 复用仓库现有图标资源：`../../assets/icon.png`、`../../assets/AppIcon.icns`、`../../nsis/app.ico`。
- 冷启动加载本地 `ui/index.html`，通过 Rust command `probe_local_api` 探活 `8096`：
  - 就绪后整页跳转 `http://<base>/gui/` 进入同源上下文；
  - 未就绪时展示诊断提示、重试按钮与「在浏览器中打开」按钮。
- 单实例锁（`tauri-plugin-single-instance`）：二次启动自动唤起并聚焦已有主窗口。
- 窗口关闭与导航约束：
  - 关闭按钮 `prevent_close` 并 `hide()` 至托盘，不退出进程；
  - `on_navigation` 白名单仅放行 `tauri://`、`tauri.localhost` 与本机 `8096`（含 `MYNET_LOCAL_API` 覆盖地址），其余外链一律拦截并转交系统默认浏览器打开。
- 融合托盘菜单（每 3 秒后台轮询更新）：
  - 只读状态行（含状态与合法 `overlay_ip`）
  - 连接隧道 / 断开隧道（动态合并项）
  - 打开主面板（`/gui/`）
  - 查看诊断（`/gui/diagnostics`）
  - 网络加速（`/gui/acceleration`）
  - 在浏览器中打开
  - 重新加载页面
  - 退出客户端（仅 `app.exit(0)`）
- 仓库配套：
  - `.gitignore` 追加 `app/src-tauri/target/` 与 `app/src-tauri/gen/`，满足 `guard.sh` C4 红线；
  - `Makefile` 末尾追加独立目标 `app-check`、`app-dev`、`app-build`。

**验收标准**：
- `make check` 通过（既有 guard / lint / test 全绿）；
- `make app-check` 通过（`cargo test` 全绿，覆盖三态判定、Origin 头、命令契约、导航白名单）。

---

### 阶段 2：体验增强与桌面能力补齐（本次推进）

在阶段 1 稳定运行后，补齐对标 `mynet_tray` 的核心桌面体验能力（继续零打扰既有安装器与流水线）：
1. **开机自启（登录时启动）**：集成 `tauri-plugin-autostart`，与 LaunchAgent / Windows Run 状态同步；读取失败时显式标注「登录时启动（状态未知）」，绝不用未勾选冒充已关闭。
2. **加速子菜单与状态联动**：接入 `GET /api/v1/acceleration/status`、`POST /api/v1/acceleration/install`、`PUT /api/v1/acceleration`（`enabled` 与 `dns_enabled` 同步下发）与 `POST /api/v1/acceleration/apply`，在托盘提供快捷加速开关、DNS 状态行、出口节点探活摘要与管理入口（`/gui/acceleration`）。
3. **虚拟 IP 一键复制**：仅认结构化字段 `overlay_ip`（经 `IpAddr` 严格校验），合法时在托盘启用「复制虚拟 IP」并写入系统剪贴板。
4. **网络断连自动回诊断页与自动恢复**：运行中若连续 2 轮（6 秒）探测到 `mynetd` 离线且主窗口停留在 `/gui/...`，自动切回内置诊断页；诊断页每 5 秒自动静默探活，服务恢复后自动无缝回到 `/gui/`。

---

### 阶段 3：双形态分发与安装器整合（长期规划）

确立**双形态产品矩阵**，保留 Go 版 `mynet_tray` 不删除，两套形态共享同一套本机 `8096` API 契约：
- **无头 / 轻量版（Agent / Lite）**：`mynet` + `mynetd` + 可选 Go `mynet_tray`（零 WebView 依赖、体积极小，适用于服务器、路由与轻量终端）。
- **Desktop 完整版**：`mynet` + `mynetd` + Tauri v2 `MyNet Desktop`（原生窗口 + 融合托盘，面向主流桌面用户）。

在此定位下推进发布收敛：
1. **CI 构建与签名公证**：在 `.github/workflows/` 新增独立 macOS（arm64/x64 Universal + Developer ID 公证）与 Windows（NSIS / MSI + 代码签名）Desktop 构建任务，产出附带 `SOURCES.txt` 来源追溯。
2. **安装器协同**：在 `macos/` 与 `nsis/` 中提供 Desktop 版打包目标，与轻量版安装包清晰分流，并在同机切换时妥善处理 `club.mynet.tray` 与 `club.mynet.desktop` 的自启项共存/切换。
3. **在线更新与渠道管理**：对接 `tauri-plugin-updater` 签名更新清单，与 `mynetd` 版本兼容矩阵联动校验。

---

## 4. 目录布局（阶段 1）

```text
mynet_desktop/
├── .gitignore                                   # 追加 app/src-tauri/target/ 与 app/src-tauri/gen/
├── Makefile                                     # 末尾追加 app-check / app-dev / app-build
├── docs/
│   └── TAURI_DESKTOP_CLIENT_PLAN_20261128.md    # 本文档
└── app/
    ├── ui/
    │   └── index.html                           # 零依赖静态冷启动探活/诊断页
    └── src-tauri/
        ├── Cargo.toml                           # 纯 Rust 依赖清单
        ├── build.rs                             # tauri-build 脚本
        ├── tauri.conf.json                      # Bundle ID: club.mynet.desktop，复用仓内图标
        ├── capabilities/
        │   └── default.json                     # Tauri v2 最小权限集
        └── src/
            ├── main.rs                          # 二进制入口
            ├── lib.rs                           # 应用装配、单实例、窗口事件、IPC 命令
            ├── local_api.rs                     # 8096 契约、Origin 头、三态判定、隧道启停、单测
            ├── navigation.rs                    # on_navigation 白名单判定与单测
            └── tray.rs                          # 融合托盘菜单与 3 秒后台轮询
```

---

## 5. 风险与约束核对

- **不触碰既有门禁与产物**：`scripts/check.sh`、`macos/`、`nsis/`、`.github/workflows/` 保持零变更；`app/src-tauri/target/` 与 `app/src-tauri/gen/` 已加入 `.gitignore`，不会触发 `guard.sh` C4 产物拦截。
- **端口防漂移（guard.sh C2）**：所有非测试源码中 `mynetd` 本机 API 默认端口唯一锚定 `8096`。
- **并发与主线程安全**：所有本机 HTTP 探活与 `POST /api/v1/command` 均在独立后台线程执行，绝不阻塞 Tauri 主事件循环。
