# TsubasaX Server

**TsubasaX 服务端与控制面组件：单机节点守护工具（`tsubasax-node`）、多节点集中控制面（`tsubasax-control`）与双模运维命令行（`tsubasax-ctl`）。**

[English](./README.md) · **简体中文**

## 组件概览

| 二进制 | 运行位置 | 职责 |
| :--- | :--- | :--- |
| `tsubasax-node` | Linux VPS | 单机 `tsubasa-tun` 出口节点的安装、升级与运维（`systemd` / Docker）、`nftables` 端口跳跃、宿主机防火墙规则管理、TLS/ACME 与按 peer 生成 `tsubasa://` 分享链接 |
| `tsubasax-control` | 管理机 / VPS | 多节点集中控制面，内置嵌入式 Web 管理后台（`/`）、REST API（`/api/v1/*`）、客户端订阅端点（`/sub/<token>`）、`/healthz` 与 `/metrics` |
| `tsubasax-ctl` | 本地运维终端 | 双模命令行：对接 `tsubasax-control` HTTP API 管理集群，或直接基于声明式 `nodes.yaml` 通过 SSH 批量管理多台节点 |

---

## 快速开始：单机节点（`tsubasax-node`）

### 环境要求

- Linux `amd64` 或 `arm64` 主机，具备 `root` / `sudo` 权限、`/dev/net/tun` 与 `nftables`（`systemd` 模式）
- `curl`、`tar`、`sha256sum`、`awk`（解析 `--version latest` 或下载私有 GitHub Release 时需 `jq` 或 `python3`）

### 通过发布安装脚本部署（`systemd`）

安装脚本会自动校验 `SHA256SUMS`，原子安装 `/usr/local/bin/tsubasax-node` 与 `/usr/local/bin/tsubasa-tun`。安装前会预检 UDP/TCP 端口占用，保留宿主机已有 UFW/firewalld 规则，并在启动后校验 `tsubasax-node.service` 稳定存活（异常自动回滚）。

```bash
# 公开 GitHub Release 安装
curl -fsSL https://github.com/shiyang1026/TsubasaX/releases/latest/download/install.sh \
  | sudo bash -s -- -- --name "US-Edge" --host "<PUBLIC_IP>"

# 私有 GitHub Release 安装（需 Contents: Read-only PAT）
export GITHUB_TOKEN="<readonly-pat>"
curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" \
  -H "Accept: application/vnd.github.raw" \
  "https://api.github.com/repos/shiyang1026/TsubasaX/contents/deploy/scripts/install.sh?ref=<TAG>" \
  | sudo -E bash -s -- --version "<TAG>" -- --name "US-Edge" --host "<PUBLIC_IP>"

# 自定义镜像源安装（例如 Cloudflare R2）
curl -fsSL "https://<MIRROR_BASE_URL>/install.sh" \
  | sudo bash -s -- --base-url "https://<MIRROR_BASE_URL>" -- --name "US-Edge" --host "<PUBLIC_IP>"
```

若宿主机 `443` 端口已被 Web 服务（如 Caddy、Nginx）占用，通过 `--udp-port` 与 `--tcp-port` 指定空闲端口（上游 `tsubasa` 默认端口为 `15300`，常用 HTTPS 备用端口为 `8443`）：

```bash
tsubasax-node install --name "US-Edge" --host "<PUBLIC_IP>" --udp-port 8443 --tcp-port 8443
```

若具备解析到本机的域名，传入 `--domain` 与 `--acme-email` 即可自动申请并续签 Let's Encrypt 证书（替代自签证书与 SHA-256 TLS Pin）：

```bash
tsubasax-node install --name "US-Edge" --domain edge.example.com --acme-email ops@example.com
```

### `--look`、`--look-site`、`CapElsewhere` 与 v313.33 安全加固

默认部署（`--transport udp` 搭配带密码鉴权的 AnyTLS 回落，且未设置 `--look-site`）会直接关闭未认证连接，不转发第三方流量。

- **`--look quic|tls` 免 SNI 与 `CapElsewhere` 备用端口**：对齐上游 `tsubasa-tun v1.313.33`，`--look quic` 与 `--look tls` 允许不填 `--sni` 与 `--look-site`，由客户端在 16 个内置 HTTP/3 站点中自动选站并在 SNI 被截断时自动切换。若需在 `look=quic` 下支持 SNI 封锁后的快速换端口恢复，可配置多端口范围（`--udp-port-end`）或开启 `--free-port-fallback`（渲染 `firewall = true` 交由 `tsubasa-tun` 自管隔离表 `table inet tsubasa_<port>`，从而启用 `SparePorts`/`FreePorts` 通告）。
- **CVE-2021-3773 NAT 源端口隔离与 CVE-2026-157840（ConfusedTCP）宿主机防护**：`table inet tsubasax_node` 从内核临时端口区间剔除服务端监听端口、端口跳跃区间、中继携带端口以及启用 `--free-port-fallback` 时的低位保留段，选取最大无冲突连续区间并通过 `masquerade to :<lo>-<hi>` 约束隧道出向 TCP/UDP NAT 源端口；同时安装 `chain host_icmp_guard` 丢弃外部发来、内嵌源地址伪造为 `127.0.0.6`（`LOOPBACK4_IPV6`）的 IPv4 ICMP 差错报文，在系统内核补丁到位前保护宿主机上同机运行的全部 TCP/UDP 服务。
- **控制通道收敛与 v313.90 内存加固**：`tsubasax-node` 仅使用绝对路径 Unix 域套接字 `unix:/run/tsubasax-node/control.sock`（`tsubasax-node doctor` 自动校验 107 字节路径上限与禁止 world 读写权限）；升级至 `tsubasa-tun v1.313.90` 后，未认证陌生握手内存上限由 500 MB 收敛至 13 MB，全流共享 8 MB 发送缓冲以防止小内存 VPS 并发下载 OOM。
- **`--client-to-client` 互通说明**：开启 `--client-to-client` 后隧道内客户端可经服务端互访；若被访问端为 `yamabiko` v313.33+，还需在对方配置开启 `let-in = true`。

手动配置 `--look-site` 时（无论 `faketcp`、`auto` 还是 `udp` 模式），上游 `tsubasa-tun` 会将未认证的 TCP（`sitestack`）或 QUIC/UDP（`ProbeRelay`）探测流量直接转发至 `--look-site` 且不校验 TLS SNI。若将 `--look-site` 指向 Cloudflare 或其他共享多租户 CDN 域名，公网扫描器可通过伪造 SNI 将节点当作开放反代（ProxyIP）转发至该 CDN 上的任意租户服务：

- 推荐使用自有域名的自建静态 HTTPS 站点并开启严格 SNI 拒收（例如 Nginx 默认 `server` 块配置 `ssl_reject_handshake on;`），或使用单租户独立源站。
- 避免将 `--look-site` 指向 Cloudflare 或其他共享多租户 CDN（如 Fastly、CloudFront）域名。`tsubasax-node install` 内置 Cloudflare 官方公网网段自动拦截（仅在明确接受风险时可通过 `--allow-shared-cdn-look-site` 或环境变量 `TSUBASAX_ALLOW_SHARED_CDN_LOOK_SITE=true` 放行），`tsubasax-node doctor` 通过 `look_site_cdn` 检查项持续报告共享 CDN 风险，`table inet tsubasax_node` 同时对 FakeTCP 监听端口施加按源 IP 的 TCP SYN 速率限制（存量节点执行 `tsubasax-node upgrade` 时自动刷新规则集）。

### Mesh 远端管理安全边界

启用 `-mesh`（`--mesh-dir`）时，上游 `tsubasa-tun` 会将控制接口挂载至 `relay.Mesh.Keeper`，并依据节点证书的 `manage` 权限鉴权（未授权对端一律返回 `403 Forbidden`）。

- 在 `systemd` 模式（`tsubasax-node.service`）下，`ProtectSystem=strict` 与 `ReadWritePaths=<MeshDir>` 将进程可写目录严格限定在 `<MeshDir>` 内：持有 `manage` 权限的远端管理节点可安全执行只读状态、活跃流与拓扑观测（`GET /v1/users`、`/v1/flows`、`/v1/map`、`/v1/about`、`/v1/settings`、`/v1/logs`）以及 `<MeshDir>` 内的拓扑同步（`POST /v1/map`）；针对 `/etc/tsubasax-node/server.toml`（`POST /v1/settings`、`POST /v1/out` 持久化）与 `/usr/local/bin/tsubasa-tun`（`POST /v1/update`）的远端写入操作会被只读文件系统沙箱拦截，节点配置与二进制升级仍由 `tsubasax-node` 本地受控编排。
- 通过 `tsubasax-node doctor` 可同时核验 `mesh_dir`（`0700` 权限与 `ReadWritePaths=<MeshDir>`）和 `mesh_remote_boundary`（`control.sock` 观测就绪态、`ProtectSystem=strict` 完整性，以及 `server.toml` 与 `tsubasa-tun` 未被放开写权限）。
- 在 Docker 模式（`read_only: true`）下，`/usr/local/bin/tsubasa-tun` 为只读不可远程替换，且容器重启时会按环境变量重新渲染 `server.toml`；仍应将 `manage` 证书权限严格限定在受信任的管理节点范围内。

### 日常节点运维

所有子命令均支持 `--json`、`--log-level (debug|info|warn|error)` 与 `--log-format (auto|json|pretty)`。

```bash
tsubasax-node status                         # 查看 systemd 服务、nftables、端口、证书有效期与 peer 统计
tsubasax-node doctor                         # 逐项检查配置、TUN、ip_forward、nftables、证书与服务状态
tsubasax-node link --all                     # 导出全部活跃 peer 的 tsubasa:// 链接
tsubasax-node link --transport tcp           # 导出强制 TCP/TLS 回落链接（auto|udp|tcp）
tsubasax-node link --via-server <entry:port> --via-password <relay-pass> alice
                                             # 在 Mesh 出口节点生成经入口中转的级联链接
tsubasax-node peers list                     # 列出所有 peer、分配的隧道 IP 与状态
tsubasax-node peers add iphone               # 新增独立 peer 并输出其专属链接
tsubasax-node peers add --streams-only alice # 新增纯流 peer（ips = "none"，不分配 TUN IP）
tsubasax-node peers add --to tokyo relay-a   # 在 Mesh 入口节点新增转发至出口节点 tokyo 的零信任中转 peer
tsubasax-node peers rotate iphone            # 轮换密码并自动重载服务
tsubasax-node peers revoke iphone            # 临时吊销指定 peer
tsubasax-node peers restore iphone           # 恢复已吊销的 peer
tsubasax-node peers remove iphone            # 永久删除指定 peer
tsubasax-node cert info                      # 查看 TLS 证书信息与 SHA-256 指纹
tsubasax-node cert renew                     # 到期前续签 ACME 证书（--force 强制续签）
tsubasax-node upgrade --version <TAG>        # 校验哈希并原子替换二进制，重启异常自动回滚
tsubasax-node uninstall                      # 卸载服务、nftables、sysctl 及仅由 tsubasax-node 新增的防火墙规则
tsubasax-node uninstall --purge              # 卸载并清除 /etc/tsubasax-node 与 /var/lib/tsubasax-node
```

Mesh 级联转发与纯流 peer（`tsubasa-tun v1.313.71+`）：
- `--streams-only` 在 `peers.toml` 中输出 `ips = "none"`，使仅使用 Wire v2 Streams 的 peer 不占用本地 TUN IP（与 `--ips`、`--to` 互斥）。
- `--to <mesh-node>` 要求入口节点已启用 `--mesh-dir`（与 `--ips`、`--streams-only` 互斥）。中转 peer 不会进入本地 AnyTLS 回落鉴权，入口节点亦拒绝为其生成本地直连链接；请在对应出口节点执行 `tsubasax-node link --via-server <entry-host:port> --via-password <relay-password> <exit-peer>` 签发客户端链接，并可通过 `tsubasax-node doctor` 的 `mesh_relay_peers` 检查项核验一致性。

### Docker 部署（`tsubasax-node`）

```bash
cd deploy/docker
cp .env.example .env
# 按需修改 .env 中的 TSUBASAX_PUBLIC_HOST / TSUBASAX_NODE_NAME / TSUBASAX_NODE_IMAGE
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
| `/etc/tsubasax-node/` | 配置目录 | `node.json`、`server.toml`、`peers.toml`、`nftables.nft`、`tls/` | 原子写入并纳入事务回滚 |
| `/var/lib/tsubasax-node/` | 状态目录 | 文件锁与 ACME 账户状态 | 仅 `uninstall --purge` 清理 |
| `table inet tsubasax_node` | `nftables` | 独立端口跳跃与 TUN NAT 表 | 不清空宿主机规则集，不干扰 Docker 规则链 |

防火墙规则所有权：`tsubasax-node install` 先检测宿主机现有的 UFW / firewalld 规则，仅记录并管理自身新增的规则；宿主机原有规则（例如 Web 服务的 `80/tcp`、`443/tcp`）在回滚、ACME 临时放行清理或 `tsubasax-node uninstall` 时均不会被覆写或误删。

---

## 集中控制面（`tsubasax-control`）与远程运维 CLI（`tsubasax-ctl`）

### 启动 `tsubasax-control`

`tsubasax-control` 单二进制内置 Web 管理后台（`/`）、Bearer 鉴权 REST API（`/api/v1/*`）与客户端订阅分发端点（`/sub/<token>`）。

```bash
# 本地开发沙箱快速体验（默认监听 127.0.0.1:8080）
make dev/control

# 独立二进制运行
TSUBASAX_CONTROL_ADMIN_TOKEN="<high-entropy-secret>" \
  tsubasax-control serve --listen 127.0.0.1:8080 --state-file /var/lib/tsubasax-control/state.json

# Docker Compose 部署
cd deploy/docker
cp .env.control.example .env.control
docker compose -f docker-compose.control.yml up -d
```

常用参数与环境变量：
- `--listen` / `TSUBASAX_CONTROL_LISTEN`（默认 `127.0.0.1:8080`）
- `--state-file` / `TSUBASAX_CONTROL_STATE_FILE`（默认 `/var/lib/tsubasax-control/state.json`）
- `--admin-token` / `TSUBASAX_CONTROL_ADMIN_TOKEN`（引导管理员 Bearer Token）
- `--tls-cert`、`--tls-key`（可选直出 TLS；生产环境也可置于反向代理之后）
- `--ssh-key`、`--known-hosts`（向受管节点事务性同步 `peers.toml` 的 SSH 凭据）
- `--metrics-public` / `TSUBASAX_CONTROL_METRICS_PUBLIC`（是否免鉴权暴露 `/metrics`，默认 `false`）

### 使用 `tsubasax-ctl`

**控制面 API 模式：**

```bash
export TSUBASAX_CONTROL_URL="https://control.example.com"
export TSUBASAX_CONTROL_TOKEN="<admin-or-api-token>"

tsubasax-ctl nodes list
tsubasax-ctl users list
tsubasax-ctl users add --streams-only --tags edge alice       # 新增纯流用户（ips = "none"）
tsubasax-ctl users add --to tokyo --tags entry relay-alice    # 新增经入口转发至 Mesh 出口 tokyo 的中转用户
tsubasax-ctl tokens api-list
tsubasax-ctl tokens sub-list
tsubasax-ctl sync
tsubasax-ctl health
tsubasax-ctl sub "<sub-token>"
```

**无中心 SSH 清单模式（无需部署 `tsubasax-control`）：**

```bash
tsubasax-ctl apply -f nodes.yaml                       # 通过 SSH 向清单内全部节点事务性同步 peers.toml
tsubasax-ctl rotate -f nodes.yaml --user alice         # 跨节点轮换指定用户密码
tsubasax-ctl status -f nodes.yaml                      # 聚合巡检清单内节点状态
tsubasax-ctl sub render -f nodes.yaml --user alice --base64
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

`server/go.mod` 不依赖 `github.com/AFK-in-RL/tsubasa`。开源分发包（`tsubasax-node`、`tsubasax-control`、`tsubasax-ctl`）与 `ghcr.io/<owner>/tsubasax-control` 镜像均不含 `PolyForm-Noncommercial-1.0.0` 代码；预编译 `tsubasa-tun` 仅隔离打包于 `tsubasax-node-tsubasa-noncommercial-*.tar.gz` 与 `ghcr.io/<owner>/tsubasax-node-noncommercial` 中，并随附 `LICENSE`、`NOTICE` 与 `THIRD-PARTY-LICENSES.txt`。
