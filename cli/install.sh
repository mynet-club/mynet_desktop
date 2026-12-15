#!/bin/sh
# MyNet Agent (CLI Edition) 安装脚本 — macOS / Linux
#
# 用法：
#   sudo sh install.sh [选项]
#
# 选项：
#   --prefix DIR         安装根目录（默认 /opt/mynet，二进制落 <prefix>/bin）
#   --home DIR           数据/配置目录 MYNET_HOME（默认 /opt/mynet）
#   --gateways URL       网关地址（默认 wss://gw.mynet.club/v1/node/connect）
#   --no-service         仅安装二进制，不注册系统服务（不执行 mynet install）
#   --uninstall          卸载二进制与系统服务（保留 conf/ 节点密钥与配置）
#   -h, --help           显示帮助
set -eu

PREFIX="/opt/mynet"
HOME_DIR="/opt/mynet"
GATEWAYS="wss://gw.mynet.club/v1/node/connect"
INSTALL_SERVICE=1
DO_UNINSTALL=0

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix)
      PREFIX="$2"; shift 2 ;;
    --home)
      HOME_DIR="$2"; shift 2 ;;
    --gateways)
      GATEWAYS="$2"; shift 2 ;;
    --no-service)
      INSTALL_SERVICE=0; shift ;;
    --uninstall)
      DO_UNINSTALL=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 2 ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "✗ 请使用 sudo 或 root 权限运行: sudo sh $0" >&2
  exit 1
fi

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
BIN_DST="${PREFIX}/bin"

if [ "$DO_UNINSTALL" -eq 1 ]; then
  echo "▸ 卸载 MyNet CLI..."
  if [ -x "${BIN_DST}/mynet" ]; then
    "${BIN_DST}/mynet" uninstall --home "${HOME_DIR}" --keep-bin || true
  fi
  if [ "$(uname -s)" = "Darwin" ]; then
    launchctl bootout system/club.mynet.mynetd 2>/dev/null || true
    launchctl bootout system/com.mynet.mynetd 2>/dev/null || true
  fi
  for f in mynet mynetd gnb gnb_ctl gnb_crypto gnb_es utcd; do
    rm -f "${BIN_DST}/${f}"
  done
  if [ -L /usr/local/bin/mynet ] && [ "$(readlink /usr/local/bin/mynet)" = "${BIN_DST}/mynet" ]; then
    rm -f /usr/local/bin/mynet
  fi
  echo "✓ 已卸载二进制与服务（节点配置与密钥保留在 ${HOME_DIR}/conf）"
  exit 0
fi

if [ ! -f "${SCRIPT_DIR}/bin/mynet" ] || [ ! -f "${SCRIPT_DIR}/bin/mynetd" ]; then
  echo "✗ 未找到 ${SCRIPT_DIR}/bin/mynet 或 mynetd，请在解压后的包目录中执行" >&2
  exit 1
fi

echo "▸ 安装 MyNet Agent (CLI) 到 ${BIN_DST}..."
mkdir -p "${BIN_DST}" "${HOME_DIR}/conf" "${HOME_DIR}/var"

# 停掉旧服务避免覆写占用（兼容旧 com.mynet.mynetd 与新 club.mynet.mynetd）
if [ "$(uname -s)" = "Darwin" ]; then
  launchctl bootout system/club.mynet.mynetd 2>/dev/null || true
  launchctl bootout system/com.mynet.mynetd 2>/dev/null || true
elif command -v systemctl >/dev/null 2>&1; then
  systemctl stop mynetd 2>/dev/null || true
fi

for f in mynet mynetd gnb gnb_ctl gnb_crypto gnb_es; do
  if [ -f "${SCRIPT_DIR}/bin/${f}" ]; then
    install -m 0755 "${SCRIPT_DIR}/bin/${f}" "${BIN_DST}/${f}"
    if [ "$(uname -s)" = "Darwin" ]; then
      xattr -d com.apple.quarantine "${BIN_DST}/${f}" 2>/dev/null || true
    fi
  fi
done

if [ -f "${SCRIPT_DIR}/SOURCES.txt" ]; then
  mkdir -p "${PREFIX}/share"
  install -m 0644 "${SCRIPT_DIR}/SOURCES.txt" "${PREFIX}/share/SOURCES.txt"
fi

# 便捷 CLI 入口
if [ -d /usr/local/bin ] && [ ! -e /usr/local/bin/mynet ] || [ -L /usr/local/bin/mynet ]; then
  ln -sf "${BIN_DST}/mynet" /usr/local/bin/mynet
fi

if [ "$INSTALL_SERVICE" -eq 1 ]; then
  echo "▸ 注册并启动 mynetd 服务..."
  "${BIN_DST}/mynet" install \
    --prefix "${PREFIX}" \
    --home "${HOME_DIR}" \
    --gateways "${GATEWAYS}" \
    --gnb-bin "${BIN_DST}/gnb"
fi

echo ""
echo "✓ MyNet Agent (CLI) 安装完成"
echo "  二进制目录: ${BIN_DST}"
echo "  配置目录:   ${HOME_DIR}"
echo ""
echo "常用命令："
echo "  sudo mynet auth login --email <邮箱> --password-stdin"
echo "  sudo mynet setup --online --tenant <租户> --node-id <节点ID>"
echo "  sudo mynet service status"
