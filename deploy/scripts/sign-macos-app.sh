#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF' >&2
Usage: sign-macos-app.sh \
  --app <path_to_TsubasaX.app> \
  [--identity <codesign_identity|->] \
  [--entitlements <path_to_entitlements>] \
  [--hardened-runtime] \
  [--timestamp]
EOF
}

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

app_bundle=""
identity="-"
entitlements=""
hardened_runtime="false"
timestamp="false"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --app)
      [ "$#" -ge 2 ] || die "--app requires a value"
      app_bundle="$2"
      shift 2
      ;;
    --identity)
      [ "$#" -ge 2 ] || die "--identity requires a value"
      identity="$2"
      shift 2
      ;;
    --entitlements)
      [ "$#" -ge 2 ] || die "--entitlements requires a value"
      entitlements="$2"
      shift 2
      ;;
    --hardened-runtime)
      hardened_runtime="true"
      shift
      ;;
    --timestamp)
      timestamp="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      die "Unknown argument: $1"
      ;;
  esac
done

[ -n "$app_bundle" ] || die "--app is required"
while [ "$app_bundle" != "/" ] && [ "${app_bundle%/}" != "$app_bundle" ]; do
  app_bundle="${app_bundle%/}"
done
[ -d "$app_bundle" ] || die "App bundle directory not found: ${app_bundle}"
[ -f "${app_bundle}/Contents/Info.plist" ] || die "Info.plist not found inside app bundle: ${app_bundle}"
[ -n "$identity" ] || die "--identity must not be empty"

if [ -n "$entitlements" ] && [ ! -f "$entitlements" ]; then
  die "Entitlements file not found: ${entitlements}"
fi

if [ "$identity" = "-" ]; then
  if [ "$timestamp" = "true" ]; then
    die "--timestamp cannot be used with ad-hoc signing (--identity -)"
  fi
  if [ "$hardened_runtime" = "true" ]; then
    # Ad-hoc binaries lack a TeamIdentifier; enabling Hardened Runtime activates
    # Library Validation, which rejects loading ad-hoc nested frameworks.
    die "--hardened-runtime cannot be used with ad-hoc signing (--identity -)"
  fi
fi

sign_args=(--force --sign "$identity")
if [ "$hardened_runtime" = "true" ]; then
  sign_args+=(--options runtime)
fi
if [ "$timestamp" = "true" ]; then
  sign_args+=(--timestamp)
fi

sign_target() {
  codesign "${sign_args[@]}" "$@"
}

xattr -cr "$app_bundle"

main_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${app_bundle}/Contents/Info.plist")"
[ -n "$main_exec" ] || die "CFBundleExecutable is empty in ${app_bundle}/Contents/Info.plist"

shopt -s nullglob

for helper_bin in "${app_bundle}/Contents/MacOS/"*; do
  [ ! -L "$helper_bin" ] || continue
  [ -f "$helper_bin" ] || continue
  [ -x "$helper_bin" ] || continue
  if [ "${helper_bin##*/}" = "$main_exec" ]; then
    continue
  fi
  sign_target "$helper_bin"
done

sparkle_fw="${app_bundle}/Contents/Frameworks/Sparkle.framework"
if [ -d "$sparkle_fw" ]; then
  sparkle_ver="${sparkle_fw}/Versions/Current"
  [ -d "$sparkle_ver" ] || die "Sparkle Versions/Current missing: ${sparkle_fw}"
  for xpc in "${sparkle_ver}/XPCServices/"*.xpc; do
    [ -d "$xpc" ] || continue
    sign_target --preserve-metadata=entitlements "$xpc"
  done
  for helper_tool in "${sparkle_ver}/Autoupdate" "${sparkle_ver}/Updater.app"; do
    [ -e "$helper_tool" ] || continue
    sign_target "$helper_tool"
  done
  sign_target "$sparkle_fw"
fi

if [ -n "$entitlements" ]; then
  sign_target --entitlements "$entitlements" "$app_bundle"
else
  sign_target "$app_bundle"
fi

test -f "${app_bundle}/Contents/_CodeSignature/CodeResources" \
  || die "CodeResources missing after signing: ${app_bundle}"
codesign --verify --deep --strict --verbose=2 "$app_bundle"
