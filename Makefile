# MyNet repo 门禁 —— 统一入口
# 用法：make lint | make test | make guard | make check | make install-hooks
#       make pack-pkg | pack-dmg | pack-nsis | pack-linux | pack-all
# 语言：平台适配脚本 + 安装器

.PHONY: lint test guard check install-hooks pack-linux pack-pkg pack-dmg pack-nsis pack-all

lint:
	@sh scripts/check.sh lint

test:
	@sh scripts/check.sh test

guard:
	@echo "▸ guard（安全红线）"
	@sh .githooks/guard.sh

check: guard lint test
	@echo "✓ check 通过"

install-hooks:
	@git config core.hooksPath .githooks
	@chmod +x .githooks/*
	@echo "✓ hooks 已安装（core.hooksPath = .githooks）"

# ── 打包（E-7）────────────────────────────────────────────────
#
# 前置：mynet_agent 侧先 `make dist`，产物在
#   ../mynet_agent/dist/mynet-cli_{platform}_{arch}_{version}/
# 本目录的 pack-* 只负责「把二进制变成可双击的安装器」。
#
# 版本从产物目录取，也可 VERSION=… 覆盖。

AGENT_DIST ?= ../mynet_agent/dist
DIST       ?= dist

pack-linux:
	@echo "▸ pack-linux（校验 tgz 布局；真包在 mynet_agent 的 make dist）"
	@test -d "$(AGENT_DIST)" || { echo "✗ 缺 $(AGENT_DIST) —— 先在 mynet_agent 跑 make dist"; exit 1; }
	@ls "$(AGENT_DIST)"/mynet-cli_linux_*.tgz >/dev/null 2>&1 || { echo "✗ 没有 linux tgz"; exit 1; }
	@for f in "$(AGENT_DIST)"/mynet-cli_linux_*.tgz; do \
		echo "  $$f"; \
		tar -tzf "$$f" | grep -E '/(mynet|mynetd)$$' >/dev/null || { echo "✗ $$f 里没有 mynet/mynetd"; exit 1; }; \
	done
	@echo "✓ linux tgz 布局 OK（安装流程见 docs/INSTALL.md）"

pack-pkg:
	@echo "▸ pack-pkg（macOS .pkg）"
	@command -v pkgbuild >/dev/null 2>&1 || { echo "✗ 需要 macOS 的 pkgbuild"; exit 1; }
	@for d in "$(AGENT_DIST)"/mynet-cli_darwin_*; do \
		[ -d "$$d" ] || continue; \
		case "$$d" in *.tgz|*.zip) continue ;; esac; \
		ver=$$(basename "$$d" | sed -n 's/.*_\(v[^_]*\)$$/\1/p'); \
		[ -n "$$ver" ] || ver=$(or $(VERSION),v0.0.0-dev); \
		sh macos/build-pkg.sh "$$d" "$$ver" || exit 1; \
	done

pack-cli:
	@echo "▸ pack-cli（命令行版 Agent：mynet + mynetd + gnb + 安装脚本）"
	@test -n "$(GNB_DIR)" || { echo "✗ 需要传 GNB_DIR=/path/to/gnb"; exit 1; }
	@for d in "$(AGENT_DIST)"/mynet-cli_*; do \
		[ -d "$$d" ] || continue; \
		case "$$d" in *.tgz|*.zip|*.tar.gz) continue ;; esac; \
		base=$$(basename "$$d"); \
		rest=$${base#mynet-cli_}; \
		plat=$${rest%%_*}; tmp=$${rest#*_}; arch=$${tmp%%_*}; ver=$${tmp#*_}; \
		case "$$plat" in darwin|linux|windows) ;; *) continue ;; esac; \
		sh cli/build-cli.sh "$$d" "$$plat" "$$arch" "$$ver" || exit 1; \
	done

pack-dmg: pack-pkg
	@echo "▸ pack-dmg（macOS .dmg）"
	@command -v hdiutil >/dev/null 2>&1 || { echo "✗ 需要 macOS 的 hdiutil"; exit 1; }
	@for p in $(DIST)/mynet-lite_darwin_*.pkg $(DIST)/mynet_darwin_*.pkg; do \
		[ -f "$$p" ] || continue; \
		sh macos/build-dmg.sh "$$p" || exit 1; \
	done

pack-nsis:
	@echo "▸ pack-nsis（Windows .exe）"
	@command -v makensis >/dev/null 2>&1 || { echo "✗ 需要 makensis（brew install makensis）"; exit 1; }
	@found=0; \
	for d in "$(AGENT_DIST)"/mynet-cli_windows_*; do \
		[ -d "$$d" ] || continue; \
		case "$$d" in *.tgz|*.zip) continue ;; esac; \
		[ -f "$$d/mynet.exe" ] || { echo "  ⚠ 跳过 $$d（缺 mynet.exe）"; continue; }; \
		found=1; \
		ver=$$(basename "$$d" | sed -n 's/.*_\(v[^_]*\)$$/\1/p'); \
		[ -n "$$ver" ] || ver=$(or $(VERSION),v0.0.0-dev); \
		sh nsis/build-nsis.sh "$$d" "$$ver" || exit 1; \
	done; \
	[ "$$found" = 1 ] || { echo "✗ 没有可用的 windows 产物目录"; exit 1; }

pack-all: pack-linux
	@-$(MAKE) --no-print-directory pack-pkg
	@-$(MAKE) --no-print-directory pack-dmg
	@-$(MAKE) --no-print-directory pack-nsis
	@echo "✓ pack-all 完成（平台工具缺失的会跳过并打印原因）"
	@ls -la $(DIST) 2>/dev/null || true

# ── Tauri v2 桌面客户端（阶段 1 旁路 MVP）──────────────────────
.PHONY: app-check app-dev app-build app-index-guard clean-launcher-dupes clean-launcher-dupes-apply pack-windows-all pack-darwin-all pack-linux-all release-linux release-windows release-darwin release-all upload

AGENT_DIR ?= ../mynet_agent
GNB_DIR   ?= ../mynet_gnb_main

# target/ 里的 .app 会被 Spotlight 索引，于是「启动器（Spotlight）」里与
# /Applications 的安装版同名并列出现两个 MyNet Desktop。构建前先放索引豁免标记，
# 让 cargo 产物从第一次落盘起就不进 Spotlight（已有旧索引用 clean-launcher-dupes 清）。
APP_TARGET_DIR ?= app/src-tauri/target

app-index-guard:
	@mkdir -p "$(APP_TARGET_DIR)"
	@touch "$(APP_TARGET_DIR)/.metadata_never_index"

app-check: app-index-guard
	@echo "▸ app-check（Tauri Rust 单元测试）"
	@cd app/src-tauri && cargo test

app-dev: app-index-guard
	@echo "▸ app-dev（Tauri 开发模式）"
	@cd app/src-tauri && cargo tauri dev

app-build: app-index-guard
	@echo "▸ app-build（Tauri 打包构建）"
	@cd app/src-tauri && cargo tauri build

# 清掉「启动器里两个 MyNet Desktop」：默认只列出会做什么，--apply 才删本仓构建产物。
clean-launcher-dupes:
	@sh scripts/clean-launcher-dupes.sh

clean-launcher-dupes-apply:
	@sh scripts/clean-launcher-dupes.sh --yes

# ── 随仓多包入口（构建机 runner 与本机共用）──────────────────────
# Windows / macOS 依次产出 Agent（命令行瘦版）+ Lite（托盘+WebUI）+ Desktop（Tauri 桌面）三包
# Linux 依次产出 Agent（命令行瘦版）+ Lite（内置 WebUI，无托盘）两包
pack-windows-all:
	@set -eu; \
	ARCH="$${ARCH:-amd64}"; \
	case "$$ARCH" in \
		amd64) RUST_TARGET="x86_64-pc-windows-msvc" ;; \
		arm64) RUST_TARGET="aarch64-pc-windows-msvc" ;; \
		*) echo "✗ 不支持的 Windows 架构: $$ARCH（支持 amd64|arm64）" >&2; exit 2 ;; \
	esac; \
	VER="$(VERSION)"; [ -n "$$VER" ] || VER=$$(git -C "$(AGENT_DIR)" describe --tags --always); \
	STAGE="$(AGENT_DIR)/dist/mynet-cli_windows_$${ARCH}_$$VER"; \
	DESKTOP_EXE="app/src-tauri/target/$$RUST_TARGET/release/mynet-desktop.exe"; \
	GNB_DIR="$(GNB_DIR)" PRODUCT=mynet-cli MYNETD_SLIM="$(MYNETD_SLIM)" sh cli/build-cli.sh "$$STAGE" windows "$$ARCH" "$$VER"; \
	GNB_DIR="$(GNB_DIR)" PRODUCT=mynet-lite MYNETD_SLIM="" sh cli/build-cli.sh "$$STAGE" windows "$$ARCH" "$$VER"; \
	GNB_DIR="$(GNB_DIR)" UTC_DIR="$(UTC_DIR)" UPDATER_EXE="$(UPDATER_EXE)" V2_PACKAGES_DIR="$(V2_PACKAGES_DIR)" REQUIRE_V2="$(REQUIRE_V2)" sh nsis/build-nsis.sh "$$STAGE" "$$VER"; \
	DESKTOP_EXE="$$DESKTOP_EXE" GNB_DIR="$(GNB_DIR)" UTC_DIR="$(UTC_DIR)" UPDATER_EXE="$(UPDATER_EXE)" V2_PACKAGES_DIR="$(V2_PACKAGES_DIR)" REQUIRE_V2="$(REQUIRE_V2)" sh nsis/build-nsis.sh "$$STAGE" "$$VER"

pack-darwin-all:
	@set -eu; \
	ARCH="$${ARCH:-arm64}"; \
	VER="$(VERSION)"; [ -n "$$VER" ] || VER=$$(git -C "$(AGENT_DIR)" describe --tags --always); \
	STAGE="$(AGENT_DIR)/dist/mynet-cli_darwin_$${ARCH}_$$VER"; \
	DESKTOP_APP="app/src-tauri/target/release/bundle/macos/MyNet Desktop.app"; \
	GNB_DIR="$(GNB_DIR)" PRODUCT=mynet-cli MYNETD_SLIM="$(MYNETD_SLIM)" sh cli/build-cli.sh "$$STAGE" darwin "$$ARCH" "$$VER"; \
	GNB_DIR="$(GNB_DIR)" PRODUCT=mynet-lite MYNETD_SLIM="" sh cli/build-cli.sh "$$STAGE" darwin "$$ARCH" "$$VER"; \
	GNB_DIR="$(GNB_DIR)" UTC_DIR="$(UTC_DIR)" UPDATER_BIN="$(UPDATER_BIN)" V2_PACKAGES_DIR="$(V2_PACKAGES_DIR)" REQUIRE_V2="$(REQUIRE_V2)" sh macos/build-pkg.sh "$$STAGE" "$$VER"; \
	DESKTOP_APP="$$DESKTOP_APP" GNB_DIR="$(GNB_DIR)" UTC_DIR="$(UTC_DIR)" UPDATER_BIN="$(UPDATER_BIN)" V2_PACKAGES_DIR="$(V2_PACKAGES_DIR)" REQUIRE_V2="$(REQUIRE_V2)" sh macos/build-pkg.sh "$$STAGE" "$$VER"

pack-linux-all:
	@set -eu; \
	ARCH="$${ARCH:-amd64}"; \
	VER="$(VERSION)"; [ -n "$$VER" ] || VER=$$(git -C "$(AGENT_DIR)" describe --tags --always); \
	STAGE="$(AGENT_DIR)/dist/mynet-cli_linux_$${ARCH}_$$VER"; \
	GNB_DIR="$(GNB_DIR)" PRODUCT=mynet-cli MYNETD_SLIM="$(MYNETD_SLIM)" sh cli/build-cli.sh "$$STAGE" linux "$$ARCH" "$$VER"; \
	GNB_DIR="$(GNB_DIR)" PRODUCT=mynet-lite MYNETD_SLIM="" sh cli/build-cli.sh "$$STAGE" linux "$$ARCH" "$$VER"

# ── 一键编译 + 出包 + checksums + dry-run/上传 ──────────────────
release-linux:
	@sh scripts/release.sh --target linux $${ARCH:+--arch "$$ARCH"} $${VERSION:+--version "$$VERSION"} $$([ "$${UPLOAD:-0}" = "1" ] && echo --upload)

release-windows:
	@sh scripts/release.sh --target windows $${ARCH:+--arch "$$ARCH"} $${VERSION:+--version "$$VERSION"} $$([ "$${UPLOAD:-0}" = "1" ] && echo --upload)

release-darwin:
	@sh scripts/release.sh --target darwin $${ARCH:+--arch "$$ARCH"} $${VERSION:+--version "$$VERSION"} $$([ "$${UPLOAD:-0}" = "1" ] && echo --upload)

release-all:
	@sh scripts/release.sh --target all $${VERSION:+--version "$$VERSION"} $$([ "$${UPLOAD:-0}" = "1" ] && echo --upload)

upload:
	@sh "$(AGENT_DIR)/scripts/release/upload-to-ctl.sh" --dist "$(DIST)" --product all $$([ "$${UPLOAD:-0}" = "1" ] && echo --upload)


