#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

: "${APP_SLUG:?APP_SLUG is required}"
: "${CHANNEL:?CHANNEL is required}"
: "${TARGET_VERSION:?TARGET_VERSION is required}"
: "${RELEASE_BUCKET:?RELEASE_BUCKET is required}"
: "${RELEASE_DISTRIBUTION:?RELEASE_DISTRIBUTION is required}"

[[ "$APP_SLUG" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "Invalid APP_SLUG '$APP_SLUG'"
[[ "$CHANNEL" =~ ^(stable|beta)$ ]] || fail "Invalid CHANNEL '$CHANNEL'"
[[ "$TARGET_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] || fail "Invalid TARGET_VERSION '$TARGET_VERSION' (pass semver without tag prefix, e.g. 0.1.0-beta.35)"
[[ "$RELEASE_BUCKET" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Invalid RELEASE_BUCKET '$RELEASE_BUCKET'"
[[ "$RELEASE_DISTRIBUTION" =~ ^[A-Z0-9]+$ ]] || fail "Invalid RELEASE_DISTRIBUTION '$RELEASE_DISTRIBUTION'"

workdir="$(mktemp -d "${RUNNER_TEMP:-/tmp}/electron-rollback.XXXXXX")"
trap 'rm -rf "$workdir"' EXIT

prefix="${APP_SLUG}/${CHANNEL}/darwin-arm64"
base="s3://${RELEASE_BUCKET}/${prefix}"
public_base="https://${RELEASE_BUCKET}/${prefix}"
version_prefix="${prefix}/${TARGET_VERSION}/"
latest_dmg="${APP_SLUG}-latest.dmg"
short_cache='public, max-age=60'
dmg_type='application/x-apple-diskimage'

metadata_file="$workdir/release-metadata.json"

if aws s3 cp "$base/$TARGET_VERSION/release-metadata.json" "$metadata_file" --only-show-errors 2>/dev/null; then
  tag="$(jq -r '.tag' "$metadata_file")"
  prerelease="$(jq -r '.prerelease' "$metadata_file")"
  pub_date="$(jq -r '.pub_date' "$metadata_file")"
  dmg_name="$(jq -r '.dmg.filename' "$metadata_file")"
  dmg_sha="$(jq -r '.dmg.sha256' "$metadata_file")"
  zip_name="$(jq -r '.zip.filename' "$metadata_file")"
  zip_sha="$(jq -r '.zip.sha256' "$metadata_file")"
  zip_size="$(jq -r '.zip.size' "$metadata_file")"

  aws s3api head-object --bucket "$RELEASE_BUCKET" --key "${version_prefix}${dmg_name}" > /dev/null \
    || fail "Rollback target DMG missing in S3: ${version_prefix}${dmg_name}"
  aws s3api head-object --bucket "$RELEASE_BUCKET" --key "${version_prefix}${zip_name}" > /dev/null \
    || fail "Rollback target ZIP missing in S3: ${version_prefix}${zip_name}"
else
  # Fallback for immutable versioned releases published without release-metadata.json.
  listing="$(aws s3api list-objects-v2 --bucket "$RELEASE_BUCKET" --prefix "$version_prefix")"
  dmg_count="$(jq '[.Contents[]? | select(.Key | endswith(".dmg"))] | length' <<< "$listing")"
  zip_count="$(jq '[.Contents[]? | select(.Key | endswith(".zip"))] | length' <<< "$listing")"
  if [[ "$dmg_count" -ne 1 || "$zip_count" -ne 1 ]]; then
    fail "Rollback target s3://${RELEASE_BUCKET}/${version_prefix} must contain exactly one DMG and one ZIP (found ${dmg_count} DMG, ${zip_count} ZIP)."
  fi

  dmg_key="$(jq -r '[.Contents[] | select(.Key | endswith(".dmg"))][0].Key' <<< "$listing")"
  zip_key="$(jq -r '[.Contents[] | select(.Key | endswith(".zip"))][0].Key' <<< "$listing")"
  zip_size="$(jq -r '[.Contents[] | select(.Key | endswith(".zip"))][0].Size' <<< "$listing")"
  pub_date="$(jq -r '[.Contents[] | select(.Key | endswith(".zip"))][0].LastModified' <<< "$listing")"
  dmg_name="${dmg_key##*/}"
  zip_name="${zip_key##*/}"

  checksums_file="$workdir/SHA256SUMS.txt"
  aws s3 cp "$base/$TARGET_VERSION/SHA256SUMS.txt" "$checksums_file" --only-show-errors \
    || fail "Neither release-metadata.json nor SHA256SUMS.txt found under s3://${RELEASE_BUCKET}/${version_prefix}"

  dmg_sha="$(awk -v f="$dmg_name" '$2 == f { print $1; exit }' "$checksums_file")"
  zip_sha="$(awk -v f="$zip_name" '$2 == f { print $1; exit }' "$checksums_file")"
  [[ "$dmg_sha" =~ ^[[:xdigit:]]{64}$ && "$zip_sha" =~ ^[[:xdigit:]]{64}$ ]] \
    || fail "SHA256SUMS.txt under ${version_prefix} is missing valid SHA-256 entries for $dmg_name and $zip_name"

  tag="${TAG_PREFIX:-v}${TARGET_VERSION}"
  if [[ "$TARGET_VERSION" == *-* ]]; then
    prerelease=true
  else
    prerelease=false
  fi
fi

jq -n \
  --arg app_slug "$APP_SLUG" \
  --arg channel "$CHANNEL" \
  --arg tag "$tag" \
  --arg version "$TARGET_VERSION" \
  --argjson prerelease "$prerelease" \
  --arg pub_date "$pub_date" \
  --arg base "$public_base" \
  --arg latest_dmg "$latest_dmg" \
  --arg dmg "$dmg_name" \
  --arg zip "$zip_name" \
  --arg dmg_sha "$dmg_sha" \
  --arg zip_sha "$zip_sha" \
  --argjson zip_size "$zip_size" \
  '{
    app_slug: $app_slug,
    channel: $channel,
    tag: $tag,
    version: $version,
    prerelease: $prerelease,
    pub_date: $pub_date,
    assets: {
      "darwin-arm64-dmg": {
        filename: $dmg,
        url: ($base + "/" + ($version | @uri) + "/" + ($dmg | @uri)),
        latest_url: ($base + "/latest/" + ($latest_dmg | @uri)),
        sha256: $dmg_sha
      },
      "darwin-arm64-zip": {
        filename: $zip,
        url: ($base + "/" + ($version | @uri) + "/" + ($zip | @uri)),
        sha256: $zip_sha,
        size: $zip_size
      }
    }
  }' > "$workdir/latest.json"

jq -n \
  --arg version "$TARGET_VERSION" \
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
          name: $version,
          pub_date: $pub_date,
          sha256: $zip_sha,
          size: $size
        }
      }
    ]
  }' > "$workdir/RELEASES.json"

aws s3 cp "$base/$TARGET_VERSION/$dmg_name" "$base/latest/$latest_dmg" \
  --metadata-directive REPLACE \
  --cache-control "$short_cache" \
  --content-type "$dmg_type" \
  --content-disposition "attachment; filename=\"$dmg_name\"" \
  --only-show-errors
aws s3 cp "$workdir/latest.json" "$base/latest/latest.json" \
  --cache-control "$short_cache" --content-type application/json --only-show-errors
aws s3 cp "$workdir/RELEASES.json" "$base/latest/RELEASES.json" \
  --cache-control "$short_cache" --content-type application/json --only-show-errors
aws cloudfront create-invalidation \
  --distribution-id "$RELEASE_DISTRIBUTION" \
  --paths "/${prefix}/latest/*"
