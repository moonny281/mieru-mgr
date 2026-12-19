# Mieru (mita) 全系统交互式部署脚本

一套面向 `enfein/mieru` 服务端（`mita`）的全系统兼容交互式部署与运维脚本，针对 **systemd** 与 **非 systemd（OpenRC / SysVinit / 容器）** 环境做了双轨优化。

## 核心特性

- **全系统兼容**：支持 Debian / Ubuntu / RHEL / Rocky / Alma / CentOS / Fedora / Alpine / Arch / openSUSE 及 Docker/LXC 容器，支持 `amd64` 与 `arm64`。
- **双轨系统优化**：
  - **systemd 系统**：优先安装官方 `.deb`/`.rpm`，自动配置 `LimitNOFILE=1048576` 与崩溃自启 drop-in，启用 `systemd-timesyncd` NTP 同步与 TCP BBR，`journalctl` 日志封装。
  - **非 systemd 系统**：自动识别 OpenRC（`supervise-daemon`）、SysVinit（`start-stop-daemon`）与无 Init 容器守护包装器，自动处理 musl 兼容层、`MITA_INSECURE_UDS=1` 与 `MITA_CONFIG_JSON_FILE` 降级、容器只读 `/proc/sys` 优雅跳过及日志轮转。
- **Mieru 协议深度适配**：单端口与连续端口段（`portRange`）、TCP/UDP、多用户 `mita reload` 零断连热重载、防火墙（`ufw`/`firewalld`/`nft`/`iptables`）自动联动、`userHintIsMandatory`、`egress` SOCKS5 链式出站。
- **客户端性能与流量模式**：支持多路复用级别（`OFF`/`LOW`/`MIDDLE`/`HIGH`）、标准/0-RTT 握手模式、`trafficPattern`（预设与逐项微调，支持自动转换为客户端 Base64），一键导出 **Mihomo YAML**、**`mierus://` 分享链接**、**官方 JSON** 与 **终端二维码**。

## 仓库结构

- `install.sh`：一键引导脚本（自动拉取主脚本、语法校验并接管 `/dev/tty` 交互终端）
- `mieru-mgr.sh`：全系统兼容交互式部署与运维主脚本
- 推送到 `moonny281/mieru-mgr` 的 `main` 分支即可直接使用下方命令一键部署。

## 一键部署命令

### 标准安装（GitHub Raw）

```bash
curl -fsSL https://raw.githubusercontent.com/moonny281/mieru-mgr/main/install.sh | sudo bash
```

### 国内 / 受限网络（jsDelivr CDN 或自定义代理）

```bash
# 方式 1：通过 jsDelivr 引导
curl -fsSL https://cdn.jsdelivr.net/gh/moonny281/mieru-mgr@main/install.sh | sudo bash

# 方式 2：指定 GitHub 加速代理前缀
curl -fsSL https://ghproxy.net/https://raw.githubusercontent.com/moonny281/mieru-mgr/main/install.sh | sudo GH_PROXY=https://ghproxy.net bash
```

### 日常管理

安装完成后已自动注册全局命令，随时执行即可呼出交互面板：

```bash
sudo mieru-mgr
```

在面板 **选项 8 → 5** 中可随时从你的 GitHub 仓库一键拉取更新脚本自身。
