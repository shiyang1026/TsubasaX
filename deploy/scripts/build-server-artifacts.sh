#!/usr/bin/env bash
set -euo pipefail

# Builds precompiled linux/amd64 and linux/arm64 server release artifacts with strict
# PolyForm-Noncommercial-1.0.0 isolation between tsubasax-node and tsubasa-tun.
# Bare tsubasa-tun binaries are never published standalone; they are exclusively
# packaged inside tsubasax-node-tsubasa-noncommercial-*.tar.gz alongside LICENSE,
# NOTICE, and THIRD-PARTY-LICENSES.txt.
#
# Usage: deploy/scripts/build-server-artifacts.sh [VERSION] [OUT_DIR]

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VERSION="${1:-dev}"
OUT_DIR="${2:-${REPO_ROOT}/server/dist}"
COMMIT="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
ARCHES=("amd64" "arm64")

case "$VERSION" in
	""|*/*|*..*|*[[:space:][:cntrl:]]*)
		echo "ERROR: invalid VERSION ${VERSION@Q} (must be non-empty without '/', '..', whitespace, or control chars)" >&2
		exit 1
		;;
esac

# Enforce PolyForm-Noncommercial-1.0.0 isolation: server/go.mod must never depend on tsubasa.
if grep -q 'github.com/AFK-in-RL/tsubasa' "${REPO_ROOT}/server/go.mod"; then
	echo "ERROR: server/go.mod must not import github.com/AFK-in-RL/tsubasa" >&2
	exit 1
fi

TSUBASA_VERSION="$(awk '$1 == "github.com/AFK-in-RL/tsubasa" { print $2; exit }' "${REPO_ROOT}/core/go.mod")"
if [ -z "$TSUBASA_VERSION" ]; then
	echo "ERROR: failed to read pinned github.com/AFK-in-RL/tsubasa version from core/go.mod" >&2
	exit 1
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
rm -f "${OUT_DIR}/SHA256SUMS" "${OUT_DIR}/install.sh"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/tsubasax-server-build.XXXXXX")"
trap 'rm -rf "${tmp_root:-}"' EXIT

ts_work="${tmp_root}/tsubasa-mod"
mkdir -p "$ts_work"
(
	cd "$ts_work"
	GOWORK=off go mod init tsubasa-server-artifact >/dev/null 2>&1
	GOWORK=off go get "github.com/AFK-in-RL/tsubasa/cmd/tsubasa-tun@${TSUBASA_VERSION}" >/dev/null
)
TSUBASA_MOD_DIR="$(cd "$ts_work" && GOWORK=off go list -m -f '{{.Dir}}' github.com/AFK-in-RL/tsubasa)"
if [ ! -f "${TSUBASA_MOD_DIR}/LICENSE" ] || [ ! -f "${TSUBASA_MOD_DIR}/NOTICE" ]; then
	echo "ERROR: upstream tsubasa module is missing LICENSE or NOTICE" >&2
	exit 1
fi

resolve_go_license() {
	local goroot candidate
	goroot="$(go env GOROOT)"
	for candidate in "${goroot}/LICENSE" "${goroot}/../LICENSE"; do
		if [ -f "$candidate" ]; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	echo "ERROR: failed to locate Go LICENSE under ${goroot}/LICENSE or ${goroot}/../LICENSE" >&2
	return 1
}

build_third_party_notice() {
	local bin_path="$1"
	local out_file="$2"
	local go_license
	go_license="$(resolve_go_license)"
	{
		echo "Third-party licenses for precompiled tsubasa-tun (${TSUBASA_VERSION}):"
		echo
		echo "==== Go standard library ($(go env GOVERSION)) ===="
		cat "$go_license"
		echo
		echo "==== Module dependencies ===="
		go version -m "$bin_path" | awk '$1 == "dep" { print $2 " " $3 }' | sort -u
	} > "$out_file"
}

assert_no_tsubasa_dep() {
	local bin_path="$1"
	local mod_info
	mod_info="$(go version -m "$bin_path")"
	if grep -Fq 'github.com/AFK-in-RL/tsubasa' <<< "$mod_info"; then
		echo "ERROR: open-source binary ${bin_path} unexpectedly links github.com/AFK-in-RL/tsubasa" >&2
		exit 1
	fi
}

checksum_targets=()
bin_root="${tmp_root}/bin"
pkg_root="${tmp_root}/pkg"
mkdir -p "$bin_root" "$pkg_root"

for arch in "${ARCHES[@]}"; do
	node_bin="${bin_root}/tsubasax-node-${VERSION}-linux-${arch}"
	control_bin="${bin_root}/tsubasax-control-${VERSION}-linux-${arch}"
	ctl_bin="${bin_root}/tsubasax-ctl-${VERSION}-linux-${arch}"
	ts_bin="${bin_root}/tsubasa-tun-${VERSION}-linux-${arch}"

	echo "Building tsubasax-node, tsubasax-control, and tsubasax-ctl (${VERSION}, linux/${arch}) ..."
	(
		cd "${REPO_ROOT}/server"
		GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
			go build -trimpath \
			-ldflags="-s -w -X main.buildVersion=${VERSION} -X main.buildCommit=${COMMIT}" \
			-o "$node_bin" ./cmd/tsubasax-node
		GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
			go build -trimpath \
			-ldflags="-s -w -X main.buildVersion=${VERSION} -X main.buildCommit=${COMMIT}" \
			-o "$control_bin" ./cmd/tsubasax-control
		GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
			go build -trimpath \
			-ldflags="-s -w -X main.buildVersion=${VERSION} -X main.buildCommit=${COMMIT}" \
			-o "$ctl_bin" ./cmd/tsubasax-ctl
	)
	assert_no_tsubasa_dep "$node_bin"
	assert_no_tsubasa_dep "$control_bin"
	assert_no_tsubasa_dep "$ctl_bin"

	echo "Building isolated noncommercial tsubasa-tun (${TSUBASA_VERSION}, linux/${arch}) ..."
	(
		cd "$ts_work"
		CGO_ENABLED=0 GOOS=linux GOARCH="$arch" GOWORK=off \
			go build -trimpath \
			-ldflags="-s -w -X github.com/AFK-in-RL/tsubasa/version.Version=${TSUBASA_VERSION}" \
			-o "$ts_bin" github.com/AFK-in-RL/tsubasa/cmd/tsubasa-tun
	)

	# 1. Standalone tsubasax-node archive (free of PolyForm-Noncommercial code).
	node_pkg_name="tsubasax-node-${VERSION}-linux-${arch}"
	node_pkg="${pkg_root}/${node_pkg_name}"
	mkdir -p "${node_pkg}/systemd"
	cp "$node_bin" "${node_pkg}/tsubasax-node"
	chmod 0755 "${node_pkg}/tsubasax-node"
	cp "${REPO_ROOT}/deploy/systemd/"tsubasax-node*.service "${REPO_ROOT}/deploy/systemd/"tsubasax-node*.timer "${node_pkg}/systemd/"
	tar -C "$pkg_root" -czf "${OUT_DIR}/${node_pkg_name}.tar.gz" "$node_pkg_name"
	checksum_targets+=("${node_pkg_name}.tar.gz")

	# 2. Isolated noncommercial bundle archive with mandatory LICENSE, NOTICE, and third-party notices.
	bundle_name="tsubasax-node-tsubasa-noncommercial-${VERSION}-linux-${arch}"
	bundle_dir="${pkg_root}/${bundle_name}"
	mkdir -p "${bundle_dir}/systemd"
	cp "$node_bin" "${bundle_dir}/tsubasax-node"
	cp "$ts_bin" "${bundle_dir}/tsubasa-tun"
	chmod 0755 "${bundle_dir}/tsubasax-node" "${bundle_dir}/tsubasa-tun"
	cp "${TSUBASA_MOD_DIR}/LICENSE" "${bundle_dir}/LICENSE"
	cp "${TSUBASA_MOD_DIR}/NOTICE" "${bundle_dir}/NOTICE"
	build_third_party_notice "$ts_bin" "${bundle_dir}/THIRD-PARTY-LICENSES.txt"
	cp "${REPO_ROOT}/deploy/systemd/"tsubasax-node*.service "${REPO_ROOT}/deploy/systemd/"tsubasax-node*.timer "${bundle_dir}/systemd/"
	tar -C "$pkg_root" -czf "${OUT_DIR}/${bundle_name}.tar.gz" "$bundle_name"
	checksum_targets+=("${bundle_name}.tar.gz")

	# 3. Standalone tsubasax-control archive (free of PolyForm-Noncommercial code).
	control_pkg_name="tsubasax-control-${VERSION}-linux-${arch}"
	control_pkg="${pkg_root}/${control_pkg_name}"
	mkdir -p "${control_pkg}/systemd"
	cp "$control_bin" "${control_pkg}/tsubasax-control"
	chmod 0755 "${control_pkg}/tsubasax-control"
	cp "${REPO_ROOT}/deploy/systemd/tsubasax-control.service" "${control_pkg}/systemd/"
	tar -C "$pkg_root" -czf "${OUT_DIR}/${control_pkg_name}.tar.gz" "$control_pkg_name"
	checksum_targets+=("${control_pkg_name}.tar.gz")

	# 4. Standalone tsubasax-ctl archive.
	ctl_pkg_name="tsubasax-ctl-${VERSION}-linux-${arch}"
	ctl_pkg="${pkg_root}/${ctl_pkg_name}"
	mkdir -p "$ctl_pkg"
	cp "$ctl_bin" "${ctl_pkg}/tsubasax-ctl"
	chmod 0755 "${ctl_pkg}/tsubasax-ctl"
	tar -C "$pkg_root" -czf "${OUT_DIR}/${ctl_pkg_name}.tar.gz" "$ctl_pkg_name"
	checksum_targets+=("${ctl_pkg_name}.tar.gz")
done

install -m 0755 "${REPO_ROOT}/deploy/scripts/install.sh" "${OUT_DIR}/install.sh"
checksum_targets+=("install.sh")

(
	cd "$OUT_DIR"
	printf '%s\n' "${checksum_targets[@]}" | LC_ALL=C sort | while IFS= read -r file; do
		sha256sum "$file"
	done > SHA256SUMS
	sha256sum -c SHA256SUMS
)

echo "Server artifacts and SHA256SUMS verified in ${OUT_DIR}."
