# Oro Proxy Server

**Oro Proxy 服务端与控制面组件：单机节点守护工具（`oro-node`）、多节点集中控制面（`oro-control`）与双模运维命令行（`oro-ctl`）。**

[English](./README.md) · **简体中文**

## 组件概览

| 二进制 | 运行位置 | 职责 |
| :--- | :--- | :--- |
| `oro-node` | Linux VPS | 单机 `tsubasa-tun` 出口节点的安装、升级与运维（`systemd` / Docker）、`nftables` 端口跳跃、宿主机防火墙规则管理、TLS/ACME 与按 peer 生成 `tsubasa://` 分享链接 |
| `oro-control` | 管理机 / VPS | 多节点集中控制面，内置嵌入式 Web 管理后台（`/`）、REST API（`/api/v1/*`）、客户端订阅端点（`/sub/<token>`）、`/healthz` 与 `/metrics` |
| `oro-ctl` | 本地运维终端 | 双模命令行：对接 `oro-control` HTTP API 管理集群，或直接基于声明式 `nodes.yaml` 通过 SSH 批量管理多台节点 |

---

## 快速开始：单机节点（`oro-node`）

### 环境要求

- Linux `amd64` 或 `arm64` 主机，具备 `root` / `sudo` 权限、`/dev/net/tun` 与 `nftables`（`systemd` 模式）
- `curl`、`tar`、`sha256sum`、`awk`（解析 `--version latest` 或下载私有 GitHub Release 时需 `jq` 或 `python3`）

### 通过发布安装脚本部署（`systemd`）

安装脚本会自动校验 `SHA256SUMS`，原子安装 `/usr/local/bin/oro-node` 与 `/usr/local/bin/tsubasa-tun`。安装前会预检 UDP/TCP 端口占用，保留宿主机已有 UFW/firewalld 规则，并在启动后校验 `oro-node.service` 稳定存活（异常自动回滚）。

```bash
# 公开 GitHub Release 安装
curl -fsSL https://github.com/allrealai/oro-proxy/releases/latest/download/install.sh \
  | sudo bash -s -- -- --name "US-Edge" --host "<PUBLIC_IP>"

# 私有 GitHub Release 安装（需 Contents: Read-only PAT）
export GITHUB_TOKEN="<readonly-pat>"
curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" \
  -H "Accept: application/vnd.github.raw" \
  "https://api.github.com/repos/allrealai/oro-proxy/contents/deploy/scripts/install.sh?ref=<TAG>" \
  | sudo -E bash -s -- --version "<TAG>" -- --name "US-Edge" --host "<PUBLIC_IP>"

# 自定义镜像源安装（例如 Cloudflare R2）
curl -fsSL "https://<MIRROR_BASE_URL>/install.sh" \
  | sudo bash -s -- --base-url "https://<MIRROR_BASE_URL>" -- --name "US-Edge" --host "<PUBLIC_IP>"
```

若宿主机 `443` 端口已被 Web 服务（如 Caddy、Nginx）占用，通过 `--udp-port` 与 `--tcp-port` 指定空闲端口（上游 `tsubasa` 默认端口为 `15300`，常用 HTTPS 备用端口为 `8443`）：

```bash
oro-node install --name "US-Edge" --host "<PUBLIC_IP>" --udp-port 8443 --tcp-port 8443
```

若具备解析到本机的域名，传入 `--domain` 与 `--acme-email` 即可自动申请并续签 Let's Encrypt 证书（替代自签证书与 SHA-256 TLS Pin）：

```bash
oro-node install --name "US-Edge" --domain edge.example.com --acme-email ops@example.com
```

### 日常节点运维

所有子命令均支持 `--json`、`--log-level (debug|info|warn|error)` 与 `--log-format (auto|json|pretty)`。

```bash
oro-node status                         # 查看 systemd 服务、nftables、端口、证书有效期与 peer 统计
oro-node doctor                         # 逐项检查配置、TUN、ip_forward、nftables、证书与服务状态
oro-node link --all                     # 导出全部活跃 peer 的 tsubasa:// 链接
oro-node link --transport tcp           # 导出强制 TCP/TLS 回落链接（auto|udp|tcp）
oro-node peers list                     # 列出所有 peer、分配的隧道 IP 与状态
oro-node peers add iphone               # 新增独立 peer 并输出其专属链接
oro-node peers rotate iphone            # 轮换密码并自动重载服务
oro-node peers revoke iphone            # 临时吊销指定 peer
oro-node peers restore iphone           # 恢复已吊销的 peer
oro-node peers remove iphone            # 永久删除指定 peer
oro-node cert info                      # 查看 TLS 证书信息与 SHA-256 指纹
oro-node cert renew                     # 到期前续签 ACME 证书（--force 强制续签）
oro-node upgrade --version <TAG>        # 校验哈希并原子替换二进制，重启异常自动回滚
oro-node uninstall                      # 卸载服务、nftables、sysctl 及仅由 oro-node 新增的防火墙规则
oro-node uninstall --purge              # 卸载并清除 /etc/oro-node 与 /var/lib/oro-node
```

### Docker 部署（`oro-node`）

```bash
cd deploy/docker
cp .env.example .env
# 按需修改 .env 中的 ORO_PUBLIC_HOST / ORO_NODE_NAME / ORO_NODE_IMAGE
sudo sysctl -w net.ipv4.ip_forward=1
docker compose up -d
```

容器所需最小权限（`NET_ADMIN`、`NET_BIND_SERVICE`、`/dev/net/tun`、`network_mode: host`）见 [deploy/docker/docker-compose.yml](../deploy/docker/docker-compose.yml) 与 [deploy/docker/.env.example](../deploy/docker/.env.example)。

---

## 端口、防火墙与宿主机状态

| 端口 / 路径 | 协议 / 范围 | 用途 | 说明 |
| :--- | :--- | :--- | :--- |
| `443`（默认） | UDP | `tsubasa` 主监听端口 | 可通过 `--udp-port` 覆盖 |
| `443`（默认） | TCP | TLS 回落监听端口 | 可通过 `--tcp-port` 覆盖（`0` 关闭） |
| `20000-50000`（默认） | UDP | 端口跳跃范围（`nftables` 重定向） | 可通过 `--hop-range START-END\|off` 覆盖 |
| `80`（仅 ACME `http-01`） | TCP | ACME 临时校验监听 | 仅在 `--domain` 模式且宿主机尚未放行时临时开启 |
| `/etc/oro-node/` | 配置目录 | `node.json`、`server.toml`、`peers.toml`、`nftables.nft`、`tls/` | 原子写入并纳入事务回滚 |
| `/var/lib/oro-node/` | 状态目录 | 文件锁与 ACME 账户状态 | 仅 `uninstall --purge` 清理 |
| `table inet oro_node` | `nftables` | 独立端口跳跃与 TUN NAT 表 | 不清空宿主机规则集，不干扰 Docker 规则链 |

防火墙规则所有权：`oro-node install` 先检测宿主机现有的 UFW / firewalld 规则，仅记录并管理自身新增的规则；宿主机原有规则（例如 Web 服务的 `80/tcp`、`443/tcp`）在回滚、ACME 临时放行清理或 `oro-node uninstall` 时均不会被覆写或误删。

---

## 集中控制面（`oro-control`）与远程运维 CLI（`oro-ctl`）

### 启动 `oro-control`

`oro-control` 单二进制内置 Web 管理后台（`/`）、Bearer 鉴权 REST API（`/api/v1/*`）与客户端订阅分发端点（`/sub/<token>`）。

```bash
# 本地开发沙箱快速体验（默认监听 127.0.0.1:8080）
make dev/control

# 独立二进制运行
ORO_CONTROL_ADMIN_TOKEN="<high-entropy-secret>" \
  oro-control serve --listen 127.0.0.1:8080 --state-file /var/lib/oro-control/state.json

# Docker Compose 部署
cd deploy/docker
cp .env.control.example .env.control
docker compose -f docker-compose.control.yml up -d
```

常用参数与环境变量：
- `--listen` / `ORO_CONTROL_LISTEN`（默认 `127.0.0.1:8080`）
- `--state-file` / `ORO_CONTROL_STATE_FILE`（默认 `/var/lib/oro-control/state.json`）
- `--admin-token` / `ORO_CONTROL_ADMIN_TOKEN`（引导管理员 Bearer Token）
- `--tls-cert`、`--tls-key`（可选直出 TLS；生产环境也可置于反向代理之后）
- `--ssh-key`、`--known-hosts`（向受管节点事务性同步 `peers.toml` 的 SSH 凭据）
- `--metrics-public` / `ORO_CONTROL_METRICS_PUBLIC`（是否免鉴权暴露 `/metrics`，默认 `false`）

### 使用 `oro-ctl`

**控制面 API 模式：**

```bash
export ORO_CONTROL_URL="https://control.example.com"
export ORO_CONTROL_TOKEN="<admin-or-api-token>"

oro-ctl nodes list
oro-ctl users list
oro-ctl tokens api-list
oro-ctl tokens sub-list
oro-ctl sync
oro-ctl health
oro-ctl sub "<sub-token>"
```

**无中心 SSH 清单模式（无需部署 `oro-control`）：**

```bash
oro-ctl apply -f nodes.yaml                       # 通过 SSH 向清单内全部节点事务性同步 peers.toml
oro-ctl rotate -f nodes.yaml --user alice         # 跨节点轮换指定用户密码
oro-ctl status -f nodes.yaml                      # 聚合巡检清单内节点状态
oro-ctl sub render -f nodes.yaml --user alice --base64
```

---

## 本地构建、测试与许可隔离

```bash
make server/fmt-check    # 格式校验
make server/lint         # golangci-lint 静态检查
make server/test         # 单元测试（-race）
make server/build        # 构建宿主机二进制至 .dev-run/bin/
make server/artifacts    # 交叉编译 linux/{amd64,arm64} 压缩包、install.sh 与 SHA256SUMS
```

`server/go.mod` 不依赖 `github.com/AFK-in-RL/tsubasa`。开源分发包（`oro-node`、`oro-control`、`oro-ctl`）与 `ghcr.io/<owner>/oro-control` 镜像均不含 `PolyForm-Noncommercial-1.0.0` 代码；预编译 `tsubasa-tun` 仅隔离打包于 `oro-node-tsubasa-noncommercial-*.tar.gz` 与 `ghcr.io/<owner>/oro-node-noncommercial` 中，并随附 `LICENSE`、`NOTICE` 与 `THIRD-PARTY-LICENSES.txt`。
