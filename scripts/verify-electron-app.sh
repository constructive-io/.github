#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

manifest=''
app_slug=''
app_name_override=''
channel='stable'
platform='darwin'
arch='arm64'
calling_repo=''
release_bucket_override=''
cloudfront_override=''
tag_prefix_override=''
allow_org_github=false
mirror_legacy_latest=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest) manifest=$2; shift 2 ;;
    --app-slug) app_slug=$2; shift 2 ;;
    --app-name) app_name_override=$2; shift 2 ;;
    --channel) channel=$2; shift 2 ;;
    --platform) platform=$2; shift 2 ;;
    --arch) arch=$2; shift 2 ;;
    --calling-repo) calling_repo=$2; shift 2 ;;
    --release-bucket) release_bucket_override=$2; shift 2 ;;
    --cloudfront-distribution-id) cloudfront_override=$2; shift 2 ;;
    --tag-prefix) tag_prefix_override=$2; shift 2 ;;
    --allow-org-github) allow_org_github=true; shift ;;
    --mirror-legacy-latest) mirror_legacy_latest=true; shift ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ -n "$manifest" && -f "$manifest" ]] || fail "Manifest not found: ${manifest:-<empty>}"
[[ "$app_slug" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "Invalid app_slug '$app_slug': must match ^[a-z0-9][a-z0-9-]*$"
[[ "$platform" =~ ^(darwin|win32|linux)$ ]] || fail "Invalid platform '$platform': must be darwin, win32, or linux"
[[ "$arch" =~ ^(arm64|x64|universal)$ ]] || fail "Invalid arch '$arch': must be arm64, x64, or universal"
[[ -n "$calling_repo" ]] || fail "calling_repo is required"

# Verify manifest integrity: unique repositories, unique io.constructive.* bundle IDs,
# non-empty app_name, unique URL-safe artifact_name, and valid optional legacy_latest.
if ! jq -e '
  (.apps | type == "object")
  and (.channels | type == "array" and length > 0)
  and ((.apps | to_entries | map(.value.repository) | length) == (.apps | to_entries | map(.value.repository) | unique | length))
  and ((.apps | to_entries | map(.value.bundle_id) | length) == (.apps | to_entries | map(.value.bundle_id) | unique | length))
  and ((.apps | to_entries | map(.value.artifact_name) | length) == (.apps | to_entries | map(.value.artifact_name) | unique | length))
  and (.apps | to_entries | all(.value.bundle_id | startswith("io.constructive.")))
  and (.apps | to_entries | all(.value.app_name | type == "string" and length > 0))
  and (.apps | to_entries | all(.value.artifact_name | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9-]*$")))
  and (.apps | to_entries | all(
    (.value.legacy_latest == null) or (
      (.value.legacy_latest | type == "object")
      and (.value.legacy_latest.channel | type == "string" and length > 0)
      and (.value.legacy_latest.prefix | type == "string" and test("^[a-z0-9][a-z0-9/-]*[a-z0-9]$"))
      and (.value.legacy_latest.dmg_filename | type == "string" and test("^[A-Za-z0-9._-]+\\.dmg$"))
    )
  ))
' "$manifest" > /dev/null; then
  fail "electron-apps.json failed integrity check (duplicate repository/bundle_id/artifact_name, invalid artifact_name/legacy_latest, or non-io.constructive.* bundle_id)"
fi

if ! jq -e --arg channel "$channel" '.channels | index($channel) != null' "$manifest" > /dev/null; then
  allowed="$(jq -r '.channels | join(", ")' "$manifest")"
  fail "Invalid channel '$channel'. Allowed channels: $allowed"
fi

if ! jq -e --arg slug "$app_slug" '.apps | has($slug)' "$manifest" > /dev/null; then
  known="$(jq -r '.apps | keys | join(", ")' "$manifest")"
  fail "Unknown app_slug '$app_slug'. Registered slugs in electron-apps.json: $known"
fi

expected_repo="$(jq -r --arg slug "$app_slug" '.apps[$slug].repository' "$manifest")"
bundle_id="$(jq -r --arg slug "$app_slug" '.apps[$slug].bundle_id' "$manifest")"
manifest_app_name="$(jq -r --arg slug "$app_slug" '.apps[$slug].app_name' "$manifest")"
manifest_artifact_name="$(jq -r --arg slug "$app_slug" '.apps[$slug].artifact_name' "$manifest")"
manifest_tag_prefix="$(jq -r --arg slug "$app_slug" '.apps[$slug].tag_prefix // "v"' "$manifest")"
manifest_bucket="$(jq -r '.release_bucket' "$manifest")"
manifest_distribution="$(jq -r '.cloudfront_distribution_id' "$manifest")"

if [[ -n "$app_name_override" && "$app_name_override" != "$manifest_app_name" ]]; then
  fail "app_name '$app_name_override' does not match manifest app_name '$manifest_app_name' for app_slug '$app_slug'."
fi

if [[ "$calling_repo" != "$expected_repo" ]]; then
  if [[ "$allow_org_github" == true && "$calling_repo" == "constructive-io/.github" ]]; then
    :
  else
    fail "Repository '$calling_repo' is not authorized for app_slug '$app_slug' (manifest maps '$app_slug' to '$expected_repo')."
  fi
fi

legacy_latest_prefix=''
legacy_latest_dmg=''
if [[ "$mirror_legacy_latest" == true ]]; then
  if ! jq -e --arg slug "$app_slug" '.apps[$slug].legacy_latest != null' "$manifest" > /dev/null; then
    fail "mirror_legacy_latest requested for '$app_slug', but no legacy_latest transition config exists in electron-apps.json."
  fi
  legacy_channel="$(jq -r --arg slug "$app_slug" '.apps[$slug].legacy_latest.channel' "$manifest")"
  if [[ "$channel" != "$legacy_channel" ]]; then
    fail "mirror_legacy_latest for '$app_slug' is only permitted on channel '$legacy_channel' (got '$channel')."
  fi
  legacy_latest_prefix="$(jq -r --arg slug "$app_slug" '.apps[$slug].legacy_latest.prefix' "$manifest")"
  legacy_latest_dmg="$(jq -r --arg slug "$app_slug" '.apps[$slug].legacy_latest.dmg_filename' "$manifest")"
fi

release_bucket="${release_bucket_override:-$manifest_bucket}"
cloudfront_distribution_id="${cloudfront_override:-$manifest_distribution}"
tag_prefix="${tag_prefix_override:-$manifest_tag_prefix}"

[[ "$release_bucket" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Invalid release_bucket '$release_bucket'"
[[ "$cloudfront_distribution_id" =~ ^[A-Z0-9]+$ ]] || fail "Invalid cloudfront_distribution_id '$cloudfront_distribution_id'"
[[ -n "$tag_prefix" && "$tag_prefix" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Invalid tag_prefix '$tag_prefix'"

update_feed_url="https://${release_bucket}/${app_slug}/${channel}/${platform}-${arch}/latest/RELEASES.json"

emit() {
  local key=$1 value=$2
  printf '%s=%s\n' "$key" "$value"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
}

emit repository "$expected_repo"
emit bundle_id "$bundle_id"
emit app_name "$manifest_app_name"
emit artifact_name "$manifest_artifact_name"
emit tag_prefix "$tag_prefix"
emit platform "$platform"
emit arch "$arch"
emit release_bucket "$release_bucket"
emit cloudfront_distribution_id "$cloudfront_distribution_id"
emit update_feed_url "$update_feed_url"
emit legacy_latest_prefix "$legacy_latest_prefix"
emit legacy_latest_dmg "$legacy_latest_dmg"
