#!/usr/bin/env bash
# Repair rathole-server on x86_64 Linux when /usr/local/bin/rathole fails with:
#   error while loading shared libraries: libssl.so.3: cannot open shared object file
#
# What it does:
#   - Replaces /usr/local/bin/rathole with the official static musl v0.4.8 build
#     (no OpenSSL/libssl runtime dependency), verified by SHA-256.
#   - Backs up the previous binary to /usr/local/bin/rathole.bak-<timestamp>.
#   - Restarts only rathole-server.service and verifies it is active.
#   - Does NOT modify configs, tokens, firewall, routing, or other services.
#
# Usage:
#   sudo bash repair-rathole.sh
# Optional offline zip:
#   sudo RATHOLE_048_ZIP=/path/to/rathole-x86_64-unknown-linux-musl.zip bash repair-rathole.sh
set -u

RATHOLE_BIN="/usr/local/bin/rathole"
SERVICE="rathole-server"
ZIP_NAME="rathole-x86_64-unknown-linux-musl.zip"
ZIP_URL="https://github.com/rapiz1/rathole/releases/download/v0.4.8/$ZIP_NAME"
ZIP_SHA="5252ae734d3bc191efdb95074830509a7ae4293fa25ce866b9fe35c455e61058"
BIN_SHA="df45998228e69059f1a139e14125a30ed2e17013a2a061177ae00d8e2c55d705"
TMP_DIR=""
cleanup() { [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR" 2>/dev/null || true; }
on_interrupt() { printf '\n已取消\n' >&2; cleanup; trap - EXIT INT TERM; exit 130; }
trap cleanup EXIT
trap on_interrupt INT TERM

info() { printf '%s\n' "$*"; }
ok() { printf 'OK: %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
修复 Linux x86_64 服务端 rathole-server 缺少 libssl.so.3 导致无法启动的问题

用法:
  sudo bash repair-rathole.sh

可选环境变量:
  RATHOLE_048_ZIP=/path/to/rathole-x86_64-unknown-linux-musl.zip   使用本地离线 zip

脚本会把 /usr/local/bin/rathole 替换为官方静态 musl v0.4.8 构建（SHA-256 校验），
备份原二进制后仅重启 rathole-server.service；不修改配置、令牌、防火墙或其他业务。
EOF
  exit 0
fi

[ "$(uname -s 2>/dev/null || true)" = "Linux" ] || die "本修复脚本仅适用于 Linux"
arch="$(uname -m 2>/dev/null || true)"
case "$arch" in
  x86_64|amd64) ;;
  *) die "本修复脚本仅适用于 x86_64/amd64（当前: ${arch}）" ;;
esac

if [ "$(id -u)" -ne 0 ]; then
  if [ -t 0 ] && have sudo; then
    exec sudo -E bash "$0" "$@"
  fi
  die "需要 root/sudo 权限运行"
fi

for c in systemctl; do have "$c" || die "缺少命令: $c"; done
if ! have sha256sum && ! have shasum; then die "缺少 sha256sum/shasum"; fi
[ -x "$RATHOLE_BIN" ] || die "未找到可执行文件: $RATHOLE_BIN"
if ! systemctl list-unit-files "$SERVICE.service" >/dev/null 2>&1 && [ ! -f "/etc/systemd/system/$SERVICE.service" ] && [ ! -f "/lib/systemd/system/$SERVICE.service" ] && [ ! -f "/usr/lib/systemd/system/$SERVICE.service" ]; then
  die "未找到 systemd 服务: $SERVICE.service"
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/repair-rathole.XXXXXX")" || die "mktemp 失败"

sha256_file() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}

info "检查当前 $RATHOLE_BIN ..."
version_out="$("$RATHOLE_BIN" --version 2>&1 || true)"
if [ -n "$version_out" ] && printf '%s' "$version_out" | grep -q "Build Version"; then
  info "当前 rathole 已可正常执行："
  printf '%s\n' "$version_out" | sed -n '1,4p'
  info "暂不需要修复。"
  exit 0
fi
printf '%s\n' "$version_out" >&2
if ! printf '%s' "$version_out" | grep -Eq 'libssl\.so\.3|cannot open shared object file'; then
  die "当前错误不是缺少 libssl.so.3 的已知场景；请先人工检查，脚本未修改任何文件"
fi

ZIP="$TMP_DIR/$ZIP_NAME"
if [ -n "${RATHOLE_048_ZIP:-}" ] && [ -f "${RATHOLE_048_ZIP}" ]; then
  cp "${RATHOLE_048_ZIP}" "$ZIP" || die "复制离线 zip 失败"
else
  have curl || die "缺少 curl；可设置 RATHOLE_048_ZIP 使用离线 zip"
  info "下载官方静态 rathole v0.4.8 ..."
  curl -fL --retry 3 --connect-timeout 20 --max-time 120 -o "$ZIP" "$ZIP_URL" >/dev/null 2>&1 || die "下载失败: $ZIP_URL"
fi

actual_zip="$(sha256_file "$ZIP")"
[ "$actual_zip" = "$ZIP_SHA" ] || die "$ZIP_NAME SHA-256 校验失败 (期望 ${ZIP_SHA}，实际 $actual_zip)"
ok "zip SHA-256 校验通过"

EXTRACT="$TMP_DIR/extract"
mkdir -p "$EXTRACT"
if have unzip; then
  unzip -q -o "$ZIP" -d "$EXTRACT" || die "unzip 解压失败"
elif have python3; then
  python3 -m zipfile -e "$ZIP" "$EXTRACT" || die "python3 解压失败"
else
  die "缺少解压工具 unzip/python3"
fi
NEW_BIN="$EXTRACT/rathole"
[ -f "$NEW_BIN" ] || die "zip 内未找到 rathole"
actual_bin="$(sha256_file "$NEW_BIN")"
[ "$actual_bin" = "$BIN_SHA" ] || die "解压后的 rathole SHA-256 校验失败 (期望 ${BIN_SHA}，实际 $actual_bin)"
chmod 755 "$NEW_BIN"
ver_check="$("$NEW_BIN" --version 2>&1 || true)"
if ! printf '%s' "$ver_check" | grep -q "Build Version:.*0\.4\.8"; then
  printf '%s\n' "$ver_check" >&2
  die "新 rathole 二进制无法在当前系统运行或版本不符，未修改系统"
fi
ok "新 rathole v0.4.8 静态二进制可执行，SHA-256 校验通过"

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP="${RATHOLE_BIN}.bak-${TS}"
cp -a "$RATHOLE_BIN" "$BACKUP" || die "备份旧二进制失败"
chmod 755 "$BACKUP" 2>/dev/null || true
info "已备份旧二进制: $BACKUP"

info "停止 $SERVICE 并安装静态二进制 ..."
systemctl stop "$SERVICE.service" >/dev/null 2>&1 || true
install -o root -g root -m 0755 "$NEW_BIN" "$RATHOLE_BIN" || {
  warn "安装新二进制失败，正在恢复备份"
  cp -a "$BACKUP" "$RATHOLE_BIN" 2>/dev/null || true
  die "替换失败"
}
ok "已安装 $RATHOLE_BIN (v0.4.8 静态版)"

systemctl reset-failed "$SERVICE.service" >/dev/null 2>&1 || true
systemctl restart "$SERVICE.service" || true

active=0
i=0
while [ "$i" -lt 15 ]; do
  if systemctl is-active --quiet "$SERVICE.service" 2>/dev/null; then active=1; break; fi
  sleep 1
  i=$((i + 1))
done

if [ "$active" -ne 1 ]; then
  printf '\n--- systemctl status %s ---\n' "$SERVICE" >&2
  systemctl status "$SERVICE.service" --no-pager -l >&2 || true
  printf '\n--- recent journal ---\n' >&2
  journalctl -u "$SERVICE.service" -n 40 --no-pager >&2 || true
  die "rathole-server 尚未 active；旧二进制已备份到 ${BACKUP}，请人工检查上述日志"
fi

ok "$SERVICE 已 active"
if (exec 3<>"/dev/tcp/127.0.0.1/7000") 2>/dev/null; then
  ok "127.0.0.1:7000 已监听"
else
  warn "暂未检测到 127.0.0.1:7000，请等待几秒后检查"
fi
info "最近日志："
journalctl -u "$SERVICE.service" -n 15 --no-pager || true
if have ss; then
  info "监听端口："
  ss -lntp 2>/dev/null | grep -E ':(7000|20001|20002|20003)\b' || true
fi
info ""
ok "修复完成；客户端会自动重连，稍等几秒后重新查看服务端客户端状态。"
info "旧二进制备份: ${BACKUP}（确认新版本长期稳定后再考虑删除）"
