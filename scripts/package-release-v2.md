# 分包与组合发布

`package-release-v2.py` 汇总构建机签好的小包。输入使用 `mynet_agent/scripts/package-v2.sh` 的产物目录。工具使用 Python 3.11、OpenSSL 3 和 curl。

## 一键发布桌面 beta 小包

在本机 `mynet_desktop` 目录执行。下例按发行锁检出 Agent、GUI 和静态链接的 Xfer。指定的本地分支或提交也必须与锁一致。

```sh
scripts/release-small-beta.sh "$(jq -er .agent.version release-lock.json)"
```

使用环境中的 CTL_TOKEN 或由 CTL_TOKEN_FILE 指向的本地发布凭据。脚本从本机同步独立快照，在 100.20 上测试、打包、签名和上传，再校验 beta 索引及全部六个产物。目标包括 macOS 和 Linux 的 arm64、amd64，Windows amd64，以及通用 GUI。脚本仅查询本机更新计划，不安装更新，不推送 Git 分支或标签。

若编译机访问 CTL 返回 HTTP 410 而本机正常，设置 `MYNET_LOCAL_PUBLISH=1` 执行同一命令。本机获取通道索引，并在构建后取回签名产物和公钥执行上传及回读。构建、校验、签名仍在 100.20 上完成。

若上传中断，使用输出中的 `scripts/release-small-beta.sh --resume <暂存目录>` 续发同一份签名产物。已发布的版本号不可重复使用。

## 上传桌面原生安装器（Windows `.exe` / macOS `.pkg`）

`release-small-beta.sh` 只发布组件小包（`mynet-agent` + `mynet-gui`），不包含桌面安装器。产出的 `.exe` / `.pkg` + `.sig` 使用以下脚本单独上传并回读校验（实际路径为 `/d/v2/{edition}/installers/{file}`，**不是** `/d/v2/mynet-desktop/installers/`）：

```sh
scripts/publish-desktop-installer.sh \
  --edition mynet \
  --file dist/mynet_windows_amd64_v0.5.0-rc.16.exe \
  --sig dist/mynet_windows_amd64_v0.5.0-rc.16.exe.sig
```

## 从 100.20 直接发布

本机通过 rsync 同步源码到编译机。在 100.20 构建并签名，将暂存目录保留在 `/opt/mynet-club/artifacts/` 下。回到本机的 `mynet_desktop` 目录运行以下命令，参数是编译机上的绝对路径。

```sh
# 发布或续发，使用本机环境中的 CTL_TOKEN
scripts/publish-v2-10020.sh publish "$STAGE"

# 已发布版本的只读核验，无需 CTL_TOKEN
scripts/publish-v2-10020.sh verify "$STAGE"
```

入口只向编译机同步发布脚本。上传和回读都由 100.20 直接访问 CTL。本机只用客户端在线升级本机需要的包。核验会检查当前通道和指定序号的清单、签名以及本次暂存的产物。通道已切换到更新版本时，旧暂存目录不能通过当前通道核验。

断线后用相同目录续发，已匹配的索引无需重复提交。需要重新打包时，使用新构建 ID 和新暂存目录，重新生成归档及签名。

## 组件版本与在线更新

产品版本使用 `product_version`，桌面壳和托盘随原生安装器更新，LuCI 使用自身版本和原生包修订号。Xfer 随 Agent 静态链接，构建和签名时同时校验其提交及 Cargo 版本。GUI 使用独立的 `gui.version`，平台矩阵只生成一份 `any_all/mynet-gui`，所有目标共用该构建 ID。不得取所有组件中的最大版本作为产品版本。

全量在线升级时，将 `platform-matrix-summary.json` 的分包及 OpenWrt fragment 的分包按各自输出目录转换为相对计划的路径。每个分包在整个计划中只列一次。为每个产品提供原有签名索引与递增序号，保留撤销记录。先准备 `mynet-updater`，再登记 Agent、GUI、GNB、UTC 的独立索引。只更新 Agent 与 GUI 时才使用上方小包脚本。新包与安装器在 build、verify-stage 和 publish 时使用同一份冻结锁，旧索引内历史候选保留原版本。

## 构建计划

单包索引发布可只提供 `packages` 和索引头。下面的计划同时生成 Linux CLI 安装器与离线介质。路径相对于计划文件。用实际产物里的 build ID 替换示例值。续发时增加 `sequence`，并在 `previous_indexes` 中提供当前已签名索引的本地副本及同名 `.sig`。

```json
{
  "channel": "beta",
  "sequence": 2,
  "issued_at": "2026-12-18T08:00:00Z",
  "expires_at": "2026-12-25T08:00:00Z",
  "packages": ["agent", "gnb", "updater", "utc-client"],
  "previous_indexes": {"mynet-agent": "previous/mynet-agent.json"},
  "bundle": {
    "edition": "mynet-cli",
    "release_version": "0.5.0-rc.15",
    "sequence": 2,
    "target": {"os": "linux", "arch": "amd64", "libc": "glibc"},
    "recommended": {
      "mynet-agent": "build-agent",
      "gnb": "build-gnb",
      "utc-client": "build-utc-client",
      "mynet-updater": "build-updater"
    }
  }
}
```

```sh
scripts/package-release-v2.py build --lock release-lock.json --spec "$PLAN" --out "$STAGE" --key "$RELEASE_KEY_FILE"
scripts/package-release-v2.py verify-stage --lock release-lock.json --stage "$STAGE" --pub "$RELEASE_PUBLIC_KEY_FILE"
sh scripts/publish-ctl-release.sh --package-v2 --lock release-lock.json --stage "$STAGE" --ctl "$CTL_URL" --pub "$RELEASE_PUBLIC_KEY_FILE"
```

构建阶段验证签名包、候选和签名清单的绑定，输出新目录。网络中断时，使用同一个目录重跑 publish，保留原签名和归档字节。publish 从环境读取 `CTL_TOKEN`，先验签和预检远端，再上传并回读产物，随后登记产品索引，最后切换组合基线。组合安装器使用独立的 `/d/v2/{edition}/installers/` 下载路径，无须登记到旧客户端使用的发行表。Windows 和 macOS 原生安装器使用对应构建任务的产物，并在计划的 `bundle.installer` 指向文件。

Linux CLI 安装器包含 `install.sh` 和从签名 updater 小包引导的可执行文件。验签并解包后，在安装器目录运行 `sh install.sh /opt/mynet`。同目录中的 `packages/` 提供安装需要的签名小包。离线 `.bundle` 同时提供签名组合基线、签名产品索引、安装器和小包，供离线导入验证使用。

使用同一阶段目录对独立 SQLite 及回环 HTTP 中的真实 CTL 做发布和重试验收。

```sh
sh scripts/test-package-release-ctl.sh "$STAGE" "$RELEASE_PUBLIC_KEY_FILE" /path/to/mynet_ctl
```

测试 CTL 需要已安装 Composer 依赖及 PHP SQLite 和 sodium 扩展。使用临时数据库、临时存储及临时上传令牌。请给测试工具提供用于签署该阶段的测试公钥。

## GNB 内部候选来源

两个 V2 矩阵共用 `release-lock.json` 中的 `gnb_channels.beta`。从 `mynet_gnb_main` 的 checkout 校验发行表，按 source 导出 1.7.0-beta-rc.1，协议仍为 1.7.0。只允许内部验证，保留历史 Stable 回滚来源。桌面和 OpenWrt 使用同一对提交，禁止使用已撤回的 1.7.0.1。

`checkout` 固定构建脚本和渠道表所在的提交，`source` 固定渠道表导出的产品源码。编译机使用其他目录时用 `MYNET_GNB_ROOT` 指向与 checkout 一致的 Git 工作树，必须具备 source 对象和校验所需历史。仅预览计划时允许缺少默认工作树，此时会明确提示未校验来源。指定 `--gnb-version` 只能复述渠道版本。

## 全平台 AMD64 / ARM64 分包矩阵

本阶段统一覆盖 `linux`、`openwrt`、`darwin`、`windows` 四个平台的 `amd64` 与 `arm64` 架构，单一事实源为 `scripts/platform-matrix.json`，编排入口为 `scripts/build-v2-platform-matrix.sh`：

```sh
# 预览全平台矩阵与本机交叉编译工具链就绪状态（无须编译）
sh scripts/build-v2-platform-matrix.sh --plan

# 按平台/架构/分包过滤构建
sh scripts/build-v2-platform-matrix.sh \
  --version "$(jq -er .product_version release-lock.json)" --channel beta --os linux --arch "amd64 arm64" \
  --packages "mynet-agent mynet-updater gnb utc-client" \
  --out /tmp/plat-rc16 --key "$RELEASE_KEY_FILE"
```

OpenWrt 目标自动委派给下方的 `scripts/build-v2-openwrt-matrix.sh`（按 `sdk_series` 与 `abi` 细分）。

## OpenWrt 多架构矩阵构建

OpenWrt 统一发行矩阵由 `scripts/openwrt-matrix.json` 定义，统一构建入口为 `scripts/build-v2-openwrt-matrix.sh`：

```sh
# 预览 P0/全量矩阵与本机 SDK 就绪状态（无须编译）
sh scripts/build-v2-openwrt-matrix.sh --plan --all

# 构建 P0 矩阵（x86_64 / aarch64_generic / aarch64_cortex-a53），按 (series, goarch) 复用共享分包，
# 按真实目标 SDK 生成原生 .ipk/.apk 并产出 openwrt-matrix-fragment.json
sh scripts/build-v2-openwrt-matrix.sh \
  --version "$(jq -er .product_version release-lock.json)" --channel beta --series "23.05 24.10 25.12" \
  --priority P0 --skip-missing-sdk --out /tmp/owrt-rc16 --key "$RELEASE_KEY_FILE"
```

规则与验收口径见 `mynet_ctl/docs/knowledge-base/spec/openwrt-release-matrix.md`。

### macOS 本地隔离验证

在隔离工作区核对上面的 Beta 来源锁。只验证组件时选择 `--os darwin --arch "arm64 amd64" --packages gnb --gnb-version 1.7.0-beta-rc.1`，宿主版本单独传入。仅内部测试在这一条构建命令前设置 `MYNET_GNB_TEST_ADHOC=1`，并使用临时测试包密钥。Darwin 原生构建为每个目标创建临时工具目录，对四个程序分别检查单一架构，执行 strip、临时签名和严格验签。Linux 交叉构建沿用 osxcross 和 rcodesign。两种路径的测试包都不得进入发布索引。

Mach-O 临时签名只供本地执行。包签名、原版升级器信任、Apple 分发签名和公证须分别核验。不要用测试信任替换在用信任。已装同版本异构建时保留拒绝结果，不强制覆盖。

### GUI 发布前回归检查

向正式 CTL 发布含 mynet-gui 的 v2 制品时，单包和整版均须通过以下检查。工作站需要 OpenSSL 3、Python Playwright 1.48 以上和 Chromium（python3 -m playwright install chromium）。

1. 在 gui-regressions.json 维护历史缺陷、修复提交和预期行为。每项在 gui-regression.py 的 CHECKS 中注册同名断言，顺序一致。新增缺陷先用旧签名包验证可复现，再用修复包验证通过。
2. 发布器验签后，在 Chromium 中加载待发布归档中的 /gui/lite，用模拟接口分别验证完整与部分设备清单。禁止连接真实用户数据。缺依赖、清单不匹配、断言失败或包摘要不一致均阻断上传。

通过 publish-v2-10020.sh 发布时，工作站从编译机取回 GUI 制品和公钥，自动测试并将结果传入本次独立临时目录，远端按 SHA-256、检查项和两种场景核对。直接在源码目录运行 package-release-v2.py publish 时自动执行同一测试。verify-only 仅回读。单独验证可运行

```sh
python3 scripts/gui-regression.py "$GUI_PACKAGE_DIR" --pub "$PUBLIC_KEY" --receipt "$TEMP_DIR/result.json"
```

GUI 2.2.0-rc.30 使用 releases/gui-rc30/release-lock.json，远程发布脚本第三参数为 gui-rc30。后续版本需使用对应的新锁文件。
