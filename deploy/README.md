# Deployment Assets

本目录存放服务端与桌面端部署资产：

- `systemd/`：`tsubasax-node.service`（加固版 `tsubasa-tun` 守护单元）、`tsubasax-node-nft.service`（独立 `table inet tsubasax_node` 持久化规则单元）、`tsubasax-node-renew.{service,timer}`（ACME 证书自动续签单元）与 `tsubasax-control.service`（非特权多节点集中控制面单元）。
- `docker/`：
  - 单机节点：`Dockerfile`、`docker-compose.yml`（`network_mode: host` + `cap_drop: ALL` + `cap_add: [NET_ADMIN, NET_BIND_SERVICE]` + `/dev/net/tun` + `read_only: true`）与 `.env.example`。
  - 集中控制面：`Dockerfile.control`（不含 `tsubasa`，非 root 最小镜像）、`docker-compose.control.yml` 与 `.env.control.example`。
- `scripts/`：
  - `install.sh`：Linux VPS 一键安装与卸载脚本（支持公开仓库、私有仓库 `GITHUB_TOKEN` 鉴权及 `--base-url` 自定义镜像如 R2，精确解析 `server-v*` 版本、校验 `SHA256SUMS`、零现场编译）。
  - `build-server-artifacts.sh`：CI 与本地预编译打包脚本，生成 `tsubasax-node`、`tsubasax-control`、`tsubasax-ctl` 的 `linux-amd64` 与 `linux-arm64` `.tar.gz` 压缩包、`install.sh` 及统一 `SHA256SUMS`，并将纯开源二进制与非商业 `tsubasa-tun`（`PolyForm-Noncommercial-1.0.0`）分发包严格隔离。
  - `build-windows-client.ps1`：Windows x64 客户端打包脚本，构建 `tsubasax-core`、`tsubasax-helper`、`tsubasax-windows-ui` 并生成便携版 ZIP、Inno Setup 自解压安装包与 `SHA256SUMS`。
  - `build-macos-dmg.py`：基于 `dmgbuild` 与 `Pillow` 的 macOS Retina DMG 打包脚本。
  - `render-windows-update-manifest.ps1`：基于已签名最终产物与 `SHA256SUMS` 渲染并校验 Windows 自动更新清单 `tsubasax-windows-update.json`（Schema v1）。
  - `render-winget-manifest.ps1`：渲染 `deploy/winget/` 多文件模板（版本号、下载 URL、SHA-256、发布日期与许可证），执行结构化 YAML 校验并在 `winget` CLI 可用时调用 `winget validate`。
  - `render-homebrew-cask.sh`：基于公证并重新计算后的 macOS DMG `SHA256SUMS` 渲染并校验 `tsubasax.rb` Homebrew Cask 清单。
- `desktop/`：桌面端特权服务 `tsubasax-helper` 的 macOS LaunchDaemon 与 Linux systemd 配置模板。
- `windows/`：`tsubasax.iss` Inno Setup 6 自解压引导脚本（`PrivilegesRequired=lowest`、`CreateAppDir=no`、`Uninstallable=no`，通过 `{param:DIR|}` 透传安装目录并拉起原生 GPUI 安装向导；卸载登记与 `tsubasa://` / `tsubasax://` URL Scheme 注册由 `tsubasax-windows-ui` 的 `setup_engine.rs` 负责）。
- `winget/`：遵循 `winget-pkgs` 1.28.0 Schema 的多文件清单模板（`shiyang1026.TsubasaX.yaml`、`shiyang1026.TsubasaX.installer.yaml`、`shiyang1026.TsubasaX.locale.en-US.yaml`）。安装器类型与参数与 `deploy/windows/tsubasax.iss` 保持一致（`InstallerType: inno`、`Scope: user`、`InstallModes: [interactive]`、安装路径参数 `/DIR="<INSTALLPATH>"`），由 `.github/workflows/release-windows.yml` 自动渲染并作为 Release 资产发布。
- `homebrew/`：`tsubasax.rb.tmpl` Homebrew Cask 模板，绑定 macOS Bundle ID `io.github.shiyang1026.tsubasax.macos`、LaunchDaemon `io.github.shiyang1026.tsubasax.helper`、`macOS >= 14.0 (sonoma)`、`arm64` 架构以及系统级与用户级 `zap` 清理路径，由 `.github/workflows/build-macos.yml` 在 DMG 公证与 `SHA256SUMS` 更新后渲染校验并随产物与 Release 发布。
