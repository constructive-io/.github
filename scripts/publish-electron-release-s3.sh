#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

release_dir="${1:?Usage: $0 RELEASE_DIR UPDATE_LATEST}"
update_latest="${2:?Usage: $0 RELEASE_DIR UPDATE_LATEST}"

: "${APP_SLUG:?APP_SLUG is required}"
: "${CHANNEL:?CHANNEL is required}"
: "${RELEASE_VERSION:?RELEASE_VERSION is required}"
: "${RELEASE_TAG:?RELEASE_TAG is required}"
: "${RELEASE_PRERELEASE:?RELEASE_PRERELEASE is required}"
: "${RELEASE_BUCKET:?RELEASE_BUCKET is required}"
: "${RELEASE_DISTRIBUTION:?RELEASE_DISTRIBUTION is required}"

APP_NAME="${APP_NAME:-$APP_SLUG}"
ARTIFACT_NAME="${ARTIFACT_NAME:-}"
PLATFORM="${PLATFORM:-darwin}"
ARCH="${ARCH:-arm64}"
LEGACY_LATEST_PREFIX="${LEGACY_LATEST_PREFIX:-}"
LEGACY_LATEST_DMG="${LEGACY_LATEST_DMG:-}"

[[ "$APP_SLUG" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "Invalid APP_SLUG '$APP_SLUG'"
[[ "$CHANNEL" =~ ^(stable|beta)$ ]] || fail "Invalid CHANNEL '$CHANNEL'"
[[ "$PLATFORM" =~ ^(darwin|win32|linux)$ ]] || fail "Invalid PLATFORM '$PLATFORM'"
[[ "$ARCH" =~ ^(arm64|x64|universal)$ ]] || fail "Invalid ARCH '$ARCH'"
[[ "$RELEASE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] || fail "Invalid RELEASE_VERSION '$RELEASE_VERSION'"
[[ "$RELEASE_BUCKET" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Invalid RELEASE_BUCKET '$RELEASE_BUCKET'"
[[ "$RELEASE_DISTRIBUTION" =~ ^[A-Z0-9]+$ ]] || fail "Invalid RELEASE_DISTRIBUTION '$RELEASE_DISTRIBUTION'"
[[ "$RELEASE_PRERELEASE" == "true" || "$RELEASE_PRERELEASE" == "false" ]] || fail "RELEASE_PRERELEASE must be true or false"
[[ "$update_latest" == "true" || "$update_latest" == "false" ]] || fail "update_latest must be true or false"

if [[ -n "$ARTIFACT_NAME" ]]; then
  [[ "$ARTIFACT_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || fail "Invalid ARTIFACT_NAME '$ARTIFACT_NAME'"
fi
if [[ -n "$LEGACY_LATEST_PREFIX" || -n "$LEGACY_LATEST_DMG" ]]; then
  [[ "$LEGACY_LATEST_PREFIX" =~ ^[a-z0-9][a-z0-9/-]*[a-z0-9]$ ]] || fail "Invalid LEGACY_LATEST_PREFIX '$LEGACY_LATEST_PREFIX'"
  [[ "$LEGACY_LATEST_DMG" =~ ^[A-Za-z0-9._-]+\.dmg$ ]] || fail "Invalid LEGACY_LATEST_DMG '$LEGACY_LATEST_DMG'"
fi

version_no_build="${RELEASE_VERSION%%+*}"
is_pre_semver=false
if [[ "$version_no_build" == *-* ]]; then
  is_pre_semver=true
fi
if [[ "$CHANNEL" == "stable" && ( "$RELEASE_PRERELEASE" == "true" || "$is_pre_semver" == "true" ) ]]; then
  fail "Prerelease version '$RELEASE_VERSION' cannot be published to the 'stable' channel; use channel 'beta'."
fi
if [[ "$CHANNEL" == "beta" && "$RELEASE_PRERELEASE" != "true" && "$is_pre_semver" != "true" ]]; then
  fail "Non-prerelease version '$RELEASE_VERSION' cannot be published to the 'beta' channel; use channel 'stable'."
fi

shopt -s nullglob
dmgs=("$release_dir"/*.dmg)
zips=("$release_dir"/*.zip)
if [[ ${#dmgs[@]} -ne 1 || ${#zips[@]} -ne 1 ]]; then
  fail "Expected exactly one DMG and one ZIP for $RELEASE_TAG (found ${#dmgs[@]} DMG, ${#zips[@]} ZIP)."
fi

dmg="${dmgs[0]}"
zip="${zips[0]}"
orig_dmg_name="${dmg##*/}"
orig_zip_name="${zip##*/}"
platform_arch="${PLATFORM}-${ARCH}"
latest_dmg="${APP_SLUG}-latest.dmg"
release_title="${APP_NAME} v${RELEASE_VERSION}"
immutable='public, max-age=31536000, immutable'
short_cache='public, max-age=60'
dmg_type='application/x-apple-diskimage'

prefix="${APP_SLUG}/${CHANNEL}/${platform_arch}"
base="s3://${RELEASE_BUCKET}/${prefix}"
public_base="https://${RELEASE_BUCKET}/${prefix}"

sha256_file() {
  if command -v shasum > /dev/null 2>&1; then
    shasum -a 256 < "$1" | awk '{print $1}'
  else
    sha256sum < "$1" | awk '{print $1}'
  fi
}

dmg_sha="$(sha256_file "$dmg")"
zip_sha="$(sha256_file "$zip")"
zip_size="$(wc -c < "$zip" | tr -d '[:space:]')"
pub_date="${RELEASE_PUB_DATE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"

lookup_recorded_sha() {
  local file=$1 target=$2 line sha name normalized
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^([[:xdigit:]]{64})[[:space:]]+\*?(.+)$ ]] || continue
    sha="${BASH_REMATCH[1]}"
    name="${BASH_REMATCH[2]}"
    normalized="${name// /.}"
    if [[ "$name" == "$target" || "$normalized" == "$target" ]]; then
      printf '%s\n' "$sha"
      return 0
    fi
  done < "$file"
  return 1
}

checksums_file="$release_dir/SHA256SUMS.txt"
if [[ -f "$checksums_file" ]]; then
  recorded_dmg_sha="$(lookup_recorded_sha "$checksums_file" "$orig_dmg_name" || true)"
  recorded_zip_sha="$(lookup_recorded_sha "$checksums_file" "$orig_zip_name" || true)"
  [[ -n "$recorded_dmg_sha" ]] || fail "SHA256SUMS.txt is missing an entry for $orig_dmg_name."
  [[ -n "$recorded_zip_sha" ]] || fail "SHA256SUMS.txt is missing an entry for $orig_zip_name."
  if [[ "$recorded_dmg_sha" != "$dmg_sha" ]]; then
    fail "SHA256SUMS.txt mismatch for $orig_dmg_name (expected $recorded_dmg_sha, got $dmg_sha)."
  fi
  if [[ "$recorded_zip_sha" != "$zip_sha" ]]; then
    fail "SHA256SUMS.txt mismatch for $orig_zip_name (expected $recorded_zip_sha, got $zip_sha)."
  fi
fi

dmg_name="$orig_dmg_name"
zip_name="$orig_zip_name"
if [[ -n "$ARTIFACT_NAME" ]]; then
  canonical_dmg_name="${ARTIFACT_NAME}-${RELEASE_VERSION}-${platform_arch}.dmg"
  canonical_zip_name="${ARTIFACT_NAME}-${RELEASE_VERSION}-${platform_arch}.zip"
  if [[ "$orig_dmg_name" != "$canonical_dmg_name" ]]; then
    mv "$dmg" "$release_dir/$canonical_dmg_name"
    dmg="$release_dir/$canonical_dmg_name"
    dmg_name="$canonical_dmg_name"
  fi
  if [[ "$orig_zip_name" != "$canonical_zip_name" ]]; then
    mv "$zip" "$release_dir/$canonical_zip_name"
    zip="$release_dir/$canonical_zip_name"
    zip_name="$canonical_zip_name"
  fi
fi

printf '%s  %s\n%s  %s\n' "$dmg_sha" "$dmg_name" "$zip_sha" "$zip_name" > "$checksums_file"

jq -n \
  --arg app_slug "$APP_SLUG" \
  --arg app_name "$APP_NAME" \
  --arg release_title "$release_title" \
  --arg channel "$CHANNEL" \
  --arg platform "$PLATFORM" \
  --arg arch "$ARCH" \
  --arg tag "$RELEASE_TAG" \
  --arg version "$RELEASE_VERSION" \
  --argjson prerelease "$RELEASE_PRERELEASE" \
  --arg pub_date "$pub_date" \
  --arg dmg_name "$dmg_name" \
  --arg dmg_sha "$dmg_sha" \
  --arg zip_name "$zip_name" \
  --arg zip_sha "$zip_sha" \
  --argjson zip_size "$zip_size" \
  '{
    app_slug: $app_slug,
    app_name: $app_name,
    release_title: $release_title,
    channel: $channel,
    platform: $platform,
    arch: $arch,
    tag: $tag,
    version: $version,
    prerelease: $prerelease,
    pub_date: $pub_date,
    dmg: { filename: $dmg_name, sha256: $dmg_sha },
    zip: { filename: $zip_name, sha256: $zip_sha, size: $zip_size }
  }' > "$release_dir/release-metadata.json"

existing_meta="$release_dir/.existing-release-metadata.json"
if aws s3 cp "$base/$RELEASE_VERSION/release-metadata.json" "$existing_meta" --only-show-errors 2>/dev/null; then
  existing_dmg_sha="$(jq -r '.dmg.sha256 // ""' "$existing_meta")"
  existing_zip_sha="$(jq -r '.zip.sha256 // ""' "$existing_meta")"
  existing_dmg_name="$(jq -r '.dmg.filename // ""' "$existing_meta")"
  existing_zip_name="$(jq -r '.zip.filename // ""' "$existing_meta")"
  rm -f "$existing_meta"
  if [[ "$existing_dmg_sha" != "$dmg_sha" || "$existing_zip_sha" != "$zip_sha" \
     || -z "$existing_dmg_name" || -z "$existing_zip_name" ]]; then
    fail "Immutable release $RELEASE_VERSION already exists in S3 with different assets or checksums; bump the version instead of overwriting."
  fi
  # Reuse the already-published immutable S3 filenames when bytes are identical
  # (for example, republishing a legacy-named version after enabling ARTIFACT_NAME).
  dmg_name="$existing_dmg_name"
  zip_name="$existing_zip_name"
else
  rm -f "$existing_meta"
  if aws s3api head-object --bucket "$RELEASE_BUCKET" --key "${prefix}/${RELEASE_VERSION}/${dmg_name}" > /dev/null 2>&1 \
     || aws s3api head-object --bucket "$RELEASE_BUCKET" --key "${prefix}/${RELEASE_VERSION}/${zip_name}" > /dev/null 2>&1; then
    fail "Immutable release assets already exist under ${prefix}/${RELEASE_VERSION}/ without release-metadata.json; bump the version instead of overwriting."
  fi
  aws s3 cp "$dmg" "$base/$RELEASE_VERSION/$dmg_name" \
    --cache-control "$immutable" --content-type "$dmg_type" --only-show-errors
  aws s3 cp "$zip" "$base/$RELEASE_VERSION/$zip_name" \
    --cache-control "$immutable" --content-type application/zip --only-show-errors
  aws s3 cp "$checksums_file" "$base/$RELEASE_VERSION/SHA256SUMS.txt" \
    --cache-control "$immutable" --content-type 'text/plain; charset=utf-8' --only-show-errors
  aws s3 cp "$release_dir/release-metadata.json" "$base/$RELEASE_VERSION/release-metadata.json" \
    --cache-control "$immutable" --content-type application/json --only-show-errors
fi

if [[ "$update_latest" != true ]]; then
  exit 0
fi

dmg_asset_key="${platform_arch}-dmg"
zip_asset_key="${platform_arch}-zip"

jq -n \
  --arg app_slug "$APP_SLUG" \
  --arg app_name "$APP_NAME" \
  --arg release_title "$release_title" \
  --arg channel "$CHANNEL" \
  --arg platform "$PLATFORM" \
  --arg arch "$ARCH" \
  --arg tag "$RELEASE_TAG" \
  --arg version "$RELEASE_VERSION" \
  --argjson prerelease "$RELEASE_PRERELEASE" \
  --arg pub_date "$pub_date" \
  --arg base "$public_base" \
  --arg latest_dmg "$latest_dmg" \
  --arg dmg_key "$dmg_asset_key" \
  --arg zip_key "$zip_asset_key" \
  --arg dmg "$dmg_name" \
  --arg zip "$zip_name" \
  --arg dmg_sha "$dmg_sha" \
  --arg zip_sha "$zip_sha" \
  --argjson zip_size "$zip_size" \
  '{
    app_slug: $app_slug,
    app_name: $app_name,
    release_title: $release_title,
    channel: $channel,
    platform: $platform,
    arch: $arch,
    tag: $tag,
    version: $version,
    prerelease: $prerelease,
    pub_date: $pub_date,
    assets: {
      ($dmg_key): {
        filename: $dmg,
        url: ($base + "/" + ($version | @uri) + "/" + ($dmg | @uri)),
        latest_url: ($base + "/latest/" + ($latest_dmg | @uri)),
        sha256: $dmg_sha
      },
      ($zip_key): {
        filename: $zip,
        url: ($base + "/" + ($version | @uri) + "/" + ($zip | @uri)),
        sha256: $zip_sha,
        size: $zip_size
      }
    }
  }' > "$release_dir/latest.json"

jq -n \
  --arg version "$RELEASE_VERSION" \
  --arg release_title "$release_title" \
  --arg base "$public_base" \
  --arg zip "$zip_name" \
  --arg zip_sha "$zip_sha" \
  --arg pub_date "$pub_date" \
  --argjson size "$zip_size" \
  '{
    currentRelease: $version,
    releases: [
      {
        version: $version,
        updateTo: {
          version: $version,
          url: ($base + "/" + ($version | @uri) + "/" + ($zip | @uri)),
          name: $release_title,
          pub_date: $pub_date,
          sha256: $zip_sha,
          size: $size
        }
      }
    ]
  }' > "$release_dir/RELEASES.json"

aws s3 cp "$dmg" "$base/latest/$latest_dmg" \
  --cache-control "$short_cache" --content-type "$dmg_type" \
  --content-disposition "attachment; filename=\"$dmg_name\"" --only-show-errors
aws s3 cp "$release_dir/latest.json" "$base/latest/latest.json" \
  --cache-control "$short_cache" --content-type application/json --only-show-errors
aws s3 cp "$release_dir/RELEASES.json" "$base/latest/RELEASES.json" \
  --cache-control "$short_cache" --content-type application/json --only-show-errors

invalidation_paths=("/${prefix}/latest/*")
if [[ -n "$LEGACY_LATEST_PREFIX" ]]; then
  legacy_base="s3://${RELEASE_BUCKET}/${LEGACY_LATEST_PREFIX}"
  aws s3 cp "$dmg" "${legacy_base}/${LEGACY_LATEST_DMG}" \
    --cache-control "$short_cache" --content-type "$dmg_type" \
    --content-disposition "attachment; filename=\"$dmg_name\"" --only-show-errors
  aws s3 cp "$release_dir/latest.json" "${legacy_base}/latest.json" \
    --cache-control "$short_cache" --content-type application/json --only-show-errors
  aws s3 cp "$release_dir/RELEASES.json" "${legacy_base}/RELEASES.json" \
    --cache-control "$short_cache" --content-type application/json --only-show-errors
  invalidation_paths+=("/${LEGACY_LATEST_PREFIX}/*")
fi

aws cloudfront create-invalidation \
  --distribution-id "$RELEASE_DISTRIBUTION" \
  --paths "${invalidation_paths[@]}"
