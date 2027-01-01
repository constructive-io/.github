#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

manifest=''
app_slug=''
channel='stable'
calling_repo=''
release_bucket_override=''
cloudfront_override=''
tag_prefix_override=''
allow_org_github=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest) manifest=$2; shift 2 ;;
    --app-slug) app_slug=$2; shift 2 ;;
    --channel) channel=$2; shift 2 ;;
    --calling-repo) calling_repo=$2; shift 2 ;;
    --release-bucket) release_bucket_override=$2; shift 2 ;;
    --cloudfront-distribution-id) cloudfront_override=$2; shift 2 ;;
    --tag-prefix) tag_prefix_override=$2; shift 2 ;;
    --allow-org-github) allow_org_github=true; shift ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ -n "$manifest" && -f "$manifest" ]] || fail "Manifest not found: ${manifest:-<empty>}"
[[ "$app_slug" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "Invalid app_slug '$app_slug': must match ^[a-z0-9][a-z0-9-]*$"
[[ -n "$calling_repo" ]] || fail "calling_repo is required"

# Verify manifest integrity: unique repositories and unique io.constructive.* bundle IDs.
if ! jq -e '
  (.apps | type == "object")
  and (.channels | type == "array" and length > 0)
  and ((.apps | to_entries | map(.value.repository) | length) == (.apps | to_entries | map(.value.repository) | unique | length))
  and ((.apps | to_entries | map(.value.bundle_id) | length) == (.apps | to_entries | map(.value.bundle_id) | unique | length))
  and (.apps | to_entries | all(.value.bundle_id | startswith("io.constructive.")))
' "$manifest" > /dev/null; then
  fail "electron-apps.json failed integrity check (duplicate repository/bundle_id or non-io.constructive.* bundle_id)"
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
manifest_tag_prefix="$(jq -r --arg slug "$app_slug" '.apps[$slug].tag_prefix // "v"' "$manifest")"
manifest_bucket="$(jq -r '.release_bucket' "$manifest")"
manifest_distribution="$(jq -r '.cloudfront_distribution_id' "$manifest")"

if [[ "$calling_repo" != "$expected_repo" ]]; then
  if [[ "$allow_org_github" == true && "$calling_repo" == "constructive-io/.github" ]]; then
    :
  else
    fail "Repository '$calling_repo' is not authorized for app_slug '$app_slug' (manifest maps '$app_slug' to '$expected_repo')."
  fi
fi

release_bucket="${release_bucket_override:-$manifest_bucket}"
cloudfront_distribution_id="${cloudfront_override:-$manifest_distribution}"
tag_prefix="${tag_prefix_override:-$manifest_tag_prefix}"

[[ "$release_bucket" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Invalid release_bucket '$release_bucket'"
[[ "$cloudfront_distribution_id" =~ ^[A-Z0-9]+$ ]] || fail "Invalid cloudfront_distribution_id '$cloudfront_distribution_id'"
[[ -n "$tag_prefix" && "$tag_prefix" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Invalid tag_prefix '$tag_prefix'"

update_feed_url="https://${release_bucket}/${app_slug}/${channel}/darwin-arm64/latest/RELEASES.json"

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
emit tag_prefix "$tag_prefix"
emit release_bucket "$release_bucket"
emit cloudfront_distribution_id "$cloudfront_distribution_id"
emit update_feed_url "$update_feed_url"
