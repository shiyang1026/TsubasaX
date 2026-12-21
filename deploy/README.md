# Deployment Assets

本目录存放服务端与桌面端部署资产：

- `systemd/`：`oro-node.service`（加固版 `tsubasa-tun` 守护单元）、`oro-node-nft.service`（独立 `table inet oro_node` 持久化规则单元）与 `oro-node-renew.{service,timer}`（ACME 证书自动续签单元）。
- `docker/`：服务端多阶段 `Dockerfile`、`docker-compose.yml`（`network_mode: host` + `cap_drop: ALL` + `cap_add: [NET_ADMIN, NET_BIND_SERVICE]` + `/dev/net/tun` + `read_only: true`）与 `.env.example`。
- `scripts/`：
  - `install.sh`：Linux VPS 一键安装与卸载脚本（下载预编译二进制、校验 `SHA256SUMS`、零现场编译）。
  - `build-server-artifacts.sh`：CI 与本地预编译打包脚本，生成 `linux-amd64` 与 `linux-arm64` 产物及 `SHA256SUMS`，并将纯 `oro-node` 二进制与非商业 `tsubasa-tun`（`PolyForm-Noncommercial-1.0.0`）分发包严格隔离。
- `desktop/`：桌面端特权服务 `oro-helper` 的 macOS LaunchDaemon 与 Linux systemd 配置模板。
