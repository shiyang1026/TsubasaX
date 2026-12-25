# Deployment Assets

本目录存放服务端与桌面端部署资产：

- `systemd/`：`tsubasax-node.service`（加固版 `tsubasa-tun` 守护单元）、`tsubasax-node-nft.service`（独立 `table inet tsubasax_node` 持久化规则单元）、`tsubasax-node-renew.{service,timer}`（ACME 证书自动续签单元）与 `tsubasax-control.service`（非特权多节点集中控制面单元）。
- `docker/`：
  - 单机节点：`Dockerfile`、`docker-compose.yml`（`network_mode: host` + `cap_drop: ALL` + `cap_add: [NET_ADMIN, NET_BIND_SERVICE]` + `/dev/net/tun` + `read_only: true`）与 `.env.example`。
  - 集中控制面：`Dockerfile.control`（不含 `tsubasa`，非 root 最小镜像）、`docker-compose.control.yml` 与 `.env.control.example`。
- `scripts/`：
  - `install.sh`：Linux VPS 一键安装与卸载脚本（支持公开仓库、私有仓库 `GITHUB_TOKEN` 鉴权及 `--base-url` 自定义镜像如 R2，精确解析 `server-v*` 版本、校验 `SHA256SUMS`、零现场编译）。
  - `build-server-artifacts.sh`：CI 与本地预编译打包脚本，生成 `tsubasax-node`、`tsubasax-control`、`tsubasax-ctl` 的 `linux-amd64` 与 `linux-arm64` `.tar.gz` 压缩包、`install.sh` 及统一 `SHA256SUMS`，并将纯开源二进制与非商业 `tsubasa-tun`（`PolyForm-Noncommercial-1.0.0`）分发包严格隔离。
- `desktop/`：桌面端特权服务 `tsubasax-helper` 的 macOS LaunchDaemon 与 Linux systemd 配置模板。
