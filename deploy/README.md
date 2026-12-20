# Deployment Assets

本目录存放服务端部署资产（在 M1 阶段按 [#8](https://github.com/allrealai/oro-proxy/issues/8) 与 [#9](https://github.com/allrealai/oro-proxy/issues/9) 落地）：

- `systemd/`：`tsubasa-tun`、`oro-node` 与 `oro-control` 系统服务模板
- `docker/`：服务端与控制服务容器编排（`Dockerfile`、`docker-compose.yml`）
- `scripts/`：Linux VPS 一键安装、升级与验收脚本
