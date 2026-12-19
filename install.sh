#!/usr/bin/env bash
# ==============================================================================
# install.sh — Mieru (mita) GitHub 一键引导安装脚本
# 用法：
#   curl -fsSL https://raw.githubusercontent.com/<USER>/<REPO>/main/install.sh | sudo bash
# 可选环境变量：
#   MIERU_MGR_REPO="owner/repo"   自定义仓库
#   MIERU_MGR_BRANCH="main"       自定义分支或标签
#   GH_PROXY="https://..."        GitHub 加速代理前缀
# ==============================================================================

set -euo pipefail

# 默认托管仓库（可通过环境变量 MIERU_MGR_REPO / MIERU_MGR_BRANCH 覆盖）
REPO_SLUG="${MIERU_MGR_REPO:-moonny281/mieru-mgr}"
REPO_BRANCH="${MIERU_MGR_BRANCH:-main}"
GH_PROXY="${GH_PROXY:-}"
INSTALL_BIN="/usr/local/bin/mieru-mgr"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "$@"
  else
    echo "[ERROR] 请使用 root 权限运行本脚本。" >&2
    exit 1
  fi
fi

if [[ -z "${REPO_SLUG}" ]]; then
  echo "[ERROR] REPO_SLUG 不能为空。" >&2
  exit 1
fi

# 检查下载工具
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
  echo "[INFO] 未检测到 curl/wget，尝试自动安装 curl..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq curl ca-certificates
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl ca-certificates
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q curl ca-certificates
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache -q bash curl ca-certificates
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm --needed curl ca-certificates
  fi
fi

download_file() {
  local url="$1"
  local dst="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 30 "${url}" -o "${dst}"
  else
    wget -qO "${dst}" --timeout=30 "${url}"
  fi
}

RAW_URL="https://raw.githubusercontent.com/${REPO_SLUG}/${REPO_BRANCH}/mieru-mgr.sh"
[[ -n "${GH_PROXY}" ]] && RAW_URL="${GH_PROXY%/}/${RAW_URL}"
CDN_URL="https://cdn.jsdelivr.net/gh/${REPO_SLUG}@${REPO_BRANCH}/mieru-mgr.sh"

TMP_FILE="$(mktemp /tmp/mieru-mgr.XXXXXX.sh)"
trap 'rm -f "${TMP_FILE}"' EXIT

echo "[INFO] 正在从 GitHub (${REPO_SLUG}@${REPO_BRANCH}) 下载 mieru-mgr.sh ..."
if ! download_file "${RAW_URL}" "${TMP_FILE}" 2>/dev/null; then
  echo "[WARN] GitHub Raw 拉取失败，尝试 jsDelivr CDN 回退..."
  download_file "${CDN_URL}" "${TMP_FILE}"
fi

# 校验脚本完整性与语法
if ! head -n1 "${TMP_FILE}" | grep -q "bash"; then
  echo "[ERROR] 下载的文件不是有效的 Bash 脚本（可能命中了 404 页面）。" >&2
  exit 1
fi
bash -n "${TMP_FILE}"

install -m 755 "${TMP_FILE}" "${INSTALL_BIN}"
echo "[OK] 已安装至 ${INSTALL_BIN}"

# 绑定真实终端并启动交互向导
if [[ -r /dev/tty ]]; then
  exec env MIERU_MGR_REPO="${REPO_SLUG}" MIERU_MGR_BRANCH="${REPO_BRANCH}" GH_PROXY="${GH_PROXY}" "${INSTALL_BIN}" </dev/tty
else
  echo "[INFO] 安装完成！请在交互式终端中执行：mieru-mgr"
fi
