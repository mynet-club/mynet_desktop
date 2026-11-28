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

### 阶段 2：体验增强与桌面能力补齐（后续规划）

在阶段 1 稳定运行后，逐步补齐对标 `mynet_tray` 的桌面体验能力：
1. **开机自启（登录时启动）**：集成 `tauri-plugin-autostart`，与 LaunchAgent / Windows Run 注册表状态同步，状态未知时显式标注而非猜测。
2. **加速子菜单与状态联动**：接入 `GET /api/v1/acceleration/status` 与 `PUT /api/v1/acceleration` + `POST /api/v1/acceleration/apply`，在托盘提供快捷加速开关与出口节点探活状态。
3. **虚拟 IP 一键复制 & 状态图标**：按连接态切换托盘模板图标（在线 / 降级 / 异常 / 离线），并在 `overlay_ip` 合法时提供快捷复制项。
4. **窗口状态记忆与网络断线恢复**：记忆窗口尺寸/位置；若运行中 `mynetd` 重启或断连，自动切回内置诊断页并在服务恢复后自动回到 `/gui/`。
5. **原生系统通知**：隧道异常、DNS 被外部覆写等关键事件通过系统通知提示，继续遵守文案脱敏与长度截断规则。

---

### 阶段 3：安装器整合与发布收敛（长期规划）

在阶段 2 经过真机验证并获得发布裁决后，再统一整合到安装包与 CI 流水线：
1. **CI 构建与签名公证**：在 `.github/workflows/` 新增独立 macOS（arm64/x64 Universal + Developer ID 公证）与 Windows（NSIS / MSI + 代码签名）构建任务，产出附带 `SOURCES.txt` 来源追溯。
2. **安装器协同**：评估与现有 `macos/build-pkg.sh`、`nsis/mynet-agent.nsi` 的打包形态（独立安装或替换 `mynet_tray`），统一升级迁移路径并处理 `club.mynet.tray` → `club.mynet.desktop` 的自启项清理。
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
