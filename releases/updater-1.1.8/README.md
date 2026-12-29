# Desktop 与 Lite 在线更新 1.1.8

此锁仅用于 Beta 组件增量发行。沿用 rc.24 安装器，不改已有安装器或历史身份包。使用 scripts/package-release-v2.py build --lock releases/updater-1.1.8/release-lock.json 生成签名索引。通过 scripts/publish-v2-10020.sh 的第三个参数 updater-1.1.8 选择同一把发行锁。

- 先独立升级 Updater，再更新 Agent 与 GUI，重新检查后更新已安装的 Desktop 或 Lite 托盘。完整版托盘随 Desktop。
- 使用 mynet-pack -online-shell -shell-source 生成新包。macOS 传入签名完整的 .app，Windows 传入对应的可执行文件。构建元数据 +online.1 用于区分同版本的安装器身份包。应用运行版本仍为 0.5.0-rc.24。
- 只允许受管原生安装。macOS 应用签名和团队标识必须匹配。Windows 当前支持默认 Program Files 路径和活动控制台会话。LuCI 保持原生安装方式。
- 新版启动失败时事务恢复上一代。发布异常时暂停受影响的候选并用更高序号重发签名索引，保留历史制品与撤销记录。
