#!/usr/bin/env bash
set -euo pipefail

# Oro Node Linux VPS installer (zero on-host compilation, SHA-256 verified).
# Downloads precompiled oro-node + tsubasa-tun noncommercial bundle (PolyForm-Noncommercial-1.0.0),
# verifies SHA256SUMS, installs atomically into /usr/local/bin, and invokes `oro-node install`.

REPO="${ORO_REPO:-allrealai/oro-proxy}"
VERSION="${ORO_VERSION:-latest}"
BASE_URL="${ORO_RELEASE_BASE_URL:-}"
BIN_DIR="${ORO_BIN_DIR:-/usr/local/bin}"
LICENSE_DIR="${ORO_LICENSE_DIR:-/usr/share/licenses/oro-node}"
SKIP_INSTALL_CMD=0
UNINSTALL_MODE=0
PURGE_MODE=0
PASSTHROUGH_ARGS=()

usage() {
	cat <<'EOF'
Usage: install.sh [installer options] [-- oro-node install options]

Installer options:
  --version <ver>       Release version tag (default: latest)
  --base-url <url>      Custom release artifact base URL
  --binaries-only       Install verified binaries without running `oro-node install`
  --uninstall           Uninstall oro-node service, nftables, and sysctl
  --purge               With --uninstall, also remove /etc/oro-node, /var/lib/oro-node, and binaries
  -h, --help            Show this help message

Any unrecognized arguments are forwarded directly to `oro-node install` (or `oro-node uninstall` with --uninstall).
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--version)
			VERSION="${2:?--version requires a value}"
			shift 2
			;;
		--base-url)
			BASE_URL="${2:?--base-url requires a value}"
			shift 2
			;;
		--binaries-only)
			SKIP_INSTALL_CMD=1
			shift
			;;
		--uninstall)
			UNINSTALL_MODE=1
			shift
			;;
		--purge)
			PURGE_MODE=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		--)
			shift
			PASSTHROUGH_ARGS+=("$@")
			break
			;;
		*)
			PASSTHROUGH_ARGS+=("$1")
			shift
			;;
	esac
done

if [ "$(id -u)" -ne 0 ]; then
	echo "oro-node install.sh must be run as root (use sudo)." >&2
	exit 1
fi

if [ "$(uname -s)" != "Linux" ]; then
	echo "oro-node install.sh supports Linux hosts only." >&2
	exit 1
fi

if [ "$UNINSTALL_MODE" -eq 1 ]; then
	if [ -x "${BIN_DIR}/oro-node" ]; then
		if [ "$PURGE_MODE" -eq 1 ]; then
			"${BIN_DIR}/oro-node" uninstall --purge "${PASSTHROUGH_ARGS[@]}"
		else
			"${BIN_DIR}/oro-node" uninstall "${PASSTHROUGH_ARGS[@]}"
		fi
	fi
	if [ "$PURGE_MODE" -eq 1 ]; then
		rm -f "${BIN_DIR}/oro-node" "${BIN_DIR}/tsubasa-tun"
		rm -rf "${LICENSE_DIR}"
	fi
	exit 0
fi

for cmd in curl tar sha256sum; do
	if ! command -v "$cmd" >/dev/null 2>&1; then
		echo "missing required tool: $cmd" >&2
		exit 1
	fi
done

raw_arch="$(uname -m)"
case "$raw_arch" in
	x86_64|amd64)
		ARCH="amd64"
		;;
	aarch64|arm64)
		ARCH="arm64"
		;;
	*)
		echo "unsupported Linux architecture: ${raw_arch} (supported: amd64, arm64)" >&2
		exit 1
		;;
esac

if [ -z "$BASE_URL" ]; then
	if [ "$VERSION" = "latest" ]; then
		BASE_URL="https://github.com/${REPO}/releases/latest/download"
	else
		BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
	fi
fi
BASE_URL="${BASE_URL%/}"

tmp_dir="$(mktemp -d /tmp/oro-node-install.XXXXXX)"
cleanup() {
	rm -rf "${tmp_dir:-}" "${BIN_DIR}/.oro-node.new" "${BIN_DIR}/.tsubasa-tun.new"
}
trap cleanup EXIT

checksums_file="${tmp_dir}/SHA256SUMS"
echo "Downloading SHA256SUMS from ${BASE_URL}/SHA256SUMS ..."
curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/SHA256SUMS" -o "$checksums_file"

archive_name="$(awk -v arch="$ARCH" '$2 ~ ("^\\*?oro-node-tsubasa-noncommercial-[A-Za-z0-9._-]+-linux-" arch "\\.tar\\.gz$") { sub(/^\*/, "", $2); print $2; exit }' "$checksums_file")"
if [ -z "$archive_name" ]; then
	echo "failed to locate linux-${ARCH} noncommercial archive entry in SHA256SUMS" >&2
	exit 1
fi
case "$archive_name" in
	*/*|*..*)
		echo "unsafe archive name in SHA256SUMS: ${archive_name}" >&2
		exit 1
		;;
esac

expected_sum="$(awk -v target="$archive_name" '{ name=$2; sub(/^\*/, "", name); if (name == target) { print $1; exit } }' "$checksums_file")"
if [ -z "$expected_sum" ]; then
	echo "failed to extract SHA-256 checksum for ${archive_name}" >&2
	exit 1
fi

archive_path="${tmp_dir}/${archive_name}"
echo "Downloading ${archive_name} ..."
curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/${archive_name}" -o "$archive_path"

printf '%s  %s\n' "$expected_sum" "$archive_path" | sha256sum -c -

extract_dir="${tmp_dir}/extract"
mkdir -p "$extract_dir"
tar --no-same-owner --no-same-permissions -xzf "$archive_path" -C "$extract_dir"

oro_bin_src="$(find "$extract_dir" -type f -name 'oro-node' | head -n 1)"
ts_bin_src="$(find "$extract_dir" -type f -name 'tsubasa-tun' | head -n 1)"
if [ -z "$oro_bin_src" ] || [ -z "$ts_bin_src" ]; then
	echo "archive ${archive_name} is missing oro-node or tsubasa-tun binary" >&2
	exit 1
fi

install -d -m 0755 "$BIN_DIR" "$LICENSE_DIR"
install -m 0755 "$oro_bin_src" "${BIN_DIR}/.oro-node.new"
install -m 0755 "$ts_bin_src" "${BIN_DIR}/.tsubasa-tun.new"
mv -f "${BIN_DIR}/.oro-node.new" "${BIN_DIR}/oro-node"
mv -f "${BIN_DIR}/.tsubasa-tun.new" "${BIN_DIR}/tsubasa-tun"

for lic in LICENSE NOTICE THIRD-PARTY-LICENSES.txt; do
	found_lic="$(find "$extract_dir" -type f -name "$lic" | head -n 1 || true)"
	if [ -n "$found_lic" ]; then
		install -m 0644 "$found_lic" "${LICENSE_DIR}/${lic}"
	fi
done

echo "Installed verified binaries to ${BIN_DIR}/oro-node and ${BIN_DIR}/tsubasa-tun."

if [ "$SKIP_INSTALL_CMD" -eq 1 ]; then
	exit 0
fi

exec "${BIN_DIR}/oro-node" install "${PASSTHROUGH_ARGS[@]}"
