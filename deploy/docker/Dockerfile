# syntax=docker/dockerfile:1.7

ARG GO_VERSION=1.27.5
ARG TSUBASA_VERSION=v1.313.6-0.20261227161859-3d48354744da
ARG BUILD_VERSION=dev
ARG BUILD_COMMIT=unknown

FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-bookworm AS node-builder
ARG TARGETOS=linux
ARG TARGETARCH
ARG BUILD_VERSION
ARG BUILD_COMMIT

WORKDIR /src
COPY pkg/logging ./pkg/logging
COPY third_party/sing-anytls ./third_party/sing-anytls
COPY server ./server

WORKDIR /src/server
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -trimpath \
      -ldflags="-s -w -X main.buildVersion=${BUILD_VERSION} -X main.buildCommit=${BUILD_COMMIT}" \
      -o /out/tsubasax-node ./cmd/tsubasax-node

# Isolated build stage for AFK-in-RL/tsubasa (PolyForm-Noncommercial-1.0.0).
# Kept strictly separate from server/go.mod and bundled with required upstream notices.
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-bookworm AS tsubasa-builder
ARG TARGETOS=linux
ARG TARGETARCH
ARG TSUBASA_VERSION

WORKDIR /tmp/tsubasa-build
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    go mod init tsubasa-server-build && \
    go get "github.com/AFK-in-RL/tsubasa/cmd/tsubasa-tun@${TSUBASA_VERSION}" && \
    CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
    go build -trimpath \
      -ldflags="-s -w -X github.com/AFK-in-RL/tsubasa/version.Version=${TSUBASA_VERSION}" \
      -o /out/tsubasa-tun github.com/AFK-in-RL/tsubasa/cmd/tsubasa-tun && \
    MOD_DIR="$(go list -m -f '{{.Dir}}' github.com/AFK-in-RL/tsubasa)" && \
    mkdir -p /out/licenses && \
    cp "${MOD_DIR}/LICENSE" /out/licenses/LICENSE && \
    cp "${MOD_DIR}/NOTICE" /out/licenses/NOTICE && \
    { \
      echo "Third-party licenses for precompiled tsubasa-tun (${TSUBASA_VERSION}):"; \
      echo; \
      echo "==== Go standard library ($(go env GOVERSION)) ===="; \
      cat "$(go env GOROOT)/LICENSE"; \
      echo; \
      echo "==== Module dependencies ===="; \
      go version -m /out/tsubasa-tun | awk '$1 == "dep" { print $2 " " $3 }' | sort -u; \
    } > /out/licenses/THIRD-PARTY-LICENSES.txt

FROM debian:bookworm-slim AS runtime

LABEL org.opencontainers.image.title="tsubasax-node-noncommercial" \
      org.opencontainers.image.description="TsubasaX single-node server runtime bundling precompiled tsubasa-tun (PolyForm-Noncommercial-1.0.0)" \
      org.opencontainers.image.source="https://github.com/shiyang1026/TsubasaX" \
      org.opencontainers.image.licenses="PolyForm-Noncommercial-1.0.0"

RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates iproute2 nftables && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p /etc/tsubasax-node /var/lib/tsubasax-node /usr/share/licenses/tsubasa

COPY --from=node-builder /out/tsubasax-node /usr/local/bin/tsubasax-node
COPY --from=tsubasa-builder /out/tsubasa-tun /usr/local/bin/tsubasa-tun
COPY --from=tsubasa-builder /out/licenses/ /usr/share/licenses/tsubasa/

VOLUME ["/etc/tsubasax-node", "/var/lib/tsubasax-node"]

ENTRYPOINT ["/usr/local/bin/tsubasax-node"]
CMD ["serve", "--config-dir", "/etc/tsubasax-node", "--state-dir", "/var/lib/tsubasax-node", "--log-format", "json"]
