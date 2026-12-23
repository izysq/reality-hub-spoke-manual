#!/usr/bin/env bash
# Single-file tunnel installer/maintenance tool for hub (server) and node (client).
#
# Supported:
#   Linux (systemd, x86_64/arm64)
#   macOS (launchd, x86_64/arm64; rathole uses x86_64 binary via Rosetta on arm64)
#   Windows (Git Bash/MSYS2 as Administrator, x86_64/arm64; Task Scheduler auto-start)
#
# Notes:
#   - This script NEVER modifies existing firewall rules, sysctl, kernel modules,
#     global limits, routing tables, or existing business services.
#   - Required TCP ports must already be allowed by existing firewall/cloud rules.
#   - Tunnel: Xray VLESS+REALITY (TCP) + rathole reverse tunnel + sing-box TUN on hub.
#   - Defaults: virtual IP prefix 10.0.0, tunnel port 8443, REALITY target www.microsoft.com.
#   - Windows must be run from an Administrator Git Bash/MSYS2 terminal.
#   - Optional offline/download cache: TUNNEL_ASSET_DIR=/path/to/assets
#
set -u

SCRIPT_PATH="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")"
TUNNEL_SCRIPT_VERSION="2026122401"
TUNNEL_UPDATE_URL="${TUNNEL_UPDATE_URL:-https://raw.githubusercontent.com/izysq/reality-hub-spoke-manual/main/tunnel.sh}"
TMP_DIR=""
cleanup_tmp() {
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR" 2>/dev/null || true
  fi
}
on_interrupt() {
  printf '\n已取消，退出脚本。\n' >&2
  cleanup_tmp
  trap - EXIT INT TERM
  exit 130
}

# ---------------------------------------------------------------------------
# Basic output / prompts
# ---------------------------------------------------------------------------
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
info() { printf '%s\n' "$*"; }
ok() { printf 'OK: %s\n' "$*"; }

prompt() {
  # prompt <text> [default] -> sets REPLY
  local p="$1" d="${2:-}" input=""
  if [ -n "$d" ]; then
    read -r -p "$p [$d]: " input || exit 1
  else
    read -r -p "$p: " input || exit 1
  fi
  [ -n "$input" ] || input="$d"
  REPLY="$input"
}

confirm() {
  # confirm <text> [default Y|N]
  local p="$1" def="${2:-N}" input="" hint="[y/N]"
  [ "$def" = "Y" ] && hint="[Y/n]"
  read -r -p "$p $hint: " input || exit 1
  [ -n "$input" ] || input="$def"
  case "$input" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

have() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Platform/path detection
# ---------------------------------------------------------------------------
OS_KIND=""
OS_DESC=""
ARCH=""

detect_platform() {
  local s a
  s="$(uname -s 2>/dev/null || printf unknown)"
  case "$s" in
    Linux*)
      OS_KIND="linux"
      if grep -qi microsoft /proc/version 2>/dev/null; then OS_DESC="Linux/WSL"; else OS_DESC="Linux"; fi
      ;;
    Darwin*)
      OS_KIND="macos"
      OS_DESC="macOS"
      ;;
    MINGW*|MSYS*|CYGWIN*)
      OS_KIND="windows"
      OS_DESC="Windows (Git Bash/MSYS2)"
      ;;
    *)
      die "不支持的系统: $s (支持 Linux、macOS、Windows Git Bash/MSYS2)"
      ;;
  esac
  a="$(uname -m 2>/dev/null || printf '')"
  if [ "$OS_KIND" = "windows" ] && [ -n "${PROCESSOR_ARCHITECTURE:-}" ]; then
    a="$PROCESSOR_ARCHITECTURE"
  fi
  case "$a" in
    x86_64|amd64|AMD64|x64) ARCH="x86_64" ;;
    arm64|aarch64|ARM64) ARCH="arm64" ;;
    *) die "不支持的 CPU 架构: $a (仅支持 x86_64/arm64)" ;;
  esac
}

init_paths() {
  if [ "$OS_KIND" = "windows" ]; then
    have cygpath || die "Windows 环境缺少 cygpath（请在 Git Bash/MSYS2 中运行）"
    [ -n "${PROGRAMDATA:-}" ] || PROGRAMDATA='C:\ProgramData'
    ROOT="$(cygpath -u "$PROGRAMDATA")/tunnel"
    WIN_ROOT="$(cygpath -w "$ROOT")"
    BIN_DIR="$ROOT/bin"
    EXE_SUFFIX=".exe"
    ETC_XRAY="$ROOT/etc/xray"
    ETC_RATHOLE="$ROOT/etc/rathole"
    ETC_SINGBOX="$ROOT/etc/sing-box"
    SELF_INSTALL="$ROOT/bin/tunnel.sh"
    IVPN_BIN="$ROOT/bin/ivpn"
    IVPN_CMD="$ROOT/bin/ivpn.cmd"
    LOG_DIR="$ROOT/logs"
    RUN_DIR="$ROOT/run/wg"
  else
    ROOT="/etc/tunnel"
    BIN_DIR="/usr/local/bin"
    EXE_SUFFIX=""
    ETC_XRAY="/etc/xray"
    ETC_RATHOLE="/etc/rathole"
    ETC_SINGBOX="/etc/sing-box"
    SELF_INSTALL="/usr/local/sbin/tunnel"
    IVPN_BIN="/usr/local/bin/ivpn"
    IVPN_CMD=""
    LOG_DIR="/var/log/tunnel"
    RUN_DIR="/var/run/wg"
  fi
  STATE_DIR="$ROOT"
  STATE_FILE="$ROOT/state.conf"
  CLIENTS_DIR="$ROOT/clients"
  PROFILES_DIR="$ROOT/profiles"
  BACKUP_DIR="$ROOT/backups"
  WG_BIN="$BIN_DIR/wg"
  WG_LIB_DIR="/usr/local/lib/wg"
  WG_HELPER="$WG_LIB_DIR/wg.py"
  LINUX_SYSTEMD_DIR="/etc/systemd/system"
  MAC_DAEMON_DIR="/Library/LaunchDaemons"
  WIN_BIN_WIN=""
  if [ "$OS_KIND" = "windows" ]; then
    WIN_BIN_WIN="$(cygpath -w "$BIN_DIR")"
  fi
}

# ---------------------------------------------------------------------------
# Privilege / dependencies / validators
# ---------------------------------------------------------------------------
need_root() {
  if [ "$OS_KIND" = "windows" ]; then
    if have net && MSYS_NO_PATHCONV=1 net session >/dev/null 2>&1; then return 0; fi
    die "Windows: 请以管理员身份运行 Git Bash/MSYS2 后再执行本脚本"
  fi
  if [ "$(id -u)" -eq 0 ]; then return 0; fi
  if [ -t 0 ] && have sudo; then
    info "需要 root 权限，正在通过 sudo 重新执行..."
    exec sudo -E bash "$SCRIPT_PATH" "$@"
  fi
  die "需要 root/sudo 权限运行本脚本"
}

check_dependencies() {
  local missing="" c
  for c in uname mkdir rm mv cp chmod cat sed awk grep tr cut head tail sort mktemp curl openssl find sleep date; do
    have "$c" || missing="$missing $c"
  done
  if ! have sha256sum && ! have shasum; then missing="$missing sha256sum/shasum"; fi
  if ! have tar; then missing="$missing tar"; fi
  if ! have unzip; then
    if [ "$OS_KIND" = "windows" ] && have powershell.exe; then
      :
    else
      missing="$missing unzip"
    fi
  fi
  if [ -n "$missing" ]; then
    die "缺少依赖命令:${missing}。本脚本不会自动安装系统软件，请人工确认后安装再重试。"
  fi
  if [ "$OS_KIND" = "linux" ]; then
    have systemctl || die "Linux 需要 systemd (systemctl)"
    have ip || die "Linux 需要 iproute2 (ip)"
    if [ ! -d /run/systemd/system ]; then die "未检测到运行中的 systemd；无法保证重启自启，已停止"; fi
  elif [ "$OS_KIND" = "macos" ]; then
    have launchctl || die "macOS 需要 launchctl"
    have ifconfig || die "macOS 需要 ifconfig"
  else
    have cygpath || die "Windows 需要 cygpath (Git Bash/MSYS2)"
    have schtasks || die "Windows 需要 schtasks"
    have netstat || die "Windows 需要 netstat"
    have tasklist || die "Windows 需要 tasklist"
  fi
}

require_mac_rosetta_for_arm64() {
  [ "$OS_KIND" = "macos" ] && [ "$ARCH" = "arm64" ] || return 0
  if ! /usr/bin/arch -x86_64 /usr/bin/true >/dev/null 2>&1; then
    die "macOS arm64 上 rathole v0.5.0 官方仅提供 x86_64 包，需要 Rosetta 2。请先人工确认安装：softwareupdate --install-rosetta --agree-to-license；本次未安装任何二进制。"
  fi
}

sha256_file() {
  if have sha256sum; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

auto_update_self() {
  local url tmp remote_ver newtmp
  [ "${TUNNEL_SKIP_UPDATE:-0}" = "1" ] && return 0
  [ -n "${TMP_DIR:-}" ] || return 0
  have curl || return 0
  tmp="$TMP_DIR/update-tunnel.sh"
  url="$TUNNEL_UPDATE_URL"
  case "$url" in
    file://*) ;;
    *\?*) url="${url}&_=$(date +%s)" ;;
    *) url="${url}?_=$(date +%s)" ;;
  esac
  info "检查脚本更新 (当前版本 ${TUNNEL_SCRIPT_VERSION}) ..."
  if ! curl -fsSL --connect-timeout 10 --max-time 30 -o "$tmp" "$url" 2>/dev/null; then
    rm -f "$tmp"
    warn "检查更新超时(30秒)或失败，继续运行当前版本 ${TUNNEL_SCRIPT_VERSION}"
    return 0
  fi
  remote_ver="$(sed -n 's/^TUNNEL_SCRIPT_VERSION="\([0-9][0-9]*\)".*/\1/p' "$tmp" 2>/dev/null | head -n 1)"
  if ! printf '%s' "$remote_ver" | grep -Eq '^[0-9]+$'; then
    warn "远端更新文件缺少版本标记，跳过更新"
    rm -f "$tmp"
    return 0
  fi
  if [ "$((10#$remote_ver))" -le "$((10#$TUNNEL_SCRIPT_VERSION))" ]; then
    info "当前已是最新版本 (${TUNNEL_SCRIPT_VERSION})"
    rm -f "$tmp"
    return 0
  fi
  if ! bash -n "$tmp" >/dev/null 2>&1; then
    warn "新版本脚本语法校验失败，跳过更新"
    rm -f "$tmp"
    return 0
  fi
  newtmp="$SCRIPT_PATH.update.$$"
  if cp "$tmp" "$newtmp" && chmod 755 "$newtmp" && mv -f "$newtmp" "$SCRIPT_PATH"; then
    chmod 755 "$SCRIPT_PATH" 2>/dev/null || true
    rm -f "$tmp"
    rm -rf "$TMP_DIR" 2>/dev/null || true
    TMP_DIR=""
    export TUNNEL_SKIP_UPDATE=1
    info "脚本已自动更新: ${TUNNEL_SCRIPT_VERSION} -> ${remote_ver}，正在重新运行..."
    exec bash "$SCRIPT_PATH" "$@"
  fi
  rm -f "$newtmp" "$tmp"
  warn "写入新版本失败，继续使用当前版本 ${TUNNEL_SCRIPT_VERSION}"
  return 0
}

rand_hex() {
  local n="${1:-16}"
  if have openssl; then
    openssl rand -hex "$n" 2>/dev/null
  else
    od -An -N "$n" -tx1 /dev/urandom | tr -d ' \n'
  fi
}

gen_uuid() {
  local h
  h="$(rand_hex 16)"
  [ "${#h}" -eq 32 ] || die "随机 UUID 生成失败"
  h="${h:0:12}4${h:13:3}8${h:17:15}"
  printf '%s-%s-%s-%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:12:4}" "${h:16:4}" "${h:20:12}"
}

name_ok() {
  [ -n "$1" ] && [ "${#1}" -le 32 ] && printf '%s' "$1" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$'
}

host_ok() {
  [ -n "$1" ] && [ "${#1}" -le 253 ] && printf '%s' "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
}

sni_ok() {
  [ -n "$1" ] && [ "${#1}" -le 253 ] && printf '%s' "$1" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'
}

port_ok() {
  local p="$1"
  case "$p" in ''|*[!0-9]*) return 1 ;; esac
  [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || return 1
  [ "$p" -ge 20000 ] && [ "$p" -le 20253 ] && return 1
  case "$p" in 1080|7000|10085|17000) return 1 ;; esac
  return 0
}

valid_ipv4() {
  local ip="$1" o1 o2 o3 o4 rest
  case "$ip" in ''|*[!0-9.]*) return 1 ;; esac
  IFS=. read -r o1 o2 o3 o4 rest <<< "$ip"
  [ -n "${o4:-}" ] && [ -z "${rest:-}" ] || return 1
  for o in "$o1" "$o2" "$o3" "$o4"; do
    case "$o" in ''|*[!0-9]*) return 1 ;; esac
    [ "$((10#$o))" -le 255 ] || return 1
  done
  return 0
}

valid_vip() {
  local ip="$1" last
  valid_ipv4 "$ip" || return 1
  last="${ip##*.}"
  last=$((10#$last))
  [ "$last" -ge 2 ] && [ "$last" -le 254 ]
}

normalize_net() {
  # Accept 10.0.0, 10.0.0.x, 10.0.0.0/24 -> 10.0.0
  local n c1 c2 c3 c4 rest
  n="$(printf '%s' "$1" | tr -d '[:space:]' | tr 'A-Z' 'a-z')"
  n="${n%/24}"
  n="${n%.x}"
  IFS=. read -r c1 c2 c3 c4 rest <<< "$n"
  if [ -n "${c4:-}" ]; then
    [ -z "${rest:-}" ] && [ "$c4" = "0" ] || return 1
  fi
  for o in "$c1" "$c2" "$c3"; do
    case "$o" in ''|*[!0-9]*) return 1 ;; esac
    [ "$((10#$o))" -le 255 ] || return 1
  done
  local a=$((10#$c1)) b=$((10#$c2)) c=$((10#$c3))
  [ "$a" -ge 1 ] && [ "$a" -le 223 ] || return 1
  [ "$a" -eq 127 ] && return 1
  [ "$a" -eq 169 ] && [ "$b" -eq 254 ] && return 1
  printf '%s.%s.%s\n' "$a" "$b" "$c"
}

valid_spider_x() {
  printf '%s' "$1" | grep -Eq '^/[A-Za-z0-9._~/-]*$'
}

valid_key() {
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_-]{43}$'
}

valid_short_id() {
  printf '%s' "$1" | grep -Eq '^([0-9a-f]{2}){1,8}$'
}

valid_uuid() {
  printf '%s' "$1" | grep -Eiq '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

valid_secret() {
  local v="$1" min="$2" max="$3"
  [ "${#v}" -ge "$min" ] && [ "${#v}" -le "$max" ] || return 1
  printf '%s' "$v" | grep -Eq '^[A-Za-z0-9._~+/=-]+$'
}

# ---------------------------------------------------------------------------
# Port / network / state helpers
# ---------------------------------------------------------------------------
port_in_use() {
  local port="$1"
  if [ "$OS_KIND" = "windows" ]; then
    MSYS_NO_PATHCONV=1 netstat -ano -p tcp 2>/dev/null | grep -E "[:.]$port[[:space:]]+.*LISTEN" >/dev/null 2>&1
    return $?
  fi
  if [ "$OS_KIND" = "macos" ] && have lsof; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    return 1
  fi
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") >/dev/null 2>&1; then
    return 0
  fi
  if have ss; then
    ss -Hltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$port$" && return 0
  fi
  return 1
}

wait_port() {
  local port="$1" tries="${2:-10}" i=0
  while [ "$i" -lt "$tries" ]; do
    if port_in_use "$port"; then return 0; fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

net_route_conflict() {
  local net="$1"
  if [ "$OS_KIND" = "linux" ] && have ip; then
    ip -4 route show "$net.0/24" 2>/dev/null | grep -q . && return 0
  elif [ "$OS_KIND" = "macos" ] && have netstat; then
    netstat -rn -f inet 2>/dev/null | grep -q "$net\." && return 0
  elif [ "$OS_KIND" = "windows" ] && have netstat; then
    MSYS_NO_PATHCONV=1 netstat -rn 2>/dev/null | grep -q "$net\." && return 0
  fi
  return 1
}

address_present() {
  local vip="$1"
  if [ "$OS_KIND" = "linux" ] && have ip; then
    ip -4 addr show 2>/dev/null | grep -Fq "$vip/"
  elif [ "$OS_KIND" = "macos" ] && have ifconfig; then
    ifconfig 2>/dev/null | grep -Fq "inet $vip"
  else
    ifconfig 2>/dev/null | grep -Fq "$vip" 2>/dev/null || MSYS_NO_PATHCONV=1 ipconfig 2>/dev/null | grep -Fq "$vip"
  fi
}

address_add_ip() {
  local vip="$1"
  case "$OS_KIND" in
    linux)
      ip addr replace "$vip/32" dev lo || die "添加回环 VIP $vip 失败"
      ;;
    macos)
      if ! address_present "$vip"; then
        ifconfig lo0 alias "$vip" 255.255.255.255 2>/dev/null || ifconfig lo0 alias "$vip" || die "添加回环 VIP $vip 失败"
      fi
      ;;
    windows)
      write_win_address_cmd
      MSYS_NO_PATHCONV=1 netsh interface ipv4 add address name="Loopback Pseudo-Interface 1" address="$vip" mask="255.255.255.255" >/dev/null 2>&1 || warn "Windows 添加回环 VIP $vip 返回失败；请检查 Loopback Pseudo-Interface 1 是否支持该地址"
      ;;
  esac
}

address_remove_ip() {
  local vip="$1"
  case "$OS_KIND" in
    linux) ip addr del "$vip/32" dev lo >/dev/null 2>&1 || true ;;
    macos) ifconfig lo0 -alias "$vip" >/dev/null 2>&1 || true ;;
    windows) MSYS_NO_PATHCONV=1 netsh interface ipv4 delete address name="Loopback Pseudo-Interface 1" address="$vip" >/dev/null 2>&1 || true ;;
  esac
}

load_state() {
  [ -f "$STATE_FILE" ] || return 1
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  case "${TUN_ROLE:-}" in
    server|client) return 0 ;;
    *) die "状态文件损坏或角色未知: $STATE_FILE" ;;
  esac
}

state_exists() { [ -f "$STATE_FILE" ]; }

save_server_state() {
  mkdir -p "$STATE_DIR" || die "无法创建 $STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  local tmp="$STATE_FILE.tmp.$$"
  (
    umask 077
    {
      printf 'TUN_VERSION=1\n'
      printf 'TUN_ROLE=server\n'
      printf 'TUN_PORT=%s\n' "$TUN_PORT"
      printf 'TUN_NET=%s\n' "$TUN_NET"
      printf 'TUN_SNI=%s\n' "$TUN_SNI"
      printf 'TUN_PUBLIC_ADDR=%s\n' "$TUN_PUBLIC_ADDR"
      printf 'TUN_REALITY_PRIVATE=%s\n' "$TUN_REALITY_PRIVATE"
      printf 'TUN_REALITY_PUBLIC=%s\n' "$TUN_REALITY_PUBLIC"
      printf 'TUN_SHORT_ID=%s\n' "$TUN_SHORT_ID"
      printf 'TUN_SPIDER_X=%s\n' "$TUN_SPIDER_X"
    } > "$tmp"
  )
  chmod 600 "$tmp"
  mv "$tmp" "$STATE_FILE" || die "写入状态文件失败: $STATE_FILE"
}

save_client_state() {
  mkdir -p "$STATE_DIR" || die "无法创建 $STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  local tmp="$STATE_FILE.tmp.$$"
  (
    umask 077
    {
      printf 'TUN_VERSION=1\n'
      printf 'TUN_ROLE=client\n'
      printf 'TUN_NAME=%s\n' "$TUN_NAME"
      printf 'TUN_VIP=%s\n' "$TUN_VIP"
      printf 'TUN_NET=%s\n' "$TUN_NET"
      printf 'TUN_SERVER_ADDR=%s\n' "$TUN_SERVER_ADDR"
      printf 'TUN_PORT=%s\n' "$TUN_PORT"
      printf 'TUN_SNI=%s\n' "$TUN_SNI"
      printf 'TUN_REALITY_PUBLIC=%s\n' "$TUN_REALITY_PUBLIC"
      printf 'TUN_SHORT_ID=%s\n' "$TUN_SHORT_ID"
      printf 'TUN_SPIDER_X=%s\n' "$TUN_SPIDER_X"
      printf 'TUN_UUID=%s\n' "$TUN_UUID"
      printf 'TUN_RATHOLE_TOKEN=%s\n' "$TUN_RATHOLE_TOKEN"
      printf 'TUN_SOCKS_USER=%s\n' "$TUN_SOCKS_USER"
      printf 'TUN_SOCKS_PASS=%s\n' "$TUN_SOCKS_PASS"
    } > "$tmp"
  )
  chmod 600 "$tmp"
  mv "$tmp" "$STATE_FILE" || die "写入状态文件失败: $STATE_FILE"
}

# ---------------------------------------------------------------------------
# Clients (server-side metadata)
# ---------------------------------------------------------------------------
client_list() {
  local cf
  for cf in "$CLIENTS_DIR"/*.conf; do
    [ -f "$cf" ] || continue
    (
      # shellcheck disable=SC1090
      . "$cf"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$TUN_CLIENT_NAME" "$TUN_CLIENT_OCTET" "$TUN_CLIENT_UUID" \
        "$TUN_CLIENT_RATHOLE_TOKEN" "$TUN_CLIENT_SOCKS_USER" "$TUN_CLIENT_SOCKS_PASS"
    )
  done | sort -t "$(printf '\t')" -k2,2n
}

client_count() {
  local n
  n="$(client_list | wc -l | tr -d ' ')"
  printf '%s\n' "$n"
}

client_octet_used() {
  local want="$1" name octet rest
  while IFS="$(printf '\t')" read -r name octet rest; do
    [ -n "${name:-}" ] || continue
    [ "$((10#$octet))" -eq "$((10#$want))" ] && return 0
  done < <(client_list)
  return 1
}

next_octet() {
  local i
  for i in {2..254}; do
    if ! client_octet_used "$i"; then printf '%s\n' "$i"; return 0; fi
  done
  return 1
}

create_client_file() {
  local name="$1" octet="$2" cf uuid token suser spass
  name_ok "$name" || die "非法客户端名称: $name"
  [ -n "$octet" ] && [ "$((10#$octet))" -ge 2 ] && [ "$((10#$octet))" -le 254 ] || die "非法客户端 VIP 尾数: $octet"
  cf="$CLIENTS_DIR/$name.conf"
  [ -e "$cf" ] && die "客户端已存在: $name"
  client_octet_used "$octet" && die "VIP 尾数 .$octet 已被其他客户端占用"
  mkdir -p "$CLIENTS_DIR" || die "无法创建 $CLIENTS_DIR"
  chmod 700 "$CLIENTS_DIR" 2>/dev/null || true
  uuid="$(gen_uuid)" || die "生成 UUID 失败"
  token="$(rand_hex 32)" || die "生成 rathole token 失败"
  suser="node-$name"
  spass="$(rand_hex 24)" || die "生成 SOCKS 口令失败"
  (
    umask 077
    {
      printf 'TUN_CLIENT_NAME=%s\n' "$name"
      printf 'TUN_CLIENT_OCTET=%s\n' "$((10#$octet))"
      printf 'TUN_CLIENT_UUID=%s\n' "$uuid"
      printf 'TUN_CLIENT_RATHOLE_TOKEN=%s\n' "$token"
      printf 'TUN_CLIENT_SOCKS_USER=%s\n' "$suser"
      printf 'TUN_CLIENT_SOCKS_PASS=%s\n' "$spass"
    } > "$cf"
  )
  chmod 600 "$cf"
}

enroll_token_encode() {
  local name="$1" cf payload
  cf="$CLIENTS_DIR/$name.conf"
  [ -f "$cf" ] || die "客户端不存在: $name"
  (
    # shellcheck disable=SC1090
    . "$cf"
    payload="$(printf '%s\n' \
      'TUN_ENROLL_VERSION=1' \
      "TUN_NAME=$TUN_CLIENT_NAME" \
      "TUN_NET=$TUN_NET" \
      "TUN_VIP=$TUN_NET.$((10#$TUN_CLIENT_OCTET))" \
      "TUN_SERVER_ADDR=$TUN_PUBLIC_ADDR" \
      "TUN_PORT=$TUN_PORT" \
      "TUN_SNI=$TUN_SNI" \
      "TUN_REALITY_PUBLIC=$TUN_REALITY_PUBLIC" \
      "TUN_SHORT_ID=$TUN_SHORT_ID" \
      "TUN_SPIDER_X=$TUN_SPIDER_X" \
      "TUN_UUID=$TUN_CLIENT_UUID" \
      "TUN_RATHOLE_TOKEN=$TUN_CLIENT_RATHOLE_TOKEN" \
      "TUN_SOCKS_USER=$TUN_CLIENT_SOCKS_USER" \
      "TUN_SOCKS_PASS=$TUN_CLIENT_SOCKS_PASS")"
    printf '%s\n' "$payload" | openssl base64 -A
  )
  printf '\n'
}

# Parse enrollment token into E_* globals without sourcing untrusted shell code.
E_NAME=""; E_NET=""; E_VIP=""; E_SERVER_ADDR=""; E_PORT=""; E_SNI=""
E_REALITY_PUBLIC=""; E_SHORT_ID=""; E_SPIDER_X=""; E_UUID=""
E_RATHOLE_TOKEN=""; E_SOCKS_USER=""; E_SOCKS_PASS=""

decode_enroll_token() {
  local token="$1" decoded line key val ver=""
  E_NAME=""; E_NET=""; E_VIP=""; E_SERVER_ADDR=""; E_PORT=""; E_SNI=""
  E_REALITY_PUBLIC=""; E_SHORT_ID=""; E_SPIDER_X=""; E_UUID=""
  E_RATHOLE_TOKEN=""; E_SOCKS_USER=""; E_SOCKS_PASS=""
  token="$(printf '%s' "$token" | tr -d '[:space:]')"
  [ -n "$token" ] || return 1
  decoded="$(printf '%s' "$token" | openssl base64 -d -A 2>/dev/null | tr -d '\r')" || return 1
  [ -n "$decoded" ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      *=*) key="${line%%=*}"; val="${line#*=}" ;;
      *) return 1 ;;
    esac
    case "$key" in
      TUN_ENROLL_VERSION) ver="$val" ;;
      TUN_NAME) E_NAME="$val" ;;
      TUN_NET) E_NET="$val" ;;
      TUN_VIP) E_VIP="$val" ;;
      TUN_SERVER_ADDR) E_SERVER_ADDR="$val" ;;
      TUN_PORT) E_PORT="$val" ;;
      TUN_SNI) E_SNI="$val" ;;
      TUN_REALITY_PUBLIC) E_REALITY_PUBLIC="$val" ;;
      TUN_SHORT_ID) E_SHORT_ID="$val" ;;
      TUN_SPIDER_X) E_SPIDER_X="$val" ;;
      TUN_UUID) E_UUID="$val" ;;
      TUN_RATHOLE_TOKEN) E_RATHOLE_TOKEN="$val" ;;
      TUN_SOCKS_USER) E_SOCKS_USER="$val" ;;
      TUN_SOCKS_PASS) E_SOCKS_PASS="$val" ;;
      *) return 1 ;;
    esac
  done <<EOF
$decoded
EOF
  [ "$ver" = "1" ] || return 1
  name_ok "$E_NAME" || return 1
  E_NET="$(normalize_net "$E_NET")" || return 1
  valid_vip "$E_VIP" || return 1
  host_ok "$E_SERVER_ADDR" || return 1
  port_ok "$E_PORT" || return 1
  sni_ok "$E_SNI" || return 1
  valid_key "$E_REALITY_PUBLIC" || return 1
  valid_short_id "$E_SHORT_ID" || return 1
  valid_spider_x "$E_SPIDER_X" || return 1
  valid_uuid "$E_UUID" || return 1
  valid_secret "$E_RATHOLE_TOKEN" 16 256 || return 1
  valid_secret "$E_SOCKS_USER" 1 64 || return 1
  valid_secret "$E_SOCKS_PASS" 12 256 || return 1
  return 0
}

# ---------------------------------------------------------------------------
# Client profiles (multi-server, multi-active)
# ---------------------------------------------------------------------------
profile_ids() {
  local f id
  for f in "$PROFILES_DIR"/*.conf; do
    [ -f "$f" ] || continue
    id="$(basename "$f" .conf)"
    printf '%s\n' "$id"
  done | sort
}

profile_count() {
  local n
  n="$(profile_ids | wc -l | tr -d ' ')"
  printf '%s\n' "$n"
}

profile_exists() {
  [ -n "$1" ] && [ -f "$PROFILES_DIR/$1.conf" ]
}

profile_load() {
  local id="$1" file="$PROFILES_DIR/$1.conf"
  [ -f "$file" ] || return 1
  P_ID=""; P_NAME=""; P_VIP=""; P_NET=""; P_SERVER_ADDR=""; P_PORT=""
  P_SNI=""; P_REALITY_PUBLIC=""; P_SHORT_ID=""; P_SPIDER_X=""
  P_UUID=""; P_RATHOLE_TOKEN=""; P_SOCKS_USER=""; P_SOCKS_PASS=""; P_INDEX=""
  # shellcheck disable=SC1090
  . "$file"
  [ "${P_ID:-}" = "$id" ] || return 1
  P_INDEX="$((10#$P_INDEX))"
  return 0
}

profile_save_current() {
  local id="$P_ID" cf
  name_ok "$id" || die "非法本机配置名称: $id"
  cf="$PROFILES_DIR/$id.conf"
  mkdir -p "$PROFILES_DIR" || die "无法创建 $PROFILES_DIR"
  chmod 700 "$PROFILES_DIR" 2>/dev/null || true
  (
    umask 077
    {
      printf 'P_ID=%s\n' "$P_ID"
      printf 'P_INDEX=%s\n' "$P_INDEX"
      printf 'P_NAME=%s\n' "$P_NAME"
      printf 'P_VIP=%s\n' "$P_VIP"
      printf 'P_NET=%s\n' "$P_NET"
      printf 'P_SERVER_ADDR=%s\n' "$P_SERVER_ADDR"
      printf 'P_PORT=%s\n' "$P_PORT"
      printf 'P_SNI=%s\n' "$P_SNI"
      printf 'P_REALITY_PUBLIC=%s\n' "$P_REALITY_PUBLIC"
      printf 'P_SHORT_ID=%s\n' "$P_SHORT_ID"
      printf 'P_SPIDER_X=%s\n' "$P_SPIDER_X"
      printf 'P_UUID=%s\n' "$P_UUID"
      printf 'P_RATHOLE_TOKEN=%s\n' "$P_RATHOLE_TOKEN"
      printf 'P_SOCKS_USER=%s\n' "$P_SOCKS_USER"
      printf 'P_SOCKS_PASS=%s\n' "$P_SOCKS_PASS"
    } > "$cf"
  )
  chmod 600 "$cf"
}

save_client_state_v2() {
  mkdir -p "$STATE_DIR" || die "无法创建 $STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true
  local tmp="$STATE_FILE.tmp.$$"
  (
    umask 077
    {
      printf 'TUN_VERSION=2\n'
      printf 'TUN_ROLE=client\n'
    } > "$tmp"
  )
  chmod 600 "$tmp"
  mv "$tmp" "$STATE_FILE" || die "写入状态文件失败: $STATE_FILE"
}

profile_index_used() {
  local want="$((10#$1))" exclude="${2:-}" id
  for id in $(profile_ids); do
    [ -n "$exclude" ] && [ "$id" = "$exclude" ] && continue
    ( profile_load "$id" || exit 1; [ "$P_INDEX" -eq "$want" ] ) && return 0
  done
  return 1
}

next_profile_index() {
  local i
  for i in {0..31}; do
    if ! profile_index_used "$i"; then printf '%s\n' "$i"; return 0; fi
  done
  return 1
}

profile_vip_used() {
  local vip="$1" exclude="${2:-}" id
  for id in $(profile_ids); do
    [ -n "$exclude" ] && [ "$id" = "$exclude" ] && continue
    ( profile_load "$id" || exit 1; [ "$P_VIP" = "$vip" ] ) && return 0
  done
  return 1
}

profile_net_used() {
  local net="$1" exclude="${2:-}" id
  for id in $(profile_ids); do
    [ -n "$exclude" ] && [ "$id" = "$exclude" ] && continue
    ( profile_load "$id" || exit 1; [ "$P_NET" = "$net" ] ) && return 0
  done
  return 1
}

client_profile_rows() {
  local id
  for id in $(profile_ids); do
    (
      profile_load "$id" || exit 1
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$P_ID" "$P_NAME" "$P_VIP" "$P_SERVER_ADDR" "$P_PORT" "$P_INDEX"
    )
  done | sort -t "$(printf '\t')" -k6,6n
}

client_profile_vips() {
  local id
  for id in $(profile_ids); do
    ( profile_load "$id" || exit 1; printf '%s\n' "$P_VIP" )
  done | sort -u
}

set_profile_from_enroll() {
  # set_profile_from_enroll <local-profile-id> <index> <server-addr> <server-port>
  P_ID="$1"
  P_INDEX="$((10#$2))"
  P_NAME="$E_NAME"
  P_NET="$E_NET"
  P_VIP="$E_VIP"
  P_SERVER_ADDR="$3"
  P_PORT="$4"
  P_SNI="$E_SNI"
  P_REALITY_PUBLIC="$E_REALITY_PUBLIC"
  P_SHORT_ID="$E_SHORT_ID"
  P_SPIDER_X="$E_SPIDER_X"
  P_UUID="$E_UUID"
  P_RATHOLE_TOKEN="$E_RATHOLE_TOKEN"
  P_SOCKS_USER="$E_SOCKS_USER"
  P_SOCKS_PASS="$E_SOCKS_PASS"
  profile_save_current
}

preflight_client_profile() {
  # preflight_client_profile <vip> <net> <index>
  local vip="$1" net="$2" idx="$3" sp rp
  sp=$((1080 + 10#$idx))
  rp=$((17000 + 10#$idx))
  if port_in_use "$sp"; then die "本地端口 $sp 已被占用；为不影响已有业务已停止"; fi
  if port_in_use "$rp"; then die "本地端口 $rp 已被占用；为不影响已有业务已停止"; fi
  if net_route_conflict "$net" && ! profile_net_used "$net"; then
    die "虚拟网段 ${net}.0/24 已存在于本机路由；请人工确认或让服务端使用其他网段"
  fi
  if address_present "$vip" && ! profile_vip_used "$vip"; then
    die "回环地址 $vip 已存在且不属于本脚本客户端配置；请人工确认"
  fi
}

print_profile_brief() {
  local id="$1"
  profile_load "$id" || return 1
  printf '  %-14s 名称=%-12s VIP=%-12s 服务端=%s:%s 本地端口=%s/%s\n' \
    "$P_ID" "$P_NAME" "$P_VIP" "$P_SERVER_ADDR" "$P_PORT" \
    "$((1080 + P_INDEX))" "$((17000 + P_INDEX))"
}

# ---------------------------------------------------------------------------
# Binary assets / downloads
# ---------------------------------------------------------------------------
ASSET_NAME=""; ASSET_URL=""; ASSET_SHA=""; ASSET_KIND=""

set_asset() {
  local component="$1" base=""
  case "$component:$OS_KIND:$ARCH" in
    xray:linux:x86_64)
      ASSET_NAME="Xray-linux-64.zip"; ASSET_SHA="70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e"; ASSET_KIND="zip" ;;
    xray:linux:arm64)
      ASSET_NAME="Xray-linux-arm64-v8a.zip"; ASSET_SHA="8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6"; ASSET_KIND="zip" ;;
    xray:macos:x86_64)
      ASSET_NAME="Xray-macos-64.zip"; ASSET_SHA="feb840618e02b5df981a920f19b00222c5ff939dfde8e56ac2f7b2cf5a91e6da"; ASSET_KIND="zip" ;;
    xray:macos:arm64)
      ASSET_NAME="Xray-macos-arm64-v8a.zip"; ASSET_SHA="c3557df4142391c5d10e9f05ef35bd7ed5ea0bb6e6d847eeb03ec350db2f130d"; ASSET_KIND="zip" ;;
    xray:windows:x86_64)
      ASSET_NAME="Xray-windows-64.zip"; ASSET_SHA="911102b2e68f91e38c44a54081657c25c586a1f4119a809b68e24c2e382a369d"; ASSET_KIND="zip" ;;
    xray:windows:arm64)
      ASSET_NAME="Xray-windows-arm64-v8a.zip"; ASSET_SHA="7617ed02a0cbe8c1257d042b3adc0ce480df148fbd60dce72259341e606811db"; ASSET_KIND="zip" ;;
    rathole:linux:x86_64)
      ASSET_NAME="rathole-x86_64-unknown-linux-gnu.zip"; ASSET_SHA="3e7d0d0f365120cd3cd351d147d1a12ee960c8068b464d4dd533a3821873b80e"; ASSET_KIND="zip" ;;
    rathole:linux:arm64)
      ASSET_NAME="rathole-aarch64-unknown-linux-musl.zip"; ASSET_SHA="fa4a6fc63d86f8f1faa7c103a845e4715ce79a048455c0eec897b27237576564"; ASSET_KIND="zip" ;;
    rathole:macos:x86_64)
      ASSET_NAME="rathole-x86_64-apple-darwin.zip"; ASSET_SHA="768789bf3298d6ebcd03995ad1a0af4de83af5d894030c67e70edc229f61bd75"; ASSET_KIND="zip" ;;
    rathole:macos:arm64)
      # Official v0.5.0 has no darwin-arm64 build; use x86_64 binary via Rosetta 2.
      ASSET_NAME="rathole-x86_64-apple-darwin.zip"; ASSET_SHA="768789bf3298d6ebcd03995ad1a0af4de83af5d894030c67e70edc229f61bd75"; ASSET_KIND="zip" ;;
    rathole:windows:x86_64)
      ASSET_NAME="rathole-x86_64-pc-windows-msvc.zip"; ASSET_SHA="2f3b4900a63d32a14e1578b2de68f78daad89b7c47b9388c26d922962faef430"; ASSET_KIND="zip" ;;
    rathole:windows:arm64)
      # Official v0.5.0 has no windows-arm64 build; Windows x64 emulation runs x86_64 binary.
      ASSET_NAME="rathole-x86_64-pc-windows-msvc.zip"; ASSET_SHA="2f3b4900a63d32a14e1578b2de68f78daad89b7c47b9388c26d922962faef430"; ASSET_KIND="zip" ;;
    sing-box:linux:x86_64)
      ASSET_NAME="sing-box-1.14.10-linux-amd64.tar.gz"; ASSET_SHA="735c69efe07748af75f29ab5cb6c75b233980cc8591cb8439b037e2d1d1d00ef"; ASSET_KIND="tar.gz" ;;
    sing-box:linux:arm64)
      ASSET_NAME="sing-box-1.14.10-linux-arm64.tar.gz"; ASSET_SHA="93eb704158172adbc85b44670a3dc547db43efd4613a99400e84fdc079de7578"; ASSET_KIND="tar.gz" ;;
    sing-box:macos:x86_64)
      ASSET_NAME="sing-box-1.14.10-darwin-amd64.tar.gz"; ASSET_SHA="f76d7c2a27e2034f142d94b59f3fdd986822dc5ed7b970925e2098704731a993"; ASSET_KIND="tar.gz" ;;
    sing-box:macos:arm64)
      ASSET_NAME="sing-box-1.14.10-darwin-arm64.tar.gz"; ASSET_SHA="6a50c4b429911288d4a204d26d17030f113bd2158d0aa4493960baba52740675"; ASSET_KIND="tar.gz" ;;
    sing-box:windows:x86_64)
      ASSET_NAME="sing-box-1.14.10-windows-amd64.zip"; ASSET_SHA="d7511909646e200c4e37ca518755d9c111d890eb41db7314e88c92c5f8005a77"; ASSET_KIND="zip" ;;
    sing-box:windows:arm64)
      ASSET_NAME="sing-box-1.14.10-windows-arm64.zip"; ASSET_SHA="d222b986517aaf285e3ded7caa957dadf6f2a5b589ccad853b02fcf33025e2b4"; ASSET_KIND="zip" ;;
    *) return 1 ;;
  esac
  case "$component" in
    xray) base="https://github.com/XTLS/Xray-core/releases/download/v26.12.22" ;;
    rathole) base="https://github.com/rapiz1/rathole/releases/download/v0.5.0" ;;
    sing-box) base="https://github.com/SagerNet/sing-box/releases/download/v1.14.10" ;;
  esac
  ASSET_URL="$base/$ASSET_NAME"
}

extract_asset() {
  local file="$1" kind="$2" dir="$3"
  mkdir -p "$dir"
  case "$kind" in
    zip)
      if have unzip; then
        unzip -q -o "$file" -d "$dir" >/dev/null 2>&1 || die "unzip 解压失败: $file"
      elif [ "$OS_KIND" = "windows" ] && have powershell.exe; then
        powershell.exe -NoProfile -Command "Expand-Archive -LiteralPath '$(cygpath -w "$file")' -DestinationPath '$(cygpath -w "$dir")' -Force" >/dev/null 2>&1 || die "PowerShell 解压失败: $file"
      else
        die "缺少解压工具 (unzip)"
      fi
      ;;
    tar.gz)
      tar -xzf "$file" -C "$dir" >/dev/null 2>&1 || die "tar 解压失败: $file"
      ;;
    *)
      die "未知压缩格式: $kind"
      ;;
  esac
}

install_component() {
  local component="$1" file extract found dest
  set_asset "$component" || die "没有适用于 $OS_KIND/$ARCH 的 $component 资产"
  file="$TMP_DIR/$ASSET_NAME"
  if [ -n "${TUNNEL_ASSET_DIR:-}" ] && [ -f "${TUNNEL_ASSET_DIR%/}/$ASSET_NAME" ]; then
    cp "${TUNNEL_ASSET_DIR%/}/$ASSET_NAME" "$file" || die "无法复制离线资产: $ASSET_NAME"
  else
    if [ -f "$file" ]; then
      rm -f "$file"
    fi
    info "下载 $ASSET_NAME ..."
    curl -fL --retry 3 --connect-timeout 20 --max-time 600 -o "$file" "$ASSET_URL" >/dev/null 2>&1 || die "下载失败: $ASSET_URL"
  fi
  local actual
  actual="$(sha256_file "$file")"
  if [ "$actual" != "$ASSET_SHA" ]; then
    die "$ASSET_NAME SHA-256 校验失败 (期望 ${ASSET_SHA}，实际 $actual)"
  fi
  extract="$TMP_DIR/extract-$component"
  rm -rf "$extract"
  extract_asset "$file" "$ASSET_KIND" "$extract"
  found="$(find "$extract" -type f \( -name "$component" -o -name "$component.exe" \) 2>/dev/null | head -n 1)"
  [ -n "$found" ] || die "压缩包内找不到 $component 可执行文件"
  dest="$BIN_DIR/$component$EXE_SUFFIX"
  [ -e "$dest" ] && die "目标已存在，拒绝覆盖: $dest"
  mkdir -p "$BIN_DIR" || die "无法创建 $BIN_DIR"
  cp "$found" "$dest" || die "复制 $component 失败"
  chmod 755 "$dest" 2>/dev/null || true
  ok "已安装 $dest"
}

generate_reality_keys() {
  local xray_bin="$BIN_DIR/xray$EXE_SUFFIX" out priv pub
  out="$("$xray_bin" x25519 2>/dev/null | tr -d '\r')" || die "xray x25519 执行失败"
  priv="$(printf '%s\n' "$out" | awk -F': *' '/PrivateKey|Private key/ {print $2; exit}')"
  pub="$(printf '%s\n' "$out" | awk -F': *' '/Password|PublicKey|Public key/ {print $2; exit}')"
  valid_key "$priv" || die "无法从 xray x25519 输出解析私钥"
  valid_key "$pub" || die "无法从 xray x25519 输出解析公钥"
  TUN_REALITY_PRIVATE="$priv"
  TUN_REALITY_PUBLIC="$pub"
}

# ---------------------------------------------------------------------------
# Config generation / validation / installation
# ---------------------------------------------------------------------------
generate_server_configs_to() {
  local dir="$1"
  local users_json="" outbounds_json="" routes_json="" services_toml=""
  local sep="" cname coctet cuuid ctoken cuser cpass vip rport tag tun_fields
  while IFS="$(printf '\t')" read -r cname coctet cuuid ctoken cuser cpass; do
    [ -n "${cname:-}" ] || continue
    vip="$TUN_NET.$((10#$coctet))"
    rport=$((20000 + 10#$coctet - 1))
    tag="node-$cname"
    users_json="${users_json}${sep}{\"id\":\"$cuuid\",\"email\":\"$cname\",\"flow\":\"xtls-rprx-vision\"}"
    outbounds_json="${outbounds_json}${sep}{\"type\":\"socks\",\"tag\":\"$tag\",\"server\":\"127.0.0.1\",\"server_port\":$rport,\"version\":\"5\",\"username\":\"$cuser\",\"password\":\"$cpass\",\"network\":\"tcp\"}"
    routes_json="${routes_json}${sep}{\"action\":\"route\",\"ip_cidr\":[\"$vip/32\"],\"outbound\":\"$tag\"}"
    services_toml="${services_toml}
[server.services.node_${cname//-/_}]
bind_addr = \"127.0.0.1:$rport\"
token = \"$ctoken\"
nodelay = false
"
    sep=","
  done < <(client_list)
  [ -n "$users_json" ] || die "没有客户端；拒绝生成空的服务端配置"

  mkdir -p "$dir" || die "无法创建临时目录 $dir"
  cat > "$dir/xray-config.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "stats": {},
  "api": {"tag": "api", "listen": "127.0.0.1:10085", "services": ["StatsService"]},
  "policy": {"levels": {"0": {"connIdle": 31536000, "statsUserUplink": true, "statsUserDownlink": true, "statsUserOnline": true}}},
  "inbounds": [
    {
      "tag": "vless-in",
      "listen": "0.0.0.0",
      "port": $TUN_PORT,
      "protocol": "vless",
      "settings": {
        "users": [$users_json],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${TUN_SNI}:443",
          "xver": 0,
          "serverNames": ["${TUN_SNI}"],
          "privateKey": "${TUN_REALITY_PRIVATE}",
          "shortIds": ["${TUN_SHORT_ID}"]
        }
      },
      "sniffing": {"enabled": false}
    }
  ],
  "outbounds": [
    {
      "tag": "to-rathole",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "AsIs",
        "firewall": [
          {"action": "allow", "ip": ["127.0.0.1/32"], "port": "7000"}
        ]
      }
    },
    {"tag": "block", "protocol": "blackhole", "settings": {}}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {"type": "field", "inboundTag": ["vless-in"], "ip": ["127.0.0.1/32"], "port": "7000", "outboundTag": "to-rathole"},
      {"type": "field", "inboundTag": ["vless-in"], "outboundTag": "block"}
    ]
  }
}
EOF

  cat > "$dir/rathole-server.toml" <<EOF
[server]
bind_addr = "127.0.0.1:7000"
heartbeat_interval = 30

[server.transport]
type = "tcp"

[server.transport.tcp]
nodelay = false
keepalive_secs = 20
keepalive_interval = 8

${services_toml}
EOF

  if [ "$OS_KIND" = "linux" ]; then
    tun_fields='      "interface_name": "tun0",
      "auto_route": false,'
  else
    tun_fields="      \"auto_route\": true,
      \"route_address\": [\"${TUN_NET}.0/24\"],"
  fi

  cat > "$dir/sing-box-config.json" <<EOF
{
  "log": {"level": "warn", "timestamp": true},
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
${tun_fields}
      "address": ["${TUN_NET}.1/24"],
      "mtu": 1500,
      "strict_route": false,
      "dns_mode": "disabled",
      "stack": "gvisor"
    }
  ],
  "outbounds": [${outbounds_json}, {"type": "block", "tag": "block"}],
  "route": {
    "rules": [
      {"inbound": ["tun-in"], "network": ["udp", "icmp"], "action": "reject", "method": "drop"},
      ${routes_json},
      {"inbound": ["tun-in"], "action": "reject", "method": "drop"}
    ],
    "auto_detect_interface": false,
    "final": "block"
  }
}
EOF
}

generate_client_profile_configs_to() {
  local dir="$1" id="$2" key socks_port rathole_port
  profile_load "$id" || die "客户端配置不存在: $id"
  key="node_${P_NAME//-/_}"
  socks_port=$((1080 + P_INDEX))
  rathole_port=$((17000 + P_INDEX))
  mkdir -p "$dir" || die "无法创建临时目录 $dir"
  cat > "$dir/xray-config.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "policy": {"levels": {"0": {"connIdle": 31536000}}},
  "inbounds": [
    {
      "tag": "rathole-in",
      "listen": "127.0.0.1",
      "port": $rathole_port,
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1",
        "port": 7000,
        "network": "tcp",
        "followRedirect": false
      }
    },
    {
      "tag": "socks-in",
      "listen": "127.0.0.1",
      "port": $socks_port,
      "protocol": "socks",
      "settings": {
        "auth": "password",
        "accounts": [
          {"user": "${P_SOCKS_USER}", "pass": "${P_SOCKS_PASS}"}
        ],
        "udp": false
      }
    }
  ],
  "outbounds": [
    {
      "tag": "vless-out",
      "protocol": "vless",
      "settings": {
        "address": "${P_SERVER_ADDR}",
        "port": $P_PORT,
        "id": "${P_UUID}",
        "encryption": "none",
        "flow": "xtls-rprx-vision",
        "level": 0
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "serverName": "${P_SNI}",
          "fingerprint": "chrome",
          "password": "${P_REALITY_PUBLIC}",
          "shortId": "${P_SHORT_ID}",
          "spiderX": "${P_SPIDER_X}"
        }
      }
    },
    {"tag": "direct", "protocol": "freedom", "settings": {"domainStrategy": "AsIs"}},
    {"tag": "block", "protocol": "blackhole", "settings": {}}
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {"type": "field", "inboundTag": ["rathole-in"], "outboundTag": "vless-out"},
      {"type": "field", "inboundTag": ["socks-in"], "ip": ["${P_VIP}/32"], "outboundTag": "direct"},
      {"type": "field", "inboundTag": ["socks-in"], "outboundTag": "block"}
    ]
  }
}
EOF
  cat > "$dir/rathole-client.toml" <<EOF
[client]
remote_addr = "127.0.0.1:$rathole_port"
heartbeat_timeout = 40
retry_interval = 1

[client.transport]
type = "tcp"

[client.transport.tcp]
nodelay = false
keepalive_secs = 20
keepalive_interval = 8

[client.services.${key}]
local_addr = "127.0.0.1:$socks_port"
token = "${P_RATHOLE_TOKEN}"
nodelay = false
EOF
}

validate_configs_to() {
  local dir="$1" role="$2" logf
  logf="$TMP_DIR/validate-$$.log"
  if ! "$BIN_DIR/xray$EXE_SUFFIX" run -test -config "$dir/xray-config.json" >"$logf" 2>&1; then
    cat "$logf" >&2
    die "Xray 配置校验失败"
  fi
  if [ "$role" = "server" ]; then
    if ! "$BIN_DIR/sing-box$EXE_SUFFIX" check -c "$dir/sing-box-config.json" >"$logf" 2>&1; then
      cat "$logf" >&2
      die "sing-box 配置校验失败"
    fi
  fi
}

apply_configs_to() {
  local dir="$1" role="$2"
  [ "$role" = "server" ] || die "内部错误: apply_configs_to 只用于服务端"
  mkdir -p "$ETC_XRAY" "$ETC_RATHOLE" "$ETC_SINGBOX" || die "无法创建配置目录"
  cp "$dir/xray-config.json" "$ETC_XRAY/config.json" || die "写入 Xray 配置失败"
  cp "$dir/rathole-server.toml" "$ETC_RATHOLE/server.toml" || die "写入 rathole 服务端配置失败"
  cp "$dir/sing-box-config.json" "$ETC_SINGBOX/config.json" || die "写入 sing-box 配置失败"
  chmod 600 "$ETC_XRAY/config.json" "$ETC_RATHOLE/server.toml" "$ETC_SINGBOX/config.json" 2>/dev/null || true
}

apply_client_profile_configs_to() {
  local dir="$1" id="$2" xdir rdir
  xdir="$ETC_XRAY/clients/$id"
  rdir="$ETC_RATHOLE/clients/$id"
  mkdir -p "$xdir" "$rdir" || die "无法创建客户端配置目录"
  chmod 700 "$ETC_XRAY/clients" "$ETC_RATHOLE/clients" "$xdir" "$rdir" 2>/dev/null || true
  cp "$dir/xray-config.json" "$xdir/config.json" || die "写入 Xray 配置失败"
  cp "$dir/rathole-client.toml" "$rdir/client.toml" || die "写入 rathole 客户端配置失败"
  chmod 600 "$xdir/config.json" "$rdir/client.toml" 2>/dev/null || true
}

backup_configs() {
  local ts dir f name
  ts="$(date +%Y%m%d-%H%M%S)"
  dir="$BACKUP_DIR/$ts"
  mkdir -p "$dir" || return 1
  chmod 700 "$BACKUP_DIR" "$dir" 2>/dev/null || true
  if [ "${TUN_ROLE:-}" = "client" ]; then
    [ -d "$PROFILES_DIR" ] && cp -a "$PROFILES_DIR" "$dir/profiles" 2>/dev/null || true
    [ -d "$ETC_XRAY/clients" ] && cp -a "$ETC_XRAY/clients" "$dir/xray-clients" 2>/dev/null || true
    [ -d "$ETC_RATHOLE/clients" ] && cp -a "$ETC_RATHOLE/clients" "$dir/rathole-clients" 2>/dev/null || true
    [ -f "$STATE_FILE" ] && cp "$STATE_FILE" "$dir/state.conf" 2>/dev/null || true
  else
    for f in "$ETC_XRAY/config.json" "$ETC_RATHOLE/server.toml" "$ETC_SINGBOX/config.json" "$STATE_FILE"; do
      [ -f "$f" ] || continue
      name="$(printf '%s' "$f" | tr '/' '_')"
      cp "$f" "$dir/$name" 2>/dev/null || true
    done
  fi
  printf '%s\n' "$dir"
}

regenerate_server_and_restart() {
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/tunnel-cfg.XXXXXX")" || die "mktemp 失败"
  generate_server_configs_to "$tmp"
  validate_configs_to "$tmp" server
  apply_configs_to "$tmp" server
  rm -rf "$tmp"
  save_server_state
  restart_server_services
}

regenerate_client_profile_configs() {
  local id="$1" tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/tunnel-cfg.XXXXXX")" || die "mktemp 失败"
  generate_client_profile_configs_to "$tmp" "$id"
  validate_configs_to "$tmp" client
  apply_client_profile_configs_to "$tmp" "$id"
  rm -rf "$tmp"
}

# ---------------------------------------------------------------------------
# Address boot helpers / service management
# ---------------------------------------------------------------------------
ensure_win_path_entry() {
  local psf="$ROOT/bin/.add-path-$$.ps1" winbin
  have powershell.exe || { warn "未找到 powershell.exe；请手动将 $BIN_DIR 加入 PATH 后重开终端使用 ivpn"; return 0; }
  winbin="$(cygpath -w "$BIN_DIR")"
  mkdir -p "$ROOT/bin" || return 1
  cat > "$psf" <<EOF
\$dir = '${winbin}'
\$p = [Environment]::GetEnvironmentVariable('Path','Machine')
if (\$null -eq \$p) { \$p = '' }
\$parts = @(\$p -split ';' | Where-Object { \$_ -ne '' })
if (\$parts -notcontains \$dir) {
  \$new = if (\$p) { \$p.TrimEnd(';') + ';' + \$dir } else { \$dir }
  [Environment]::SetEnvironmentVariable('Path', \$new, 'Machine')
}
EOF
  MSYS_NO_PATHCONV=1 powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$psf")" >/dev/null 2>&1 || warn "向系统 PATH 添加 $BIN_DIR 失败；请手动添加后重开终端使用 ivpn"
  rm -f "$psf"
  if [ "${WIN_IVPN_PATH_NOTED:-0}" != "1" ]; then
    info "Windows: 已尝试将 $BIN_DIR 加入系统 PATH；如当前终端找不到 ivpn，请重新打开终端。"
    WIN_IVPN_PATH_NOTED=1
  fi
}

remove_win_path_entry() {
  local psf="$ROOT/bin/.remove-path-$$.ps1" winbin
  have powershell.exe || return 0
  winbin="$(cygpath -w "$BIN_DIR")"
  mkdir -p "$ROOT/bin" || return 0
  cat > "$psf" <<EOF
\$dir = '${winbin}'
\$p = [Environment]::GetEnvironmentVariable('Path','Machine')
if (\$p) {
  \$parts = @(\$p -split ';' | Where-Object { \$_ -ne '' -and \$_ -ne \$dir })
  [Environment]::SetEnvironmentVariable('Path', (\$parts -join ';'), 'Machine')
}
EOF
  MSYS_NO_PATHCONV=1 powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$psf")" >/dev/null 2>&1 || true
  rm -f "$psf"
}

install_self_copy() {
  local marker="tunnel-ivpn-wrapper"
  if [ "$OS_KIND" = "windows" ]; then
    mkdir -p "$ROOT/bin" || die "无法创建 $ROOT/bin"
    if [ "$SCRIPT_PATH" != "$SELF_INSTALL" ]; then
      cp "$SCRIPT_PATH" "$SELF_INSTALL" || die "复制脚本到 $SELF_INSTALL 失败"
    fi
    chmod 755 "$SELF_INSTALL" 2>/dev/null || true
    if [ -e "$IVPN_BIN" ] && ! grep -q "$marker" "$IVPN_BIN" 2>/dev/null; then
      die "$IVPN_BIN 已存在且不是本脚本创建的命令；为避免覆盖已有命令，已停止"
    fi
    if [ -e "$IVPN_CMD" ] && ! grep -q "$marker" "$IVPN_CMD" 2>/dev/null; then
      die "$IVPN_CMD 已存在且不是本脚本创建的命令；为避免覆盖已有命令，已停止"
    fi
    local bash_posix bash_win self_win
    bash_posix="$(command -v bash 2>/dev/null || true)"
    [ -n "$bash_posix" ] || die "无法定位 bash，不能创建 ivpn 命令"
    bash_win="$(cygpath -w "$bash_posix")"
    self_win="$(cygpath -w "$SELF_INSTALL")"
    {
      printf '#!/usr/bin/env bash\n'
      printf '# %s\n' "$marker"
      printf 'exec "%s" "$@"\n' "$SELF_INSTALL"
    } > "$IVPN_BIN"
    {
      printf '@echo off\r\n'
      printf 'rem %s\r\n' "$marker"
      printf '"%s" "%s" %%*\r\n' "$bash_win" "$self_win"
    } > "$IVPN_CMD"
    chmod 755 "$IVPN_BIN" "$IVPN_CMD" 2>/dev/null || true
    ensure_win_path_entry
    return 0
  fi
  if [ "$SCRIPT_PATH" != "$SELF_INSTALL" ]; then
    mkdir -p "$(dirname "$SELF_INSTALL")" || die "无法创建 $(dirname "$SELF_INSTALL")"
    cp "$SCRIPT_PATH" "$SELF_INSTALL" || die "复制脚本到 $SELF_INSTALL 失败"
  fi
  chmod 755 "$SELF_INSTALL"
  if [ -e "$IVPN_BIN" ] && ! grep -q "$marker" "$IVPN_BIN" 2>/dev/null; then
    die "$IVPN_BIN 已存在且不是本脚本创建的命令；为避免覆盖已有命令，已停止"
  fi
  mkdir -p "$(dirname "$IVPN_BIN")" || die "无法创建 $(dirname "$IVPN_BIN")"
  local tmpc="$IVPN_BIN.tmp.$$"
  {
    printf '#!/usr/bin/env bash\n'
    printf '# %s\n' "$marker"
    printf 'exec "%s" "$@"\n' "$SELF_INSTALL"
  } > "$tmpc" || die "写入 $IVPN_BIN 失败"
  chmod 755 "$tmpc"
  mv -f "$tmpc" "$IVPN_BIN" || die "安装 $IVPN_BIN 失败"
}

address_apply_all_profiles() {
  local vip vips
  vips="$(client_profile_vips | tr '\n' ' ')"
  [ -n "$vips" ] || return 0
  case "$OS_KIND" in
    linux)
      for vip in $vips; do
        ip addr replace "$vip/32" dev lo || die "添加回环 VIP $vip 失败"
      done
      ;;
    macos)
      for vip in $vips; do address_add_ip "$vip"; done
      ;;
    windows)
      write_win_address_cmd
      for vip in $vips; do
        MSYS_NO_PATHCONV=1 netsh interface ipv4 add address name="Loopback Pseudo-Interface 1" address="$vip" mask="255.255.255.255" >/dev/null 2>&1 || true
      done
      ;;
  esac
}

boot_address_up() {
  load_state || return 0
  [ "${TUN_ROLE:-}" = "client" ] || return 0
  address_apply_all_profiles
}

boot_address_down() {
  local vip
  load_state || return 0
  [ "${TUN_ROLE:-}" = "client" ] || return 0
  for vip in $(client_profile_vips); do
    address_remove_ip "$vip"
  done
}

write_win_address_cmd() {
  local f="$ROOT/bin/tunnel-address.cmd" vip
  mkdir -p "$ROOT/bin" || return 1
  printf '@echo off\r\n' > "$f"
  for vip in $(client_profile_vips); do
    printf 'netsh interface ipv4 add address name="Loopback Pseudo-Interface 1" address=%s mask=255.255.255.255 >nul 2>&1\r\n' "$vip" >> "$f"
  done
}

# ---- Linux systemd ----
linux_write_server_units() {
  mkdir -p "$LINUX_SYSTEMD_DIR" || die "无法创建 $LINUX_SYSTEMD_DIR"
  cat > "$LINUX_SYSTEMD_DIR/rathole-server.service" <<EOF
[Unit]
Description=Tunnel rathole server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BIN_DIR/rathole $ETC_RATHOLE/server.toml
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  cat > "$LINUX_SYSTEMD_DIR/xray.service" <<EOF
[Unit]
Description=Tunnel Xray systemd service
After=network-online.target rathole-server.service
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=$BIN_DIR/xray run -test -config $ETC_XRAY/config.json
ExecStart=$BIN_DIR/xray run -config $ETC_XRAY/config.json
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  cat > "$LINUX_SYSTEMD_DIR/sing-box.service" <<EOF
[Unit]
Description=Tunnel sing-box TUN router
After=network-online.target rathole-server.service
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=$BIN_DIR/sing-box check -c $ETC_SINGBOX/config.json
ExecStart=$BIN_DIR/sing-box run -c $ETC_SINGBOX/config.json
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || die "systemctl daemon-reload 失败"
  systemctl enable rathole-server.service xray.service sing-box.service >/dev/null 2>&1 || die "systemctl enable 服务端失败"
}

linux_write_client_base_units() {
  mkdir -p "$LINUX_SYSTEMD_DIR" || die "无法创建 $LINUX_SYSTEMD_DIR"
  cat > "$LINUX_SYSTEMD_DIR/tunnel-address.service" <<EOF
[Unit]
Description=Tunnel client virtual IPs on loopback
After=local-fs.target
Before=network-online.target xray-client@.service rathole-client@.service

[Service]
Type=oneshot
ExecStart=$SELF_INSTALL _boot-address-up
ExecStop=$SELF_INSTALL _boot-address-down
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  cat > "$LINUX_SYSTEMD_DIR/xray-client@.service" <<EOF
[Unit]
Description=Tunnel Xray client %i
After=network-online.target tunnel-address.service
Wants=network-online.target
Requires=tunnel-address.service

[Service]
Type=simple
ExecStartPre=$BIN_DIR/xray run -test -config $ETC_XRAY/clients/%i/config.json
ExecStart=$BIN_DIR/xray run -config $ETC_XRAY/clients/%i/config.json
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  cat > "$LINUX_SYSTEMD_DIR/rathole-client@.service" <<EOF
[Unit]
Description=Tunnel rathole client %i
After=network-online.target xray-client@%i.service tunnel-address.service
Wants=network-online.target
Requires=xray-client@%i.service

[Service]
Type=simple
ExecStart=$BIN_DIR/rathole $ETC_RATHOLE/clients/%i/client.toml
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload >/dev/null 2>&1 || die "systemctl daemon-reload 失败"
  systemctl enable tunnel-address.service >/dev/null 2>&1 || die "systemctl enable tunnel-address.service 失败"
}

linux_write_client_profile_services() {
  local id="$1"
  systemctl daemon-reload >/dev/null 2>&1 || return 1
  systemctl enable "xray-client@$id.service" "rathole-client@$id.service" >/dev/null 2>&1
}

linux_start_client_profile_services() {
  local id="$1"
  systemctl start tunnel-address.service || return 1
  systemctl start "xray-client@$id.service" || return 1
  sleep 1
  systemctl start "rathole-client@$id.service" || return 1
}

linux_stop_client_profile_services() {
  local id="$1"
  systemctl stop "rathole-client@$id.service" "xray-client@$id.service" >/dev/null 2>&1 || true
}

linux_restart_client_profile_services() {
  local id="$1"
  linux_stop_client_profile_services "$id"
  sleep 1
  systemctl start "xray-client@$id.service" || return 1
  sleep 1
  systemctl start "rathole-client@$id.service" || return 1
}

linux_disable_client_profile_services() {
  local id="$1"
  systemctl disable --now "rathole-client@$id.service" "xray-client@$id.service" >/dev/null 2>&1 || true
}

linux_start_server_services() {
  systemctl start rathole-server.service || return 1
  sleep 1
  systemctl start xray.service || return 1
  sleep 1
  systemctl start sing-box.service || return 1
}
linux_start_client_services() {
  local id
  systemctl start tunnel-address.service || return 1
  for id in $(profile_ids); do
    systemctl start "xray-client@$id.service" || return 1
  done
  sleep 1
  for id in $(profile_ids); do
    systemctl start "rathole-client@$id.service" || return 1
  done
}
linux_stop_server_services() { systemctl stop sing-box.service xray.service rathole-server.service >/dev/null 2>&1 || true; }
linux_stop_client_services() {
  local id
  for id in $(profile_ids); do
    systemctl stop "rathole-client@$id.service" "xray-client@$id.service" >/dev/null 2>&1 || true
  done
}
linux_restart_server_services() { linux_stop_server_services; sleep 1; linux_start_server_services; }
linux_restart_client_services() { linux_stop_client_services; sleep 1; linux_start_client_services; }

# ---- macOS launchd ----
xml_escape() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }

mac_write_daemon_plist() {
  local name="$1" label plist arg
  shift
  label="com.tunnel.$name"
  plist="$MAC_DAEMON_DIR/$label.plist"
  mkdir -p "$MAC_DAEMON_DIR" "$LOG_DIR" || die "无法创建 launchd/log 目录"
  {
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' '<plist version="1.0">' '<dict>'
    printf '  <key>Label</key><string>%s</string>\n' "$(xml_escape "$label")"
    printf '%s\n' '  <key>ProgramArguments</key>' '  <array>'
    for arg in "$@"; do printf '    <string>%s</string>\n' "$(xml_escape "$arg")"; done
    printf '%s\n' '  </array>'
    printf '%s\n' '  <key>RunAtLoad</key><true/>' '  <key>KeepAlive</key><true/>' '  <key>ProcessType</key><string>Background</string>' '  <key>ThrottleInterval</key><integer>5</integer>'
    printf '  <key>StandardOutPath</key><string>%s</string>\n' "$(xml_escape "$LOG_DIR/$name.out.log")"
    printf '  <key>StandardErrorPath</key><string>%s</string>\n' "$(xml_escape "$LOG_DIR/$name.err.log")"
    printf '%s\n' '</dict>' '</plist>'
  } > "$plist"
}

mac_write_oneshot_plist() {
  local name="$1" label plist arg
  shift
  label="com.tunnel.$name"
  plist="$MAC_DAEMON_DIR/$label.plist"
  mkdir -p "$MAC_DAEMON_DIR" || die "无法创建 $MAC_DAEMON_DIR"
  {
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' '<plist version="1.0">' '<dict>'
    printf '  <key>Label</key><string>%s</string>\n' "$(xml_escape "$label")"
    printf '%s\n' '  <key>ProgramArguments</key>' '  <array>'
    for arg in "$@"; do printf '    <string>%s</string>\n' "$(xml_escape "$arg")"; done
    printf '%s\n' '  </array>'
    printf '%s\n' '  <key>RunAtLoad</key><true/>' '  <key>KeepAlive</key><false/>' '  <key>ProcessType</key><string>Background</string>'
    printf '%s\n' '</dict>' '</plist>'
  } > "$plist"
}

mac_write_server_plists() {
  if [ "$ARCH" = "arm64" ]; then
    mac_write_daemon_plist rathole /usr/bin/arch -x86_64 "$BIN_DIR/rathole" "$ETC_RATHOLE/server.toml"
  else
    mac_write_daemon_plist rathole "$BIN_DIR/rathole" "$ETC_RATHOLE/server.toml"
  fi
  mac_write_daemon_plist xray "$BIN_DIR/xray" run -config "$ETC_XRAY/config.json"
  mac_write_daemon_plist singbox "$BIN_DIR/sing-box" run -c "$ETC_SINGBOX/config.json"
}
mac_write_client_base_plists() {
  mac_write_oneshot_plist address "$SELF_INSTALL" _boot-address-up
}

mac_write_client_profile_plists() {
  local id="$1" args
  mac_write_daemon_plist "xray.$id" "$BIN_DIR/xray" run -config "$ETC_XRAY/clients/$id/config.json"
  if [ "$ARCH" = "arm64" ]; then
    mac_write_daemon_plist "rathole.$id" /usr/bin/arch -x86_64 "$BIN_DIR/rathole" "$ETC_RATHOLE/clients/$id/client.toml"
  else
    mac_write_daemon_plist "rathole.$id" "$BIN_DIR/rathole" "$ETC_RATHOLE/clients/$id/client.toml"
  fi
}

mac_load_label() {
  local name="$1" label plist
  label="com.tunnel.$name"
  plist="$MAC_DAEMON_DIR/$label.plist"
  launchctl bootout "system/$label" >/dev/null 2>&1 || true
  if ! launchctl bootstrap system "$plist" >/dev/null 2>&1; then
    launchctl load -w "$plist" >/dev/null 2>&1 || return 1
  fi
  launchctl enable "system/$label" >/dev/null 2>&1 || true
  return 0
}
mac_stop_label() {
  local name="$1" label plist
  label="com.tunnel.$name"
  plist="$MAC_DAEMON_DIR/$label.plist"
  launchctl bootout "system/$label" >/dev/null 2>&1 || launchctl unload "$plist" >/dev/null 2>&1 || true
}
mac_start_server_services() {
  mac_load_label rathole || return 1
  sleep 1
  mac_load_label xray || return 1
  sleep 1
  mac_load_label singbox || return 1
}
mac_start_client_services() {
  local id
  mac_load_label address || true
  sleep 1
  for id in $(profile_ids); do
    mac_load_label "xray.$id" || return 1
  done
  sleep 1
  for id in $(profile_ids); do
    mac_load_label "rathole.$id" || return 1
  done
}
mac_start_client_profile_services() {
  local id="$1"
  mac_load_label address || true
  sleep 1
  mac_load_label "xray.$id" || return 1
  sleep 1
  mac_load_label "rathole.$id" || return 1
}
mac_stop_client_profile_services() {
  local id="$1"
  mac_stop_label "rathole.$id"
  mac_stop_label "xray.$id"
}
mac_restart_client_profile_services() {
  local id="$1"
  mac_stop_client_profile_services "$id"
  sleep 1
  mac_load_label "xray.$id" || return 1
  sleep 1
  mac_load_label "rathole.$id" || return 1
}
mac_disable_client_profile_services() {
  local id="$1" label plist
  mac_stop_client_profile_services "$id"
  for label in "com.tunnel.xray.$id" "com.tunnel.rathole.$id"; do
    plist="$MAC_DAEMON_DIR/$label.plist"
    rm -f "$plist" 2>/dev/null || true
  done
}
mac_stop_server_services() { mac_stop_label singbox; mac_stop_label xray; mac_stop_label rathole; }
mac_stop_client_services() {
  local id
  for id in $(profile_ids); do
    mac_stop_client_profile_services "$id"
  done
}
mac_restart_server_services() { mac_stop_server_services; sleep 1; mac_start_server_services; }
mac_restart_client_services() { mac_stop_client_services; sleep 1; mac_start_client_services; }

# ---- Windows Task Scheduler ----
win_create_task_xml() {
  # win_create_task_xml <task-name> <exe-win-path> <arguments> <boot-delay-seconds>
  local task="$1" exe="$2" args="$3" delay="${4:-0}" xmlf="$ROOT/tasks/$1.xml" delay_xml=""
  mkdir -p "$ROOT/tasks" || return 1
  if [ "$delay" -gt 0 ]; then delay_xml="<Delay>PT${delay}S</Delay>"; fi
  cat > "$xmlf" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>Tunnel service $task</Description></RegistrationInfo>
  <Triggers>
    <BootTrigger><Enabled>true</Enabled>${delay_xml}</BootTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author"><UserId>S-1-5-18</UserId><LogonType>ServiceAccount</LogonType><RunLevel>HighestAvailable</RunLevel></Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <DisallowStartOnRemoteAppSession>false</DisallowStartOnRemoteAppSession>
    <UseUnifiedSchedulingEngine>true</UseUnifiedSchedulingEngine>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>7</Priority>
    <RestartOnFailure><Interval>PT1M</Interval><Count>999</Count></RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec><Command>$(xml_escape "$exe")</Command><Arguments>$(xml_escape "$args")</Arguments></Exec>
  </Actions>
</Task>
EOF
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' schtasks /Create /TN "$task" /XML "$(cygpath -w "$xmlf")" /F >/dev/null 2>&1
}
win_run_task() {
  local task="$1"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' schtasks /Run /TN "$task" >/dev/null 2>&1
}
win_end_task() {
  local task="$1"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' schtasks /End /TN "$task" >/dev/null 2>&1 || true
}
win_task_exists() {
  local task="$1"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' schtasks /Query /TN "$task" >/dev/null 2>&1
}
win_delete_task() {
  local task="$1"
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' schtasks /Delete /TN "$task" /F >/dev/null 2>&1 || true
}
win_write_server_tasks() {
  local wb wx wr ws
  wb="$(cygpath -w "$BIN_DIR")"
  wx="$(cygpath -w "$ETC_XRAY")"
  wr="$(cygpath -w "$ETC_RATHOLE")"
  ws="$(cygpath -w "$ETC_SINGBOX")"
  win_create_task_xml "Tunnel-Rathole" "$wb\\rathole.exe" "\"$wr\\server.toml\"" 0 || die "创建计划任务 Tunnel-Rathole 失败"
  win_create_task_xml "Tunnel-Xray" "$wb\\xray.exe" "run -config \"$wx\\config.json\"" 3 || die "创建计划任务 Tunnel-Xray 失败"
  win_create_task_xml "Tunnel-SingBox" "$wb\\sing-box.exe" "run -c \"$ws\\config.json\"" 6 || die "创建计划任务 Tunnel-SingBox 失败"
}
win_write_client_base_tasks() {
  win_create_task_xml "Tunnel-Address" "cmd.exe" "/c \"$WIN_ROOT\\bin\\tunnel-address.cmd\"" 0 || die "创建计划任务 Tunnel-Address 失败"
}

win_write_client_profile_tasks() {
  local id="$1" wb wx wr
  wb="$(cygpath -w "$BIN_DIR")"
  wx="$(cygpath -w "$ETC_XRAY")"
  wr="$(cygpath -w "$ETC_RATHOLE")"
  win_create_task_xml "Tunnel-Xray-$id" "$wb\\xray.exe" "run -config \"$wx\\clients\\$id\\config.json\"" 3 || die "创建计划任务 Tunnel-Xray-$id 失败"
  win_create_task_xml "Tunnel-Rathole-$id" "$wb\\rathole.exe" "\"$wr\\clients\\$id\\client.toml\"" 8 || die "创建计划任务 Tunnel-Rathole-$id 失败"
}

win_start_client_profile_services() {
  local id="$1"
  win_run_task "Tunnel-Address" || true
  sleep 1
  win_run_task "Tunnel-Xray-$id" || return 1
  sleep 1
  win_run_task "Tunnel-Rathole-$id" || return 1
}
win_stop_client_profile_services() {
  local id="$1"
  win_end_task "Tunnel-Rathole-$id"
  win_end_task "Tunnel-Xray-$id"
  sleep 1
}
win_restart_client_profile_services() {
  local id="$1"
  win_stop_client_profile_services "$id"
  win_start_client_profile_services "$id"
}
win_disable_client_profile_services() {
  local id="$1"
  win_stop_client_profile_services "$id"
  win_delete_task "Tunnel-Xray-$id"
  win_delete_task "Tunnel-Rathole-$id"
}
win_start_server_services() {
  win_run_task "Tunnel-Rathole" || return 1
  sleep 1
  win_run_task "Tunnel-Xray" || return 1
  sleep 1
  win_run_task "Tunnel-SingBox" || return 1
}
win_start_client_services() {
  local id
  win_run_task "Tunnel-Address" || true
  for id in $(profile_ids); do
    win_run_task "Tunnel-Xray-$id" || return 1
  done
  sleep 1
  for id in $(profile_ids); do
    win_run_task "Tunnel-Rathole-$id" || return 1
  done
}
win_stop_server_services() { win_end_task "Tunnel-SingBox"; win_end_task "Tunnel-Xray"; win_end_task "Tunnel-Rathole"; sleep 1; }
win_stop_client_services() {
  local id
  for id in $(profile_ids); do
    win_end_task "Tunnel-Rathole-$id"
    win_end_task "Tunnel-Xray-$id"
  done
  sleep 1
}
win_restart_server_services() { win_stop_server_services; win_start_server_services; }
win_restart_client_services() { win_stop_client_services; win_start_client_services; }

# ---- unified dispatch ----
write_server_service_files() {
  case "$OS_KIND" in
    linux) linux_write_server_units ;;
    macos) mac_write_server_plists ;;
    windows) win_write_server_tasks ;;
  esac
}
write_client_base_service_files() {
  case "$OS_KIND" in
    linux) linux_write_client_base_units ;;
    macos) mac_write_client_base_plists ;;
    windows) win_write_client_base_tasks ;;
  esac
}
write_client_profile_service_files() {
  local id="$1"
  case "$OS_KIND" in
    linux) linux_write_client_profile_services "$id" ;;
    macos) mac_write_client_profile_plists "$id" ;;
    windows) win_write_client_profile_tasks "$id" ;;
  esac
}
start_client_profile_services() {
  local id="$1"
  case "$OS_KIND" in
    linux) linux_start_client_profile_services "$id" ;;
    macos) mac_start_client_profile_services "$id" ;;
    windows) win_start_client_profile_services "$id" ;;
  esac
}
stop_client_profile_services() {
  local id="$1"
  case "$OS_KIND" in
    linux) linux_stop_client_profile_services "$id" ;;
    macos) mac_stop_client_profile_services "$id" ;;
    windows) win_stop_client_profile_services "$id" ;;
  esac
}
restart_client_profile_services() {
  local id="$1"
  case "$OS_KIND" in
    linux) linux_restart_client_profile_services "$id" ;;
    macos) mac_restart_client_profile_services "$id" ;;
    windows) win_restart_client_profile_services "$id" ;;
  esac
}
disable_client_profile_services() {
  local id="$1"
  case "$OS_KIND" in
    linux) linux_disable_client_profile_services "$id" ;;
    macos) mac_disable_client_profile_services "$id" ;;
    windows) win_disable_client_profile_services "$id" ;;
  esac
}
start_server_services() {
  case "$OS_KIND" in
    linux) linux_start_server_services ;;
    macos) mac_start_server_services ;;
    windows) win_start_server_services ;;
  esac
}
start_client_services() {
  case "$OS_KIND" in
    linux) linux_start_client_services ;;
    macos) mac_start_client_services ;;
    windows) win_start_client_services ;;
  esac
}
stop_server_services() {
  case "$OS_KIND" in
    linux) linux_stop_server_services ;;
    macos) mac_stop_server_services ;;
    windows) win_stop_server_services ;;
  esac
}
stop_client_services() {
  case "$OS_KIND" in
    linux) linux_stop_client_services ;;
    macos) mac_stop_client_services ;;
    windows) win_stop_client_services ;;
  esac
}
restart_server_services() {
  case "$OS_KIND" in
    linux) linux_restart_server_services ;;
    macos) mac_restart_server_services ;;
    windows) win_restart_server_services ;;
  esac
}
restart_client_services() {
  case "$OS_KIND" in
    linux) linux_restart_client_services ;;
    macos) mac_restart_client_services ;;
    windows) win_restart_client_services ;;
  esac
}

service_state_line() {
  local role="$1" svc="$2" state="unknown" unit="$2"
  case "$OS_KIND" in
    linux)
      case "$svc" in
        rathole)
          if [ "${TUN_ROLE:-}" = "server" ]; then unit="rathole-server"; else unit="rathole-client"; fi ;;
        singbox) unit="sing-box" ;;
        address) unit="tunnel-address" ;;
      esac
      if systemctl is-active --quiet "$unit.service" 2>/dev/null; then state="active"; else state="inactive"; fi
      ;;
    macos)
      if launchctl print "system/com.tunnel.$svc" >/dev/null 2>&1; then state="loaded"; else state="not-loaded"; fi
      ;;
    windows)
      case "$svc" in
        xray) if MSYS_NO_PATHCONV=1 tasklist /FI "IMAGENAME eq xray.exe" /NH 2>/dev/null | grep -qi 'xray.exe'; then state="running"; else state="not-running"; fi ;;
        rathole)
          if MSYS_NO_PATHCONV=1 tasklist /FI "IMAGENAME eq rathole.exe" /NH 2>/dev/null | grep -qi 'rathole.exe'; then state="running"; else state="not-running"; fi ;;
        singbox)
          if MSYS_NO_PATHCONV=1 tasklist /FI "IMAGENAME eq sing-box.exe" /NH 2>/dev/null | grep -qi 'sing-box.exe'; then state="running"; else state="not-running"; fi ;;
      esac
      ;;
  esac
  printf '  %-8s %-8s %s\n' "$role" "$svc" "$state"
}

# ---------------------------------------------------------------------------
# Preflight / install flows
# ---------------------------------------------------------------------------
check_root_dir_empty_or_absent() {
  if [ -e "$ROOT" ] && [ -n "$(ls -A "$ROOT" 2>/dev/null || true)" ]; then
    die "检测到 $ROOT 已存在且非空，但缺少状态文件 ${STATE_FILE}；拒绝覆盖已有部署。请人工检查。"
  fi
}

check_existing_conflicts() {
  local role="$1" p existing=""
  check_root_dir_empty_or_absent
  for p in \
    "$STATE_FILE" "$IVPN_BIN" \
    "$BIN_DIR/xray$EXE_SUFFIX" "$BIN_DIR/rathole$EXE_SUFFIX" "$BIN_DIR/sing-box$EXE_SUFFIX" \
    "$ETC_XRAY/config.json" "$ETC_RATHOLE/server.toml" "$ETC_RATHOLE/client.toml" "$ETC_SINGBOX/config.json" \
    "$SELF_INSTALL"; do
    if [ -e "$p" ]; then existing="$existing $p"; fi
  done
  if [ -d "$ETC_XRAY/clients" ] && [ -n "$(ls -A "$ETC_XRAY/clients" 2>/dev/null || true)" ]; then existing="$existing $ETC_XRAY/clients"; fi
  if [ -d "$ETC_RATHOLE/clients" ] && [ -n "$(ls -A "$ETC_RATHOLE/clients" 2>/dev/null || true)" ]; then existing="$existing $ETC_RATHOLE/clients"; fi
  if [ "$OS_KIND" = "linux" ]; then
    for p in \
      "$LINUX_SYSTEMD_DIR/xray.service" "$LINUX_SYSTEMD_DIR/rathole-server.service" \
      "$LINUX_SYSTEMD_DIR/rathole-client.service" "$LINUX_SYSTEMD_DIR/sing-box.service" \
      "$LINUX_SYSTEMD_DIR/xray-client@.service" "$LINUX_SYSTEMD_DIR/rathole-client@.service" \
      "$LINUX_SYSTEMD_DIR/tunnel-address.service" \
      "$LINUX_SYSTEMD_DIR/wg-sampler.service" "$LINUX_SYSTEMD_DIR/wg-sampler.timer"; do
      if [ -e "$p" ]; then existing="$existing $p"; fi
    done
  elif [ "$OS_KIND" = "macos" ]; then
    for p in "$MAC_DAEMON_DIR"/com.tunnel.*.plist; do
      if [ -e "$p" ]; then existing="$existing $p"; fi
    done
  else
    local task
    for task in Tunnel-Xray Tunnel-Rathole Tunnel-SingBox Tunnel-Address Tunnel-WgSampler; do
      if win_task_exists "$task"; then existing="$existing task:$task"; fi
    done
  fi
  if [ -n "$existing" ]; then
    die "检测到已有隧道相关文件/任务，缺少本脚本状态文件，拒绝覆盖:$existing. 请人工确认是否是旧安装。"
  fi
}

preflight_server_fresh() {
  local p
  for p in "$TUN_PORT" 7000 10085 20001; do
    if port_in_use "$p"; then die "端口 $p 已被占用；为不影响已有业务，已停止。请先人工确认或改用其他端口。"; fi
  done
  if [ "$OS_KIND" = "linux" ]; then
    [ -e /dev/net/tun ] || die "缺少 /dev/net/tun；本脚本不会自动加载内核模块/modprobe，请人工处理后再试"
    if ip link show tun0 >/dev/null 2>&1; then die "已存在 tun0 接口；为避免影响现有网络，已停止"; fi
  fi
  if net_route_conflict "$TUN_NET"; then die "虚拟网段 ${TUN_NET}.0/24 已存在于现有路由；请人工确认或更换网段"; fi
}

preflight_client_fresh() {
  local p
  for p in 1080 17000; do
    if port_in_use "$p"; then die "本机端口 $p 已被占用；为不影响已有业务，已停止。"; fi
  done
  if net_route_conflict "$E_NET"; then die "虚拟网段 ${E_NET}.0/24 已存在于现有路由；请人工确认或更换网段"; fi
  if address_present "$E_VIP"; then die "回环地址 $E_VIP 已存在；请人工确认或让服务端分配其他 VIP"; fi
}

confirm_server_firewall() {
  printf '\n'
  info "本脚本不会修改任何现有防火墙、云安全组、系统路由、sysctl、内核模块或现有业务。"
  info "服务端需要现有防火墙/云安全组放行入站 TCP ${TUN_PORT}；客户端需要能出站访问服务端 TCP ${TUN_PORT}。"
  if ! confirm "请确认现有防火墙/云安全组已放行该流量，继续部署？" N; then
    die "已停止：未确认现有防火墙策略。"
  fi
}

print_token() {
  local name="$1" token
  token="$(enroll_token_encode "$name")"
  printf '\n'
  info "客户端 [$name] 注册令牌（含凭据，请通过安全渠道交给客户端，勿公开）："
  printf '%s\n' "$token"
  printf '\n'
}

install_services_common_dirs() {
  mkdir -p "$ROOT" "$BIN_DIR" "$LOG_DIR" "$STATE_DIR" || die "无法创建安装目录"
  chmod 700 "$ROOT" "$STATE_DIR" 2>/dev/null || true
}

deploy_server() {
  local auto_addr="" tport tnet tsni tpub cname first_octet tmp
  info ""
  info "=== 部署服务端 (hub) ==="
  check_existing_conflicts server
  require_mac_rosetta_for_arm64

  prompt "隧道监听 TCP 端口 (默认 8443，可自定义；不能是 1080/7000/10085/17000/20000-20253)" "8443"
  tport="$REPLY"
  port_ok "$tport" || die "端口无效或与内部保留端口冲突: $tport"
  TUN_PORT="$tport"
  TUN_ROLE="server"

  prompt "虚拟 IP 网段前缀 (默认 10.0.0，将生成 10.0.0.0/24 和 10.0.0.2、.3 ...)" "10.0.0"
  tnet="$(normalize_net "$REPLY")" || die "虚拟 IP 网段无效（示例: 10.0.0）"
  TUN_NET="$tnet"

  prompt "REALITY 目标域名 (需支持 TLS1.3+HTTP/2，客户端也用它作为 SNI)" "www.microsoft.com"
  tsni="$(printf '%s' "$REPLY" | tr 'A-Z' 'a-z')"
  sni_ok "$tsni" || die "REALITY 目标域名无效: $tsni"
  TUN_SNI="$tsni"

  if have curl; then auto_addr="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)"; fi
  host_ok "$auto_addr" || auto_addr=""
  if [ -n "$auto_addr" ]; then
    prompt "客户端连接服务端使用的公网 IP 或域名" "$auto_addr"
  else
    prompt "客户端连接服务端使用的公网 IP 或域名" ""
  fi
  tpub="$REPLY"
  host_ok "$tpub" || die "服务端对外地址无效: $tpub"
  TUN_PUBLIC_ADDR="$tpub"

  prompt "第一个客户端名称 (仅小写字母/数字/内部 -，最长 32)" "client"
  cname="$REPLY"
  name_ok "$cname" || die "客户端名称无效: $cname"

  preflight_server_fresh
  confirm_server_firewall

  info "检查并下载/校验锁定版本二进制..."
  install_component xray
  install_component rathole
  install_component sing-box
  generate_reality_keys
  TUN_SHORT_ID="$(rand_hex 8)"
  TUN_SPIDER_X="/"

  install_services_common_dirs
  first_octet=2
  create_client_file "$cname" "$first_octet"

  tmp="$(mktemp -d "${TMPDIR:-/tmp}/tunnel-cfg.XXXXXX")" || die "mktemp 失败"
  generate_server_configs_to "$tmp"
  validate_configs_to "$tmp" server
  apply_configs_to "$tmp" server
  rm -rf "$tmp"

  save_server_state
  install_self_copy
  write_server_service_files
  info "启动服务端服务..."
  start_server_services || die "启动服务端服务失败；请检查状态/日志（配置和状态已保存，可修复后进入维护模式）"

  if wait_port "$TUN_PORT" 10; then ok "Xray 已监听 TCP $TUN_PORT"; else warn "暂未检测到 TCP $TUN_PORT 监听，请检查服务日志"; fi
  if wait_port 7000 5; then ok "rathole 服务端已监听 127.0.0.1:7000"; else warn "暂未检测到 127.0.0.1:7000"; fi
  if wait_port 10085 5; then ok "Xray 本地统计 API 已监听 127.0.0.1:10085"; else warn "暂未检测到 127.0.0.1:10085"; fi
  ok "服务端部署完成（重启后由系统服务自动启动）。"
  info "客户端数量: 1；后续可在维护模式添加更多客户端。"
  print_token "$cname"
}

deploy_client() {
  local token saddr sport pid pid_default idx sp rp tmp
  info ""
  info "=== 部署客户端 (node) — 多服务器多活模式 ==="
  check_existing_conflicts client
  require_mac_rosetta_for_arm64
  prompt "粘贴服务端生成的客户端注册令牌 (一行 base64)" ""
  token="$REPLY"
  [ -n "$token" ] || die "注册令牌不能为空"
  decode_enroll_token "$token" || die "注册令牌无效或损坏；请从服务端维护模式重新生成"

  prompt "服务端地址 (IP 或域名)" "$E_SERVER_ADDR"
  saddr="$REPLY"
  host_ok "$saddr" || die "服务端地址无效: $saddr"
  prompt "服务端端口" "$E_PORT"
  sport="$REPLY"
  port_ok "$sport" || die "服务端端口无效: $sport"

  pid_default="$E_NAME"
  if profile_exists "$pid_default"; then
    local n=2
    while profile_exists "$E_NAME-$n"; do n=$((n + 1)); done
    pid_default="$E_NAME-$n"
  fi
  prompt "本机配置名称 (用于区分多个服务器，小写字母/数字/内部 -)" "$pid_default"
  pid="$REPLY"
  name_ok "$pid" || die "本机配置名称无效: $pid"
  profile_exists "$pid" && die "本机配置名称已存在: $pid"

  idx="$(next_profile_index)" || die "本机配置数量已达上限"
  preflight_client_profile "$E_VIP" "$E_NET" "$idx"
  info "本脚本不会修改现有防火墙；请确保客户端能出站访问 ${saddr}:${sport}。"
  info "新服务器将使用本地端口: SOCKS=$((1080 + idx)) rathole=$((17000 + idx))"

  info "检查并下载/校验锁定版本二进制..."
  install_component xray
  install_component rathole

  install_services_common_dirs
  mkdir -p "$PROFILES_DIR" "$ETC_XRAY/clients" "$ETC_RATHOLE/clients" || die "无法创建配置目录"
  set_profile_from_enroll "$pid" "$idx" "$saddr" "$sport"
  save_client_state_v2

  tmp="$(mktemp -d "${TMPDIR:-/tmp}/tunnel-cfg.XXXXXX")" || die "mktemp 失败"
  generate_client_profile_configs_to "$tmp" "$pid"
  validate_configs_to "$tmp" client
  apply_client_profile_configs_to "$tmp" "$pid"
  rm -rf "$tmp"

  install_self_copy
  address_apply_all_profiles
  write_client_base_service_files
  write_client_profile_service_files "$pid"
  info "启动客户端服务..."
  start_client_profile_services "$pid" || die "启动客户端服务失败；请检查状态/日志（状态已保存，可进入维护模式修复）"

  sp=$((1080 + idx))
  rp=$((17000 + idx))
  if wait_port "$rp" 5; then ok "客户端 Xray 已监听 127.0.0.1:$rp"; else warn "暂未检测到 127.0.0.1:$rp"; fi
  if wait_port "$sp" 5; then ok "客户端 Xray SOCKS 已监听 127.0.0.1:$sp"; else warn "暂未检测到 127.0.0.1:$sp"; fi
  ok "客户端部署完成（重启后由系统服务自动启动）。"
  info "本机配置: $pid  客户端名称: $P_NAME  VIP: $P_VIP  服务端: $saddr:$sport"
  info "请在对应 hub 上验证: curl http://$P_VIP:<业务端口>/（业务需监听 $P_VIP 或 0.0.0.0）"
  info "后续可在维护模式继续添加更多服务器（多活），互不影响。"
}

# ---------------------------------------------------------------------------
# Status / maintenance
# ---------------------------------------------------------------------------
show_server_status() {
  local cname coctet rest vip rport count
  info "角色: 服务端 (hub)"
  info "对外连接地址: $TUN_PUBLIC_ADDR"
  info "隧道端口: $TUN_PORT    虚拟网段: $TUN_NET.x/24    REALITY SNI: $TUN_SNI"
  info "客户端列表:"
  count=0
  while IFS="$(printf '\t')" read -r cname coctet rest; do
    [ -n "${cname:-}" ] || continue
    vip="$TUN_NET.$((10#$coctet))"
    rport=$((20000 + 10#$coctet - 1))
    info "  $cname  VIP=$vip  rathole=127.0.0.1:$rport"
    count=$((count + 1))
  done < <(client_list)
  [ "$count" -gt 0 ] || info "  (无客户端)"
  info "服务状态:"
  service_state_line "local" xray
  service_state_line "local" rathole
  service_state_line "local" singbox
  if port_in_use "$TUN_PORT"; then info "  端口 TCP $TUN_PORT: LISTEN" ; else info "  端口 TCP $TUN_PORT: 未监听"; fi
  if port_in_use 10085; then info "  端口 127.0.0.1:10085: LISTEN"; else info "  端口 127.0.0.1:10085: 未监听"; fi
}

maintenance_add_client() {
  local cname octet token
  prompt "新客户端名称 (小写字母/数字/内部 -)" ""
  cname="$REPLY"
  name_ok "$cname" || die "客户端名称无效"
  [ -f "$CLIENTS_DIR/$cname.conf" ] && die "客户端已存在: $cname"
  octet="$(next_octet)" || die "没有可用的 VIP 尾数（最多 253 个客户端）"
  prompt "客户端 VIP 尾数 (将使用 $TUN_NET.$octet)" "$octet"
  octet="$REPLY"
  [ "$((10#$octet))" -ge 2 ] && [ "$((10#$octet))" -le 254 ] || die "VIP 尾数无效"
  client_octet_used "$octet" && die "VIP 尾数 .$octet 已被占用"
  if ! confirm "添加客户端 [$cname] 需要更新 hub 配置并重启隧道服务，现有客户端连接会短暂中断；继续？" N; then
    info "已取消"; return 0
  fi
  backup_configs >/dev/null || true
  create_client_file "$cname" "$octet"
  if ! regenerate_server_and_restart; then
    die "客户端文件已生成，但应用配置或重启服务失败；请检查服务状态后重试重启服务（备份位于 ${BACKUP_DIR}）"
  fi
  ok "客户端 [$cname] 已添加，VIP=$TUN_NET.$((10#$octet))"
  print_token "$cname"
}

maintenance_list_clients() {
  local cname coctet rest vip rport
  info "当前客户端:"
  while IFS="$(printf '\t')" read -r cname coctet rest; do
    [ -n "${cname:-}" ] || continue
    vip="$TUN_NET.$((10#$coctet))"
    rport=$((20000 + 10#$coctet - 1))
    info "  $cname  VIP=$vip  rathole=127.0.0.1:$rport"
  done < <(client_list)
}

maintenance_show_token() {
  local cname
  maintenance_list_clients
  prompt "要显示注册令牌的客户端名称" ""
  cname="$REPLY"
  [ -f "$CLIENTS_DIR/$cname.conf" ] || die "客户端不存在: $cname"
  print_token "$cname"
}

maintenance_remove_client() {
  local cname cf count
  maintenance_list_clients
  prompt "要删除的客户端名称" ""
  cname="$REPLY"
  name_ok "$cname" || die "客户端名称无效"
  cf="$CLIENTS_DIR/$cname.conf"
  [ -f "$cf" ] || die "客户端不存在: $cname"
  count="$(client_count)"
  [ "$count" -gt 1 ] || die "至少保留一个客户端；不能删除最后一个客户端"
  if ! confirm "删除客户端 [$cname] 并更新/重启 hub 隧道服务（现有连接会短暂中断）？" N; then
    info "已取消"; return 0
  fi
  backup_configs >/dev/null || true
  rm -f "$cf"
  if ! regenerate_server_and_restart; then
    die "客户端文件已删除，但应用配置或重启服务失败；请检查服务状态后人工处理（备份位于 ${BACKUP_DIR}）"
  fi
  ok "已删除客户端 [$cname]"
}

maintenance_change_server_port() {
  local newp
  prompt "新的隧道 TCP 端口" "$TUN_PORT"
  newp="$REPLY"
  port_ok "$newp" || die "端口无效或与内部保留端口冲突"
  [ "$newp" = "$TUN_PORT" ] && { info "端口未变化"; return 0; }
  port_in_use "$newp" && die "端口 $newp 已被其他进程占用"
  if ! confirm "修改端口为 $newp 需要重启 hub 隧道服务；现有客户端必须重新获取令牌/更新端口才能连接。继续？" N; then
    info "已取消"; return 0
  fi
  backup_configs >/dev/null || true
  TUN_PORT="$newp"
  if ! regenerate_server_and_restart; then
    die "应用配置或重启服务失败；备份位于 $BACKUP_DIR"
  fi
  ok "隧道端口已改为 ${TUN_PORT}。请为各客户端重新导出令牌并在客户端重新导入/修改端口。"
}

maintenance_change_server_net() {
  local newnet
  prompt "新的虚拟 IP 网段前缀 (例如 10.0.0)" "$TUN_NET"
  newnet="$(normalize_net "$REPLY")" || die "虚拟网段无效"
  [ "$newnet" = "$TUN_NET" ] && { info "网段未变化"; return 0; }
  if net_route_conflict "$newnet"; then die "新网段 ${newnet}.0/24 已存在于现有路由"; fi
  if ! confirm "修改虚拟网段为 ${newnet}.0/24 会改变全部客户端 VIP，需要重启 hub 隧道服务；现有客户端必须重新导入令牌。继续？" N; then
    info "已取消"; return 0
  fi
  backup_configs >/dev/null || true
  TUN_NET="$newnet"
  if ! regenerate_server_and_restart; then
    die "应用配置或重启服务失败；备份位于 $BACKUP_DIR"
  fi
  ok "虚拟网段已改为 ${TUN_NET}.0/24。请为各客户端重新导出令牌并在客户端重新导入。"
}

maintenance_change_server_sni() {
  local newsni
  prompt "新的 REALITY 目标域名 (TLS1.3+HTTP/2)" "$TUN_SNI"
  newsni="$(printf '%s' "$REPLY" | tr 'A-Z' 'a-z')"
  sni_ok "$newsni" || die "REALITY 目标域名无效"
  [ "$newsni" = "$TUN_SNI" ] && { info "目标域名未变化"; return 0; }
  if ! confirm "修改 REALITY 目标域名为 $newsni 需要重启 hub xray，且现有客户端必须重新导入令牌。继续？" N; then
    info "已取消"; return 0
  fi
  backup_configs >/dev/null || true
  TUN_SNI="$newsni"
  if ! regenerate_server_and_restart; then
    die "应用配置或重启服务失败；备份位于 $BACKUP_DIR"
  fi
  ok "REALITY 目标域名已改为 ${TUN_SNI}。请为各客户端重新导出令牌并在客户端重新导入。"
}

maintenance_change_server_public_addr() {
  local newaddr
  prompt "新的客户端连接地址 (公网 IP 或域名)" "$TUN_PUBLIC_ADDR"
  newaddr="$REPLY"
  host_ok "$newaddr" || die "服务端地址无效"
  TUN_PUBLIC_ADDR="$newaddr"
  save_server_state
  ok "对外连接地址已改为 ${TUN_PUBLIC_ADDR}；后续生成的客户端令牌将使用新地址。已有客户端如需更改请重新导入令牌或修改服务器地址。"
}

maintenance_server() {
  local choice
  while true; do
    info ""
    info "=== 维护模式：服务端 (hub) ==="
    info "1) 查看状态与客户端列表"
    info "2) 添加客户端（生成注册令牌）"
    info "3) 显示已有客户端注册令牌"
    info "4) 删除客户端"
    info "5) 修改监听端口 (当前 $TUN_PORT)"
    info "6) 修改虚拟 IP 网段前缀 (当前 $TUN_NET.x)"
    info "7) 修改 REALITY 目标域名 (当前 $TUN_SNI)"
    info "8) 修改客户端连接地址 (当前 $TUN_PUBLIC_ADDR)"
    info "9) 重启全部服务"
    info "10) 一键卸载服务端隧道"
    info "0) 退出"
    read -r -p "请选择: " choice || exit 1
    case "$choice" in
      1) show_server_status ;;
      2) maintenance_add_client || true ;;
      3) maintenance_show_token || true ;;
      4) maintenance_remove_client || true ;;
      5) maintenance_change_server_port || true ;;
      6) maintenance_change_server_net || true ;;
      7) maintenance_change_server_sni || true ;;
      8) maintenance_change_server_public_addr || true ;;
      9)
        if confirm "重启 hub 全部隧道服务？现有客户端连接会短暂中断。" N; then
          if restart_server_services; then ok "服务已重启"; show_server_status; else warn "重启失败，请检查服务日志"; fi
        fi
        ;;
      10) uninstall_tunnel ;;
      0|q|Q) return 0 ;;
      *) info "无效选择" ;;
    esac
  done
}


show_client_status() {
  local id pname vip server port idx sp rp state
  info "角色: 客户端 (node) — 多服务器多活模式"
  info "已配置服务器数量: $(profile_count)"
  if [ "$OS_KIND" = "linux" ]; then service_state_line "local" address; fi
  while IFS="$(printf '\t')" read -r id pname vip server port idx; do
    [ -n "${id:-}" ] || continue
    sp=$((1080 + 10#$idx))
    rp=$((17000 + 10#$idx))
    info ""
    info "配置 [$id]  客户端名=$pname  VIP=$vip  服务端=$server:$port"
    info "  本地 SOCKS=127.0.0.1:$sp  rathole-in=127.0.0.1:$rp"
    case "$OS_KIND" in
      linux)
        if systemctl is-active --quiet "xray-client@$id.service" 2>/dev/null; then state="active"; else state="inactive"; fi
        info "  xray-client@$id: $state"
        if systemctl is-active --quiet "rathole-client@$id.service" 2>/dev/null; then state="active"; else state="inactive"; fi
        info "  rathole-client@$id: $state"
        ;;
      macos)
        if launchctl print "system/com.tunnel.xray.$id" >/dev/null 2>&1; then state="loaded"; else state="not-loaded"; fi
        info "  xray.$id: $state"
        if launchctl print "system/com.tunnel.rathole.$id" >/dev/null 2>&1; then state="loaded"; else state="not-loaded"; fi
        info "  rathole.$id: $state"
        ;;
      windows)
        if win_task_exists "Tunnel-Xray-$id"; then state="task-exists"; else state="task-missing"; fi
        info "  Tunnel-Xray-$id: $state"
        if win_task_exists "Tunnel-Rathole-$id"; then state="task-exists"; else state="task-missing"; fi
        info "  Tunnel-Rathole-$id: $state"
        ;;
    esac
    if port_in_use "$sp"; then info "  端口 127.0.0.1:$sp: LISTEN"; else warn "  端口 127.0.0.1:$sp: 未监听"; fi
    if port_in_use "$rp"; then info "  端口 127.0.0.1:$rp: LISTEN"; else warn "  端口 127.0.0.1:$rp: 未监听"; fi
    if address_present "$vip"; then info "  回环 VIP $vip: 已配置"; else warn "  回环 VIP $vip: 未检测到"; fi
  done < <(client_profile_rows)
}

maintenance_list_client_profiles() {
  local id pname vip server port idx
  info "当前本机配置的服务器:"
  while IFS="$(printf '\t')" read -r id pname vip server port idx; do
    [ -n "${id:-}" ] || continue
    info "  [$id] 服务端=$server:$port VIP=$vip 本地端口=$((1080 + 10#$idx))/$((17000 + 10#$idx)) 客户端名=$pname"
  done < <(client_profile_rows)
}

choose_client_profile() {
  SELECTED_PROFILE=""
  maintenance_list_client_profiles
  prompt "请选择本机配置名称" ""
  SELECTED_PROFILE="$REPLY"
  profile_exists "$SELECTED_PROFILE" || die "本机配置不存在: $SELECTED_PROFILE"
  profile_load "$SELECTED_PROFILE" || die "无法读取配置: $SELECTED_PROFILE"
}

add_client_profile_interactive() {
  local token saddr sport pid_default pid idx sp rp vips
  prompt "粘贴服务端生成的客户端注册令牌 (一行 base64)" ""
  token="$REPLY"
  [ -n "$token" ] || die "注册令牌不能为空"
  decode_enroll_token "$token" || die "注册令牌无效或损坏"
  prompt "服务端地址 (IP 或域名)" "$E_SERVER_ADDR"
  saddr="$REPLY"
  host_ok "$saddr" || die "服务端地址无效: $saddr"
  prompt "服务端端口" "$E_PORT"
  sport="$REPLY"
  port_ok "$sport" || die "服务端端口无效: $sport"

  pid_default="$E_NAME"
  if profile_exists "$pid_default"; then
    local n=2
    while profile_exists "$E_NAME-$n"; do n=$((n + 1)); done
    pid_default="$E_NAME-$n"
  fi
  prompt "本机配置名称 (用于区分多个服务器)" "$pid_default"
  pid="$REPLY"
  name_ok "$pid" || die "本机配置名称无效: $pid"
  profile_exists "$pid" && die "本机配置名称已存在: $pid"

  idx="$(next_profile_index)" || die "本机配置数量已达上限"
  preflight_client_profile "$E_VIP" "$E_NET" "$idx"
  sp=$((1080 + idx))
  rp=$((17000 + idx))
  info "新增服务器不会重启其他已有连接；新配置将使用本地端口 SOCKS=$sp rathole-in=${rp}，VIP=$E_VIP"

  backup_configs >/dev/null || true
  set_profile_from_enroll "$pid" "$idx" "$saddr" "$sport"
  generate_client_profile_configs_to "$TMP_DIR/new-profile-$pid" "$pid"
  validate_configs_to "$TMP_DIR/new-profile-$pid" client
  apply_client_profile_configs_to "$TMP_DIR/new-profile-$pid" "$pid"
  save_client_state_v2
  install_self_copy
  address_apply_all_profiles
  write_client_base_service_files
  write_client_profile_service_files "$pid"
  start_client_profile_services "$pid" || die "新服务器配置已保存，但启动服务失败；请检查状态/日志后重试"
  ok "已添加服务器配置 [$pid]"
  print_profile_brief "$pid"
  if wait_port "$sp" 5; then ok "本地 SOCKS 127.0.0.1:$sp 已监听"; else warn "暂未检测到 127.0.0.1:$sp"; fi
  if wait_port "$rp" 5; then ok "本地 rathole-in 127.0.0.1:$rp 已监听"; else warn "暂未检测到 127.0.0.1:$rp"; fi
}

maintenance_change_client_server() {
  local id saddr sport oldaddr oldport
  choose_client_profile
  id="$SELECTED_PROFILE"
  oldaddr="$P_SERVER_ADDR"
  oldport="$P_PORT"
  prompt "新的服务端地址 (IP 或域名)" "$P_SERVER_ADDR"
  saddr="$REPLY"
  host_ok "$saddr" || die "服务端地址无效"
  prompt "新的服务端端口" "$P_PORT"
  sport="$REPLY"
  port_ok "$sport" || die "服务端端口无效"
  [ "$saddr" = "$oldaddr" ] && [ "$sport" = "$oldport" ] && { info "服务端地址和端口未变化"; return 0; }
  if ! confirm "修改配置 [$id] 的服务端为 $saddr:$sport 并重启该配置对应服务？" Y; then info "已取消"; return 0; fi
  backup_configs >/dev/null || true
  P_SERVER_ADDR="$saddr"
  P_PORT="$sport"
  profile_save_current
  regenerate_client_profile_configs "$id"
  restart_client_profile_services "$id" || die "重启 [$id] 服务失败；请检查状态/日志"
  ok "配置 [$id] 已更新为服务端 $saddr:${sport}，其他服务器连接未重启。"
}

maintenance_reimport_client_token() {
  local id token saddr sport oldvip newvip idx
  choose_client_profile
  id="$SELECTED_PROFILE"
  oldvip="$P_VIP"
  idx="$P_INDEX"
  prompt "粘贴新的客户端注册令牌 (一行 base64)" ""
  token="$REPLY"
  decode_enroll_token "$token" || die "注册令牌无效"
  prompt "服务端地址 (IP 或域名)" "$P_SERVER_ADDR"
  saddr="$REPLY"
  host_ok "$saddr" || die "服务端地址无效"
  prompt "服务端端口" "$P_PORT"
  sport="$REPLY"
  port_ok "$sport" || die "服务端端口无效"
  if ! confirm "导入新令牌会替换配置 [$id] 的凭据/VIP/密钥并重启该配置服务；其他服务器连接不受影响。继续？" N; then info "已取消"; return 0; fi
  backup_configs >/dev/null || true
  set_profile_from_enroll "$id" "$idx" "$saddr" "$sport"
  newvip="$P_VIP"
  regenerate_client_profile_configs "$id"
  if [ "$oldvip" != "$newvip" ] && ! profile_vip_used "$oldvip" "$id"; then
    address_remove_ip "$oldvip"
  fi
  address_apply_all_profiles
  write_client_base_service_files
  restart_client_profile_services "$id" || die "重启 [$id] 服务失败；请检查状态/日志"
  ok "配置 [$id] 已重新导入：客户端名=$P_NAME VIP=$P_VIP 服务端=$P_SERVER_ADDR:$P_PORT"
}

maintenance_remove_client_profile() {
  local id oldvip count
  choose_client_profile
  id="$SELECTED_PROFILE"
  oldvip="$P_VIP"
  count="$(profile_count)"
  [ "$count" -gt 1 ] || die "至少保留一个服务器配置；如要全部移除请使用一键卸载"
  if ! confirm "删除本机配置 [$id]（停止该服务器连接；其他服务器连接不受影响）？" N; then info "已取消"; return 0; fi
  backup_configs >/dev/null || true
  disable_client_profile_services "$id"
  rm -f "$PROFILES_DIR/$id.conf"
  rm -rf "$ETC_XRAY/clients/$id" "$ETC_RATHOLE/clients/$id"
  if ! profile_vip_used "$oldvip"; then
    address_remove_ip "$oldvip"
  fi
  address_apply_all_profiles
  write_client_base_service_files
  ok "已删除服务器配置 [$id]；其他配置保持运行。"
}

maintenance_restart_all_client_profiles() {
  local id
  if ! confirm "重启客户端全部 $(profile_count) 个服务器连接？所有隧道连接会短暂中断。" N; then
    return 0
  fi
  for id in $(profile_ids); do
    restart_client_profile_services "$id" || { warn "重启配置 [$id] 失败"; return 1; }
  done
  ok "已重启全部客户端服务器连接"
}

# Upgrade the version-1 single-server client state to the v2 multi-profile state.
migrate_client_v1_to_v2() {
  local id ts bk oldvip
  [ "${TUN_ROLE:-}" = "client" ] || return 0
  [ "$(profile_count)" -eq 0 ] || return 0
  [ -n "${TUN_SERVER_ADDR:-}" ] || return 0
  info "检测到旧版单服务器客户端状态，正在自动升级为多服务器多活格式..."
  id="${TUN_NAME:-client}"
  name_ok "$id" || id="client"
  [ -f "$PROFILES_DIR/$id.conf" ] && id="${id}-legacy"
  ts="$(date +%Y%m%d-%H%M%S)"
  bk="$ROOT/legacy-v1-backup-$ts"
  mkdir -p "$bk" || die "无法创建备份目录 $bk"
  chmod 700 "$bk" 2>/dev/null || true
  cp "$STATE_FILE" "$bk/state.conf" 2>/dev/null || true

  case "$OS_KIND" in
    linux)
      systemctl disable --now rathole-client.service xray.service tunnel-address.service >/dev/null 2>&1 || true
      for f in "$ETC_XRAY/config.json" "$ETC_RATHOLE/client.toml" \
        "$LINUX_SYSTEMD_DIR/xray.service" "$LINUX_SYSTEMD_DIR/rathole-client.service" \
        "$LINUX_SYSTEMD_DIR/tunnel-address.service"; do
        [ -e "$f" ] && mv "$f" "$bk/$(printf '%s' "$f" | tr '/' '_')" 2>/dev/null || true
      done
      systemctl daemon-reload >/dev/null 2>&1 || true
      ;;
    macos)
      mac_stop_label rathole; mac_stop_label xray; mac_stop_label address
      for f in "$ETC_XRAY/config.json" "$ETC_RATHOLE/client.toml" \
        "$MAC_DAEMON_DIR/com.tunnel.xray.plist" "$MAC_DAEMON_DIR/com.tunnel.rathole.plist" \
        "$MAC_DAEMON_DIR/com.tunnel.address.plist"; do
        [ -e "$f" ] && mv "$f" "$bk/$(basename "$f")" 2>/dev/null || true
      done
      ;;
    windows)
      win_end_task "Tunnel-Rathole"; win_end_task "Tunnel-Xray"
      win_delete_task "Tunnel-Rathole"; win_delete_task "Tunnel-Xray"; win_delete_task "Tunnel-Address"
      for f in "$ETC_XRAY/config.json" "$ETC_RATHOLE/client.toml"; do
        [ -e "$f" ] && mv "$f" "$bk/$(basename "$f")" 2>/dev/null || true
      done
      ;;
  esac

  P_ID="$id"
  P_INDEX=0
  P_NAME="$TUN_NAME"
  P_NET="$TUN_NET"
  P_VIP="$TUN_VIP"
  P_SERVER_ADDR="$TUN_SERVER_ADDR"
  P_PORT="$TUN_PORT"
  P_SNI="$TUN_SNI"
  P_REALITY_PUBLIC="$TUN_REALITY_PUBLIC"
  P_SHORT_ID="$TUN_SHORT_ID"
  P_SPIDER_X="$TUN_SPIDER_X"
  P_UUID="$TUN_UUID"
  P_RATHOLE_TOKEN="$TUN_RATHOLE_TOKEN"
  P_SOCKS_USER="$TUN_SOCKS_USER"
  P_SOCKS_PASS="$TUN_SOCKS_PASS"
  profile_save_current
  save_client_state_v2
  regenerate_client_profile_configs "$id"
  install_self_copy
  oldvip="$P_VIP"
  address_apply_all_profiles
  write_client_base_service_files
  write_client_profile_service_files "$id"
  start_client_profile_services "$id" || die "旧版客户端升级失败；备份位于 $bk"
  ok "旧版客户端已升级为多服务器多活格式（配置 [$id]）；原文件备份位于 $bk"
}

uninstall_confirm() {
  local what="$1"
  info "即将停止并删除本脚本安装的${what}：服务、配置、二进制、状态文件都会移除。"
  info "不会修改已有防火墙、云安全组、路由、nginx/SSH 等其他业务。"
  prompt "输入 UNINSTALL 确认卸载（其他任意输入取消）" ""
  [ "$REPLY" = "UNINSTALL" ]
}

uninstall_server() {
  local p
  case "$OS_KIND" in
    linux)
      systemctl disable --now sing-box.service xray.service rathole-server.service wg-sampler.timer wg-sampler.service >/dev/null 2>&1 || true
      for p in "$LINUX_SYSTEMD_DIR/xray.service" "$LINUX_SYSTEMD_DIR/rathole-server.service" \
        "$LINUX_SYSTEMD_DIR/sing-box.service" "$LINUX_SYSTEMD_DIR/wg-sampler.service" \
        "$LINUX_SYSTEMD_DIR/wg-sampler.timer"; do
        rm -f "$p" 2>/dev/null || true
      done
      systemctl daemon-reload >/dev/null 2>&1 || true
      ;;
    macos)
      mac_stop_server_services
      rm -f "$MAC_DAEMON_DIR/com.tunnel.xray.plist" "$MAC_DAEMON_DIR/com.tunnel.rathole.plist" \
        "$MAC_DAEMON_DIR/com.tunnel.singbox.plist" "$MAC_DAEMON_DIR/com.tunnel.address.plist" 2>/dev/null || true
      ;;
    windows)
      win_stop_server_services
      win_delete_task "Tunnel-SingBox"; win_delete_task "Tunnel-Xray"; win_delete_task "Tunnel-Rathole"; win_delete_task "Tunnel-Address"
      remove_win_path_entry
      ;;
  esac
  rm -f "$ETC_XRAY/config.json" "$ETC_RATHOLE/server.toml" "$ETC_RATHOLE/client.toml" "$ETC_SINGBOX/config.json" 2>/dev/null || true
  rm -f "$BIN_DIR/xray$EXE_SUFFIX" "$BIN_DIR/rathole$EXE_SUFFIX" "$BIN_DIR/sing-box$EXE_SUFFIX" 2>/dev/null || true
  rm -f "$IVPN_BIN" "$IVPN_CMD" 2>/dev/null || true
  [ "$OS_KIND" != "windows" ] && rm -f "$SELF_INSTALL" 2>/dev/null || true
  if [ "$OS_KIND" != "windows" ]; then
    rmdir "$ETC_XRAY" "$ETC_RATHOLE" "$ETC_SINGBOX" 2>/dev/null || true
    rm -rf "$LOG_DIR" 2>/dev/null || true
  fi
  rm -rf "$ROOT" 2>/dev/null || true
}

uninstall_client() {
  local id vip
  for id in $(profile_ids); do
    disable_client_profile_services "$id"
  done
  for vip in $(client_profile_vips); do
    address_remove_ip "$vip"
  done
  case "$OS_KIND" in
    linux)
      systemctl disable --now tunnel-address.service >/dev/null 2>&1 || true
      rm -f "$LINUX_SYSTEMD_DIR/xray-client@.service" "$LINUX_SYSTEMD_DIR/rathole-client@.service" \
        "$LINUX_SYSTEMD_DIR/tunnel-address.service" 2>/dev/null || true
      systemctl daemon-reload >/dev/null 2>&1 || true
      ;;
    macos)
      mac_stop_label address
      rm -f "$MAC_DAEMON_DIR/com.tunnel.address.plist" 2>/dev/null || true
      rm -f "$MAC_DAEMON_DIR"/com.tunnel.xray.*.plist "$MAC_DAEMON_DIR"/com.tunnel.rathole.*.plist 2>/dev/null || true
      ;;
    windows)
      win_delete_task "Tunnel-Address"
      remove_win_path_entry
      ;;
  esac
  rm -rf "$ETC_XRAY/clients" "$ETC_RATHOLE/clients" 2>/dev/null || true
  rm -f "$ETC_XRAY/config.json" "$ETC_RATHOLE/client.toml" "$ETC_RATHOLE/server.toml" "$ETC_SINGBOX/config.json" 2>/dev/null || true
  rm -f "$BIN_DIR/xray$EXE_SUFFIX" "$BIN_DIR/rathole$EXE_SUFFIX" 2>/dev/null || true
  rm -f "$IVPN_BIN" "$IVPN_CMD" 2>/dev/null || true
  [ "$OS_KIND" != "windows" ] && rm -f "$SELF_INSTALL" 2>/dev/null || true
  if [ "$OS_KIND" != "windows" ]; then
    rmdir "$ETC_XRAY" "$ETC_RATHOLE" "$ETC_SINGBOX" 2>/dev/null || true
    rm -rf "$LOG_DIR" 2>/dev/null || true
  fi
  rm -rf "$ROOT" 2>/dev/null || true
}

uninstall_tunnel() {
  local role="${TUN_ROLE:-}"
  if ! uninstall_confirm "隧道（当前角色: ${role}）"; then
    info "已取消卸载"; return 0
  fi
  if [ "$role" = "server" ]; then uninstall_server; else uninstall_client; fi
  ok "卸载完成（防火墙策略未改动；如曾手工修改其他配置请自行核对）"
  exit 0
}

maintenance_client() {
  local choice
  while true; do
    info ""
    info "=== 维护模式：客户端 (node) — 多服务器多活 ==="
    info "1) 查看状态与服务器配置列表"
    info "2) 添加一个服务器（多活，粘贴新注册令牌）"
    info "3) 修改某个服务器地址/端口"
    info "4) 重新导入某个服务器的注册令牌"
    info "5) 删除某个服务器配置"
    info "6) 重启全部客户端服务器连接"
    info "7) 一键卸载客户端隧道"
    info "0) 退出"
    read -r -p "请选择: " choice || exit 1
    case "$choice" in
      1) show_client_status ;;
      2) add_client_profile_interactive || true ;;
      3) maintenance_change_client_server || true ;;
      4) maintenance_reimport_client_token || true ;;
      5) maintenance_remove_client_profile || true ;;
      6) maintenance_restart_all_client_profiles || true ;;
      7) uninstall_tunnel ;;
      0|q|Q) return 0 ;;
      *) info "无效选择" ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------
usage() {
  cat <<'EOF'
Tunnel 单文件部署/维护脚本

用法:
  在 Linux/macOS 终端以 root/sudo 运行；Windows 请以管理员身份在 Git Bash/MSYS2 中运行：
    bash tunnel.sh

功能:
  - 未安装：CLI 菜单选择部署服务端 (hub) 或客户端 (node)
  - 服务端默认 TCP 8443、虚拟 IP 段 10.0.0.x，可自定义端口/网段/REALITY 目标域名/对外地址
  - 客户端为多服务器多活模式：粘贴注册令牌添加服务器；每增加一个服务器使用独立的本地端口
    (SOCKS 1080+序号、rathole-in 17000+序号)，已有服务器连接不需要重启
  - 已安装：自动识别服务端/客户端并进入维护模式，可修改常用参数、增删服务器、重启服务
  - 每次运行自动检查 GitHub 更新（30 秒超时；超时/失败则继续当前版本；有新版自动更新后重新运行）
  - 部署后安装系统命令 ivpn；终端直接输入 ivpn 即可启动本脚本（Windows 需重开终端）
  - 服务端和客户端维护菜单均支持一键卸载（需输入 UNINSTALL 确认）
  - 菜单/提示中按 Ctrl+C 可立即退出脚本
  - 安装后注册系统服务/Task，重启服务器后自动上线（Linux systemd / macOS launchd / Windows Task Scheduler）

重要:
  - 不修改任何现有防火墙、云安全组、路由、sysctl、内核模块、全局 limits 或现有业务
  - 需要现有防火墙已放行服务端 TCP 端口；脚本遇到端口/文件冲突会停止
  - 需要系统已有 curl/openssl/tar/unzip(或 Windows PowerShell)/root(管理员)
  - 可通过 TUNNEL_ASSET_DIR=/path/to/assets 使用预先下载的锁定版本资产
  - 临时跳过自动更新：TUNNEL_SKIP_UPDATE=1
  - Windows 要求 Git Bash/MSYS2；WSL 按 Linux 处理（需 systemd）
EOF
}

main() {
  TMP_DIR=""
  trap cleanup_tmp EXIT
  trap on_interrupt INT TERM
  case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    _boot-address-up)
      detect_platform; init_paths; load_state || exit 0; boot_address_up; exit 0 ;;
    _boot-address-down)
      detect_platform; init_paths; load_state || exit 0; boot_address_down; exit 0 ;;
  esac
  detect_platform
  init_paths
  need_root "$@"
  check_dependencies
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tunnel.XXXXXX")" || die "无法创建临时目录"
  auto_update_self "$@"
  info "检测到系统: ${OS_DESC} / ${ARCH}；安装目录: ${ROOT}"

  if state_exists; then
    load_state
    install_self_copy
    info "检测到已安装隧道，角色: ${TUN_ROLE}。进入维护模式..."
    if [ "$TUN_ROLE" = "server" ]; then
      maintenance_server
    else
      if [ "$(profile_count)" -eq 0 ]; then
        if [ -n "${TUN_SERVER_ADDR:-}" ]; then
          migrate_client_v1_to_v2
        else
          die "客户端没有可用服务器配置；状态文件异常，请人工检查 $STATE_FILE"
        fi
      fi
      maintenance_client
    fi
    return 0
  fi

  info ""
  info "未检测到本脚本安装的隧道。"
  info "1) 部署服务端 (hub)"
  info "2) 部署客户端 (node)"
  info "0) 退出"
  local choice
  read -r -p "请选择: " choice || exit 1
  case "$choice" in
    1) deploy_server ;;
    2) deploy_client ;;
    0|q|Q) exit 0 ;;
    *) die "无效选择" ;;
  esac
}

main "$@"
