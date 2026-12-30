# TsubasaX Server

**Single-node runtime wrapper (`tsubasax-node`), multi-node control plane (`tsubasax-control`), and dual-mode ops CLI (`tsubasax-ctl`) for TsubasaX.**

**English** · [简体中文](./README.zh-CN.md)

## Components

| Binary | Runs On | Role |
| :--- | :--- | :--- |
| `tsubasax-node` | Linux VPS | Installs, configures, and operates a single `tsubasa-tun` exit node (`systemd` or Docker), `nftables` port hopping, host firewall rules, TLS/ACME, and per-peer `tsubasa://` share links |
| `tsubasax-control` | Management host / VPS | Multi-node control plane with embedded Web UI (`/`), REST API (`/api/v1/*`), client subscription endpoint (`/sub/<token>`), `/healthz`, and `/metrics` |
| `tsubasax-ctl` | Operator workstation | Dual-mode CLI: drives `tsubasax-control` over HTTP API, or manages multiple nodes directly over SSH from a declarative `nodes.yaml` inventory |

---

## Quick Start: Single Node (`tsubasax-node`)

### Prerequisites

- Linux `amd64` or `arm64` host with `root` / `sudo`, `/dev/net/tun`, and `nftables` (`systemd` mode)
- `curl`, `tar`, `sha256sum`, `awk` (`jq` or `python3` when resolving `--version latest` or downloading from a private GitHub repository)

### Install via Release Installer (`systemd`)

The installer verifies `SHA256SUMS`, atomically installs `/usr/local/bin/tsubasax-node` and `/usr/local/bin/tsubasa-tun`, checks UDP/TCP port availability before modifying host state, preserves pre-existing UFW/firewalld rules, and verifies that `tsubasax-node.service` stays active.

```bash
# Public GitHub Release
curl -fsSL https://github.com/shiyang1026/TsubasaX/releases/latest/download/install.sh \
  | sudo bash -s -- -- --name "US-Edge" --host "<PUBLIC_IP>"

# Private GitHub Release (requires a read-only Contents PAT)
export GITHUB_TOKEN="<readonly-pat>"
curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" \
  -H "Accept: application/vnd.github.raw" \
  "https://api.github.com/repos/shiyang1026/TsubasaX/contents/deploy/scripts/install.sh?ref=<TAG>" \
  | sudo -E bash -s -- --version "<TAG>" -- --name "US-Edge" --host "<PUBLIC_IP>"

# Custom mirror (e.g. Cloudflare R2)
curl -fsSL "https://<MIRROR_BASE_URL>/install.sh" \
  | sudo bash -s -- --base-url "https://<MIRROR_BASE_URL>" -- --name "US-Edge" --host "<PUBLIC_IP>"
```

On hosts where port `443` is already used by a web server (such as Caddy or Nginx), pass dedicated ports (upstream `tsubasa` defaults to `15300`; `8443` is a common HTTPS fallback alternative):

```bash
tsubasax-node install --name "US-Edge" --host "<PUBLIC_IP>" --udp-port 8443 --tcp-port 8443
```

For automatic Let's Encrypt TLS instead of a self-signed certificate with SHA-256 TLS pinning, pass `--domain` and `--acme-email`:

```bash
tsubasax-node install --name "US-Edge" --domain edge.example.com --acme-email ops@example.com
```

### `--look`, `--look-site`, CapElsewhere & v313.33 Security Hardening

Default deployments (`--transport udp` with authenticated AnyTLS fallback and no `--look-site`) close unauthenticated connections and do not relay third-party traffic.

- **SNI-optional `--look quic|tls` & `CapElsewhere` spare ports**: Aligned with upstream `tsubasa-tun v1.313.33`, `--sni` and `--look-site` may be omitted under `--look quic` or `--look tls` so clients automatically select among 16 built-in HTTP/3 sites and switch away from blocked SNIs. For fast port-switch failover under `look=quic`, either configure a native UDP port range (`--udp-port-end`) or enable `--free-port-fallback` (which delegates `firewall = true` to `tsubasa-tun`'s isolated `table inet tsubasa_<port>` so `SparePorts`/`FreePorts` discovery is active).
- **CVE-2021-3773 NAT source-port isolation & CVE-2026-157840 (ConfusedTCP) host protection**: `table inet tsubasax_node` computes the widest collision-free contiguous egress port interval from the kernel ephemeral range (excluding server listening ports, hop range, carry ports, and the lower port range when `--free-port-fallback` delegates the host firewall) and constrains tunnel TCP/UDP NAT masquerading to that isolated pool (`masquerade to :<lo>-<hi>`). It also installs `chain host_icmp_guard` to drop forged non-loopback IPv4 ICMP error packets quoting `127.0.0.6` (`LOOPBACK4_IPV6`), protecting all TCP/UDP services on the host while kernel updates roll out.
- **Control socket & v313.90 memory hardening**: `tsubasax-node` exclusively uses an absolute Unix domain socket (`unix:/run/tsubasax-node/control.sock`, checked by `tsubasax-node doctor` for the 107-byte path limit and non-world-accessible permissions). Bundled `tsubasa-tun v1.313.90` caps unauthenticated handshake memory to 13 MB and shares an 8 MB stream send budget across concurrent downloads to prevent OOM on memory-constrained VPS hosts.
- **`--client-to-client` interoperability**: Enabling `--client-to-client` allows tunnel peers to reach each other through the server; `yamabiko` v313.33+ peers that should accept inbound connections from other clients also require `let-in = true`.

When configuring `--look-site` (under `faketcp`, `auto`, or `udp`), upstream `tsubasa-tun` forwards unauthenticated TCP (`sitestack`) or QUIC/UDP (`ProbeRelay`) probes directly to `--look-site` without checking the TLS SNI. Pointing `--look-site` at Cloudflare or another shared multi-tenant CDN domain turns the node into an open reverse proxy (ProxyIP) usable by public scanners for arbitrary tenants on that CDN:

- Use a self-hosted static HTTPS site on your own domain with strict SNI rejection (for example Nginx `ssl_reject_handshake on;` on the default server block), or a single-tenant origin server.
- Avoid pointing `--look-site` at Cloudflare or other shared multi-tenant CDN domains (such as Fastly or CloudFront). `tsubasax-node install` automatically blocks resolved Cloudflare public edge IPs by default (override only when accepting the risk via `--allow-shared-cdn-look-site` or `TSUBASAX_ALLOW_SHARED_CDN_LOOK_SITE=true`), `tsubasax-node doctor` reports shared-CDN risk via the `look_site_cdn` check, and `table inet tsubasax_node` applies per-source-IP TCP SYN rate limiting on FakeTCP listening ports (refreshed automatically on `tsubasax-node upgrade`).

### Mesh Remote Management Security Boundary

When `-mesh` (`--mesh-dir`) is enabled, upstream `tsubasa-tun` attaches its control handler to `relay.Mesh.Keeper` and enforces peer certificate `manage` rights (`403 Forbidden` for peers without `manage`).

- Under `systemd` (`tsubasax-node.service`), `ProtectSystem=strict` combined with `ReadWritePaths=<MeshDir>` scopes writable filesystem access exclusively to `<MeshDir>`. Authorized remote `manage` peers can perform read-only status/flow/topology observation (`GET /v1/users`, `/v1/flows`, `/v1/map`, `/v1/about`, `/v1/settings`, `/v1/logs`) and Mesh map operations inside `<MeshDir>` (`POST /v1/map`), while remote attempts to write `/etc/tsubasax-node/server.toml` (`POST /v1/settings`, `POST /v1/out` persistence) or replace `/usr/local/bin/tsubasa-tun` (`POST /v1/update`) are blocked by the read-only filesystem sandbox. Host configuration and binary upgrades remain orchestrated locally by `tsubasax-node`.
- Run `tsubasax-node doctor` to verify both `mesh_dir` (`0700` permissions and `ReadWritePaths=<MeshDir>`) and `mesh_remote_boundary` (active `control.sock` readiness, `ProtectSystem=strict`, and non-exposure of `server.toml` and `tsubasa-tun`).
- In Docker mode (`read_only: true`), `/usr/local/bin/tsubasa-tun` is immutable and `server.toml` is re-rendered from environment variables on restart; restrict `manage` certificate rights strictly to trusted management nodes.

### Day-2 Node Operations

All subcommands support `--json`, `--log-level (debug|info|warn|error)`, and `--log-format (auto|json|pretty)`.

```bash
tsubasax-node status                         # Service, nftables, endpoints, cert expiry, peer counts
tsubasax-node doctor                         # Run host, TUN, ip_forward, nftables, cert, and unit checks
tsubasax-node link --all                     # Print tsubasa:// share URIs for all active peers
tsubasax-node link --transport tcp           # Force TCP/TLS fallback URI (auto|udp|tcp)
tsubasax-node link --via-server <entry:port> --via-password <relay-pass> alice
                                             # On a Mesh exit node, generate a cascading URI via entry relay
tsubasax-node peers list                     # List peers, assigned TUN IPs, and status
tsubasax-node peers add iphone               # Add an isolated peer and print its share URI
tsubasax-node peers add --streams-only alice # Add a streams-only peer (ips = "none", no TUN IP allocated)
tsubasax-node peers add --to tokyo relay-a   # On a Mesh entry node, add a zero-trust relay peer to exit "tokyo"
tsubasax-node peers rotate iphone            # Rotate password and reload service
tsubasax-node peers revoke iphone            # Temporarily block a peer
tsubasax-node peers restore iphone           # Re-enable a revoked peer
tsubasax-node peers remove iphone            # Permanently delete a peer
tsubasax-node cert info                      # Inspect TLS certificate and SHA-256 pin
tsubasax-node cert renew                     # Renew ACME certificate if near expiry (--force to force)
tsubasax-node upgrade --version <TAG>        # Verify checksums, swap binaries atomically, rollback on failure
tsubasax-node uninstall                      # Remove units, nftables, sysctl, and tsubasax-node-owned firewall rules
tsubasax-node uninstall --purge              # Same as above, plus delete /etc/tsubasax-node and /var/lib/tsubasax-node
```

Mesh cascading & streams-only peers (`tsubasa-tun v1.313.71+`):
- `--streams-only` writes `ips = "none"` in `peers.toml` so Wire v2 streams peers do not consume TUN IP addresses (mutually exclusive with `--ips` and `--to`).
- `--to <mesh-node>` requires `--mesh-dir` on the entry node (mutually exclusive with `--ips` and `--streams-only`). Relay peers are excluded from local AnyTLS fallback and local `link` generation; generate the client URI on the exit node with `tsubasax-node link --via-server <entry-host:port> --via-password <relay-password> <exit-peer>`. Run `tsubasax-node doctor` to check `mesh_relay_peers` consistency.

### Docker Deployment (`tsubasax-node`)

```bash
cd deploy/docker
cp .env.example .env
# Edit TSUBASAX_PUBLIC_HOST / TSUBASAX_NODE_NAME / TSUBASAX_NODE_IMAGE in .env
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
| `/etc/tsubasax-node/` | Config | `node.json`, `server.toml`, `peers.toml`, `nftables.nft`, `tls/` | Managed atomically with transaction rollback |
| `/var/lib/tsubasax-node/` | State | Lock files and ACME account state | Removed only with `uninstall --purge` |
| `table inet tsubasax_node` | `nftables` | Isolated port-hopping redirect and TUN NAT | Does not flush host rulesets or alter Docker chains |

Firewall rule ownership: during `tsubasax-node install`, existing UFW and firewalld rules are inspected first. Pre-existing host rules (such as web server `80/tcp` or `443/tcp`) are never overwritten or deleted on rollback, ACME cleanup, or `tsubasax-node uninstall`.

---

## Control Plane (`tsubasax-control`) & Ops CLI (`tsubasax-ctl`)

### Run `tsubasax-control`

`tsubasax-control` serves an embedded Web UI at `/`, a Bearer-authenticated REST API at `/api/v1/*`, and client subscription feeds at `/sub/<token>`.

```bash
# Local development sandbox (listens on 127.0.0.1:8080)
make dev/control

# Standalone binary
TSUBASAX_CONTROL_ADMIN_TOKEN="<high-entropy-secret>" \
  tsubasax-control serve --listen 127.0.0.1:8080 --state-file /var/lib/tsubasax-control/state.json

# Docker Compose
cd deploy/docker
cp .env.control.example .env.control
docker compose -f docker-compose.control.yml up -d
```

Key flags / environment variables:
- `--listen` / `TSUBASAX_CONTROL_LISTEN` (default `127.0.0.1:8080`)
- `--state-file` / `TSUBASAX_CONTROL_STATE_FILE` (default `/var/lib/tsubasax-control/state.json`)
- `--admin-token` / `TSUBASAX_CONTROL_ADMIN_TOKEN` (bootstrap admin bearer token)
- `--tls-cert`, `--tls-key` (optional direct TLS; otherwise terminate TLS behind a reverse proxy)
- `--ssh-key`, `--known-hosts` (SSH credentials for transactional `peers.toml` sync to nodes)
- `--metrics-public` / `TSUBASAX_CONTROL_METRICS_PUBLIC` (expose `/metrics` without auth, default `false`)

### Operate via `tsubasax-ctl`

**Control plane API mode:**

```bash
export TSUBASAX_CONTROL_URL="https://control.example.com"
export TSUBASAX_CONTROL_TOKEN="<admin-or-api-token>"

tsubasax-ctl nodes list
tsubasax-ctl users list
tsubasax-ctl users add --streams-only --tags edge alice       # Add a streams-only user (ips = "none")
tsubasax-ctl users add --to tokyo --tags entry relay-alice    # Add a Mesh relay user forwarding to exit "tokyo"
tsubasax-ctl tokens api-list
tsubasax-ctl tokens sub-list
tsubasax-ctl sync
tsubasax-ctl health
tsubasax-ctl sub "<sub-token>"
```

**Decentralized SSH inventory mode (no `tsubasax-control` required):**

```bash
tsubasax-ctl apply -f nodes.yaml                       # Sync peers.toml across nodes over SSH with rollback
tsubasax-ctl rotate -f nodes.yaml --user alice         # Rotate a user's password across all nodes
tsubasax-ctl status -f nodes.yaml                      # Check node service health across inventory
tsubasax-ctl sub render -f nodes.yaml --user alice --base64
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

`server/go.mod` never imports `github.com/AFK-in-RL/tsubasa`. Open-source archives (`tsubasax-node`, `tsubasax-control`, `tsubasax-ctl`) and `ghcr.io/<owner>/tsubasax-control` contain no `PolyForm-Noncommercial-1.0.0` code; precompiled `tsubasa-tun` is strictly isolated in `tsubasax-node-tsubasa-noncommercial-*.tar.gz` and `ghcr.io/<owner>/tsubasax-node-noncommercial` alongside `LICENSE`, `NOTICE`, and `THIRD-PARTY-LICENSES.txt`.
