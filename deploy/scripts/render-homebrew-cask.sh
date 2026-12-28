#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF' >&2
Usage: render-homebrew-cask.sh \
  --version <marketing_version> \
  [--build-number <build_number>] \
  --tag <release_tag> \
  --dmg-name <dmg_filename> \
  --sums-file <path_to_SHA256SUMS> \
  --output <path_to_tsubasax.rb> \
  [--bundle-id <bundle_id>] \
  [--repo <owner/repo>] \
  [--template <path_to_tmpl>]
EOF
}

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

validate_safe_value() {
  local label="$1"
  local value="$2"
  if [ -z "$value" ]; then
    die "${label} must not be empty"
  fi
  case "$value" in
    *'"'*|*\'*|*'`'*|*'$'*|*$'\n'*|*$'\r'*)
      die "${label} contains disallowed characters: ${value}"
      ;;
  esac
}

version=""
build_number=""
tag_name=""
dmg_name=""
sums_file=""
output_path=""
bundle_id="io.github.shiyang1026.tsubasax.macos"
repo_slug="shiyang1026/TsubasaX"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
template_path="${script_dir}/../homebrew/tsubasax.rb.tmpl"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || die "--version requires a value"
      version="$2"
      shift 2
      ;;
    --build-number)
      [ "$#" -ge 2 ] || die "--build-number requires a value"
      build_number="$2"
      shift 2
      ;;
    --tag)
      [ "$#" -ge 2 ] || die "--tag requires a value"
      tag_name="$2"
      shift 2
      ;;
    --dmg-name)
      [ "$#" -ge 2 ] || die "--dmg-name requires a value"
      dmg_name="$2"
      shift 2
      ;;
    --sums-file)
      [ "$#" -ge 2 ] || die "--sums-file requires a value"
      sums_file="$2"
      shift 2
      ;;
    --output)
      [ "$#" -ge 2 ] || die "--output requires a value"
      output_path="$2"
      shift 2
      ;;
    --bundle-id)
      [ "$#" -ge 2 ] || die "--bundle-id requires a value"
      bundle_id="$2"
      shift 2
      ;;
    --repo)
      [ "$#" -ge 2 ] || die "--repo requires a value"
      repo_slug="$2"
      shift 2
      ;;
    --template)
      [ "$#" -ge 2 ] || die "--template requires a value"
      template_path="$2"
      shift 2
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

validate_safe_value "version" "$version"
validate_safe_value "tag" "$tag_name"
validate_safe_value "dmg-name" "$dmg_name"
validate_safe_value "bundle-id" "$bundle_id"
validate_safe_value "repo" "$repo_slug"
[ -n "$sums_file" ] || die "--sums-file is required"
[ -n "$output_path" ] || die "--output is required"
[ -f "$template_path" ] || die "Template not found: ${template_path}"
[ -f "$sums_file" ] || die "SHA256SUMS not found: ${sums_file}"

if [ -n "$build_number" ]; then
  validate_safe_value "build-number" "$build_number"
  cask_version="${version},${build_number}"
else
  cask_version="$version"
fi

dmg_sha256=""
while IFS= read -r raw_line || [ -n "$raw_line" ]; do
  line="${raw_line%$'\r'}"
  [ -n "$line" ] || continue
  read -r entry_hash entry_file <<< "$line"
  entry_file="${entry_file#\*}"
  if [ "$entry_file" = "$dmg_name" ]; then
    dmg_sha256="$(printf '%s' "$entry_hash" | tr '[:upper:]' '[:lower:]')"
    break
  fi
done < "$sums_file"

if ! [[ "$dmg_sha256" =~ ^[0-9a-f]{64}$ ]]; then
  die "Valid SHA256 for '${dmg_name}' not found in ${sums_file}"
fi

dmg_url="https://github.com/${repo_slug}/releases/download/${tag_name}/${dmg_name}"

mkdir -p "$(dirname "$output_path")"
tmp_output="${output_path}.tmp.$$"
trap 'rm -f "$tmp_output"' EXIT

: > "$tmp_output"
while IFS= read -r raw_line || [ -n "$raw_line" ]; do
  line="${raw_line%$'\r'}"
  line="${line//\{\{VERSION\}\}/$cask_version}"
  line="${line//\{\{DMG_SHA256\}\}/$dmg_sha256}"
  line="${line//\{\{DMG_URL\}\}/$dmg_url}"
  line="${line//\{\{REPO\}\}/$repo_slug}"
  line="${line//\{\{BUNDLE_ID\}\}/$bundle_id}"
  printf '%s\n' "$line" >> "$tmp_output"
done < "$template_path"

if grep -Eq '\{\{[^}]+\}\}' "$tmp_output"; then
  die "Unresolved template placeholder remains in rendered Homebrew Cask"
fi

check_exact_line() {
  local expected="$1"
  if ! grep -Fqx "$expected" "$tmp_output"; then
    die "Rendered Homebrew Cask missing expected line: ${expected}"
  fi
}

check_exact_line 'cask "tsubasax" do'
check_exact_line "  version \"${cask_version}\""
check_exact_line "  sha256 \"${dmg_sha256}\""
check_exact_line "  url \"${dmg_url}\""
check_exact_line '  name "TsubasaX"'
check_exact_line "  homepage \"https://github.com/${repo_slug}\""
check_exact_line '  app "TsubasaX.app"'
check_exact_line '  uninstall launchctl: "io.github.shiyang1026.tsubasax.helper",'
check_exact_line '              "/Library/LaunchDaemons/io.github.shiyang1026.tsubasax.helper.plist",'
check_exact_line '              "/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.helper",'
check_exact_line '              "/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.core",'
check_exact_line '              "/var/run/tsubasax",'
check_exact_line "            quit:      \"${bundle_id}\""
check_exact_line '        "/Library/Application Support/TsubasaX",'
check_exact_line '        "~/Library/Application Support/TsubasaX",'
check_exact_line "        \"~/Library/Preferences/${bundle_id}.plist\","
check_exact_line 'end'

if command -v ruby >/dev/null 2>&1; then
  ruby -c "$tmp_output" >/dev/null
fi

mv -f "$tmp_output" "$output_path"
trap - EXIT
printf 'Rendered and validated Homebrew Cask: %s\n' "$output_path"
