#!/usr/bin/env bash
set -euo pipefail

# Builds precompiled linux/amd64 and linux/arm64 server artifacts with strict
# PolyForm-Noncommercial-1.0.0 isolation between oro-node and tsubasa-tun.
# Bare tsubasa-tun binaries are never published standalone; they are exclusively
# packaged inside oro-node-tsubasa-noncommercial-*.tar.gz alongside LICENSE,
# NOTICE, and THIRD-PARTY-LICENSES.txt.
#
# Usage: deploy/scripts/build-server-artifacts.sh [VERSION] [OUT_DIR]

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VERSION="${1:-dev}"
OUT_DIR="${2:-${REPO_ROOT}/server/dist}"
COMMIT="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
ARCHES=("amd64" "arm64")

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
rm -f "${OUT_DIR}/SHA256SUMS"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/oro-server-build.XXXXXX")"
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

build_third_party_notice() {
	local bin_path="$1"
	local out_file="$2"
	{
		echo "Third-party licenses for precompiled tsubasa-tun (${TSUBASA_VERSION}):"
		echo
		echo "==== Go standard library ($(go env GOVERSION)) ===="
		cat "$(go env GOROOT)/LICENSE"
		echo
		echo "==== Module dependencies ===="
		go version -m "$bin_path" | awk '$1 == "dep" { print $2 " " $3 }' | sort -u
	} > "$out_file"
}

for arch in "${ARCHES[@]}"; do
	oro_bin="${OUT_DIR}/oro-node-${VERSION}-linux-${arch}"
	control_bin="${OUT_DIR}/oro-control-${VERSION}-linux-${arch}"
	ctl_bin="${OUT_DIR}/oro-ctl-${VERSION}-linux-${arch}"
	ts_bin="${tmp_root}/tsubasa-tun-${VERSION}-linux-${arch}"

	echo "Building oro-node, oro-control, and oro-ctl (${VERSION}, linux/${arch}) ..."
	(
		cd "${REPO_ROOT}/server"
		CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
			go build -trimpath \
			-ldflags="-s -w -X main.buildVersion=${VERSION} -X main.buildCommit=${COMMIT}" \
			-o "$oro_bin" ./cmd/oro-node
		CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
			go build -trimpath \
			-ldflags="-s -w -X main.buildVersion=${VERSION} -X main.buildCommit=${COMMIT}" \
			-o "$control_bin" ./cmd/oro-control
		CGO_ENABLED=0 GOOS=linux GOARCH="$arch" \
			go build -trimpath \
			-ldflags="-s -w -X main.buildVersion=${VERSION} -X main.buildCommit=${COMMIT}" \
			-o "$ctl_bin" ./cmd/oro-ctl
	)

	echo "Building isolated noncommercial tsubasa-tun (${TSUBASA_VERSION}, linux/${arch}) ..."
	(
		cd "$ts_work"
		CGO_ENABLED=0 GOOS=linux GOARCH="$arch" GOWORK=off \
			go build -trimpath \
			-ldflags="-s -w -X github.com/AFK-in-RL/tsubasa/version.Version=${TSUBASA_VERSION}" \
			-o "$ts_bin" github.com/AFK-in-RL/tsubasa/cmd/tsubasa-tun
	)

	# 1. Standalone oro-node archive (free of PolyForm-Noncommercial code).
	oro_pkg="${tmp_root}/oro-node-${VERSION}-linux-${arch}"
	mkdir -p "$oro_pkg"
	cp "$oro_bin" "${oro_pkg}/oro-node"
	chmod 0755 "${oro_pkg}/oro-node"
	tar -C "$tmp_root" -czf "${OUT_DIR}/oro-node-${VERSION}-linux-${arch}.tar.gz" "oro-node-${VERSION}-linux-${arch}"

	# 2. Isolated noncommercial bundle archive with mandatory LICENSE, NOTICE, and third-party notices.
	bundle_name="oro-node-tsubasa-noncommercial-${VERSION}-linux-${arch}"
	bundle_dir="${tmp_root}/${bundle_name}"
	mkdir -p "${bundle_dir}/systemd"
	cp "$oro_bin" "${bundle_dir}/oro-node"
	cp "$ts_bin" "${bundle_dir}/tsubasa-tun"
	chmod 0755 "${bundle_dir}/oro-node" "${bundle_dir}/tsubasa-tun"
	cp "${TSUBASA_MOD_DIR}/LICENSE" "${bundle_dir}/LICENSE"
	cp "${TSUBASA_MOD_DIR}/NOTICE" "${bundle_dir}/NOTICE"
	build_third_party_notice "$ts_bin" "${bundle_dir}/THIRD-PARTY-LICENSES.txt"
	cp "${REPO_ROOT}/deploy/systemd/"oro-node*.service "${REPO_ROOT}/deploy/systemd/"oro-node*.timer "${bundle_dir}/systemd/"
	tar -C "$tmp_root" -czf "${OUT_DIR}/${bundle_name}.tar.gz" "$bundle_name"
done

(
	cd "$OUT_DIR"
	sha256sum \
		"oro-node-${VERSION}-linux-"* \
		"oro-control-${VERSION}-linux-"* \
		"oro-ctl-${VERSION}-linux-"* \
		"oro-node-tsubasa-noncommercial-${VERSION}-linux-"*.tar.gz \
		> SHA256SUMS
	sha256sum -c SHA256SUMS
)

echo "Server artifacts and SHA256SUMS verified in ${OUT_DIR}."
