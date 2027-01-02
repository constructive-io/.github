#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

dmg=''
zip=''
artifact_name=''
version=''
platform='darwin'
arch='arm64'
out_dir=''

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dmg) dmg=$2; shift 2 ;;
    --zip) zip=$2; shift 2 ;;
    --artifact-name) artifact_name=$2; shift 2 ;;
    --version) version=$2; shift 2 ;;
    --platform) platform=$2; shift 2 ;;
    --arch) arch=$2; shift 2 ;;
    --out-dir) out_dir=$2; shift 2 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ -n "$dmg" && -f "$dmg" ]] || fail "DMG file not found: ${dmg:-<empty>}"
[[ -n "$zip" && -f "$zip" ]] || fail "ZIP file not found: ${zip:-<empty>}"
[[ "$artifact_name" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || fail "Invalid artifact_name '$artifact_name': must match ^[A-Za-z0-9][A-Za-z0-9-]*$"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] || fail "Invalid version '$version': must be semver"
[[ "$platform" =~ ^(darwin|win32|linux)$ ]] || fail "Invalid platform '$platform'"
[[ "$arch" =~ ^(arm64|x64|universal)$ ]] || fail "Invalid arch '$arch'"
[[ -n "$out_dir" ]] || fail "out_dir is required"

sha256_file() {
  if command -v shasum > /dev/null 2>&1; then
    shasum -a 256 < "$1" | awk '{print $1}'
  else
    sha256sum < "$1" | awk '{print $1}'
  fi
}

mkdir -p "$out_dir"

dmg_name="${artifact_name}-${version}-${platform}-${arch}.dmg"
zip_name="${artifact_name}-${version}-${platform}-${arch}.zip"
staged_dmg="${out_dir}/${dmg_name}"
staged_zip="${out_dir}/${zip_name}"
checksums="${out_dir}/SHA256SUMS.txt"

cp -f "$dmg" "$staged_dmg"
cp -f "$zip" "$staged_zip"

dmg_sha="$(sha256_file "$staged_dmg")"
zip_sha="$(sha256_file "$staged_zip")"
printf '%s  %s\n%s  %s\n' "$dmg_sha" "$dmg_name" "$zip_sha" "$zip_name" > "$checksums"

emit() {
  local key=$1 value=$2
  printf '%s=%s\n' "$key" "$value"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
}

emit dmg "$staged_dmg"
emit zip "$staged_zip"
emit dmg_name "$dmg_name"
emit zip_name "$zip_name"
emit checksums "$checksums"
