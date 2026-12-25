#!/usr/bin/env bash
set -euo pipefail

# TsubasaX Node Linux VPS installer (zero on-host compilation, SHA-256 verified).
# Downloads precompiled tsubasax-node + tsubasa-tun noncommercial bundle (PolyForm-Noncommercial-1.0.0),
# verifies SHA256SUMS, installs atomically into /usr/local/bin, and invokes `tsubasax-node install`.

REPO="${TSUBASAX_REPO:-shiyang1026/TsubasaX}"
VERSION="${TSUBASAX_VERSION:-latest}"
BASE_URL="${TSUBASAX_RELEASE_BASE_URL:-}"
WEB_URL="${TSUBASAX_GITHUB_WEB_URL:-https://github.com}"
API_URL="${TSUBASAX_GITHUB_API_URL:-https://api.github.com}"
GITHUB_TOKEN_VAL="${TSUBASAX_GITHUB_TOKEN:-${GITHUB_TOKEN:-${GH_TOKEN:-}}}"
BIN_DIR="${TSUBASAX_BIN_DIR:-/usr/local/bin}"
LICENSE_DIR="${TSUBASAX_LICENSE_DIR:-/usr/share/licenses/tsubasax-node}"
TAG_PREFIX="${TSUBASAX_SERVER_TAG_PREFIX:-server-v}"
INCLUDE_PRERELEASE=0
SKIP_INSTALL_CMD=0
UNINSTALL_MODE=0
PURGE_MODE=0
PASSTHROUGH_ARGS=()

usage() {
	cat <<'EOF'
Usage: install.sh [installer options] [-- tsubasax-node install options]

Installer options:
  --version <ver>       Release version tag (default: latest server-v* release)
  --prerelease          Allow resolving prerelease server-v* tags when --version is latest
  --base-url <url>      Custom release artifact base URL (e.g. Cloudflare R2 / mirror)
  --token <token>       GitHub token for private repository releases (prefer env GITHUB_TOKEN / GH_TOKEN)
  --binaries-only       Install verified binaries without running `tsubasax-node install`
  --uninstall           Uninstall tsubasax-node service, nftables, and sysctl
  --purge               With --uninstall, also remove /etc/tsubasax-node, /var/lib/tsubasax-node, and binaries
  -h, --help            Show this help message

Any unrecognized arguments are forwarded directly to `tsubasax-node install` (or `tsubasax-node uninstall` with --uninstall).
EOF
}

validate_repo() {
	local val="$1"
	local owner="${val%%/*}"
	local name="${val#*/}"
	if [ -z "$owner" ] || [ -z "$name" ] || [ "${owner}/${name}" != "$val" ] || [[ "$name" == */* ]]; then
		echo "invalid repository identifier: ${val}" >&2
		exit 1
	fi
	case "$val" in
		*..*|*\?*|*\#*|*[[:space:][:cntrl:]]*)
			echo "invalid repository identifier: ${val}" >&2
			exit 1
			;;
	esac
}

validate_version() {
	local val="$1"
	if [ "$val" = "latest" ]; then
		return 0
	fi
	case "$val" in
		""|*/*|*..*|*\?*|*\#*|*[[:space:][:cntrl:]]*)
			echo "invalid release version tag: ${val}" >&2
			exit 1
			;;
	esac
}

while [ $# -gt 0 ]; do
	case "$1" in
		--version)
			VERSION="${2:?--version requires a value}"
			shift 2
			;;
		--prerelease)
			INCLUDE_PRERELEASE=1
			shift
			;;
		--base-url)
			BASE_URL="${2:?--base-url requires a value}"
			shift 2
			;;
		--token)
			GITHUB_TOKEN_VAL="${2:?--token requires a value}"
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
	echo "tsubasax-node install.sh must be run as root (use sudo)." >&2
	exit 1
fi

if [ "$(uname -s)" != "Linux" ]; then
	echo "tsubasax-node install.sh supports Linux hosts only." >&2
	exit 1
fi

if [ "$UNINSTALL_MODE" -eq 1 ]; then
	if [ -x "${BIN_DIR}/tsubasax-node" ]; then
		if [ "$PURGE_MODE" -eq 1 ]; then
			"${BIN_DIR}/tsubasax-node" uninstall --purge ${PASSTHROUGH_ARGS[@]+"${PASSTHROUGH_ARGS[@]}"}
		else
			"${BIN_DIR}/tsubasax-node" uninstall ${PASSTHROUGH_ARGS[@]+"${PASSTHROUGH_ARGS[@]}"}
		fi
	fi
	if [ "$PURGE_MODE" -eq 1 ]; then
		rm -f "${BIN_DIR}/tsubasax-node" "${BIN_DIR}/tsubasa-tun"
		rm -rf "${LICENSE_DIR}"
	fi
	exit 0
fi

for cmd in curl tar sha256sum awk; do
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
	validate_repo "$REPO"
	validate_version "$VERSION"
fi

tmp_dir="$(umask 077 && mktemp -d /tmp/tsubasax-node-install.XXXXXX)"
cleanup() {
	rm -rf "${tmp_dir:-}" "${BIN_DIR}/.tsubasax-node.new" "${BIN_DIR}/.tsubasa-tun.new"
}
trap cleanup EXIT

curl_auth_cfg=""
if [ -n "$GITHUB_TOKEN_VAL" ]; then
	if [[ "$GITHUB_TOKEN_VAL" == *$'\n'* ]] || [[ "$GITHUB_TOKEN_VAL" == *$'\r'* ]]; then
		echo "invalid GitHub token: control characters are not allowed" >&2
		exit 1
	fi
	escaped_token="${GITHUB_TOKEN_VAL//\\/\\\\}"
	escaped_token="${escaped_token//\"/\\\"}"
	curl_auth_cfg="${tmp_dir}/curl-auth.cfg"
	(
		umask 077
		printf 'header = "Authorization: Bearer %s"\n' "$escaped_token" > "$curl_auth_cfg"
	)
fi

github_api_get() {
	local url="$1"
	local out_file="$2"
	local -a curl_args=(
		-fsSL
		--retry 3
		--retry-delay 2
		-H "Accept: application/vnd.github+json"
		-H "X-GitHub-Api-Version: 2022-11-28"
	)
	if [ -n "$curl_auth_cfg" ]; then
		curl_args+=(-K "$curl_auth_cfg")
	fi
	curl "${curl_args[@]}" "$url" -o "$out_file"
}

select_release_tag_from_json() {
	local json_file="$1"
	local prefix="$2"
	local allow_pre="$3"

	if command -v jq >/dev/null 2>&1; then
		jq -r --arg prefix "$prefix" --argjson allow_pre "$allow_pre" '
			[ .[] | select(.draft == false and ((.tag_name // "") | startswith($prefix)) and ($allow_pre == 1 or .prerelease == false)) ]
			| .[0].tag_name // empty
		' "$json_file"
		return 0
	fi

	if command -v python3 >/dev/null 2>&1; then
		python3 - "$json_file" "$prefix" "$allow_pre" <<'PY'
import json, sys

path, prefix, allow_pre = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
with open(path, "r", encoding="utf-8") as fh:
    releases = json.load(fh)

for rel in releases:
    if rel.get("draft"):
        continue
    tag = rel.get("tag_name") or ""
    if not tag.startswith(prefix):
        continue
    if not allow_pre and rel.get("prerelease"):
        continue
    print(tag)
    break
PY
		return 0
	fi

	echo "resolving --version latest via GitHub API requires jq or python3; install one or pass --version <tag> / --base-url <url>" >&2
	return 1
}

extract_asset_url_from_release_json() {
	local json_file="$1"
	local asset_name="$2"
	local field="$3"

	if command -v jq >/dev/null 2>&1; then
		jq -r --arg name "$asset_name" --arg field "$field" '
			(.assets // []) | map(select(.name == $name)) | .[0][$field] // empty
		' "$json_file"
		return 0
	fi

	if command -v python3 >/dev/null 2>&1; then
		python3 - "$json_file" "$asset_name" "$field" <<'PY'
import json, sys

path, name, field = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r", encoding="utf-8") as fh:
    rel = json.load(fh)

for asset in rel.get("assets") or []:
    if asset.get("name") == name:
        val = asset.get(field)
        if val:
            print(val)
        break
PY
		return 0
	fi

	echo "downloading private GitHub release assets requires jq or python3; install one or pass --base-url <url>" >&2
	return 1
}

WEB_URL="${WEB_URL%/}"
API_URL="${API_URL%/}"
release_json=""

download_private_github_asset() {
	local asset_api_url="$1"
	local out_file="$2"
	local meta http_code redirect_url

	# Keep auth strictly on the GitHub API hop so redirected object-storage URLs never receive Bearer tokens,
	# even on older curl (< 7.58.0) that may forward custom Authorization headers across hosts.
	meta="$(curl -fsS --retry 3 --retry-delay 2 \
		-K "$curl_auth_cfg" \
		-H "Accept: application/octet-stream" \
		-H "X-GitHub-Api-Version: 2022-11-28" \
		-o "$out_file" \
		-w '%{http_code}\n%{redirect_url}' \
		"$asset_api_url")"

	http_code="$(printf '%s\n' "$meta" | sed -n '1p')"
	redirect_url="$(printf '%s\n' "$meta" | sed -n '2p')"

	case "$http_code" in
		200)
			return 0
			;;
		301|302|303|307|308)
			if [ -z "$redirect_url" ]; then
				echo "empty redirect target while downloading ${asset_api_url}" >&2
				return 1
			fi
			curl -fsSL --retry 3 --retry-delay 2 "$redirect_url" -o "$out_file"
			return 0
			;;
		*)
			echo "unexpected HTTP status ${http_code} while downloading ${asset_api_url}" >&2
			return 1
			;;
	esac
}

download_asset() {
	local asset_name="$1"
	local out_file="$2"

	if [ -n "$BASE_URL" ]; then
		echo "Downloading ${asset_name} from ${BASE_URL}/${asset_name} ..."
		curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/${asset_name}" -o "$out_file"
		return 0
	fi

	if [ -n "$curl_auth_cfg" ]; then
		local asset_api_url
		asset_api_url="$(extract_asset_url_from_release_json "$release_json" "$asset_name" "url")"
		if [ -z "$asset_api_url" ]; then
			echo "failed to locate asset ${asset_name} in GitHub release ${VERSION}" >&2
			return 1
		fi
		echo "Downloading ${asset_name} from GitHub release ${VERSION} (authenticated) ..."
		download_private_github_asset "$asset_api_url" "$out_file"
		return 0
	fi

	local direct_url="${WEB_URL}/${REPO}/releases/download/${VERSION}/${asset_name}"
	echo "Downloading ${asset_name} from ${direct_url} ..."
	curl -fsSL --retry 3 --retry-delay 2 "$direct_url" -o "$out_file"
}

if [ -n "$BASE_URL" ]; then
	BASE_URL="${BASE_URL%/}"
else
	if [ "$VERSION" = "latest" ]; then
		releases_json="${tmp_dir}/releases.json"
		echo "Resolving latest ${TAG_PREFIX}* release for ${REPO} ..."
		if ! github_api_get "${API_URL}/repos/${REPO}/releases?per_page=100" "$releases_json"; then
			echo "failed to query GitHub releases for ${REPO}; if the repository is private, set GITHUB_TOKEN or pass --token" >&2
			exit 1
		fi
		resolved_tag="$(select_release_tag_from_json "$releases_json" "$TAG_PREFIX" "$INCLUDE_PRERELEASE")"
		if [ -z "$resolved_tag" ]; then
			if [ "$INCLUDE_PRERELEASE" -eq 0 ]; then
				echo "no stable ${TAG_PREFIX}* release found for ${REPO}; re-run with --prerelease or --version <tag>" >&2
			else
				echo "no ${TAG_PREFIX}* release found for ${REPO}" >&2
			fi
			exit 1
		fi
		validate_version "$resolved_tag"
		VERSION="$resolved_tag"
		echo "Resolved release tag: ${VERSION}"
	fi

	if [ -n "$curl_auth_cfg" ]; then
		release_json="${tmp_dir}/release.json"
		if ! github_api_get "${API_URL}/repos/${REPO}/releases/tags/${VERSION}" "$release_json"; then
			echo "failed to fetch GitHub release metadata for tag ${VERSION} in ${REPO}" >&2
			exit 1
		fi
	fi
fi

checksums_file="${tmp_dir}/SHA256SUMS"
download_asset "SHA256SUMS" "$checksums_file"

archive_name="$(awk -v arch="$ARCH" '
	{
		name = $2
		if (substr(name, 1, 1) == "*") {
			name = substr(name, 2)
		}
		prefix = "tsubasax-node-tsubasa-noncommercial-"
		suffix = "-linux-" arch ".tar.gz"
		if (index(name, prefix) == 1 && length(name) > length(prefix) + length(suffix) &&
			substr(name, length(name) - length(suffix) + 1) == suffix) {
			print name
			exit
		}
	}
' "$checksums_file")"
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
download_asset "$archive_name" "$archive_path"

printf '%s  %s\n' "$expected_sum" "$archive_path" | sha256sum -c -

extract_dir="${tmp_dir}/extract"
mkdir -p "$extract_dir"
tar --no-same-owner --no-same-permissions -xzf "$archive_path" -C "$extract_dir"

node_bin_src="$(find "$extract_dir" -type f -name 'tsubasax-node' -print -quit)"
ts_bin_src="$(find "$extract_dir" -type f -name 'tsubasa-tun' -print -quit)"
if [ -z "$node_bin_src" ] || [ -z "$ts_bin_src" ]; then
	echo "archive ${archive_name} is missing tsubasax-node or tsubasa-tun binary" >&2
	exit 1
fi

install -d -m 0755 "$BIN_DIR" "$LICENSE_DIR"
install -m 0755 "$node_bin_src" "${BIN_DIR}/.tsubasax-node.new"
install -m 0755 "$ts_bin_src" "${BIN_DIR}/.tsubasa-tun.new"
mv -f "${BIN_DIR}/.tsubasax-node.new" "${BIN_DIR}/tsubasax-node"
mv -f "${BIN_DIR}/.tsubasa-tun.new" "${BIN_DIR}/tsubasa-tun"

for lic in LICENSE NOTICE THIRD-PARTY-LICENSES.txt; do
	found_lic="$(find "$extract_dir" -type f -name "$lic" -print -quit)"
	if [ -n "$found_lic" ]; then
		install -m 0644 "$found_lic" "${LICENSE_DIR}/${lic}"
	fi
done

echo "Installed verified binaries to ${BIN_DIR}/tsubasax-node and ${BIN_DIR}/tsubasa-tun."

if [ "$SKIP_INSTALL_CMD" -eq 1 ]; then
	exit 0
fi

# `exec` replaces the shell process and bypasses EXIT traps; remove temp files (including curl auth config) first.
cleanup
trap - EXIT
exec "${BIN_DIR}/tsubasax-node" install ${PASSTHROUGH_ARGS[@]+"${PASSTHROUGH_ARGS[@]}"}
