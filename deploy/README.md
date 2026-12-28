# Deployment Assets

本目录存放服务端与桌面端部署资产：

- `systemd/`：`tsubasax-node.service`（加固版 `tsubasa-tun` 守护单元；启用 Mesh 时由 `tsubasax-node install` 自动注入 `ReadWritePaths=<MeshDir>` 保持 `ProtectSystem=strict` 最小权限）、`tsubasax-node-nft.service`（独立 `table inet tsubasax_node` 持久化规则单元）、`tsubasax-node-renew.{service,timer}`（ACME 证书自动续签单元）与 `tsubasax-control.service`（非特权多节点集中控制面单元）。
  - Mesh 远端管理安全边界：上游 `tsubasa-tun` 在 `-mesh` 模式下通过 `relay.Mesh.Keeper` 暴露控制面路由，并由节点证书的 `manage` 权限校验访问（无权限返回 `403 Forbidden`）。在 `tsubasax-node.service` 的 `ProtectSystem=strict` + `ReadWritePaths=<MeshDir>` 沙箱约束下，持有 `manage` 权限的远端管理节点可安全执行只读观测（`GET /v1/users`、`/v1/flows`、`/v1/map`、`/v1/about`、`/v1/settings`、`/v1/logs`）及 `<MeshDir>` 内的拓扑同步（`POST /v1/map`），但针对 `/etc/tsubasax-node/server.toml`（`POST /v1/settings`、`POST /v1/out` 持久化）与 `/usr/local/bin/tsubasa-tun`（`POST /v1/update`）的远端写入操作会被只读文件系统拦截；二进制升级与配置变更仍由 `tsubasax-node` 本地事务性编排，可通过 `tsubasax-node doctor` 的 `mesh_remote_boundary` 检查项核验该边界。
- `docker/`：
  - 单机节点：`Dockerfile`（预编译 `tsubasa-tun v1.313.33`）、`docker-compose.yml`（`network_mode: host` + `cap_drop: ALL` + `cap_add: [NET_ADMIN, NET_BIND_SERVICE]` + `/dev/net/tun` + `read_only: true`）与 `.env.example`。
    - 宿主机内核调优（Linux < 6.18 容器/非特权环境）：未持有 `CAP_NET_ADMIN` 的进程默认仅能获得 208 KiB UDP 接收缓冲，高吞吐下载易丢包；建议在宿主机执行 `sysctl -w net.core.rmem_max=8388608` 并持久化至 `/etc/sysctl.d/`（对应上游 `tsubasa` v313.33 建议）。
    - Mesh 自组网状态目录：默认随 `/var/lib/tsubasax-node` 卷持久化于 `/var/lib/tsubasax-node/mesh`（通过 `TSUBASAX_MESH_DIR` 与可选 `TSUBASAX_MESH_OUT` 启用）；目录权限须保持严格 `0700`，供 `tsubasa-tun` 持久化私钥、证书拓扑与 `control.sock`。
    - nftables 防护、CVE-2021-3773 源端口隔离与 OpenNAT 特性：容器内通过 `CAP_NET_ADMIN` 操作独立 `table inet tsubasax_node`（内置 CVE-2021-3773 宿主机/服务端源端口隔离 `lent_asked`/`lent_lends`，老内核自动降级至静态监听端口改写；默认启用 `TSUBASAX_UDP_FLOOD_GUARD`，可选 `TSUBASAX_OPEN_NAT` Full-Cone NAT）。启用 `TSUBASAX_FREE_PORT_FALLBACK=true` 时，渲染 `firewall = true` 交由 `tsubasa-tun` 自管隔离表 `table inet tsubasa_<port>` 以启用 `SparePorts`（`10000-32767`）与 `look=quic` 的 `CapElsewhere` 备用端口切换，同时在 `table inet tsubasax_node` 跳过重复限速并保护 `udp sport 10000-32767` 不被隧道客户端出向 NAT 复用。
    - 控制通道与内存上限：`tsubasax-node` 仅使用受限权限的 Unix 域套接字 `unix:/run/tsubasax-node/control.sock`（对齐上游 v313.33 `-control` 安全收口，且 `tsubasax-node.service` 在 `CapabilityBoundingSet` 保留 `CAP_CHOWN`）；上游 `tsubasa-tun v1.313.33` 将所有 `look` 伪装站点合并为单一全局 `ProbeRelay`，陌生包探测内存上限收敛至约 8 MB。
  - 集中控制面：`Dockerfile.control`（不含 `tsubasa`，非 root 最小镜像）、`docker-compose.control.yml` 与 `.env.control.example`。
- `scripts/`：
  - `install.sh`：Linux VPS 一键安装与卸载脚本（支持公开仓库、私有仓库 `GITHUB_TOKEN` 鉴权及 `--base-url` 自定义镜像如 R2，精确解析 `server-v*` 版本、校验 `SHA256SUMS`、零现场编译）。
  - `build-server-artifacts.sh`：CI 与本地预编译打包脚本，生成 `tsubasax-node`、`tsubasax-control`、`tsubasax-ctl` 的 `linux-amd64` 与 `linux-arm64` `.tar.gz` 压缩包、`install.sh` 及统一 `SHA256SUMS`，并将纯开源二进制与非商业 `tsubasa-tun`（`PolyForm-Noncommercial-1.0.0`）分发包严格隔离。
  - `build-windows-client.ps1`：Windows x64 客户端打包脚本，构建 `tsubasax-core`、`tsubasax-helper`、`tsubasax-windows-ui` 并生成便携版 ZIP、Inno Setup 自解压安装包与 `SHA256SUMS`。
  - `build-macos-dmg.py`：基于 `dmgbuild` 与 `Pillow` 的 macOS Retina DMG 打包脚本。
  - `render-windows-update-manifest.ps1`：基于已签名最终产物与 `SHA256SUMS` 渲染并校验 Windows 自动更新清单 `tsubasax-windows-update.json`（Schema v1）。
  - `render-winget-manifest.ps1`：渲染 `deploy/winget/` 多文件模板（版本号、下载 URL、SHA-256、发布日期与许可证），执行结构化 YAML 校验并在 `winget` CLI 可用时调用 `winget validate`。
  - `render-homebrew-cask.sh`：基于公证并重新计算后的 macOS DMG `SHA256SUMS` 渲染并校验 `tsubasax.rb` Homebrew Cask 清单。
- `desktop/`：桌面端特权服务 `tsubasax-helper` 的 macOS 传统 `/Library/LaunchDaemons` 参考模板（对应 `/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.{helper,core}` 与 `/var/run/tsubasax/tsubasax-helper.sock`，运行时由 macOS 客户端按签名形态动态生成并附加对端鉴权参数）与 Linux systemd 配置模板。
- `windows/`：`tsubasax.iss` Inno Setup 6 自解压引导脚本（`PrivilegesRequired=lowest`、`CreateAppDir=no`、`Uninstallable=no`，通过 `{param:DIR|}` 透传安装目录并拉起原生 GPUI 安装向导；卸载登记与 `tsubasa://` / `tsubasax://` URL Scheme 注册由 `tsubasax-windows-ui` 的 `setup_engine.rs` 负责）。
- `winget/`：遵循 `winget-pkgs` 1.28.0 Schema 的多文件清单模板（`shiyang1026.TsubasaX.yaml`、`shiyang1026.TsubasaX.installer.yaml`、`shiyang1026.TsubasaX.locale.en-US.yaml`）。安装器类型与参数与 `deploy/windows/tsubasax.iss` 保持一致（`InstallerType: inno`、`Scope: user`、`InstallModes: [interactive]`、安装路径参数 `/DIR="<INSTALLPATH>"`），由 `.github/workflows/release-windows.yml` 自动渲染并作为 Release 资产发布。
- `homebrew/`：`tsubasax.rb.tmpl` Homebrew Cask 模板，绑定 macOS Bundle ID `io.github.shiyang1026.tsubasax.macos`、传统 LaunchDaemon `io.github.shiyang1026.tsubasax.helper`、`macOS >= 14.0 (sonoma)`、`arm64` 架构，`uninstall` 清理 `/Library/LaunchDaemons` plist、`/Library/PrivilegedHelperTools` 双二进制与 `/var/run/tsubasax`，`zap` 清理系统级 `/Library/Application Support/TsubasaX` 与用户级数据路径，由 `.github/workflows/build-macos.yml` 在 DMG 公证与 `SHA256SUMS` 更新后渲染校验并随产物与 Release 发布。
