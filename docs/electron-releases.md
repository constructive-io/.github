# Electron Release Naming & Publishing Standard

All Constructive Electron apps share one collision-free release pipeline defined in `electron-apps.json` and the reusable workflows in `.github/workflows/`:

- `macos-electron-release.yml` — signs, notarizes, stages canonical artifacts, and creates a draft GitHub Release.
- `publish-electron-release-s3.yml` — publishes immutable versioned assets and refreshes `latest/` pointers on S3 + CloudFront.
- `rollback-electron-release-s3.yml` — atomically repoints `latest/` to an earlier immutable version in S3.

## Registered Apps (`electron-apps.json`)

| `app_slug` | Repository | `bundle_id` | `app_name` | `artifact_name` | `tag_prefix` |
| --- | --- | --- | --- | --- | --- |
| `desktop` | `constructive-io/constructive-desktop` | `io.constructive.desktop` | `Constructive Desktop` | `Constructive-Desktop` | `v` |
| `studio` | `constructive-io/constructive-studio` | `io.constructive.studio` | `Constructive Studio` | `Constructive-Studio` | `v` |
| `decryption` | `constructive-io/decryption` | `io.constructive.decryption` | `Decryption by Constructive` | `Decryption` | `app-v` |
| `wavegrid` | `constructive-io/wavegrid` | `io.constructive.wavegrid` | `Wavegrid Desktop` | `Wavegrid-Desktop` | `v` |

`verify-electron-app.sh` enforces unique `repository`, `bundle_id` (`io.constructive.*`), and URL-safe `artifact_name` (`^[A-Za-z0-9][A-Za-z0-9-]*$`) across the manifest and verifies the calling repository owns the requested `app_slug`.

## Naming Standard

### 1. Git Tags & Channels
- **Tag format**: `<tag_prefix><semver>` (e.g. `v0.1.0-beta.37`, `v1.0.0`, `app-v0.1.1`).
- **`stable` channel**: non-prerelease SemVer only (no `-prerelease` segment, GitHub Release `isPrerelease: false`).
- **`beta` channel**: prerelease SemVer only (must contain `-prerelease`, e.g. `-beta.1`, GitHub Release `isPrerelease: true`).
- Both `macos-electron-release.yml`, `publish-electron-release-s3.yml`, and `rollback-electron-release-s3.sh` reject mismatched channel/prerelease combinations.

### 2. GitHub Release Titles
- **Format**: `<app_name> v<version>`
  - Example: `Constructive Desktop v0.1.0-beta.37`, `Decryption by Constructive v0.1.1`, `Constructive Studio v0.1.0`, `Wavegrid Desktop v0.1.0`.
- `macos-electron-release.yml` always derives the release title from `electron-apps.json`'s `app_name` (and enforces it on draft re-runs).
- `RELEASES.json` sets `updateTo.name` to `<app_name> v<version>`, and `release-metadata.json` / `latest.json` record both `app_name` and `release_title`.

### 3. Artifact Filenames (GitHub Releases & S3)
Every macOS release uploads three space-free, URL-safe files staged by `scripts/stage-electron-artifacts.sh`:
- `<artifact_name>-<version>-<platform>-<arch>.dmg` (e.g. `Constructive-Desktop-0.1.0-beta.37-darwin-arm64.dmg`)
- `<artifact_name>-<version>-<platform>-<arch>.zip` (e.g. `Constructive-Desktop-0.1.0-beta.37-darwin-arm64.zip`)
- `SHA256SUMS.txt` — SHA-256 checksums referencing those exact filenames so `shasum -a 256 -c SHA256SUMS.txt` works identically on GitHub Releases and S3 downloads (avoiding GitHub's space-to-dot filename mangling).

When `publish-electron-release-s3.sh` publishes a legacy pre-standardization GitHub Release (such as Desktop `<= v0.1.0-beta.36`), it verifies any existing `SHA256SUMS.txt` first and then normalizes the S3 filenames to `<artifact_name>-<version>-<platform>-<arch>.{dmg,zip}`.

### 4. S3 & CloudFront Layout
Bucket / CDN host: `releases.constructive.zone` (CloudFront distribution `E2SR9R68HFPE5E`).

- **Immutable versioned prefix** (`Cache-Control: public, max-age=31536000, immutable`):
  ```
  <app_slug>/<channel>/<platform>-<arch>/<version>/
    <artifact_name>-<version>-<platform>-<arch>.dmg
    <artifact_name>-<version>-<platform>-<arch>.zip
    SHA256SUMS.txt
    release-metadata.json
  ```
- **Mutable latest prefix** (`Cache-Control: public, max-age=60`, invalidated via `/<app_slug>/<channel>/<platform>-<arch>/latest/*`):
  ```
  <app_slug>/<channel>/<platform>-<arch>/latest/
    <app_slug>-latest.dmg       (Content-Disposition: attachment; filename="<canonical_dmg>")
    latest.json
    RELEASES.json               (Squirrel.Mac feed pointing to the immutable versioned ZIP)
  ```
- **Update feed URL baked into builds**:
  `https://releases.constructive.zone/<app_slug>/<channel>/<platform>-<arch>/latest/RELEASES.json`

## Transitioning Existing Constructive Desktop Releases

Existing Constructive Desktop releases (`v0.1.0-beta.1` through `v0.1.0-beta.36`) were built before this standard:
1. Their GitHub Release titles are bare tags (e.g. `v0.1.0-beta.36` instead of `Constructive Desktop v0.1.0-beta.36`).
2. Their S3 assets were published to the flat legacy prefix `desktop/<tag>/` and `desktop/latest/` (`Constructive.Desktop-arm64.dmg`, `RELEASES.json`, `latest.json`).
3. Installed Desktop clients on `<= v0.1.0-beta.36` have their baked `update-feed.json` pointing at `https://releases.constructive.zone/desktop/latest/RELEASES.json`.

### Zero-Downtime Cutover Plan
1. **Migrate `constructive-desktop` workflows** to call `macos-electron-release.yml` and `publish-electron-release-s3.yml` with `app_slug: desktop`, `channel: beta`, and `mirror_legacy_latest: true`.
2. **How `mirror_legacy_latest: true` bridges existing users**:
   - New Desktop builds bake the canonical feed URL `https://releases.constructive.zone/desktop/beta/darwin-arm64/latest/RELEASES.json`.
   - On publish (and rollback), `publish-electron-release-s3.sh` writes the canonical versioned assets under `desktop/beta/darwin-arm64/<version>/` and `desktop/beta/darwin-arm64/latest/`, AND mirrors `RELEASES.json`, `latest.json`, and `Constructive.Desktop-arm64.dmg` to `desktop/latest/` (pointing `updateTo.url` at the new immutable canonical ZIP) and invalidates both `/desktop/beta/darwin-arm64/latest/*` and `/desktop/latest/*`.
   - Existing users on `<= v0.1.0-beta.36` auto-update seamlessly onto the new build, which switches them to the canonical feed URL on restart.
3. **Retire the legacy bridge**: Once active users have updated past the first standardized release, set `mirror_legacy_latest: false` in `constructive-desktop` and remove `legacy_latest` from `electron-apps.json`.
4. **Normalize historical GitHub Release titles (optional, safe dry-run default)**:
   ```bash
   node scripts/normalize-release-titles.mjs --app-slug desktop
   node scripts/normalize-release-titles.mjs --app-slug desktop --apply
   ```
   (Same for `--app-slug decryption` to normalize `Decryption App v0.1.0` -> `Decryption by Constructive v0.1.0`.)

## AWS IAM OIDC Note

The default IAM OIDC role (`arn:aws:iam::998089564943:role/constructive-desktop-release-uploader`) must have:
- Trust policy `sub` subjects allowing the calling repos (`repo:constructive-io/constructive-desktop:*`, `repo:constructive-io/decryption:*`, `repo:constructive-io/constructive-studio:*`, `repo:constructive-io/wavegrid:*`, and `repo:constructive-io/.github:ref:refs/heads/main` for dispatch rollbacks).
- S3 `PutObject` / `GetObject` / `ListBucket` permissions on `releases.constructive.zone` covering `<app_slug>/*` (plus `desktop/latest/*` while the Desktop bridge is active) and CloudFront `CreateInvalidation` on `E2SR9R68HFPE5E`.
