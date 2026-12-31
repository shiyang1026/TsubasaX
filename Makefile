# ==============================================================================
# TsubasaX — Orthogonal Monorepo Makefile
#
# Axes:
#   1. Scope      : core | desktop | apple | android | server | pkg | deploy | release | dev
#   2. Lifecycle  : fmt | fmt-check | lint | test | build | check | clean
#   3. Parameters : PROFILE=debug|release, PLATFORM=<os/arch>, VERSION=dev,
#                   IOS_PLATFORMS=ios,iossimulator, IOS_DEST=<xcodebuild dest>,
#                   ANDROID_PLATFORMS=android/arm64|android,
#                   DEVICE=<devicectl id>, DEV_DIR=.dev-run, LOG_LEVEL=info
# ==============================================================================

.DEFAULT_GOAL := help
.DELETE_ON_ERROR:

# ------------------------------------------------------------------------------
# Host Platform & Toolchain Detection
# ------------------------------------------------------------------------------
ifeq ($(OS),Windows_NT)
  HOST_OS := windows
  EXE := .exe
  HOST_ARCH := $(if $(filter ARM64,$(PROCESSOR_ARCHITECTURE)),arm64,amd64)
else
  UNAME_S := $(shell uname -s)
  UNAME_M := $(shell uname -m)
  HOST_OS := $(if $(filter Darwin,$(UNAME_S)),darwin,linux)
  EXE :=
  HOST_ARCH := $(if $(filter arm64 aarch64,$(UNAME_M)),arm64,amd64)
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

IOS_PLATFORMS     ?= ios,iossimulator
IOS_DEST          ?= generic/platform=iOS Simulator
IOS_BUNDLE_ID     ?= io.github.shiyang1026.tsubasax.ios
MACOS_SIGN_ID     ?= -
ANDROID_PLATFORMS ?= android/arm64
DEVICE            ?=

GO            ?= go
GOFMT         ?= gofmt
GOLANGCI_LINT ?= golangci-lint
CARGO         ?= cargo
SWIFT         ?= swift
SWIFTFORMAT   ?= swiftformat
SWIFTLINT     ?= swiftlint
XCODEGEN      ?= xcodegen
XCODEBUILD    ?= xcodebuild
GRADLEW       ?= ./gradlew
GRADLE_ARGS   ?= --no-daemon --console=plain
PYTHON        ?= python3
NEXTEST       ?= $(shell $(CARGO) nextest --version >/dev/null 2>&1 && echo 1 || echo 0)

ifeq ($(PROFILE),release)
  CARGO_PROFILE_FLAG := --release
  CARGO_TARGET_DIR   := desktop/target/release
  XCODE_CONFIG       := Release
  ANDROID_BUILD_TASK := assembleRelease
else
  CARGO_PROFILE_FLAG :=
  CARGO_TARGET_DIR   := desktop/target/debug
  XCODE_CONFIG       := Debug
  ANDROID_BUILD_TASK := assembleDebug
endif

CORE_BIN_PATH    := core/dist/tsubasax-core-$(HOST_OS)-$(HOST_ARCH)$(EXE)
SERVER_BIN_DIR   := $(DEV_DIR)/bin
DEV_CLIENT_DIR   := $(DEV_DIR)/client
DEV_CONTROL_DIR  := $(DEV_DIR)/control
DEV_HELPER_DIR   := $(DEV_DIR)/helper
IOS_DERIVED_DIR  := $(DEV_DIR)/ios-derived
MAC_DERIVED_DIR  := $(DEV_DIR)/macos-derived

# Include Apple targets automatically on macOS when matching tools are installed.
ifeq ($(HOST_OS),darwin)
  HAS_SWIFTFORMAT := $(shell command -v $(SWIFTFORMAT) >/dev/null 2>&1 && echo 1 || echo 0)
  HAS_XCODE       := $(shell $(XCODEBUILD) -version >/dev/null 2>&1 && echo 1 || echo 0)
  ifeq ($(HAS_SWIFTFORMAT),1)
    APPLE_FMT_TARGET       := apple/fmt
    APPLE_FMT_CHECK_TARGET := apple/fmt-check
  endif
  ifeq ($(HAS_XCODE),1)
    APPLE_TEST_TARGET := apple/test
  endif
  APPLE_CLEAN_TARGET := apple/clean
endif

# ------------------------------------------------------------------------------
# Self-Documenting Help
# ------------------------------------------------------------------------------
.PHONY: help
help: ## Show available targets grouped by orthogonal namespace
	@awk 'BEGIN { FS = ":.*## "; printf "\nUsage:\n  make [-j] <target> [PROFILE=debug|release] [VERSION=dev] [DEVICE=<id>]\n" } \
		/^##@/ { printf "\n%s\n", substr($$0, 5) } \
		/^[a-zA-Z0-9_\/-]+:.*## / { printf "  %-22s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

##@ Global Lifecycle Aggregators (Format -> Lint -> Test -> Build)

.PHONY: fmt fmt-check lint test build check clean
fmt: core/fmt desktop/fmt server/fmt pkg/fmt $(APPLE_FMT_TARGET) ## Format all supported workspaces
fmt-check: core/fmt-check desktop/fmt-check server/fmt-check pkg/fmt-check $(APPLE_FMT_CHECK_TARGET) ## Verify formatting across all supported workspaces
lint: core/lint desktop/lint server/lint pkg/lint deploy/lint ## Run static analysis across workspaces and scripts
test: core/test desktop/test server/test pkg/test $(APPLE_TEST_TARGET) ## Run unit and integration tests (supports make -j)
build: core/build desktop/build server/build ## Build host binaries (PROFILE=debug|release)
check: fmt-check lint test build ## Run full local pre-commit gate (fmt-check -> lint -> test -> build)
clean: core/clean desktop/clean server/clean $(APPLE_CLEAN_TARGET) dev/clean ## Remove local build outputs and dev sandbox

##@ Proxy Core (core/)

.PHONY: core/fmt core/fmt-check core/lint core/test core/build core/build-ios core/build-android core/clean
core/fmt: ## Format Go sources in core/
	cd core && $(GOFMT) -w .

core/fmt-check: ## Check Go formatting in core/
	cd core && test -z "$$($(GOFMT) -l .)"

core/lint: ## Run golangci-lint in core/
	cd core && $(GOLANGCI_LINT) run -c ../.golangci.yml ./...

core/test: ## Run Go tests in core/
	cd core && $(GO) test -race ./...

core/build: ## Build tsubasax-core binary for PLATFORM (default: host)
	cd core && $(GO) run ./cmd/build-libtsubasax -target desktop -platform $(PLATFORM) -version $(VERSION)

core/build-ios: ## Build iOS libtsubasax.xcframework (IOS_PLATFORMS=ios,iossimulator|ios)
	cd core && $(GO) run ./cmd/build-libtsubasax -target ios -platform $(IOS_PLATFORMS) -version $(VERSION)

core/build-android: ## Build Android libtsubasax.aar (ANDROID_PLATFORMS=android/arm64|android)
	cd core && $(GO) run ./cmd/build-libtsubasax -target android -platform $(ANDROID_PLATFORMS) -version $(VERSION)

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

desktop/build: ## Build tsubasax-helper and tsubasax-windows-ui (PROFILE=debug|release)
	cd desktop && $(CARGO) build $(CARGO_PROFILE_FLAG) -p tsubasax-helper -p tsubasax-windows-ui

desktop/clean: ## Clean Rust build artifacts in desktop/
	cd desktop && $(CARGO) clean

##@ Apple Clients (apple/)

.PHONY: apple/fmt apple/fmt-check apple/lint apple/test apple/gen apple/gen-macos apple/stage-macos apple/build apple/build-macos apple/dmg apple/run apple/clean
apple/fmt: ## Format Swift sources in apple/
	cd apple && $(SWIFTFORMAT) --config .swiftformat .

apple/fmt-check: ## Check Swift formatting in apple/
	cd apple && $(SWIFTFORMAT) --lint --config .swiftformat .

apple/lint: ## Run SwiftLint strictly in apple/
	cd apple && $(SWIFTLINT) lint --strict

apple/test: ## Run SwiftPM unit tests in apple/
	$(SWIFT) test --package-path apple

apple/gen: ## Generate apple/TsubasaX.xcodeproj from apple/project.yml
	cd apple && $(XCODEGEN) generate --spec project.yml

apple/gen-macos: ## Generate apple/TsubasaXMac.xcodeproj from apple/project-macos.yml
	cd apple && $(XCODEGEN) generate --spec project-macos.yml

apple/stage-macos: core/build ## Stage tsubasax-core and tsubasax-helper binaries into apple/dist/macos-stage
	cd desktop && TSUBASAX_HELPER_VERSION="$(VERSION)" $(CARGO) build $(CARGO_PROFILE_FLAG) -p tsubasax-helper
	mkdir -p apple/dist/macos-stage
	cp -f core/dist/tsubasax-core-darwin-arm64 apple/dist/macos-stage/tsubasax-core
	cp -f $(CARGO_TARGET_DIR)/tsubasax-helper apple/dist/macos-stage/tsubasax-helper
	chmod 755 apple/dist/macos-stage/tsubasax-core apple/dist/macos-stage/tsubasax-helper

apple/build: apple/gen ## Build iOS app + PacketTunnelExtension + TsubasaXWidgets (PROFILE, IOS_DEST, ARGS)
	$(XCODEBUILD) build \
		-project apple/TsubasaX.xcodeproj \
		-scheme TsubasaX \
		-configuration $(XCODE_CONFIG) \
		-destination '$(IOS_DEST)' \
		-derivedDataPath '$(IOS_DERIVED_DIR)' \
		$(ARGS)

apple/build-macos: apple/gen-macos ## Build macOS Apple Silicon app (PROFILE, ARGS)
	$(XCODEBUILD) build \
		-project apple/TsubasaXMac.xcodeproj \
		-scheme TsubasaXMac \
		-configuration $(XCODE_CONFIG) \
		-destination 'platform=macOS,arch=arm64' \
		-derivedDataPath '$(MAC_DERIVED_DIR)' \
		$(ARGS)

apple/dmg: ## Package built macOS TsubasaX.app into Retina DMG via dmgbuild (sequential stage -> build -> sign -> dmg)
	$(MAKE) apple/stage-macos
	$(MAKE) apple/build-macos ARGS='CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" $(ARGS)'
	@if [ "$(MACOS_SIGN_ID)" = "-" ]; then \
		bash deploy/scripts/sign-macos-app.sh \
			--app "$(MAC_DERIVED_DIR)/Build/Products/$(XCODE_CONFIG)/TsubasaX.app" \
			--identity - \
			--entitlements apple/Apps/macOS/Resources/TsubasaXMac.entitlements; \
	else \
		bash deploy/scripts/sign-macos-app.sh \
			--app "$(MAC_DERIVED_DIR)/Build/Products/$(XCODE_CONFIG)/TsubasaX.app" \
			--identity "$(MACOS_SIGN_ID)" \
			--entitlements apple/Apps/macOS/Resources/TsubasaXMac.entitlements \
			--hardened-runtime \
			--timestamp; \
	fi
	python3 deploy/scripts/build-macos-dmg.py \
		--app "$(MAC_DERIVED_DIR)/Build/Products/$(XCODE_CONFIG)/TsubasaX.app" \
		--output "apple/dist/macos-arm64/TsubasaX-$(VERSION)-macos-arm64.dmg"

apple/run: ## Install and launch built iOS .app on device (requires DEVICE=<id>)
	@test -n "$(DEVICE)" || { echo "DEVICE is required (discover via: xcrun devicectl list devices)" >&2; exit 2; }
	xcrun devicectl device install app --device "$(DEVICE)" "$(IOS_DERIVED_DIR)/Build/Products/$(XCODE_CONFIG)-iphoneos/TsubasaX.app"
	xcrun devicectl device process launch --terminate-existing --console --device "$(DEVICE)" "$(IOS_BUNDLE_ID)"

apple/clean: ## Remove apple SwiftPM, XcodeGen, and DerivedData outputs
	rm -rf apple/.build apple/TsubasaX.xcodeproj apple/TsubasaXMac.xcodeproj "$(IOS_DERIVED_DIR)" "$(MAC_DERIVED_DIR)"

##@ Android Client (android/)

.PHONY: android/fmt android/fmt-check android/lint android/test android/build android/clean
android/fmt: ## Format Kotlin and Gradle sources in android/
	cd android && $(GRADLEW) spotlessApply $(GRADLE_ARGS)

android/fmt-check: ## Check Kotlin and Gradle formatting in android/
	cd android && $(GRADLEW) spotlessCheck $(GRADLE_ARGS)

android/lint: ## Run Detekt static analysis in android/
	cd android && $(GRADLEW) detekt $(GRADLE_ARGS)

android/test: ## Run Android JVM and debug unit tests in android/
	cd android && $(GRADLEW) :core-model:test testDebugUnitTest $(GRADLE_ARGS)

android/build: ## Build Android APK in android/ (PROFILE=debug|release)
	cd android && $(GRADLEW) $(ANDROID_BUILD_TASK) $(GRADLE_ARGS)

android/clean: ## Clean Gradle build outputs in android/
	cd android && $(GRADLEW) clean $(GRADLE_ARGS)

##@ Control Plane & Node CLI (server/)

.PHONY: server/fmt server/fmt-check server/lint server/test server/build server/artifacts server/clean
server/fmt: ## Format Go sources in server/
	cd server && $(GOFMT) -w .

server/fmt-check: ## Check Go formatting in server/
	cd server && test -z "$$($(GOFMT) -l .)"

server/lint: ## Run golangci-lint in server/
	cd server && $(GOLANGCI_LINT) run -c ../.golangci.yml ./...

server/test: ## Run Go tests in server/
	cd server && $(GO) test -race ./...

server/build: ## Build tsubasax-node, tsubasax-control, and tsubasax-ctl into $(DEV_DIR)/bin/
	mkdir -p $(SERVER_BIN_DIR)
	cd server && $(GO) build -o ../$(SERVER_BIN_DIR)/tsubasax-node$(EXE) ./cmd/tsubasax-node
	cd server && $(GO) build -o ../$(SERVER_BIN_DIR)/tsubasax-control$(EXE) ./cmd/tsubasax-control
	cd server && $(GO) build -o ../$(SERVER_BIN_DIR)/tsubasax-ctl$(EXE) ./cmd/tsubasax-ctl

server/artifacts: ## Build linux-amd64 & linux-arm64 release tarballs + SHA256SUMS into server/dist/
	bash deploy/scripts/build-server-artifacts.sh "$(VERSION)" server/dist

server/clean: ## Remove built server binaries and release artifacts
	rm -rf $(SERVER_BIN_DIR) server/dist

##@ Shared Packages (pkg/) & Deploy Scripts (deploy/)

.PHONY: pkg/fmt pkg/fmt-check pkg/lint pkg/test deploy/lint
pkg/fmt: ## Format Go sources in pkg/
	cd pkg && $(GOFMT) -w .

pkg/fmt-check: ## Check Go formatting in pkg/
	cd pkg && test -z "$$($(GOFMT) -l .)"

pkg/lint: ## Run golangci-lint in pkg/
	cd pkg && $(GOLANGCI_LINT) run -c ../.golangci.yml ./...

pkg/test: ## Run Go tests in pkg/
	cd pkg && $(GO) test -race ./...

deploy/lint: ## Syntax-check and shellcheck deploy scripts
	bash -n deploy/scripts/install.sh deploy/scripts/build-server-artifacts.sh deploy/scripts/render-homebrew-cask.sh deploy/scripts/sign-macos-app.sh
	$(PYTHON) -m py_compile deploy/scripts/build-macos-dmg.py scripts/version.py scripts/test_version.py
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck deploy/scripts/install.sh deploy/scripts/build-server-artifacts.sh deploy/scripts/render-homebrew-cask.sh deploy/scripts/sign-macos-app.sh; \
	else \
		echo "shellcheck not found; skipped shellcheck lint" >&2; \
	fi

##@ Release & Version Management

.PHONY: release/check-version release/bump
release/check-version: ## Verify VERSION matches all native platform manifests
	$(PYTHON) scripts/version.py check

release/bump: ## Bump VERSION and synchronize all platform manifests (requires VERSION=x.y.z)
	@test -n "$(VERSION)" && test "$(VERSION)" != "dev" || { echo "VERSION=<semver> is required (example: make release/bump VERSION=1.0.3)" >&2; exit 2; }
	$(PYTHON) scripts/version.py bump "$(VERSION)"

##@ Local Dev Self-Test Sandbox ($(DEV_DIR)/)

.PHONY: dev/stage-client dev/client dev/install-wizard dev/uninstall-wizard dev/helper dev/control dev/ctl dev/clean
dev/stage-client: core/build desktop/build ## Stage isolated portable desktop bundle into $(DEV_DIR)/client/
	mkdir -p $(DEV_CLIENT_DIR)
	cp -f $(CARGO_TARGET_DIR)/tsubasax-windows-ui$(EXE) $(DEV_CLIENT_DIR)/tsubasax-windows-ui$(EXE)
	cp -f $(CARGO_TARGET_DIR)/tsubasax-helper$(EXE) $(DEV_CLIENT_DIR)/tsubasax-helper$(EXE)
	cp -f $(CORE_BIN_PATH) $(DEV_CLIENT_DIR)/tsubasax-core$(EXE)
	cp -f assets/brand/tsubasax.ico $(DEV_CLIENT_DIR)/tsubasax.ico
	touch $(DEV_CLIENT_DIR)/.portable

dev/client: dev/stage-client ## Launch portable desktop UI client in isolated sandbox
	cd $(DEV_CLIENT_DIR) && RUST_LOG=$(LOG_LEVEL) TSUBASAX_LOG_FORMAT=$(LOG_FORMAT) ./tsubasax-windows-ui$(EXE)

dev/install-wizard: dev/stage-client ## Launch Windows Install Wizard in isolated sandbox ($(DEV_DIR)/sandbox-install)
	./$(DEV_CLIENT_DIR)/tsubasax-windows-ui$(EXE) --install-wizard --sandbox --payload-dir "$(CURDIR)/$(DEV_CLIENT_DIR)" --install-dir "$(CURDIR)/$(DEV_DIR)/sandbox-install"

dev/uninstall-wizard: dev/stage-client ## Launch Windows Uninstall Wizard against sandbox install ($(DEV_DIR)/sandbox-install)
	./$(DEV_CLIENT_DIR)/tsubasax-windows-ui$(EXE) --uninstall-wizard --sandbox --install-dir "$(CURDIR)/$(DEV_DIR)/sandbox-install"

dev/helper: dev/stage-client ## Run tsubasax-helper foreground daemon in isolated sandbox
	mkdir -p $(DEV_HELPER_DIR)/state
	./$(DEV_CLIENT_DIR)/tsubasax-helper$(EXE) \
		--core-binary ./$(DEV_CLIENT_DIR)/tsubasax-core$(EXE) \
		--state-dir ./$(DEV_HELPER_DIR)/state \
		--log-level $(LOG_LEVEL) \
		--log-format $(LOG_FORMAT)

dev/control: server/build ## Run tsubasax-control web/API/subscription server locally on $(CONTROL_ADDR)
	mkdir -p $(DEV_CONTROL_DIR)
	TSUBASAX_CONTROL_ADMIN_TOKEN=$(CONTROL_TOKEN) ./$(SERVER_BIN_DIR)/tsubasax-control$(EXE) serve \
		--listen $(CONTROL_ADDR) \
		--state-file ./$(DEV_CONTROL_DIR)/state.json \
		--log-level $(LOG_LEVEL) \
		--log-format $(LOG_FORMAT)

dev/ctl: server/build ## Run tsubasax-ctl against local tsubasax-control (usage: make dev/ctl ARGS="nodes list")
	TSUBASAX_CONTROL_URL=http://$(CONTROL_ADDR) TSUBASAX_CONTROL_TOKEN=$(CONTROL_TOKEN) ./$(SERVER_BIN_DIR)/tsubasax-ctl$(EXE) $(ARGS)

dev/clean: ## Wipe isolated dev sandbox $(DEV_DIR)/
	rm -rf $(DEV_DIR)
