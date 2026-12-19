#!/usr/bin/env bash
# ==============================================================================
# mieru-mgr.sh — Mieru (mita) 全系统兼容交互式部署与运维脚本
# 特性：
#   - 自动识别 OS / 架构 / musl-glibc / Init (systemd, OpenRC, SysVinit, 容器)
#   - 针对 systemd 与非 systemd 环境分别做进程托管、UDS/JSON 降级、NTP、BBR、日志优化
#   - 完整支持单端口/端口段、TCP/UDP、多用户热重载、多路复用、0-RTT 握手、
#     trafficPattern 流量模式、egress SOCKS5 链式出站及多端配置导出
#   - 支持 GitHub 一键管道运行（自动重定向 /dev/tty）与脚本自身一键更新
# ==============================================================================

set -euo pipefail
umask 027

readonly SCRIPT_VERSION="1.1.1"
readonly GITHUB_REPO="enfein/mieru"
# 默认托管仓库（支持通过环境变量 MIERU_MGR_REPO / MIERU_MGR_BRANCH 覆盖）
REPO_SLUG="${MIERU_MGR_REPO:-moonny281/mieru-mgr}"
REPO_BRANCH="${MIERU_MGR_BRANCH:-main}"

readonly INSTALL_BIN="/usr/local/bin/mieru-mgr"
readonly DATA_DIR="/etc/mieru-manager"
readonly STATE_FILE="${DATA_DIR}/state.json"
readonly SERVER_CFG="${DATA_DIR}/server_config.json"
readonly BACKUP_DIR="${DATA_DIR}/backups"
readonly EXPORT_DIR="${DATA_DIR}/exports"
readonly BIN_DIR="${DATA_DIR}/bin"
readonly LOG_FILE="/var/log/mita.log"
readonly PID_DIR="/run/mita"
readonly PID_FILE="${PID_DIR}/mita.pid"
readonly WRAPPER_BIN="/usr/local/bin/mita-daemon-wrapper"

# 运行时探测变量
OS_ID="unknown"
OS_NAME="Unknown Linux"
ARCH=""
RPM_ARCH=""
PKG_MGR="none"
LIBC_TYPE="glibc"
INIT_SYSTEM="none"
IS_CONTAINER="false"
FW_TYPE="none"
PUBLIC_IPV4=""
PUBLIC_IPV6=""
GH_PROXY="${GH_PROXY:-}"
TMP_DIR=""

# 颜色定义（兼容非 TTY）
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; BOLD=''; NC=''
fi

# ------------------------------------------------------------------------------
# 基础工具与清理
# ------------------------------------------------------------------------------
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

init_tmp() {
  if [[ -z "${TMP_DIR}" || ! -d "${TMP_DIR}" ]]; then
    TMP_DIR="$(mktemp -d /tmp/mieru-mgr.XXXXXX)"
  fi
}

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

ensure_tty() {
  # 支持 curl -fsSL ... | sudo bash 管道方式运行交互菜单
  if [[ ! -t 0 ]]; then
    if [[ -r /dev/tty ]]; then
      exec </dev/tty
    else
      log_err "未检测到可用交互终端（/dev/tty），请在交互式 SSH 终端中运行。"
      exit 1
    fi
  fi
}

pause() {
  echo ""
  read -r -p "按回车键继续..." _
}

confirm() {
  local prompt="${1:-确认继续？}"
  local default="${2:-N}"
  local reply
  if [[ "${default^^}" == "Y" ]]; then
    read -r -p "${prompt} [Y/n]: " reply
    reply="${reply:-Y}"
  else
    read -r -p "${prompt} [y/N]: " reply
    reply="${reply:-N}"
  fi
  [[ "${reply^^}" == "Y" || "${reply^^}" == "YES" ]]
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_err "请使用 root 权限运行本脚本（例如：sudo bash $0）。"
    exit 1
  fi
}

gh_url() {
  local raw="$1"
  if [[ -n "${GH_PROXY}" ]]; then
    echo "${GH_PROXY%/}/${raw}"
  else
    echo "${raw}"
  fi
}

download_script_from_repo() {
  local target_file="$1"
  if [[ -z "${REPO_SLUG}" ]]; then
    return 1
  fi
  local raw_url="https://raw.githubusercontent.com/${REPO_SLUG}/${REPO_BRANCH}/mieru-mgr.sh"
  local cdn_url="https://cdn.jsdelivr.net/gh/${REPO_SLUG}@${REPO_BRANCH}/mieru-mgr.sh"
  if curl -fsSL --max-time 20 "$(gh_url "${raw_url}")" -o "${target_file}" 2>/dev/null; then
    return 0
  elif curl -fsSL --max-time 20 "${cdn_url}" -o "${target_file}" 2>/dev/null; then
    return 0
  fi
  return 1
}

self_install() {
  local self_path=""
  if [[ -f "$0" ]]; then
    self_path="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
  fi
  local base_name
  base_name="$(basename "${self_path:-bash}")"

  if [[ -n "${self_path}" && -f "${self_path}" && "${self_path}" != "${INSTALL_BIN}" && "${base_name}" != "bash" && "${base_name}" != "sh" ]]; then
    cp -f "${self_path}" "${INSTALL_BIN}"
    chmod 755 "${INSTALL_BIN}"
    log_ok "已注册全局命令：mieru-mgr（路径：${INSTALL_BIN}）"
  elif [[ ! -x "${INSTALL_BIN}" ]]; then
    init_tmp
    local tmp_self="${TMP_DIR}/mieru-mgr.sh"
    if download_script_from_repo "${tmp_self}" && bash -n "${tmp_self}" 2>/dev/null; then
      install -m 755 "${tmp_self}" "${INSTALL_BIN}"
      log_ok "已从 GitHub 注册全局命令：mieru-mgr（路径：${INSTALL_BIN}）"
    fi
  fi
}

self_update_script() {
  if [[ -z "${REPO_SLUG}" ]]; then
    log_warn "未设置 GitHub 仓库地址（MIERU_MGR_REPO）。"
    return 1
  fi
  init_tmp
  local tmp_new="${TMP_DIR}/mieru-mgr.new.sh"
  log_info "正在从 GitHub (${REPO_SLUG}@${REPO_BRANCH}) 拉取最新脚本..."
  if ! download_script_from_repo "${tmp_new}"; then
    log_err "拉取脚本失败，请检查仓库地址或网络/GH_PROXY 配置。"
    return 1
  fi
  if ! bash -n "${tmp_new}"; then
    log_err "下载的新脚本语法校验未通过，已中止更新。"
    return 1
  fi
  install -m 755 "${tmp_new}" "${INSTALL_BIN}"
  log_ok "mieru-mgr 已更新完成，正在重新加载..."
  exec "${INSTALL_BIN}"
}

url_encode() {
  local raw="$1"
  jq -nr --arg v "$raw" '$v|@uri'
}

gen_password() {
  local len="${1:-20}"
  openssl rand -base64 32 | tr -dc 'A-Za-z0-9@#%^&*_-' | head -c "${len}"
}

get_mita_bin() {
  if command -v mita >/dev/null 2>&1; then
    command -v mita
  elif [[ -x /usr/bin/mita ]]; then
    echo "/usr/bin/mita"
  elif [[ -x /usr/local/bin/mita ]]; then
    echo "/usr/local/bin/mita"
  else
    echo ""
  fi
}

# ------------------------------------------------------------------------------
# 一、全系统环境探测
# ------------------------------------------------------------------------------
detect_env() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_NAME="${PRETTY_NAME:-${NAME:-Unknown Linux}}"
  fi

  case "$(uname -m)" in
    x86_64|amd64)   ARCH="amd64"; RPM_ARCH="x86_64" ;;
    aarch64|arm64)  ARCH="arm64"; RPM_ARCH="aarch64" ;;
    *)
      log_err "暂不支持的 CPU 架构：$(uname -m)（当前支持 amd64 / arm64）"
      exit 1
      ;;
  esac

  if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"
  elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
  elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
  elif command -v apk >/dev/null 2>&1; then PKG_MGR="apk"
  elif command -v pacman >/dev/null 2>&1; then PKG_MGR="pacman"
  elif command -v zypper >/dev/null 2>&1; then PKG_MGR="zypper"
  elif command -v opkg >/dev/null 2>&1; then PKG_MGR="opkg"
  else PKG_MGR="none"
  fi

  if ls /lib/ld-musl-*.so.1 >/dev/null 2>&1 || (ldd --version 2>&1 | grep -qi musl); then
    LIBC_TYPE="musl"
  else
    LIBC_TYPE="glibc"
  fi

  if [[ -f /.dockerenv || -f /run/.containerenv ]] || grep -qaE '(docker|lxc|kubepods|containerd)' /proc/1/cgroup 2>/dev/null; then
    IS_CONTAINER="true"
  else
    IS_CONTAINER="false"
  fi

  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    INIT_SYSTEM="systemd"
  elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
    INIT_SYSTEM="openrc"
  elif [[ -d /etc/init.d ]] && (command -v service >/dev/null 2>&1 || command -v start-stop-daemon >/dev/null 2>&1); then
    INIT_SYSTEM="sysvinit"
  else
    INIT_SYSTEM="none"
  fi

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    FW_TYPE="ufw"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    FW_TYPE="firewalld"
  elif command -v nft >/dev/null 2>&1 && nft list tables >/dev/null 2>&1; then
    FW_TYPE="nft"
  elif command -v iptables >/dev/null 2>&1 && iptables -L INPUT -n >/dev/null 2>&1; then
    FW_TYPE="iptables"
  else
    FW_TYPE="none"
  fi
}

detect_public_ip() {
  PUBLIC_IPV4="$(curl -4 -fsSL --max-time 4 https://api.ipify.org 2>/dev/null \
    || curl -4 -fsSL --max-time 4 https://ifconfig.me 2>/dev/null \
    || curl -4 -fsSL --max-time 4 https://ipv4.icanhazip.com 2>/dev/null \
    || true)"
  PUBLIC_IPV4="$(echo "${PUBLIC_IPV4}" | tr -d '[:space:]')"

  PUBLIC_IPV6="$(curl -6 -fsSL --max-time 4 https://api64.ipify.org 2>/dev/null \
    || curl -6 -fsSL --max-time 4 https://ipv6.icanhazip.com 2>/dev/null \
    || true)"
  PUBLIC_IPV6="$(echo "${PUBLIC_IPV6}" | tr -d '[:space:]')"
}

install_deps() {
  local missing=()
  local cmd
  for cmd in curl jq openssl tar gzip; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done

  if [[ "${#missing[@]}" -eq 0 ]]; then
    return 0
  fi

  log_info "安装基础依赖：${missing[*]} ..."
  case "${PKG_MGR}" in
    apt)
      DEBIAN_FRONTEND=noninteractive apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl jq openssl tar gzip ca-certificates iproute2 qrencode >/dev/null 2>&1 || \
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl jq openssl tar gzip ca-certificates iproute2
      ;;
    dnf)
      dnf install -y -q curl jq openssl tar gzip ca-certificates iproute qrencode >/dev/null 2>&1 || \
      dnf install -y -q curl jq openssl tar gzip ca-certificates iproute
      ;;
    yum)
      yum install -y -q curl jq openssl tar gzip ca-certificates iproute >/dev/null 2>&1 || true
      ;;
    apk)
      apk update -q
      apk add --no-cache -q bash curl jq openssl tar gzip ca-certificates iproute2 coreutils libqrencode-tools >/dev/null 2>&1 || \
      apk add --no-cache -q bash curl jq openssl tar gzip ca-certificates iproute2 coreutils
      ;;
    pacman)
      pacman -Sy --noconfirm --needed curl jq openssl tar gzip ca-certificates iproute2 qrencode >/dev/null 2>&1 || \
      pacman -Sy --noconfirm --needed curl jq openssl tar gzip ca-certificates iproute2
      ;;
    zypper)
      zypper --non-interactive install -y curl jq openssl tar gzip ca-certificates iproute2 qrencode >/dev/null 2>&1 || \
      zypper --non-interactive install -y curl jq openssl tar gzip ca-certificates iproute2
      ;;
    opkg)
      opkg update
      opkg install curl jq openssl-util tar gzip ca-bundle ip-full
      ;;
    *)
      log_warn "未识别到受支持的包管理器，请手动确保已安装：${missing[*]}"
      ;;
  esac
}

ensure_musl_compat() {
  local bin_path="$1"
  if [[ "${LIBC_TYPE}" != "musl" || ! -x "${bin_path}" ]]; then
    return 0
  fi
  if ! "${bin_path}" version >/dev/null 2>&1; then
    log_warn "检测到 musl 环境运行二进制异常，尝试安装 glibc 兼容层（libc6-compat / gcompat）..."
    if [[ "${PKG_MGR}" == "apk" ]]; then
      apk add --no-cache -q libc6-compat gcompat >/dev/null 2>&1 || true
    fi
  fi
}

# ------------------------------------------------------------------------------
# 二、systemd 与非 systemd 差异化系统优化（NTP / BBR / 守护 / 日志）
# ------------------------------------------------------------------------------
check_http_clock_drift() {
  local remote_date remote_ts local_ts diff
  remote_date="$(curl -fsSI --max-time 5 https://www.cloudflare.com 2>/dev/null | awk -F': ' 'tolower($1)=="date"{print $2; exit}' | tr -d '\r')"
  if [[ -z "${remote_date}" ]]; then
    remote_date="$(curl -fsSI --max-time 5 https://www.google.com 2>/dev/null | awk -F': ' 'tolower($1)=="date"{print $2; exit}' | tr -d '\r')"
  fi
  if [[ -z "${remote_date}" ]]; then
    echo "unknown"
    return 0
  fi
  remote_ts="$(date -d "${remote_date}" +%s 2>/dev/null || echo "")"
  local_ts="$(date +%s)"
  if [[ -z "${remote_ts}" ]]; then
    echo "unknown"
    return 0
  fi
  diff=$(( local_ts - remote_ts ))
  [[ "${diff}" -lt 0 ]] && diff=$(( -diff ))
  echo "${diff}"
}

get_time_sync_status() {
  if [[ "${INIT_SYSTEM}" == "systemd" ]] && command -v timedatectl >/dev/null 2>&1; then
    if timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qi "yes"; then
      echo "已同步 (systemd)"
      return 0
    fi
  fi
  if command -v chronyc >/dev/null 2>&1 && chronyc tracking 2>/dev/null | grep -qi "Normal"; then
    echo "已同步 (chrony)"
    return 0
  fi
  local drift
  drift="$(check_http_clock_drift)"
  if [[ "${drift}" != "unknown" ]]; then
    if [[ "${drift}" -le 30 ]]; then
      echo "正常 (偏差 ${drift}s)"
    else
      echo "偏差过大 (${drift}s!)"
    fi
  else
    echo "未知"
  fi
}

optimize_ntp() {
  log_info "检查并优化系统时间同步（Mieru 密钥派生强依赖准确时间）..."
  if [[ "${IS_CONTAINER}" == "true" && "${INIT_SYSTEM}" == "none" ]]; then
    local drift
    drift="$(check_http_clock_drift)"
    if [[ "${drift}" == "unknown" ]]; then
      log_warn "容器环境共享宿主机时钟，无法联网校验时间偏差，请确认宿主机已开启 NTP。"
    elif [[ "${drift}" -gt 30 ]]; then
      log_err "检测到系统时间偏差约 ${drift} 秒！Mieru 可能会认证失败，请在宿主机同步 NTP 时间。"
    else
      log_ok "容器时钟校验通过（与标准时间偏差 ${drift}s）。"
    fi
    return 0
  fi

  case "${INIT_SYSTEM}" in
    systemd)
      if command -v timedatectl >/dev/null 2>&1; then
        if [[ -f /etc/systemd/timesyncd.conf ]]; then
          if ! grep -q "^NTP=" /etc/systemd/timesyncd.conf; then
            sed -i 's/^#NTP=.*/NTP=time.google.com time.cloudflare.com pool.ntp.org/' /etc/systemd/timesyncd.conf || true
          fi
        fi
        timedatectl set-ntp true >/dev/null 2>&1 || true
        systemctl restart systemd-timesyncd >/dev/null 2>&1 || systemctl restart chronyd >/dev/null 2>&1 || true
        log_ok "systemd NTP 时间同步已启用。"
      fi
      ;;
    openrc)
      if ! command -v chronyd >/dev/null 2>&1 && [[ "${PKG_MGR}" == "apk" ]]; then
        apk add --no-cache -q chrony >/dev/null 2>&1 || true
      fi
      if command -v chronyd >/dev/null 2>&1; then
        rc-update add chronyd default >/dev/null 2>&1 || true
        rc-service chronyd restart >/dev/null 2>&1 || rc-service chronyd start >/dev/null 2>&1 || true
        log_ok "OpenRC chronyd 时间同步已启用。"
      elif command -v ntpd >/dev/null 2>&1; then
        ntpd -n -q -p pool.ntp.org >/dev/null 2>&1 || true
        log_ok "已通过 ntpd 完成一次性校时。"
      else
        log_warn "未找到 chronyd/ntpd，请手动确保时间同步。"
      fi
      ;;
    sysvinit)
      if [[ -x /etc/init.d/chrony ]]; then
        /etc/init.d/chrony restart >/dev/null 2>&1 || true
        log_ok "SysVinit chrony 已启动。"
      elif [[ -x /etc/init.d/ntp ]]; then
        /etc/init.d/ntp restart >/dev/null 2>&1 || true
        log_ok "SysVinit ntp 已启动。"
      else
        local drift
        drift="$(check_http_clock_drift)"
        log_info "当前时间偏差探测：${drift}s（建议安装 chrony 保持长期同步）。"
      fi
      ;;
    *)
      local drift
      drift="$(check_http_clock_drift)"
      log_info "无标准 Init，时间偏差探测：${drift}s。"
      ;;
  esac
}

get_bbr_status() {
  local cc
  cc="$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo "unknown")"
  echo "${cc}"
}

optimize_bbr() {
  log_info "检查并优化 TCP BBR 与内核网络参数..."
  if [[ ! -w /proc/sys/net/ipv4/tcp_congestion_control ]]; then
    log_warn "当前环境 /proc/sys 只读（常见于容器/非特权 LXC），跳过内核参数写入。"
    return 0
  fi

  local cur_cc
  cur_cc="$(get_bbr_status)"
  if [[ "${cur_cc}" == "bbr" ]]; then
    log_ok "TCP BBR 已处于开启状态。"
  fi

  modprobe tcp_bbr >/dev/null 2>&1 || true
  if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    log_warn "当前内核不支持 tcp_bbr 模块，跳过 BBR 启用。"
    return 0
  fi

  local sysctl_target="/etc/sysctl.d/99-mieru.conf"
  if [[ -d /etc/sysctl.d ]]; then
    cat > "${sysctl_target}" <<'EOF'
# Mieru TCP performance tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_fastopen = 3
EOF
    sysctl --system >/dev/null 2>&1 || sysctl -p "${sysctl_target}" >/dev/null 2>&1 || true
  else
    grep -q "net.ipv4.tcp_congestion_control" /etc/sysctl.conf 2>/dev/null || {
      echo "net.core.default_qdisc = fq" >> /etc/sysctl.conf
      echo "net.ipv4.tcp_congestion_control = bbr" >> /etc/sysctl.conf
    }
    sysctl -p >/dev/null 2>&1 || true
  fi
  log_ok "TCP BBR 与缓冲区调优完成（当前拥塞控制：$(get_bbr_status)）。"
}

setup_logrotate_nonsystemd() {
  if [[ "${INIT_SYSTEM}" == "systemd" ]]; then
    return 0
  fi
  if [[ -d /etc/logrotate.d ]]; then
    cat > /etc/logrotate.d/mita <<EOF
${LOG_FILE} {
    daily
    rotate 7
    size 10M
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
EOF
  fi
}

setup_service_unit() {
  local mita_bin
  mita_bin="$(get_mita_bin)"
  mkdir -p "${PID_DIR}" /etc/mita

  case "${INIT_SYSTEM}" in
    systemd)
      if [[ ! -f /usr/lib/systemd/system/mita.service && ! -f /lib/systemd/system/mita.service && ! -f /etc/systemd/system/mita.service ]]; then
        cat > /etc/systemd/system/mita.service <<EOF
[Unit]
Description=Mieru Proxy Server (mita)
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${mita_bin} run
Restart=always
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
      fi
      mkdir -p /etc/systemd/system/mita.service.d
      cat > /etc/systemd/system/mita.service.d/override.conf <<'EOF'
[Service]
LimitNOFILE=1048576
Restart=always
RestartSec=3s
MemoryAccounting=true
EOF
      systemctl daemon-reload
      systemctl enable mita >/dev/null 2>&1 || true
      log_ok "systemd 服务与 drop-in 性能调优配置完成。"
      ;;

    openrc)
      cat > /etc/init.d/mita <<EOF
#!/sbin/openrc-run

name="mita"
description="Mieru Proxy Server (mita)"
supervisor="supervise-daemon"
command="${mita_bin}"
command_args="run"
pidfile="${PID_FILE}"
output_log="${LOG_FILE}"
error_log="${LOG_FILE}"
rc_ulimit="-n 1048576"

export MITA_INSECURE_UDS=1

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --mode 0755 ${PID_DIR}
    checkpath --directory --mode 0755 /etc/mita
    if [ -f "${SERVER_CFG}" ] && [ ! -f /etc/mita/server.conf.pb ]; then
        export MITA_CONFIG_JSON_FILE="${SERVER_CFG}"
    fi
}
EOF
      chmod 755 /etc/init.d/mita
      rc-update add mita default >/dev/null 2>&1 || true
      setup_logrotate_nonsystemd
      log_ok "OpenRC 守护服务（supervise-daemon 崩溃自启 + 1048576 FD）配置完成。"
      ;;

    sysvinit)
      cat > /etc/init.d/mita <<EOF
#!/bin/sh
### BEGIN INIT INFO
# Provides:          mita
# Required-Start:    \$network \$remote_fs
# Required-Stop:     \$network \$remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Mieru Proxy Server
### END INIT INFO

DAEMON="${mita_bin}"
PIDFILE="${PID_FILE}"
LOGFILE="${LOG_FILE}"
export MITA_INSECURE_UDS=1

case "\$1" in
  start)
    mkdir -p "${PID_DIR}" /etc/mita
    ulimit -n 1048576 2>/dev/null || true
    if [ -f "${SERVER_CFG}" ] && [ ! -f /etc/mita/server.conf.pb ]; then
      export MITA_CONFIG_JSON_FILE="${SERVER_CFG}"
    fi
    if command -v start-stop-daemon >/dev/null 2>&1; then
      start-stop-daemon --start --background --make-pidfile --pidfile "\$PIDFILE" \
        --startas /bin/sh -- -c "exec \$DAEMON run >> \$LOGFILE 2>&1"
    else
      nohup "\$DAEMON" run >> "\$LOGFILE" 2>&1 &
      echo \$! > "\$PIDFILE"
    fi
    ;;
  stop)
    if command -v start-stop-daemon >/dev/null 2>&1; then
      start-stop-daemon --stop --quiet --pidfile "\$PIDFILE" --retry=TERM/10/KILL/5
      rm -f "\$PIDFILE"
    elif [ -f "\$PIDFILE" ]; then
      kill "\$(cat "\$PIDFILE")" 2>/dev/null || true
      rm -f "\$PIDFILE"
    fi
    ;;
  restart)
    \$0 stop
    sleep 1
    \$0 start
    ;;
  status)
    if [ -f "\$PIDFILE" ] && kill -0 "\$(cat "\$PIDFILE")" 2>/dev/null; then
      echo "mita is running (pid \$(cat "\$PIDFILE"))"
      exit 0
    else
      echo "mita is not running"
      exit 3
    fi
    ;;
  *)
    echo "Usage: \$0 {start|stop|restart|status}"
    exit 1
    ;;
esac
EOF
      chmod 755 /etc/init.d/mita
      if command -v update-rc.d >/dev/null 2>&1; then
        update-rc.d mita defaults >/dev/null 2>&1 || true
      elif command -v chkconfig >/dev/null 2>&1; then
        chkconfig --add mita >/dev/null 2>&1 || true
        chkconfig mita on >/dev/null 2>&1 || true
      fi
      setup_logrotate_nonsystemd
      log_ok "SysVinit 守护服务配置完成。"
      ;;

    none)
      cat > "${WRAPPER_BIN}" <<EOF
#!/usr/bin/env bash
set -u
mkdir -p "${PID_DIR}" /etc/mita
ulimit -n 1048576 2>/dev/null || true
export MITA_INSECURE_UDS=1
if [[ -f "${SERVER_CFG}" && ! -f /etc/mita/server.conf.pb ]]; then
  export MITA_CONFIG_JSON_FILE="${SERVER_CFG}"
fi
echo \$\$ > "${PID_FILE}.supervisor"
while true; do
  if [[ -f "${LOG_FILE}" ]] && [[ \$(wc -c < "${LOG_FILE}" 2>/dev/null || echo 0) -gt 10485760 ]]; then
    tail -n 2000 "${LOG_FILE}" > "${LOG_FILE}.tmp" && mv -f "${LOG_FILE}.tmp" "${LOG_FILE}"
  fi
  "${mita_bin}" run >> "${LOG_FILE}" 2>&1 &
  child=\$!
  echo "\${child}" > "${PID_FILE}"
  wait "\${child}" || true
  sleep 2
done
EOF
      chmod 755 "${WRAPPER_BIN}"
      setup_logrotate_nonsystemd
      log_ok "无 Init/容器环境轻量守护包装器配置完成（含崩溃自启与 10MB 日志自动截断）。"
      ;;
  esac
}

service_is_running() {
  case "${INIT_SYSTEM}" in
    systemd)  systemctl is-active --quiet mita 2>/dev/null ;;
    openrc)   rc-service mita status >/dev/null 2>&1 ;;
    sysvinit) /etc/init.d/mita status >/dev/null 2>&1 ;;
    none)     [[ -f "${PID_FILE}" ]] && kill -0 "$(cat "${PID_FILE}" 2>/dev/null)" 2>/dev/null ;;
  esac
}

service_start() {
  case "${INIT_SYSTEM}" in
    systemd)  systemctl start mita ;;
    openrc)   rc-service mita start ;;
    sysvinit) /etc/init.d/mita start ;;
    none)
      if ! service_is_running; then
        nohup "${WRAPPER_BIN}" >/dev/null 2>&1 &
        sleep 1
      fi
      ;;
  esac
}

service_stop() {
  case "${INIT_SYSTEM}" in
    systemd)  systemctl stop mita 2>/dev/null || true ;;
    openrc)   rc-service mita stop 2>/dev/null || true ;;
    sysvinit) /etc/init.d/mita stop 2>/dev/null || true ;;
    none)
      if [[ -f "${PID_FILE}.supervisor" ]]; then
        kill "$(cat "${PID_FILE}.supervisor" 2>/dev/null)" 2>/dev/null || true
        rm -f "${PID_FILE}.supervisor"
      fi
      if [[ -f "${PID_FILE}" ]]; then
        kill "$(cat "${PID_FILE}" 2>/dev/null)" 2>/dev/null || true
        rm -f "${PID_FILE}"
      fi
      ;;
  esac
}

service_restart() {
  service_stop
  sleep 1
  service_start
}

mita_cli() {
  local mita_bin
  mita_bin="$(get_mita_bin)"
  if [[ "${INIT_SYSTEM}" == "systemd" ]]; then
    "${mita_bin}" "$@"
  else
    MITA_INSECURE_UDS=1 "${mita_bin}" "$@"
  fi
}

# ------------------------------------------------------------------------------
# 三、mita 安装与升级（动态匹配 GitHub Release + SHA256 校验）
# ------------------------------------------------------------------------------
fetch_release_json() {
  local tag="${1:-latest}"
  local api_url
  if [[ "${tag}" == "latest" ]]; then
    api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
  else
    api_url="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${tag}"
  fi
  curl -fsSL --max-time 15 "${api_url}"
}

verify_sha256() {
  local file_path="$1"
  local sha_url="$2"
  if [[ -z "${sha_url}" ]]; then
    log_warn "未找到对应 SHA256 校验文件，跳过完整性校验。"
    return 0
  fi
  local expected actual
  expected="$(curl -fsSL --max-time 15 "$(gh_url "${sha_url}")" 2>/dev/null | awk '{print $1}' | head -n1 || true)"
  if [[ -z "${expected}" ]]; then
    log_warn "获取 SHA256 失败，跳过校验。"
    return 0
  fi
  actual="$(sha256sum "${file_path}" | awk '{print $1}')"
  if [[ "${expected,,}" != "${actual,,}" ]]; then
    log_err "SHA256 校验失败！预期：${expected}，实际：${actual}"
    return 1
  fi
  log_ok "SHA256 完整性校验通过。"
}

install_mita() {
  local req_tag="${1:-latest}"
  init_tmp
  log_info "正在查询 ${GITHUB_REPO} 发布信息（版本：${req_tag}）..."
  local rel_json tag_name ver
  rel_json="$(fetch_release_json "${req_tag}")" || {
    log_err "获取 GitHub Release 信息失败，请检查网络连接或配置 GH_PROXY。"
    return 1
  }
  tag_name="$(echo "${rel_json}" | jq -r '.tag_name // empty')"
  ver="${tag_name#v}"
  if [[ -z "${ver}" ]]; then
    log_err "解析版本号失败。"
    return 1
  fi
  log_info "目标版本：v${ver}（系统：${OS_ID} / ${ARCH} / Init: ${INIT_SYSTEM}）"

  local mode="tarball"
  local asset_regex=""
  if [[ "${INIT_SYSTEM}" == "systemd" && "${PKG_MGR}" == "apt" ]]; then
    mode="deb"
    asset_regex="^mita_${ver}_${ARCH}\\.deb$"
  elif [[ "${INIT_SYSTEM}" == "systemd" && ( "${PKG_MGR}" == "dnf" || "${PKG_MGR}" == "yum" ) ]]; then
    mode="rpm"
    asset_regex="^mita-${ver}-1\\.${RPM_ARCH}\\.rpm$"
  else
    mode="tarball"
    asset_regex="^mita_${ver}_linux_${ARCH}\\.tar\\.gz$"
  fi

  local asset_name asset_url sha_url
  asset_name="$(echo "${rel_json}" | jq -r --arg re "${asset_regex}" '.assets[] | select(.name | test($re)) | .name' | head -n1)"
  if [[ -z "${asset_name}" && "${mode}" != "tarball" ]]; then
    mode="tarball"
    asset_regex="^mita_${ver}_linux_${ARCH}\\.tar\\.gz$"
    asset_name="$(echo "${rel_json}" | jq -r --arg re "${asset_regex}" '.assets[] | select(.name | test($re)) | .name' | head -n1)"
  fi
  if [[ -z "${asset_name}" ]]; then
    log_err "未在 Release v${ver} 中找到匹配资产（正则：${asset_regex}）。"
    return 1
  fi

  asset_url="$(echo "${rel_json}" | jq -r --arg n "${asset_name}" '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)"
  sha_url="$(echo "${rel_json}" | jq -r --arg n "${asset_name}.sha256.txt" '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)"

  local dl_file="${TMP_DIR}/${asset_name}"
  log_info "正在下载 ${asset_name} ..."
  curl -fL --progress-bar --max-time 180 "$(gh_url "${asset_url}")" -o "${dl_file}"
  verify_sha256 "${dl_file}" "${sha_url}"

  case "${mode}" in
    deb)
      dpkg -i "${dl_file}" || apt-get install -f -y -qq
      ;;
    rpm)
      rpm -Uvh --replacepkgs "${dl_file}"
      ;;
    tarball)
      local ext_dir="${TMP_DIR}/extract"
      mkdir -p "${ext_dir}"
      tar -xzf "${dl_file}" -C "${ext_dir}"
      local found_bin
      found_bin="$(find "${ext_dir}" -type f -name mita | head -n1)"
      if [[ -z "${found_bin}" ]]; then
        log_err "压缩包内未找到 mita 可执行文件。"
        return 1
      fi
      install -m 755 "${found_bin}" /usr/local/bin/mita
      ensure_musl_compat /usr/local/bin/mita
      ;;
  esac

  setup_service_unit
  log_ok "mita v${ver} 安装完成（$(get_mita_bin)）。"
}

ensure_mieru_cli_for_tp() {
  local req_tag="${1:-latest}"
  local force="${2:-false}"
  if [[ "${force}" != "true" && -x "${BIN_DIR}/mieru" ]]; then
    echo "${BIN_DIR}/mieru"
    return 0
  fi
  init_tmp
  mkdir -p "${BIN_DIR}"
  log_info "正在下载官方 mieru CLI（版本：${req_tag}）..."
  local rel_json tag_name ver asset_name asset_url
  rel_json="$(fetch_release_json "${req_tag}")" || return 1
  tag_name="$(echo "${rel_json}" | jq -r '.tag_name // empty')"
  ver="${tag_name#v}"
  asset_name="$(echo "${rel_json}" | jq -r --arg re "^mieru_${ver}_linux_${ARCH}\\.tar\\.gz$" '.assets[] | select(.name | test($re)) | .name' | head -n1)"
  if [[ -z "${asset_name}" ]]; then
    log_err "未找到 mieru_${ver}_linux_${ARCH}.tar.gz。"
    return 1
  fi
  asset_url="$(echo "${rel_json}" | jq -r --arg n "${asset_name}" '.assets[] | select(.name == $n) | .browser_download_url' | head -n1)"
  curl -fL --progress-bar --max-time 180 "$(gh_url "${asset_url}")" -o "${TMP_DIR}/${asset_name}"
  mkdir -p "${TMP_DIR}/mieru_ext"
  tar -xzf "${TMP_DIR}/${asset_name}" -C "${TMP_DIR}/mieru_ext"
  local found_bin
  found_bin="$(find "${TMP_DIR}/mieru_ext" -type f -name mieru | head -n1)"
  [[ -n "${found_bin}" ]] || return 1
  install -m 755 "${found_bin}" "${BIN_DIR}/mieru"
  ensure_musl_compat "${BIN_DIR}/mieru"
  echo "${BIN_DIR}/mieru"
}

upgrade_mita() {
  local mita_bin cur_ver_raw cur_ver latest_json latest_tag latest_ver
  mita_bin="$(get_mita_bin)"
  cur_ver_raw="未安装"
  cur_ver=""
  if [[ -n "${mita_bin}" ]]; then
    cur_ver_raw="$("${mita_bin}" version 2>/dev/null | head -n1 || echo "未知")"
    cur_ver="$(echo "${cur_ver_raw}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
  fi

  log_info "正在检查 ${GITHUB_REPO} 最新版本..."
  latest_json="$(fetch_release_json latest)" || {
    log_err "获取最新版本信息失败，请检查网络或 GH_PROXY 配置。"
    return 1
  }
  latest_tag="$(echo "${latest_json}" | jq -r '.tag_name // empty')"
  latest_ver="${latest_tag#v}"
  if [[ -z "${latest_ver}" ]]; then
    log_err "解析最新版本号失败。"
    return 1
  fi

  echo ""
  echo -e "  当前已安装版本 : ${CYAN}${cur_ver_raw}${NC}"
  echo -e "  GitHub 最新版本 : ${GREEN}v${latest_ver}${NC}"
  echo ""

  if [[ -n "${cur_ver}" && "${cur_ver}" == "${latest_ver}" ]]; then
    confirm "当前已是最新版本 (v${latest_ver})，是否仍要强制重新安装？" "N" || return 0
  else
    confirm "确认升级 mita 到 v${latest_ver} 吗？" "Y" || return 0
  fi

  backup_state
  install_mita "${latest_tag}"
  apply_server_config restart

  if [[ -x "${BIN_DIR}/mieru" ]]; then
    log_info "检测到已缓存官方 mieru CLI，正在同步更新至 v${latest_ver}..."
    if ensure_mieru_cli_for_tp "${latest_tag}" "true" >/dev/null; then
      log_ok "缓存的 mieru CLI 已同步更新至 v${latest_ver}。"
    else
      log_warn "同步更新 mieru CLI 失败，不影响 mita 服务端运行。"
    fi
  fi
}

# ------------------------------------------------------------------------------
# 四、状态管理（state.json）、服务端配置渲染与原子化生效
# ------------------------------------------------------------------------------
init_state_if_needed() {
  mkdir -p "${DATA_DIR}" "${BACKUP_DIR}" "${EXPORT_DIR}"
  chmod 700 "${DATA_DIR}" "${BACKUP_DIR}" "${EXPORT_DIR}"
  if [[ ! -f "${STATE_FILE}" ]]; then
    local host_default="${PUBLIC_IPV4:-${PUBLIC_IPV6}}"
    jq -n \
      --arg host "${host_default}" \
      '{
        server: {
          public_host: $host,
          listen_ip: "",
          mtu: 1400,
          logging_level: "INFO",
          user_hint_mandatory: true
        },
        port_bindings: [],
        users: [],
        client_defaults: {
          multiplexing: "MULTIPLEXING_LOW",
          handshake_mode: "HANDSHAKE_STANDARD",
          traffic_pattern_b64: ""
        },
        traffic_pattern: {
          enabled: false,
          seed: 0,
          unlock_all: false,
          tcp_fragment: {
            enable: false,
            max_sleep_ms: 10,
            target: "TCP_FRAGMENT_TARGET_FIRST_WRITE",
            min_len: 0,
            max_len: 0
          },
          nonce: {
            type: "NONCE_TYPE_RANDOM",
            min_len: 0,
            apply_to_all_udp: false
          },
          low_entropy: {
            mode: "LOW_ENTROPY_MODE_OFF",
            mask_rotation: "LOW_ENTROPY_MASK_NO_ROTATION"
          }
        },
        egress: {
          enabled: false,
          proxies: [],
          rules: []
        }
      }' > "${STATE_FILE}"
    chmod 600 "${STATE_FILE}"
  fi
}

backup_state() {
  local ts
  ts="$(date +%Y%m%d_%H%M%S)"
  mkdir -p "${BACKUP_DIR}"
  if [[ -f "${STATE_FILE}" ]]; then
    cp -f "${STATE_FILE}" "${BACKUP_DIR}/state_${ts}.json"
    chmod 600 "${BACKUP_DIR}/state_${ts}.json"
  fi
}

render_server_config() {
  local out_file="$1"
  jq '
    {
      portBindings: [
        .port_bindings[] |
        if (.port_range // "") != "" then
          { portRange: .port_range, protocol: .protocol }
        else
          { port: (.port | tonumber), protocol: .protocol }
        end
      ],
      users: [
        .users[] |
        {
          name: .name,
          password: .password
        }
        + (if .allow_private_ip then { allowPrivateIP: true } else {} end)
        + (if .allow_loopback_ip then { allowLoopbackIP: true } else {} end)
      ],
      loggingLevel: (.server.logging_level // "INFO"),
      mtu: (.server.mtu // 1400),
      advancedSettings: {
        userHintIsMandatory: (.server.user_hint_mandatory // true)
      }
    }
    + (if (.server.listen_ip // "") != "" then { listenIPAddress: .server.listen_ip } else {} end)
    + (if .traffic_pattern.enabled then {
        trafficPattern: (
          (if (.traffic_pattern.seed // 0) > 0 then { seed: .traffic_pattern.seed } else {} end)
          + { unlockAll: (.traffic_pattern.unlock_all // false) }
          + (if .traffic_pattern.tcp_fragment.enable then {
              tcpFragment: {
                enable: true,
                maxSleepMs: (.traffic_pattern.tcp_fragment.max_sleep_ms // 10),
                target: (.traffic_pattern.tcp_fragment.target // "TCP_FRAGMENT_TARGET_FIRST_WRITE"),
                minLen: (.traffic_pattern.tcp_fragment.min_len // 0),
                maxLen: (.traffic_pattern.tcp_fragment.max_len // 0)
              }
            } else {} end)
          + (if (.traffic_pattern.nonce.type // "NONCE_TYPE_RANDOM") != "NONCE_TYPE_RANDOM" then {
              nonce: {
                type: .traffic_pattern.nonce.type,
                minLen: (.traffic_pattern.nonce.min_len // 0),
                applyToAllUDPPacket: (.traffic_pattern.nonce.apply_to_all_udp // false)
              }
            } else {} end)
          + (if (.traffic_pattern.low_entropy.mode // "LOW_ENTROPY_MODE_OFF") != "LOW_ENTROPY_MODE_OFF" then {
              lowEntropy: {
                mode: .traffic_pattern.low_entropy.mode,
                maskRotation: (.traffic_pattern.low_entropy.mask_rotation // "LOW_ENTROPY_MASK_NO_ROTATION")
              }
            } else {} end)
        )
      } else {} end)
    + (if .egress.enabled and ((.egress.proxies | length) > 0) then {
        egress: {
          proxies: .egress.proxies,
          rules: .egress.rules
        }
      } else {} end)
  ' "${STATE_FILE}" > "${out_file}"
  chmod 600 "${out_file}"
}

apply_server_config() {
  local action="${1:-restart}"
  init_tmp
  local tmp_cfg="${TMP_DIR}/server_config.json"
  render_server_config "${tmp_cfg}"

  if ! service_is_running; then
    cp -f "${tmp_cfg}" "${SERVER_CFG}"
    chmod 600 "${SERVER_CFG}"
    service_start
    sleep 1
  fi

  local uds_ok="false"
  if mita_cli replace config "${tmp_cfg}" >/dev/null 2>&1; then
    uds_ok="true"
  fi

  if [[ "${uds_ok}" == "true" ]]; then
    cp -f "${tmp_cfg}" "${SERVER_CFG}"
    chmod 600 "${SERVER_CFG}"
    if [[ "${action}" == "reload" ]]; then
      if mita_cli reload >/dev/null 2>&1; then
        log_ok "配置已通过 mita reload 热重载生效（现有连接不断开）。"
      else
        mita_cli stop >/dev/null 2>&1 || true
        mita_cli start >/dev/null 2>&1 || service_restart
        log_ok "配置已应用并重启生效。"
      fi
    else
      mita_cli stop >/dev/null 2>&1 || true
      if ! mita_cli start >/dev/null 2>&1; then
        service_restart
        sleep 1
        mita_cli start >/dev/null 2>&1 || true
      fi
      log_ok "配置已应用并重启 mita 服务。"
    fi
  else
    if [[ "${INIT_SYSTEM}" != "systemd" ]]; then
      log_warn "UDS 控制接口不可用，降级为 MITA_CONFIG_JSON_FILE 模式重启服务..."
      cp -f "${tmp_cfg}" "${SERVER_CFG}"
      chmod 600 "${SERVER_CFG}"
      rm -f /etc/mita/server.conf.pb 2>/dev/null || true
      service_restart
      sleep 1
      if service_is_running; then
        log_ok "已通过 MITA_CONFIG_JSON_FILE 模式成功启动。"
      else
        log_err "服务启动失败，请查看日志：${LOG_FILE}"
        return 1
      fi
    else
      log_err "mita 配置校验失败，详细报错如下："
      mita_cli replace config "${tmp_cfg}" || true
      return 1
    fi
  fi
}

# ------------------------------------------------------------------------------
# 五、防火墙自动联动（支持单端口与端口段）
# ------------------------------------------------------------------------------
fw_rule() {
  local op="$1"
  local proto="$2"
  local port="$3"
  local prange="$4"
  local p_lower="${proto,,}"

  if [[ "${FW_TYPE}" == "none" ]]; then
    return 0
  fi

  local spec_colon spec_dash
  if [[ -n "${prange}" ]]; then
    spec_dash="${prange}"
    spec_colon="${prange//-/:}"
  else
    spec_dash="${port}"
    spec_colon="${port}"
  fi

  case "${FW_TYPE}" in
    ufw)
      if [[ "${op}" == "allow" ]]; then
        ufw allow "${spec_colon}/${p_lower}" comment "mieru" >/dev/null 2>&1 || true
      else
        ufw delete allow "${spec_colon}/${p_lower}" >/dev/null 2>&1 || true
      fi
      ;;
    firewalld)
      if [[ "${op}" == "allow" ]]; then
        firewall-cmd --permanent --add-port="${spec_dash}/${p_lower}" >/dev/null 2>&1 || true
      else
        firewall-cmd --permanent --remove-port="${spec_dash}/${p_lower}" >/dev/null 2>&1 || true
      fi
      firewall-cmd --reload >/dev/null 2>&1 || true
      ;;
    nft)
      if [[ "${op}" == "allow" ]]; then
        nft list table inet mieru_fw >/dev/null 2>&1 || {
          nft add table inet mieru_fw
          nft add chain inet mieru_fw input '{ type filter hook input priority 0; policy accept; }'
        }
        nft add rule inet mieru_fw input "${p_lower}" dport "${spec_dash}" accept 2>/dev/null || true
      else
        nft flush chain inet mieru_fw input 2>/dev/null || true
      fi
      ;;
    iptables)
      if [[ "${op}" == "allow" ]]; then
        iptables -C INPUT -p "${p_lower}" --dport "${spec_colon}" -j ACCEPT 2>/dev/null || \
          iptables -I INPUT -p "${p_lower}" --dport "${spec_colon}" -j ACCEPT 2>/dev/null || true
        if command -v ip6tables >/dev/null 2>&1; then
          ip6tables -C INPUT -p "${p_lower}" --dport "${spec_colon}" -j ACCEPT 2>/dev/null || \
            ip6tables -I INPUT -p "${p_lower}" --dport "${spec_colon}" -j ACCEPT 2>/dev/null || true
        fi
      else
        iptables -D INPUT -p "${p_lower}" --dport "${spec_colon}" -j ACCEPT 2>/dev/null || true
        if command -v ip6tables >/dev/null 2>&1; then
          ip6tables -D INPUT -p "${p_lower}" --dport "${spec_colon}" -j ACCEPT 2>/dev/null || true
        fi
      fi
      ;;
  esac
}

fw_sync_all() {
  if [[ "${FW_TYPE}" == "none" ]]; then
    log_warn "未检测到活跃本机防火墙（或无权操作），如使用云服务器请在安全组放行对应端口。"
    return 0
  fi
  if [[ "${FW_TYPE}" == "nft" ]]; then
    nft flush chain inet mieru_fw input 2>/dev/null || true
  fi
  local count i proto port prange
  count="$(jq '.port_bindings | length' "${STATE_FILE}")"
  for ((i=0; i<count; i++)); do
    proto="$(jq -r ".port_bindings[${i}].protocol" "${STATE_FILE}")"
    port="$(jq -r ".port_bindings[${i}].port // empty" "${STATE_FILE}")"
    prange="$(jq -r ".port_bindings[${i}].port_range // empty" "${STATE_FILE}")"
    fw_rule allow "${proto}" "${port}" "${prange}"
  done
  log_ok "防火墙规则（${FW_TYPE}）已同步。"
}

check_port_conflict() {
  local proto="$1"
  local port_or_range="$2"
  if ! command -v ss >/dev/null 2>&1; then
    return 0
  fi
  local flag="-tln"
  [[ "${proto}" == "UDP" ]] && flag="-uln"
  local start_p end_p
  if [[ "${port_or_range}" == *-* ]]; then
    start_p="${port_or_range%-*}"
    end_p="${port_or_range#*-}"
  else
    start_p="${port_or_range}"
    end_p="${port_or_range}"
  fi
  local listening p
  listening="$(ss "${flag}" | awk 'NR>1 {print $4}' | awk -F':' '{print $NF}' | sort -nu)"
  for p in ${listening}; do
    if [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= start_p && p <= end_p )); then
      log_warn "端口 ${p} (${proto}) 当前已被占用！"
      return 1
    fi
  done
  return 0
}

pick_random_port() {
  local p
  for _ in $(seq 1 20); do
    p=$(( 15000 + RANDOM % 40000 ))
    if check_port_conflict TCP "${p}" >/dev/null 2>&1; then
      echo "${p}"
      return 0
    fi
  done
  echo "20443"
}

# ------------------------------------------------------------------------------
# 六、客户端配置导出（Mihomo YAML / mierus:// / 官方 JSON / 二维码）
# ------------------------------------------------------------------------------
export_user_configs() {
  local uname="$1"
  local u_json
  u_json="$(jq -c --arg n "${uname}" '.users[] | select(.name == $n)' "${STATE_FILE}")"
  if [[ -z "${u_json}" ]]; then
    log_err "未找到用户：${uname}"
    return 1
  fi

  local upass host mtu mux hs tp_b64
  upass="$(echo "${u_json}" | jq -r '.password')"
  host="$(jq -r '.server.public_host' "${STATE_FILE}")"
  mtu="$(jq -r '.server.mtu // 1400' "${STATE_FILE}")"
  mux="$(echo "${u_json}" | jq -r '.client_multiplexing // empty')"
  [[ -z "${mux}" ]] && mux="$(jq -r '.client_defaults.multiplexing // "MULTIPLEXING_LOW"' "${STATE_FILE}")"
  hs="$(echo "${u_json}" | jq -r '.client_handshake // empty')"
  [[ -z "${hs}" ]] && hs="$(jq -r '.client_defaults.handshake_mode // "HANDSHAKE_STANDARD"' "${STATE_FILE}")"
  tp_b64="$(jq -r '.client_defaults.traffic_pattern_b64 // empty' "${STATE_FILE}")"

  local u_dir="${EXPORT_DIR}/${uname}"
  mkdir -p "${u_dir}"
  chmod 700 "${u_dir}"

  # 1. Mihomo / Clash Meta YAML
  local yaml_file="${u_dir}/mihomo.yaml"
  {
    echo "proxies:"
    local count i proto port prange node_name
    count="$(jq '.port_bindings | length' "${STATE_FILE}")"
    for ((i=0; i<count; i++)); do
      proto="$(jq -r ".port_bindings[${i}].protocol" "${STATE_FILE}")"
      port="$(jq -r ".port_bindings[${i}].port // empty" "${STATE_FILE}")"
      prange="$(jq -r ".port_bindings[${i}].port_range // empty" "${STATE_FILE}")"
      node_name="mieru-${uname}-${proto,,}"
      [[ "${count}" -gt 1 ]] && node_name="${node_name}-$((i+1))"
      echo "  - name: \"${node_name}\""
      echo "    type: mieru"
      echo "    server: ${host}"
      if [[ -n "${prange}" ]]; then
        echo "    port-range: ${prange}"
      else
        echo "    port: ${port}"
      fi
      echo "    transport: ${proto}"
      echo "    udp: true"
      echo "    username: \"${uname}\""
      echo "    password: \"${upass}\""
      echo "    multiplexing: ${mux}"
      echo "    handshake-mode: ${hs}"
      if [[ -n "${tp_b64}" ]]; then
        echo "    traffic-pattern: \"${tp_b64}\""
      fi
    done
  } > "${yaml_file}"
  chmod 600 "${yaml_file}"

  # 2. 官方 client_config.json
  local json_file="${u_dir}/client_config.json"
  local is_ip="false"
  if [[ "${host}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "${host}" == *:* ]]; then
    is_ip="true"
  fi
  jq -n \
    --arg uname "${uname}" \
    --arg upass "${upass}" \
    --arg host "${host}" \
    --arg is_ip "${is_ip}" \
    --argjson mtu "${mtu}" \
    --arg mux "${mux}" \
    --arg hs "${hs}" \
    --slurpfile st "${STATE_FILE}" \
    '{
      profiles: [
        {
          profileName: ("mieru-" + $uname),
          user: { name: $uname, password: $upass },
          servers: [
            (if $is_ip == "true" then { ipAddress: $host } else { domainName: $host } end)
            + {
              portBindings: [
                $st[0].port_bindings[] |
                if (.port_range // "") != "" then
                  { portRange: .port_range, protocol: .protocol }
                else
                  { port: (.port | tonumber), protocol: .protocol }
                end
              ]
            }
          ],
          mtu: $mtu,
          multiplexing: { level: $mux },
          handshakeMode: $hs
        }
      ],
      activeProfile: ("mieru-" + $uname),
      rpcPort: 8964,
      socks5Port: 1080,
      httpProxyPort: 8080,
      loggingLevel: "INFO"
    }' > "${json_file}"
  chmod 600 "${json_file}"

  # 3. mierus:// 分享链接
  local link_file="${u_dir}/share_links.txt"
  local host_url="${host}"
  [[ "${host}" == *:* && "${host}" != \[*\] ]] && host_url="[${host}]"
  local enc_u enc_p
  enc_u="$(url_encode "${uname}")"
  enc_p="$(url_encode "${upass}")"

  local first_link=""
  {
    local count i proto port prange p_spec link
    count="$(jq '.port_bindings | length' "${STATE_FILE}")"
    for ((i=0; i<count; i++)); do
      proto="$(jq -r ".port_bindings[${i}].protocol" "${STATE_FILE}")"
      port="$(jq -r ".port_bindings[${i}].port // empty" "${STATE_FILE}")"
      prange="$(jq -r ".port_bindings[${i}].port_range // empty" "${STATE_FILE}")"
      p_spec="${prange:-${port}}"
      link="mierus://${enc_u}:${enc_p}@${host_url}?profile=$(url_encode "mieru-${uname}")&port=$(url_encode "${p_spec}")&protocol=${proto}&mtu=${mtu}&multiplexing=${mux}&handshake-mode=${hs}"
      if [[ -n "${tp_b64}" ]]; then
        link="${link}&traffic-pattern=$(url_encode "${tp_b64}")"
      fi
      [[ -z "${first_link}" ]] && first_link="${link}"
      echo "${link}"
    done
  } > "${link_file}"
  chmod 600 "${link_file}"

  echo ""
  echo -e "${BOLD}${GREEN}========== 用户 [${uname}] 客户端配置 ==========${NC}"
  echo -e "${CYAN}[1] Mihomo / Clash Meta YAML 节点片段：${NC}"
  cat "${yaml_file}"
  echo ""
  echo -e "${CYAN}[2] 官方 / 第三方分享链接 (mierus://)：${NC}"
  cat "${link_file}"
  echo ""
  echo -e "${CYAN}[3] 已保存的本地文件：${NC}"
  echo "  - Mihomo YAML : ${yaml_file}"
  echo "  - 官方 JSON   : ${json_file}"
  echo "  - 分享链接    : ${link_file}"

  if command -v qrencode >/dev/null 2>&1 && [[ -n "${first_link}" ]]; then
    echo ""
    echo -e "${CYAN}[4] 首条链接终端二维码：${NC}"
    qrencode -t ANSIUTF8 "${first_link}" || true
  fi
}

# ------------------------------------------------------------------------------
# 七、交互式向导与子菜单
# ------------------------------------------------------------------------------
interactive_add_port_binding() {
  echo ""
  echo -e "${BOLD}--- 添加监听端口 / 端口段 ---${NC}"
  echo "  1) TCP（官方推荐，性能更高）"
  echo "  2) UDP"
  echo "  3) 同时添加 TCP + UDP"
  local p_choice
  read -r -p "选择传输协议 [1-3，默认 1]: " p_choice
  p_choice="${p_choice:-1}"

  local def_port
  def_port="$(pick_random_port)"
  local input_port
  read -r -p "输入单端口（如 ${def_port}）或端口段（如 20000-20010）[默认 ${def_port}]: " input_port
  input_port="${input_port:-${def_port}}"

  local port_val="" range_val=""
  if [[ "${input_port}" =~ ^[0-9]+-[0-9]+$ ]]; then
    local s="${input_port%-*}" e="${input_port#*-}"
    if (( s < 1 || e > 65535 || s >= e )); then
      log_err "无效端口段：${input_port}"
      return 1
    fi
    range_val="${input_port}"
  elif [[ "${input_port}" =~ ^[0-9]+$ ]] && (( input_port >= 1 && input_port <= 65535 )); then
    port_val="${input_port}"
  else
    log_err "无效端口格式：${input_port}"
    return 1
  fi

  local protos=()
  case "${p_choice}" in
    1) protos=("TCP") ;;
    2) protos=("UDP") ;;
    3) protos=("TCP" "UDP") ;;
    *) log_err "无效选项"; return 1 ;;
  esac

  local pr
  for pr in "${protos[@]}"; do
    if ! check_port_conflict "${pr}" "${input_port}"; then
      confirm "仍要强制使用该端口吗？" "N" || return 1
    fi
    local tmp
    tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
    jq --arg proto "${pr}" --arg port "${port_val}" --arg prange "${range_val}" '
      .port_bindings += [{
        protocol: $proto,
        port: (if $port != "" then ($port | tonumber) else null end),
        port_range: $prange
      }]
    ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
    chmod 600 "${STATE_FILE}"
  done
  log_ok "已添加端口绑定：${input_port} (${protos[*]})"
}

interactive_add_user() {
  local uname upass
  read -r -p "输入用户名（字母/数字/下划线，默认 admin）: " uname
  uname="${uname:-admin}"
  if jq -e --arg n "${uname}" '.users[] | select(.name == $n)' "${STATE_FILE}" >/dev/null 2>&1; then
    log_err "用户 ${uname} 已存在。"
    return 1
  fi
  read -r -p "输入密码（留空则自动生成 20 位高强度随机密码）: " upass
  if [[ -z "${upass}" ]]; then
    upass="$(gen_password 20)"
    log_info "已生成随机密码：${upass}"
  fi

  local tmp
  tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
  jq --arg n "${uname}" --arg p "${upass}" '
    .users += [{
      name: $n,
      password: $p,
      allow_private_ip: false,
      allow_loopback_ip: false,
      client_multiplexing: "",
      client_handshake: ""
    }]
  ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
  chmod 600 "${STATE_FILE}"
  log_ok "已添加用户：${uname}"
}

first_run_wizard() {
  clear 2>/dev/null || true
  echo -e "${BOLD}${BLUE}============================================================${NC}"
  echo -e "${BOLD}${BLUE}      Mieru (mita) 全系统交互式安装向导 v${SCRIPT_VERSION}${NC}"
  echo -e "${BOLD}${BLUE}============================================================${NC}"
  detect_public_ip
  echo -e "  操作系统   : ${OS_NAME} (${OS_ID} / ${LIBC_TYPE})"
  echo -e "  CPU 架构   : ${ARCH}"
  echo -e "  Init 系统  : ${BOLD}${INIT_SYSTEM}${NC}（容器环境：${IS_CONTAINER}）"
  echo -e "  防火墙     : ${FW_TYPE}"
  echo -e "  公网 IPv4  : ${PUBLIC_IPV4:-未检测到}"
  echo -e "  公网 IPv6  : ${PUBLIC_IPV6:-未检测到}"
  echo -e "  时间同步   : $(get_time_sync_status)"
  echo -e "  拥塞控制   : $(get_bbr_status)"
  echo ""

  confirm "是否立即开始部署 Mieru 服务端？" "Y" || exit 0

  read -r -p "是否使用 GitHub 加速代理（留空直连，例如 https://ghproxy.net）: " input_proxy
  [[ -n "${input_proxy}" ]] && GH_PROXY="${input_proxy}"

  install_deps
  optimize_ntp
  optimize_bbr

  if [[ -z "$(get_mita_bin)" ]]; then
    install_mita latest
  else
    log_ok "检测到已安装 mita：$(get_mita_bin)"
    setup_service_unit
  fi

  init_state_if_needed

  local def_host="${PUBLIC_IPV4:-${PUBLIC_IPV6}}"
  local input_host
  read -r -p "客户端连接的公网 IP 或域名 [默认 ${def_host}]: " input_host
  input_host="${input_host:-${def_host}}"
  local tmp
  tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
  jq --arg h "${input_host}" '.server.public_host = $h' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
  chmod 600 "${STATE_FILE}"

  interactive_add_port_binding
  interactive_add_user

  echo ""
  echo -e "${BOLD}--- 客户端默认性能预设（随时可在主菜单调整）---${NC}"
  echo "  多路复用：1) LOW(默认)  2) MIDDLE  3) HIGH  4) OFF"
  local mux_c mux_v="MULTIPLEXING_LOW"
  read -r -p "选择多路复用级别 [1-4，默认 1]: " mux_c
  case "${mux_c:-1}" in
    1) mux_v="MULTIPLEXING_LOW" ;;
    2) mux_v="MULTIPLEXING_MIDDLE" ;;
    3) mux_v="MULTIPLEXING_HIGH" ;;
    4) mux_v="MULTIPLEXING_OFF" ;;
  esac

  echo "  握手模式：1) STANDARD(标准默认)  2) NO_WAIT(0-RTT 极速握手)"
  local hs_c hs_v="HANDSHAKE_STANDARD"
  read -r -p "选择握手模式 [1-2，默认 1]: " hs_c
  [[ "${hs_c:-1}" == "2" ]] && hs_v="HANDSHAKE_NO_WAIT"

  tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
  jq --arg m "${mux_v}" --arg h "${hs_v}" '
    .client_defaults.multiplexing = $m | .client_defaults.handshake_mode = $h
  ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
  chmod 600 "${STATE_FILE}"

  backup_state
  apply_server_config restart
  fw_sync_all

  local first_user
  first_user="$(jq -r '.users[0].name' "${STATE_FILE}")"
  export_user_configs "${first_user}"
  pause
}

menu_service() {
  while true; do
    echo ""
    echo -e "${BOLD}=== 服务管理（Init: ${INIT_SYSTEM}）===${NC}"
    echo "  1) 启动服务"
    echo "  2) 停止服务"
    echo "  3) 重启服务"
    echo "  4) 热重载配置 (mita reload)"
    echo "  5) 查看服务状态与连接统计"
    echo "  6) 查看实时日志"
    echo "  0) 返回主菜单"
    local c
    read -r -p "请选择 [0-6]: " c
    case "${c}" in
      1) service_start; mita_cli start >/dev/null 2>&1 || true; log_ok "已触发启动。" ;;
      2) mita_cli stop >/dev/null 2>&1 || true; service_stop; log_ok "已停止服务。" ;;
      3) service_restart; mita_cli start >/dev/null 2>&1 || true; log_ok "已重启服务。" ;;
      4) mita_cli reload && log_ok "热重载完成。" || log_warn "热重载失败，请检查服务是否运行。" ;;
      5)
        mita_cli status || true
        echo ""
        mita_cli describe config || true
        ;;
      6)
        echo -e "${YELLOW}按 Ctrl+C 退出日志查看${NC}"
        if [[ "${INIT_SYSTEM}" == "systemd" ]]; then
          journalctl -u mita -n 50 -f --no-pager || true
        else
          tail -n 50 -f "${LOG_FILE}" || true
        fi
        ;;
      0) return 0 ;;
      *) log_warn "无效输入" ;;
    esac
  done
}

menu_users() {
  while true; do
    echo ""
    echo -e "${BOLD}=== 用户管理（增删改自动走热重载，不断连）===${NC}"
    jq -r '.users | to_entries[] | "  [\(.key+1)] \(.value.name) | 私有IP:\(.value.allow_private_ip) | 复写Mux:\(.value.client_multiplexing // "默认") | 复写握手:\(.value.client_handshake // "默认")"' "${STATE_FILE}"
    echo ""
    echo "  1) 新增用户"
    echo "  2) 删除用户"
    echo "  3) 重置用户密码"
    echo "  4) 切换用户允许访问内网/回环 IP"
    echo "  5) 为指定用户单独覆盖多路复用/握手模式"
    echo "  0) 返回主菜单"
    local c
    read -r -p "请选择 [0-5]: " c
    case "${c}" in
      1)
        backup_state
        if interactive_add_user; then
          apply_server_config reload
          local last_u
          last_u="$(jq -r '.users[-1].name' "${STATE_FILE}")"
          export_user_configs "${last_u}"
        fi
        ;;
      2)
        local del_u
        read -r -p "输入要删除的用户名: " del_u
        [[ -z "${del_u}" ]] && continue
        if [[ "$(jq '.users | length' "${STATE_FILE}")" -le 1 ]]; then
          log_err "至少需保留 1 个用户。"
          continue
        fi
        backup_state
        local tmp
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg n "${del_u}" '.users |= map(select(.name != $n))' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        rm -rf "${EXPORT_DIR:?}/${del_u}"
        apply_server_config reload
        log_ok "已删除用户 ${del_u}。"
        ;;
      3)
        local mod_u new_p
        read -r -p "输入用户名: " mod_u
        [[ -z "${mod_u}" ]] && continue
        read -r -p "输入新密码（留空随机生成）: " new_p
        [[ -z "${new_p}" ]] && new_p="$(gen_password 20)"
        backup_state
        local tmp
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg n "${mod_u}" --arg p "${new_p}" '(.users[] | select(.name == $n)).password = $p' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config reload
        log_ok "用户 ${mod_u} 新密码：${new_p}"
        ;;
      4)
        local mod_u
        read -r -p "输入用户名: " mod_u
        [[ -z "${mod_u}" ]] && continue
        local priv="false" loopb="false"
        confirm "允许访问内网私有 IP (allowPrivateIP)？" "N" && priv="true"
        confirm "允许访问本机回环 IP (allowLoopbackIP)？" "N" && loopb="true"
        backup_state
        local tmp
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg n "${mod_u}" --argjson pr "${priv}" --argjson lb "${loopb}" \
          '(.users[] | select(.name == $n)) |= (.allow_private_ip = $pr | .allow_loopback_ip = $lb)' \
          "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config reload
        ;;
      5)
        local mod_u mux_c hs_c mux_v="" hs_v=""
        read -r -p "输入用户名: " mod_u
        [[ -z "${mod_u}" ]] && continue
        echo "  多路复用：0) 跟随全局  1) OFF  2) LOW  3) MIDDLE  4) HIGH"
        read -r -p "选择 [0-4]: " mux_c
        case "${mux_c}" in
          1) mux_v="MULTIPLEXING_OFF" ;; 2) mux_v="MULTIPLEXING_LOW" ;;
          3) mux_v="MULTIPLEXING_MIDDLE" ;; 4) mux_v="MULTIPLEXING_HIGH" ;;
          *) mux_v="" ;;
        esac
        echo "  握手模式：0) 跟随全局  1) STANDARD  2) NO_WAIT(0-RTT)"
        read -r -p "选择 [0-2]: " hs_c
        case "${hs_c}" in
          1) hs_v="HANDSHAKE_STANDARD" ;; 2) hs_v="HANDSHAKE_NO_WAIT" ;;
          *) hs_v="" ;;
        esac
        local tmp
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg n "${mod_u}" --arg m "${mux_v}" --arg h "${hs_v}" \
          '(.users[] | select(.name == $n)) |= (.client_multiplexing = $m | .client_handshake = $h)' \
          "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        log_ok "已更新用户 ${mod_u} 的客户端导出预设。"
        ;;
      0) return 0 ;;
      *) log_warn "无效输入" ;;
    esac
  done
}

menu_ports() {
  while true; do
    echo ""
    echo -e "${BOLD}=== 端口、地址与 MTU 管理 ===${NC}"
    jq -r '.port_bindings | to_entries[] | "  [\(.key+1)] \(.value.protocol) : \(if (.value.port_range // "") != "" then .value.port_range else (.value.port|tostring) end)"' "${STATE_FILE}"
    echo "  公网连接地址: $(jq -r '.server.public_host' "${STATE_FILE}") | 监听IP: $(jq -r 'if (.server.listen_ip // "") == "" then "全部网卡" else .server.listen_ip end' "${STATE_FILE}") | MTU: $(jq -r '.server.mtu' "${STATE_FILE}")"
    echo ""
    echo "  1) 新增端口 / 端口段"
    echo "  2) 删除端口绑定"
    echo "  3) 修改客户端连接公网 IP / 域名"
    echo "  4) 修改服务端监听 IP (listenIPAddress)"
    echo "  5) 修改 MTU (1280-1400)"
    echo "  0) 返回主菜单"
    local c
    read -r -p "请选择 [0-5]: " c
    case "${c}" in
      1)
        backup_state
        if interactive_add_port_binding; then
          apply_server_config restart
          fw_sync_all
        fi
        ;;
      2)
        if [[ "$(jq '.port_bindings | length' "${STATE_FILE}")" -le 1 ]]; then
          log_err "至少需保留 1 条端口绑定。"
          continue
        fi
        local idx
        read -r -p "输入要删除的编号: " idx
        if [[ "${idx}" =~ ^[0-9]+$ ]] && (( idx >= 1 )); then
          local z=$((idx - 1))
          local proto port prange
          proto="$(jq -r ".port_bindings[${z}].protocol // empty" "${STATE_FILE}")"
          port="$(jq -r ".port_bindings[${z}].port // empty" "${STATE_FILE}")"
          prange="$(jq -r ".port_bindings[${z}].port_range // empty" "${STATE_FILE}")"
          [[ -z "${proto}" ]] && { log_err "编号无效"; continue; }
          backup_state
          local tmp
          tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
          jq --argjson i "${z}" 'del(.port_bindings[$i])' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
          chmod 600 "${STATE_FILE}"
          fw_rule remove "${proto}" "${port}" "${prange}"
          apply_server_config restart
          fw_sync_all
        fi
        ;;
      3)
        local nh
        read -r -p "输入新的公网 IP 或域名: " nh
        [[ -z "${nh}" ]] && continue
        local tmp
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg h "${nh}" '.server.public_host = $h' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        log_ok "已更新公网地址为 ${nh}（重新导出客户端配置生效）。"
        ;;
      4)
        local lip
        read -r -p "输入指定监听 IP（留空表示监听全部网卡）: " lip
        backup_state
        local tmp
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg l "${lip}" '.server.listen_ip = $l' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        ;;
      5)
        local nmtu
        read -r -p "输入 MTU 值 (1280-1400，默认 1400): " nmtu
        if [[ "${nmtu}" =~ ^[0-9]+$ ]] && (( nmtu >= 1280 && nmtu <= 1400 )); then
          backup_state
          local tmp
          tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
          jq --argjson m "${nmtu}" '.server.mtu = $m' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
          chmod 600 "${STATE_FILE}"
          apply_server_config restart
          log_warn "注意：UDP 模式下客户端 MTU 必须与服务端一致，请重新导出客户端配置。"
        else
          log_err "MTU 必须在 1280 到 1400 之间。"
        fi
        ;;
      0) return 0 ;;
      *) log_warn "无效输入" ;;
    esac
  done
}

menu_mux_handshake() {
  echo ""
  echo -e "${BOLD}=== 客户端全局多路复用与握手模式 ===${NC}"
  echo "  当前多路复用 : $(jq -r '.client_defaults.multiplexing' "${STATE_FILE}")"
  echo "  当前握手模式 : $(jq -r '.client_defaults.handshake_mode' "${STATE_FILE}")"
  echo ""
  echo "  选择多路复用级别："
  echo "    1) MULTIPLEXING_OFF    (关闭复用)"
  echo "    2) MULTIPLEXING_LOW    (低频复用，官方默认)"
  echo "    3) MULTIPLEXING_MIDDLE (中频复用)"
  echo "    4) MULTIPLEXING_HIGH   (高频复用，高并发推荐)"
  local mc mv=""
  read -r -p "请选择 [1-4，留空不改]: " mc
  case "${mc}" in
    1) mv="MULTIPLEXING_OFF" ;;
    2) mv="MULTIPLEXING_LOW" ;;
    3) mv="MULTIPLEXING_MIDDLE" ;;
    4) mv="MULTIPLEXING_HIGH" ;;
  esac

  echo ""
  echo "  选择握手模式："
  echo "    1) HANDSHAKE_STANDARD (标准握手，默认)"
  echo "    2) HANDSHAKE_NO_WAIT  (0-RTT 极速握手，降低首包延迟)"
  local hc hv=""
  read -r -p "请选择 [1-2，留空不改]: " hc
  case "${hc}" in
    1) hv="HANDSHAKE_STANDARD" ;;
    2) hv="HANDSHAKE_NO_WAIT" ;;
  esac

  local tmp
  tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
  jq --arg m "${mv}" --arg h "${hv}" '
    (if $m != "" then .client_defaults.multiplexing = $m else . end)
    | (if $h != "" then .client_defaults.handshake_mode = $h else . end)
  ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
  chmod 600 "${STATE_FILE}"
  log_ok "已更新全局客户端预设（服务端自动适配，重新导出客户端配置即可生效）。"
}

menu_traffic_pattern() {
  while true; do
    echo ""
    echo -e "${BOLD}=== 流量模式 (trafficPattern) 配置 ===${NC}"
    echo -e "  服务端启用 : $(jq -r '.traffic_pattern.enabled' "${STATE_FILE}") | seed: $(jq -r '.traffic_pattern.seed' "${STATE_FILE}") | unlockAll: $(jq -r '.traffic_pattern.unlock_all' "${STATE_FILE}")"
    echo -e "  TCP 分片   : $(jq -r '.traffic_pattern.tcp_fragment.enable' "${STATE_FILE}") (maxSleepMs=$(jq -r '.traffic_pattern.tcp_fragment.max_sleep_ms' "${STATE_FILE}"))"
    echo -e "  Nonce 策略 : $(jq -r '.traffic_pattern.nonce.type' "${STATE_FILE}") | 低熵模式: $(jq -r '.traffic_pattern.low_entropy.mode' "${STATE_FILE}")"
    echo -e "  客户端 B64 : $(jq -r 'if (.client_defaults.traffic_pattern_b64 // "") == "" then "未设置" else (.client_defaults.traffic_pattern_b64[0:24] + "...") end' "${STATE_FILE}")"
    echo ""
    echo "  1) 关闭服务端 trafficPattern"
    echo "  2) 预设：保守隐式模式（随机 seed，unlockAll=false）"
    echo "  3) 预设：全范围隐式模式（随机 seed，unlockAll=true）"
    echo "  4) 逐项微调（tcpFragment / nonce / lowEntropy / seed）"
    echo "  5) 为客户端生成/设置 traffic-pattern Base64（自动调用 mieru CLI 或手动粘贴）"
    echo "  0) 返回主菜单"
    local c tmp
    read -r -p "请选择 [0-5]: " c
    case "${c}" in
      1)
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq '.traffic_pattern.enabled = false' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        ;;
      2)
        local rseed=$(( 1000 + RANDOM % 900000 ))
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --argjson s "${rseed}" '
          .traffic_pattern.enabled = true
          | .traffic_pattern.seed = $s
          | .traffic_pattern.unlock_all = false
          | .traffic_pattern.tcp_fragment.enable = false
          | .traffic_pattern.nonce.type = "NONCE_TYPE_RANDOM"
          | .traffic_pattern.low_entropy.mode = "LOW_ENTROPY_MODE_OFF"
        ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        log_ok "已启用保守隐式流量模式（seed=${rseed}）。"
        ;;
      3)
        local rseed=$(( 1000 + RANDOM % 900000 ))
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --argjson s "${rseed}" '
          .traffic_pattern.enabled = true
          | .traffic_pattern.seed = $s
          | .traffic_pattern.unlock_all = true
          | .traffic_pattern.tcp_fragment.enable = false
          | .traffic_pattern.nonce.type = "NONCE_TYPE_RANDOM"
          | .traffic_pattern.low_entropy.mode = "LOW_ENTROPY_MODE_OFF"
        ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        log_ok "已启用全范围隐式流量模式（seed=${rseed}）。"
        ;;
      4)
        local s_in u_in="false" tf_in="false" tf_sleep=10 tf_tgt="TCP_FRAGMENT_TARGET_FIRST_WRITE"
        local n_c n_type="NONCE_TYPE_RANDOM" le_c le_mode="LOW_ENTROPY_MODE_OFF"
        read -r -p "输入 seed 整数（0 表示自动随机，默认 $((1000 + RANDOM % 90000))）: " s_in
        s_in="${s_in:-$((1000 + RANDOM % 90000))}"
        confirm "开启 unlockAll（允许隐式生成使用全范围选项）？" "N" && u_in="true"
        if confirm "开启 TCP 分片 (tcpFragment)？" "N"; then
          tf_in="true"
          read -r -p "分片间最大随机延迟 maxSleepMs (0-100，默认 10): " tf_sleep
          tf_sleep="${tf_sleep:-10}"
          echo "  分片目标：1) FIRST_WRITE(仅首包)  2) SESSION(全部会话控制包)"
          local tgt_c
          read -r -p "选择 [1-2，默认 1]: " tgt_c
          [[ "${tgt_c:-1}" == "2" ]] && tf_tgt="TCP_FRAGMENT_TARGET_SESSION"
        fi
        echo "  Nonce 策略：1) RANDOM(默认)  2) PRINTABLE  3) PRINTABLE_SUBSET"
        read -r -p "选择 [1-3，默认 1]: " n_c
        case "${n_c:-1}" in
          2) n_type="NONCE_TYPE_PRINTABLE" ;;
          3) n_type="NONCE_TYPE_PRINTABLE_SUBSET" ;;
          *) n_type="NONCE_TYPE_RANDOM" ;;
        esac
        echo "  低熵模式：1) OFF(默认)  2) MODE_56  3) MODE_48  4) MODE_40  5) MODE_32"
        read -r -p "选择 [1-5，默认 1]: " le_c
        case "${le_c:-1}" in
          2) le_mode="LOW_ENTROPY_MODE_56" ;;
          3) le_mode="LOW_ENTROPY_MODE_48" ;;
          4) le_mode="LOW_ENTROPY_MODE_40" ;;
          5) le_mode="LOW_ENTROPY_MODE_32" ;;
          *) le_mode="LOW_ENTROPY_MODE_OFF" ;;
        esac
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq \
          --argjson s "${s_in}" \
          --argjson u "${u_in}" \
          --argjson tf "${tf_in}" \
          --argjson tfs "${tf_sleep}" \
          --arg tft "${tf_tgt}" \
          --arg nt "${n_type}" \
          --arg lem "${le_mode}" '
          .traffic_pattern = {
            enabled: true,
            seed: $s,
            unlock_all: $u,
            tcp_fragment: { enable: $tf, max_sleep_ms: $tfs, target: $tft, min_len: 0, max_len: 0 },
            nonce: { type: $nt, min_len: 0, apply_to_all_udp: false },
            low_entropy: { mode: $lem, mask_rotation: "LOW_ENTROPY_MASK_NO_ROTATION" }
          }
        ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        ;;
      5)
        echo "  1) 自动拉取官方 mieru CLI 将当前服务端 trafficPattern 转为 Base64"
        echo "  2) 手动粘贴已有的 Base64 字符串"
        echo "  3) 清空客户端 traffic-pattern"
        local tp_m b64=""
        read -r -p "选择 [1-3]: " tp_m
        case "${tp_m}" in
          1)
            local mcli
            if mcli="$(ensure_mieru_cli_for_tp)"; then
              init_tmp
              local tp_json="${TMP_DIR}/tp_only.json"
              render_server_config "${TMP_DIR}/full.json"
              jq '{profiles:[{profileName:"tmp",user:{name:"u",password:"p"},servers:[{ipAddress:"127.0.0.1",portBindings:[{port:10000,protocol:"TCP"}]}],trafficPattern:(.trafficPattern // {})}],activeProfile:"tmp",rpcPort:18964,socks5Port:11080}' "${TMP_DIR}/full.json" > "${tp_json}"
              b64="$("${mcli}" export traffic-pattern "${tp_json}" 2>/dev/null | tail -n1 | tr -d '[:space:]' || true)"
              if [[ -n "${b64}" ]]; then
                log_ok "已生成 Base64：${b64}"
              else
                log_warn "自动导出失败（请确认服务端已启用 trafficPattern 且 mieru 版本支持该子命令）。"
                continue
              fi
            else
              log_err "拉取官方 mieru CLI 失败。"
              continue
            fi
            ;;
          2)
            read -r -p "粘贴 Base64 字符串: " b64
            ;;
          3)
            b64=""
            ;;
          *) continue ;;
        esac
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg b "${b64}" '.client_defaults.traffic_pattern_b64 = $b' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        log_ok "已更新客户端 traffic-pattern Base64。"
        ;;
      0) return 0 ;;
      *) log_warn "无效输入" ;;
    esac
  done
}

menu_advanced() {
  while true; do
    echo ""
    echo -e "${BOLD}=== 高级选项 ===${NC}"
    echo "  userHintIsMandatory : $(jq -r '.server.user_hint_mandatory' "${STATE_FILE}")"
    echo "  egress SOCKS5 出站  : $(jq -r '.egress.enabled' "${STATE_FILE}")"
    echo ""
    echo "  1) 切换 userHintIsMandatory（多用户时开启可显著降低服务端 CPU）"
    echo "  2) 配置 egress 全局 SOCKS5 链式出站（如本机 WARP / 落地代理）"
    echo "  3) 关闭 egress 出站代理（恢复直连）"
    echo "  0) 返回主菜单"
    local c tmp
    read -r -p "请选择 [0-3]: " c
    case "${c}" in
      1)
        local cur next="true"
        cur="$(jq -r '.server.user_hint_mandatory' "${STATE_FILE}")"
        [[ "${cur}" == "true" ]] && next="false"
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --argjson v "${next}" '.server.user_hint_mandatory = $v' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        ;;
      2)
        local shost sport suser spass
        read -r -p "SOCKS5 代理地址（如 127.0.0.1）: " shost
        read -r -p "SOCKS5 代理端口（如 40000）: " sport
        read -r -p "SOCKS5 用户名（无认证留空）: " suser
        spass=""
        [[ -n "${suser}" ]] && read -r -p "SOCKS5 密码: " spass
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq --arg h "${shost}" --argjson p "${sport}" --arg u "${suser}" --arg pw "${spass}" '
          .egress = {
            enabled: true,
            proxies: [
              {
                name: "upstream-socks5",
                protocol: "SOCKS5_PROXY_PROTOCOL",
                host: $h,
                port: $p
              } + (if $u != "" then { socks5Authentication: { user: $u, password: $pw } } else {} end)
            ],
            rules: [
              { ipRanges: ["*"], domainNames: ["*"], action: "PROXY", proxyNames: ["upstream-socks5"] }
            ]
          }
        ' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        log_ok "已开启全局 SOCKS5 链式出站。"
        ;;
      3)
        backup_state
        tmp="$(mktemp "${TMP_DIR:-/tmp}/st.XXXXXX")"
        jq '.egress.enabled = false' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}"
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        log_ok "已关闭 egress 代理，恢复直连。"
        ;;
      0) return 0 ;;
      *) log_warn "无效输入" ;;
    esac
  done
}

menu_ops() {
  while true; do
    echo ""
    echo -e "${BOLD}=== 升级、备份、诊断与卸载 ===${NC}"
    echo "  1) 升级 mita 到最新版本"
    echo "  2) 导出配置备份包 (.tar.gz)"
    echo "  3) 从备份包恢复配置"
    echo "  4) 重新执行系统优化与诊断（NTP + BBR + 防火墙同步）"
    echo "  5) 更新 mieru-mgr 脚本自身（从 GitHub 拉取最新）"
    echo "  6) 彻底卸载 Mieru 与管理脚本"
    echo "  0) 返回主菜单"
    local c
    read -r -p "请选择 [0-6]: " c
    case "${c}" in
      1)
        upgrade_mita
        ;;
      2)
        local ts bfile
        ts="$(date +%Y%m%d_%H%M%S)"
        bfile="/root/mieru-backup-${ts}.tar.gz"
        tar -czf "${bfile}" -C /etc mieru-manager
        chmod 600 "${bfile}"
        log_ok "备份包已生成：${bfile}（含明文凭据，请妥善保管）"
        ;;
      3)
        local rfile
        read -r -p "输入备份包完整路径 (.tar.gz): " rfile
        if [[ ! -f "${rfile}" ]]; then
          log_err "文件不存在：${rfile}"
          continue
        fi
        tar -xzf "${rfile}" -C /etc
        chmod 600 "${STATE_FILE}"
        apply_server_config restart
        fw_sync_all
        log_ok "已从备份恢复并重新生效。"
        ;;
      4)
        optimize_ntp
        optimize_bbr
        fw_sync_all
        ;;
      5)
        self_update_script
        ;;
      6)
        confirm "确认彻底卸载 mita 服务、清理防火墙规则并删除配置？" "N" || continue
        service_stop
        if [[ -f "${STATE_FILE}" ]]; then
          local cnt i proto port prange
          cnt="$(jq '.port_bindings | length' "${STATE_FILE}")"
          for ((i=0; i<cnt; i++)); do
            proto="$(jq -r ".port_bindings[${i}].protocol" "${STATE_FILE}")"
            port="$(jq -r ".port_bindings[${i}].port // empty" "${STATE_FILE}")"
            prange="$(jq -r ".port_bindings[${i}].port_range // empty" "${STATE_FILE}")"
            fw_rule remove "${proto}" "${port}" "${prange}"
          done
        fi
        case "${INIT_SYSTEM}" in
          systemd)
            systemctl disable mita >/dev/null 2>&1 || true
            rm -rf /etc/systemd/system/mita.service.d /etc/systemd/system/mita.service
            systemctl daemon-reload >/dev/null 2>&1 || true
            ;;
          openrc)
            rc-update del mita default >/dev/null 2>&1 || true
            rm -f /etc/init.d/mita
            ;;
          sysvinit)
            update-rc.d -f mita remove >/dev/null 2>&1 || chkconfig --del mita >/dev/null 2>&1 || true
            rm -f /etc/init.d/mita
            ;;
          none)
            rm -f "${WRAPPER_BIN}"
            ;;
        esac
        dpkg -r mita >/dev/null 2>&1 || rpm -e mita >/dev/null 2>&1 || true
        rm -f /usr/local/bin/mita /etc/logrotate.d/mita "${INSTALL_BIN}"
        if confirm "是否一并删除 ${DATA_DIR} 和 /etc/mita 配置目录？" "Y"; then
          rm -rf "${DATA_DIR}" /etc/mita
        fi
        log_ok "Mieru 已彻底卸载。"
        exit 0
        ;;
      0) return 0 ;;
      *) log_warn "无效输入" ;;
    esac
  done
}

# ------------------------------------------------------------------------------
# 八、主交互面板
# ------------------------------------------------------------------------------
main_menu() {
  while true; do
    clear 2>/dev/null || true
    local status_txt="${RED}● STOPPED${NC}"
    service_is_running && status_txt="${GREEN}● RUNNING${NC}"

    local mita_ver="未安装"
    local mita_bin
    mita_bin="$(get_mita_bin)"
    [[ -n "${mita_bin}" ]] && mita_ver="$("${mita_bin}" version 2>/dev/null | head -n1 || echo "已安装")"

    local host ports_summary u_count
    host="$(jq -r '.server.public_host' "${STATE_FILE}")"
    ports_summary="$(jq -r '[.port_bindings[] | "\(.protocol):\(if (.port_range // "") != "" then .port_range else (.port|tostring) end)"] | join(", ")' "${STATE_FILE}")"
    u_count="$(jq '.users | length' "${STATE_FILE}")"

    echo -e "${BOLD}${BLUE}============================================================${NC}"
    echo -e "${BOLD}${BLUE}        Mieru (mita) 交互式管理面板 v${SCRIPT_VERSION}${NC}"
    echo -e "${BOLD}${BLUE}============================================================${NC}"
    echo -e "  运行状态 : ${status_txt}    版本 : ${mita_ver}"
    echo -e "  系统环境 : ${OS_ID}/${ARCH} (${LIBC_TYPE}) | Init: ${BOLD}${INIT_SYSTEM}${NC} | 防火墙: ${FW_TYPE}"
    echo -e "  公网地址 : ${host}    用户数 : ${u_count}"
    echo -e "  监听端口 : ${ports_summary}"
    echo -e "  系统优化 : 时间 [$(get_time_sync_status)] | 拥塞控制 [$(get_bbr_status)]"
    echo -e "${BLUE}------------------------------------------------------------${NC}"
    echo "  1) 服务管理（启停 / 重启 / 热重载 / 状态 / 日志）"
    echo "  2) 用户管理（增删用户 / 重置密码 / 权限与独立预设）"
    echo "  3) 端口与网络（单端口 / 端口段 / 公网地址 / 监听IP / MTU）"
    echo "  4) 导出客户端配置（Mihomo YAML / mierus:// / 官方 JSON / 二维码）"
    echo "  5) 多路复用与握手模式（multiplexing / 0-RTT handshake）"
    echo "  6) 流量模式配置（trafficPattern 服务端微调 & 客户端导出）"
    echo "  7) 高级功能（userHintIsMandatory / egress SOCKS5 链式出站）"
    echo "  8) 升级、备份、脚本自更新与卸载"
    echo "  0) 退出"
    echo ""
    local choice
    read -r -p "请输入选项 [0-8]: " choice
    case "${choice}" in
      1) menu_service ;;
      2) menu_users ;;
      3) menu_ports ;;
      4)
        echo ""
        jq -r '.users | to_entries[] | "  [\(.key+1)] \(.value.name)"' "${STATE_FILE}"
        local pick_u target_u
        read -r -p "输入要导出的用户名 [默认首个用户]: " pick_u
        if [[ -z "${pick_u}" ]]; then
          target_u="$(jq -r '.users[0].name' "${STATE_FILE}")"
        else
          target_u="${pick_u}"
        fi
        export_user_configs "${target_u}"
        pause
        ;;
      5) menu_mux_handshake; pause ;;
      6) menu_traffic_pattern ;;
      7) menu_advanced ;;
      8) menu_ops ;;
      0) exit 0 ;;
      *) log_warn "无效选项，请重新输入。"; sleep 1 ;;
    esac
  done
}

main() {
  require_root
  ensure_tty
  detect_env
  self_install

  if [[ ! -f "${STATE_FILE}" || -z "$(get_mita_bin)" ]]; then
    first_run_wizard
  fi
  main_menu
}

main "$@"
