# Oro Proxy Server

**Single-node runtime wrapper (`oro-node`), multi-node control plane (`oro-control`), and dual-mode ops CLI (`oro-ctl`) for Oro Proxy.**

**English** · [简体中文](./README.zh-CN.md)

## Components

| Binary | Runs On | Role |
| :--- | :--- | :--- |
| `oro-node` | Linux VPS | Installs, configures, and operates a single `tsubasa-tun` exit node (`systemd` or Docker), `nftables` port hopping, host firewall rules, TLS/ACME, and per-peer `tsubasa://` share links |
| `oro-control` | Management host / VPS | Multi-node control plane with embedded Web UI (`/`), REST API (`/api/v1/*`), client subscription endpoint (`/sub/<token>`), `/healthz`, and `/metrics` |
| `oro-ctl` | Operator workstation | Dual-mode CLI: drives `oro-control` over HTTP API, or manages multiple nodes directly over SSH from a declarative `nodes.yaml` inventory |

---

## Quick Start: Single Node (`oro-node`)

### Prerequisites

- Linux `amd64` or `arm64` host with `root` / `sudo`, `/dev/net/tun`, and `nftables` (`systemd` mode)
- `curl`, `tar`, `sha256sum`, `awk` (`jq` or `python3` when resolving `--version latest` or downloading from a private GitHub repository)

### Install via Release Installer (`systemd`)

The installer verifies `SHA256SUMS`, atomically installs `/usr/local/bin/oro-node` and `/usr/local/bin/tsubasa-tun`, checks UDP/TCP port availability before modifying host state, preserves pre-existing UFW/firewalld rules, and verifies that `oro-node.service` stays active.

```bash
# Public GitHub Release
curl -fsSL https://github.com/allrealai/oro-proxy/releases/latest/download/install.sh \
  | sudo bash -s -- -- --name "US-Edge" --host "<PUBLIC_IP>"

# Private GitHub Release (requires a read-only Contents PAT)
export GITHUB_TOKEN="<readonly-pat>"
curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" \
  -H "Accept: application/vnd.github.raw" \
  "https://api.github.com/repos/allrealai/oro-proxy/contents/deploy/scripts/install.sh?ref=<TAG>" \
  | sudo -E bash -s -- --version "<TAG>" -- --name "US-Edge" --host "<PUBLIC_IP>"

# Custom mirror (e.g. Cloudflare R2)
curl -fsSL "https://<MIRROR_BASE_URL>/install.sh" \
  | sudo bash -s -- --base-url "https://<MIRROR_BASE_URL>" -- --name "US-Edge" --host "<PUBLIC_IP>"
```

On hosts where port `443` is already used by a web server (such as Caddy or Nginx), pass dedicated ports (upstream `tsubasa` defaults to `15300`; `8443` is a common HTTPS fallback alternative):

```bash
oro-node install --name "US-Edge" --host "<PUBLIC_IP>" --udp-port 8443 --tcp-port 8443
```

For automatic Let's Encrypt TLS instead of a self-signed certificate with SHA-256 TLS pinning, pass `--domain` and `--acme-email`:

```bash
oro-node install --name "US-Edge" --domain edge.example.com --acme-email ops@example.com
```

### Day-2 Node Operations

All subcommands support `--json`, `--log-level (debug|info|warn|error)`, and `--log-format (auto|json|pretty)`.

```bash
oro-node status                         # Service, nftables, endpoints, cert expiry, peer counts
oro-node doctor                         # Run host, TUN, ip_forward, nftables, cert, and unit checks
oro-node link --all                     # Print tsubasa:// share URIs for all active peers
oro-node link --transport tcp           # Force TCP/TLS fallback URI (auto|udp|tcp)
oro-node peers list                     # List peers, assigned TUN IPs, and status
oro-node peers add iphone               # Add an isolated peer and print its share URI
oro-node peers rotate iphone            # Rotate password and reload service
oro-node peers revoke iphone            # Temporarily block a peer
oro-node peers restore iphone           # Re-enable a revoked peer
oro-node peers remove iphone            # Permanently delete a peer
oro-node cert info                      # Inspect TLS certificate and SHA-256 pin
oro-node cert renew                     # Renew ACME certificate if near expiry (--force to force)
oro-node upgrade --version <TAG>        # Verify checksums, swap binaries atomically, rollback on failure
oro-node uninstall                      # Remove units, nftables, sysctl, and oro-node-owned firewall rules
oro-node uninstall --purge              # Same as above, plus delete /etc/oro-node and /var/lib/oro-node
```

### Docker Deployment (`oro-node`)

```bash
cd deploy/docker
cp .env.example .env
# Edit ORO_PUBLIC_HOST / ORO_NODE_NAME / ORO_NODE_IMAGE in .env
sudo sysctl -w net.ipv4.ip_forward=1
docker compose up -d
```

See [deploy/docker/docker-compose.yml](../deploy/docker/docker-compose.yml) and [deploy/docker/.env.example](../deploy/docker/.env.example) for required capabilities (`NET_ADMIN`, `NET_BIND_SERVICE`, `/dev/net/tun`, `network_mode: host`).

---

## Ports & Host State

| Port / Path | Protocol / Scope | Purpose | Notes |
| :--- | :--- | :--- | :--- |
| `443` (default) | UDP | Primary `tsubasa` listener | Configurable via `--udp-port` |
| `443` (default) | TCP | TLS fallback listener | Configurable via `--tcp-port` (`0` disables) |
| `20000-50000` (default) | UDP | Port-hopping range (`nftables` redirect) | Configurable via `--hop-range START-END\|off` |
| `80` (ACME `http-01` only) | TCP | Temporary ACME challenge listener | Only opened when `--domain` is set and port is not already open |
| `/etc/oro-node/` | Config | `node.json`, `server.toml`, `peers.toml`, `nftables.nft`, `tls/` | Managed atomically with transaction rollback |
| `/var/lib/oro-node/` | State | Lock files and ACME account state | Removed only with `uninstall --purge` |
| `table inet oro_node` | `nftables` | Isolated port-hopping redirect and TUN NAT | Does not flush host rulesets or alter Docker chains |

Firewall rule ownership: during `oro-node install`, existing UFW and firewalld rules are inspected first. Pre-existing host rules (such as web server `80/tcp` or `443/tcp`) are never overwritten or deleted on rollback, ACME cleanup, or `oro-node uninstall`.

---

## Control Plane (`oro-control`) & Ops CLI (`oro-ctl`)

### Run `oro-control`

`oro-control` serves an embedded Web UI at `/`, a Bearer-authenticated REST API at `/api/v1/*`, and client subscription feeds at `/sub/<token>`.

```bash
# Local development sandbox (listens on 127.0.0.1:8080)
make dev/control

# Standalone binary
ORO_CONTROL_ADMIN_TOKEN="<high-entropy-secret>" \
  oro-control serve --listen 127.0.0.1:8080 --state-file /var/lib/oro-control/state.json

# Docker Compose
cd deploy/docker
cp .env.control.example .env.control
docker compose -f docker-compose.control.yml up -d
```

Key flags / environment variables:
- `--listen` / `ORO_CONTROL_LISTEN` (default `127.0.0.1:8080`)
- `--state-file` / `ORO_CONTROL_STATE_FILE` (default `/var/lib/oro-control/state.json`)
- `--admin-token` / `ORO_CONTROL_ADMIN_TOKEN` (bootstrap admin bearer token)
- `--tls-cert`, `--tls-key` (optional direct TLS; otherwise terminate TLS behind a reverse proxy)
- `--ssh-key`, `--known-hosts` (SSH credentials for transactional `peers.toml` sync to nodes)
- `--metrics-public` / `ORO_CONTROL_METRICS_PUBLIC` (expose `/metrics` without auth, default `false`)

### Operate via `oro-ctl`

**Control plane API mode:**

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

**Decentralized SSH inventory mode (no `oro-control` required):**

```bash
oro-ctl apply -f nodes.yaml                       # Sync peers.toml across nodes over SSH with rollback
oro-ctl rotate -f nodes.yaml --user alice         # Rotate a user's password across all nodes
oro-ctl status -f nodes.yaml                      # Check node service health across inventory
oro-ctl sub render -f nodes.yaml --user alice --base64
```

---

## Build, Test & License Isolation

```bash
make server/fmt-check    # Format check
make server/lint         # golangci-lint
make server/test         # Unit tests with -race
make server/build        # Build host binaries into .dev-run/bin/
make server/artifacts    # Cross-compile linux/{amd64,arm64} tarballs, install.sh, and SHA256SUMS
```

`server/go.mod` never imports `github.com/AFK-in-RL/tsubasa`. Open-source archives (`oro-node`, `oro-control`, `oro-ctl`) and `ghcr.io/<owner>/oro-control` contain no `PolyForm-Noncommercial-1.0.0` code; precompiled `tsubasa-tun` is strictly isolated in `oro-node-tsubasa-noncommercial-*.tar.gz` and `ghcr.io/<owner>/oro-node-noncommercial` alongside `LICENSE`, `NOTICE`, and `THIRD-PARTY-LICENSES.txt`.
