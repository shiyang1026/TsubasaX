# ==============================================================================
# Oro Proxy — Orthogonal Monorepo Makefile
#
# Axes:
#   1. Scope      : core | desktop | server | pkg | dev
#   2. Lifecycle  : fmt | fmt-check | lint | test | build | check | clean
#   3. Parameters : PROFILE=debug|release, DEV_DIR=.dev-run, LOG_LEVEL=info,
#                   CONTROL_ADDR=127.0.0.1:8080, CONTROL_TOKEN=dev-admin-token
# ==============================================================================

.DEFAULT_GOAL := help
.DELETE_ON_ERROR:

# ------------------------------------------------------------------------------
# Host Platform & Toolchain Detection
# ------------------------------------------------------------------------------
ifeq ($(OS),Windows_NT)
  HOST_OS := windows
  EXE := .exe
  GO_ARCH_RAW := $(PROCESSOR_ARCHITECTURE)
  ifeq ($(GO_ARCH_RAW),ARM64)
    HOST_ARCH := arm64
  else
    HOST_ARCH := amd64
  endif
else
  UNAME_S := $(shell uname -s)
  UNAME_M := $(shell uname -m)
  ifeq ($(UNAME_S),Darwin)
    HOST_OS := darwin
  else
    HOST_OS := linux
  endif
  EXE :=
  ifeq ($(UNAME_M),arm64)
    HOST_ARCH := arm64
  else ifeq ($(UNAME_M),aarch64)
    HOST_ARCH := arm64
  else
    HOST_ARCH := amd64
  endif
endif

HOST_PLATFORM := $(HOST_OS)/$(HOST_ARCH)

# ------------------------------------------------------------------------------
# Orthogonal Parameters (override via `make <target> VAR=value`)
# ------------------------------------------------------------------------------
PROFILE       ?= debug
PLATFORM      ?= $(HOST_PLATFORM)
VERSION       ?= dev
DEV_DIR       ?= .dev-run
LOG_LEVEL     ?= info
LOG_FORMAT    ?= auto
CONTROL_ADDR  ?= 127.0.0.1:8080
CONTROL_TOKEN ?= dev-admin-token
ARGS          ?=

GO            ?= go
GOFMT         ?= gofmt
GOLANGCI_LINT ?= golangci-lint
CARGO         ?= cargo
NEXTEST       ?= $(shell $(CARGO) nextest --version >/dev/null 2>&1 && echo 1 || echo 0)

ifeq ($(PROFILE),release)
  CARGO_PROFILE_FLAG := --release
  CARGO_TARGET_DIR   := desktop/target/release
else
  CARGO_PROFILE_FLAG :=
  CARGO_TARGET_DIR   := desktop/target/debug
endif

CORE_BIN_NAME   := oro-core-$(HOST_OS)-$(HOST_ARCH)$(EXE)
CORE_BIN_PATH   := core/dist/$(CORE_BIN_NAME)
SERVER_BIN_DIR  := $(DEV_DIR)/bin
DEV_CLIENT_DIR  := $(DEV_DIR)/client
DEV_CONTROL_DIR := $(DEV_DIR)/control
DEV_HELPER_DIR  := $(DEV_DIR)/helper

# ------------------------------------------------------------------------------
# Self-Documenting Help
# ------------------------------------------------------------------------------
.PHONY: help
help: ## Show available targets grouped by orthogonal namespace
	@awk 'BEGIN { FS = ":.*## "; printf "\nUsage:\n  make <target> [PROFILE=debug|release] [LOG_LEVEL=debug|info] [CONTROL_ADDR=127.0.0.1:8080]\n" } \
		/^##@/ { printf "\n%s\n", substr($$0, 5) } \
		/^[a-zA-Z0-9_\/-]+:.*## / { printf "  %-22s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

##@ Global Lifecycle Aggregators (Format -> Lint -> Test -> Build)

.PHONY: fmt fmt-check lint test build check clean
fmt: core/fmt desktop/fmt server/fmt pkg/fmt ## Format all Go and Rust workspaces
fmt-check: core/fmt-check desktop/fmt-check server/fmt-check pkg/fmt-check ## Verify formatting across all workspaces
lint: core/lint desktop/lint server/lint pkg/lint ## Run static analysis across all workspaces
test: core/test desktop/test server/test pkg/test ## Run unit and integration tests across all workspaces
build: core/build desktop/build server/build ## Build all host binaries (PROFILE=debug|release)
check: fmt-check lint test build ## Run full local pre-commit gate (fmt-check -> lint -> test -> build)
clean: core/clean desktop/clean server/clean dev/clean ## Remove local build outputs and dev sandbox

##@ Proxy Core (core/)

.PHONY: core/fmt core/fmt-check core/lint core/test core/build core/clean
core/fmt: ## Format Go sources in core/
	cd core && $(GOFMT) -w .

core/fmt-check: ## Check Go formatting in core/
	cd core && test -z "$$($(GOFMT) -l .)"

core/lint: ## Run golangci-lint in core/
	cd core && $(GOLANGCI_LINT) run -c ../.golangci.yml ./...

core/test: ## Run Go tests in core/
	cd core && $(GO) test -race ./...

core/build: ## Build oro-core binary for PLATFORM (default: host)
	cd core && $(GO) run ./cmd/build-liboro -target desktop -platform $(PLATFORM) -version $(VERSION)

core/clean: ## Remove core/dist build artifacts
	rm -rf core/dist

##@ Desktop Helper & UI (desktop/)

.PHONY: desktop/fmt desktop/fmt-check desktop/lint desktop/test desktop/build desktop/clean
desktop/fmt: ## Format Rust workspace in desktop/
	cd desktop && $(CARGO) fmt --all

desktop/fmt-check: ## Check Rust formatting in desktop/
	cd desktop && $(CARGO) fmt --all -- --check

desktop/lint: ## Run cargo clippy with -D warnings in desktop/
	cd desktop && $(CARGO) clippy --workspace --all-targets -- -D warnings

desktop/test: ## Run Rust tests in desktop/ (uses cargo-nextest when installed)
	cd desktop && if [ "$(NEXTEST)" = "1" ]; then $(CARGO) nextest run --workspace; else $(CARGO) test --workspace; fi

desktop/build: ## Build oro-helper and oro-windows-ui (PROFILE=debug|release)
	cd desktop && $(CARGO) build $(CARGO_PROFILE_FLAG) -p oro-helper -p oro-windows-ui

desktop/clean: ## Clean Rust build artifacts in desktop/
	cd desktop && $(CARGO) clean

##@ Control Plane & Node CLI (server/)

.PHONY: server/fmt server/fmt-check server/lint server/test server/build server/clean
server/fmt: ## Format Go sources in server/
	cd server && $(GOFMT) -w .

server/fmt-check: ## Check Go formatting in server/
	cd server && test -z "$$($(GOFMT) -l .)"

server/lint: ## Run golangci-lint in server/
	cd server && $(GOLANGCI_LINT) run -c ../.golangci.yml ./...

server/test: ## Run Go tests in server/
	cd server && $(GO) test -race ./...

server/build: ## Build oro-node, oro-control, and oro-ctl into $(DEV_DIR)/bin/
	mkdir -p $(SERVER_BIN_DIR)
	cd server && $(GO) build -o ../$(SERVER_BIN_DIR)/oro-node$(EXE) ./cmd/oro-node
	cd server && $(GO) build -o ../$(SERVER_BIN_DIR)/oro-control$(EXE) ./cmd/oro-control
	cd server && $(GO) build -o ../$(SERVER_BIN_DIR)/oro-ctl$(EXE) ./cmd/oro-ctl

server/clean: ## Remove built server binaries in $(DEV_DIR)/bin/
	rm -rf $(SERVER_BIN_DIR)

##@ Shared Packages (pkg/)

.PHONY: pkg/fmt pkg/fmt-check pkg/lint pkg/test
pkg/fmt: ## Format Go sources in pkg/
	cd pkg && $(GOFMT) -w .

pkg/fmt-check: ## Check Go formatting in pkg/
	cd pkg && test -z "$$($(GOFMT) -l .)"

pkg/lint: ## Run golangci-lint in pkg/
	cd pkg && $(GOLANGCI_LINT) run -c ../.golangci.yml ./...

pkg/test: ## Run Go tests in pkg/
	cd pkg && $(GO) test -race ./...

##@ Local Dev Self-Test Sandbox ($(DEV_DIR)/)

.PHONY: dev/stage-client dev/client dev/install-wizard dev/uninstall-wizard dev/helper dev/control dev/ctl dev/clean
dev/stage-client: core/build desktop/build ## Stage isolated portable desktop bundle into $(DEV_DIR)/client/
	mkdir -p $(DEV_CLIENT_DIR)
	cp -f $(CARGO_TARGET_DIR)/oro-windows-ui$(EXE) $(DEV_CLIENT_DIR)/oro-windows-ui$(EXE)
	cp -f $(CARGO_TARGET_DIR)/oro-helper$(EXE) $(DEV_CLIENT_DIR)/oro-helper$(EXE)
	cp -f $(CORE_BIN_PATH) $(DEV_CLIENT_DIR)/oro-core$(EXE)
	cp -f assets/brand/oro-proxy.ico $(DEV_CLIENT_DIR)/oro-proxy.ico
	touch $(DEV_CLIENT_DIR)/.portable

dev/client: dev/stage-client ## Launch portable desktop UI client in isolated sandbox
	cd $(DEV_CLIENT_DIR) && RUST_LOG=$(LOG_LEVEL) ORO_LOG_FORMAT=$(LOG_FORMAT) ./oro-windows-ui$(EXE)

dev/install-wizard: dev/stage-client ## Launch Windows Install Wizard in isolated sandbox ($(DEV_DIR)/sandbox-install)
	./$(DEV_CLIENT_DIR)/oro-windows-ui$(EXE) --install-wizard --sandbox --payload-dir "$(CURDIR)/$(DEV_CLIENT_DIR)" --install-dir "$(CURDIR)/$(DEV_DIR)/sandbox-install"

dev/uninstall-wizard: dev/stage-client ## Launch Windows Uninstall Wizard against sandbox install ($(DEV_DIR)/sandbox-install)
	./$(DEV_CLIENT_DIR)/oro-windows-ui$(EXE) --uninstall-wizard --sandbox --install-dir "$(CURDIR)/$(DEV_DIR)/sandbox-install"

dev/helper: dev/stage-client ## Run oro-helper foreground daemon in isolated sandbox
	mkdir -p $(DEV_HELPER_DIR)/state
	./$(DEV_CLIENT_DIR)/oro-helper$(EXE) \
		--core-binary ./$(DEV_CLIENT_DIR)/oro-core$(EXE) \
		--state-dir ./$(DEV_HELPER_DIR)/state \
		--log-level $(LOG_LEVEL) \
		--log-format $(LOG_FORMAT)

dev/control: server/build ## Run oro-control web/API/subscription server locally on $(CONTROL_ADDR)
	mkdir -p $(DEV_CONTROL_DIR)
	ORO_CONTROL_ADMIN_TOKEN=$(CONTROL_TOKEN) ./$(SERVER_BIN_DIR)/oro-control$(EXE) serve \
		--listen $(CONTROL_ADDR) \
		--state-file ./$(DEV_CONTROL_DIR)/state.json \
		--log-level $(LOG_LEVEL) \
		--log-format $(LOG_FORMAT)

dev/ctl: server/build ## Run oro-ctl against local oro-control (usage: make dev/ctl ARGS="nodes list")
	ORO_CONTROL_URL=http://$(CONTROL_ADDR) ORO_CONTROL_TOKEN=$(CONTROL_TOKEN) ./$(SERVER_BIN_DIR)/oro-ctl$(EXE) $(ARGS)

dev/clean: ## Wipe isolated dev sandbox $(DEV_DIR)/
	rm -rf $(DEV_DIR)
