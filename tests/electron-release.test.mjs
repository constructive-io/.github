import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(fileURLToPath(new URL('..', import.meta.url)));
const manifestPath = path.join(repoRoot, 'electron-apps.json');
const verifyScript = path.join(repoRoot, 'scripts/verify-electron-app.sh');
const signingScript = path.join(repoRoot, 'scripts/macos-release-signing.sh');
const publishScript = path.join(repoRoot, 'scripts/publish-electron-release-s3.sh');
const rollbackScript = path.join(repoRoot, 'scripts/rollback-electron-release-s3.sh');
const { selectLatestReleaseTag } = await import(
  new URL('../scripts/select-latest-release.mjs', import.meta.url)
);

test('electron-apps.json registers all four apps with unique repos and io.constructive.* bundle IDs', () => {
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  assert.equal(manifest.release_bucket, 'releases.constructive.zone');
  assert.equal(manifest.cloudfront_distribution_id, 'E2SR9R68HFPE5E');
  assert.deepEqual(manifest.channels, ['stable', 'beta']);

  const slugs = Object.keys(manifest.apps).sort();
  assert.deepEqual(slugs, ['decryption', 'desktop', 'studio', 'wavegrid']);

  const repos = new Set();
  const bundleIds = new Set();
  for (const [slug, app] of Object.entries(manifest.apps)) {
    assert.match(slug, /^[a-z0-9][a-z0-9-]*$/);
    assert.match(app.repository, /^constructive-io\/[a-z0-9._-]+$/);
    assert.equal(app.bundle_id, `io.constructive.${slug}`);
    assert.ok(!repos.has(app.repository), `duplicate repository: ${app.repository}`);
    assert.ok(!bundleIds.has(app.bundle_id), `duplicate bundle_id: ${app.bundle_id}`);
    repos.add(app.repository);
    bundleIds.add(app.bundle_id);
  }
});

test('verify-electron-app.sh authorizes matching repo and emits collision-free feed URL', () => {
  const res = spawnSync(
    'bash',
    [
      verifyScript,
      '--manifest',
      manifestPath,
      '--app-slug',
      'decryption',
      '--channel',
      'beta',
      '--calling-repo',
      'constructive-io/decryption',
    ],
    { encoding: 'utf8' },
  );
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /^bundle_id=io\.constructive\.decryption$/m);
  assert.match(res.stdout, /^tag_prefix=app-v$/m);
  assert.match(
    res.stdout,
    /^update_feed_url=https:\/\/releases\.constructive\.zone\/decryption\/beta\/darwin-arm64\/latest\/RELEASES\.json$/m,
  );
});

test('verify-electron-app.sh blocks cross-repo spoofing, unknown slugs, bad channels, and tampered manifests', () => {
  const spoof = spawnSync(
    'bash',
    [
      verifyScript,
      '--manifest',
      manifestPath,
      '--app-slug',
      'desktop',
      '--channel',
      'stable',
      '--calling-repo',
      'constructive-io/decryption',
    ],
    { encoding: 'utf8' },
  );
  assert.notEqual(spoof.status, 0);
  assert.match(spoof.stderr, /not authorized for app_slug 'desktop'/);

  const orgRepoWithoutFlag = spawnSync(
    'bash',
    [
      verifyScript,
      '--manifest',
      manifestPath,
      '--app-slug',
      'desktop',
      '--channel',
      'stable',
      '--calling-repo',
      'constructive-io/.github',
    ],
    { encoding: 'utf8' },
  );
  assert.notEqual(orgRepoWithoutFlag.status, 0);

  const orgRepoWithFlag = spawnSync(
    'bash',
    [
      verifyScript,
      '--manifest',
      manifestPath,
      '--app-slug',
      'desktop',
      '--channel',
      'stable',
      '--calling-repo',
      'constructive-io/.github',
      '--allow-org-github',
    ],
    { encoding: 'utf8' },
  );
  assert.equal(orgRepoWithFlag.status, 0, orgRepoWithFlag.stderr);

  const badSlug = spawnSync(
    'bash',
    [
      verifyScript,
      '--manifest',
      manifestPath,
      '--app-slug',
      '../desktop',
      '--channel',
      'stable',
      '--calling-repo',
      'constructive-io/constructive-desktop',
    ],
    { encoding: 'utf8' },
  );
  assert.notEqual(badSlug.status, 0);

  const badChannel = spawnSync(
    'bash',
    [
      verifyScript,
      '--manifest',
      manifestPath,
      '--app-slug',
      'studio',
      '--channel',
      'nightly',
      '--calling-repo',
      'constructive-io/constructive-studio',
    ],
    { encoding: 'utf8' },
  );
  assert.notEqual(badChannel.status, 0);
  assert.match(badChannel.stderr, /Invalid channel 'nightly'/);

  const dir = mkdtempSync(path.join(tmpdir(), 'manifest-tamper-'));
  try {
    const tampered = JSON.parse(readFileSync(manifestPath, 'utf8'));
    tampered.apps.studio.bundle_id = tampered.apps.desktop.bundle_id;
    const tamperedPath = path.join(dir, 'electron-apps.json');
    writeFileSync(tamperedPath, JSON.stringify(tampered));
    const dupCheck = spawnSync(
      'bash',
      [
        verifyScript,
        '--manifest',
        tamperedPath,
        '--app-slug',
        'desktop',
        '--channel',
        'stable',
        '--calling-repo',
        'constructive-io/constructive-desktop',
      ],
      { encoding: 'utf8' },
    );
    assert.notEqual(dupCheck.status, 0);
    assert.match(dupCheck.stderr, /integrity check/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('publish-electron-release-s3.sh publishes immutable versioned assets and invalidates only app/channel latest/*', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'electron-s3-pub-'));
  const dmg = 'Constructive.Studio-1.2.3-arm64.dmg';
  const zip = 'Constructive.Studio-darwin-arm64-1.2.3.zip';
  const bucket = 'releases.constructive.zone';
  try {
    writeFileSync(path.join(dir, dmg), 'dmg-payload');
    writeFileSync(path.join(dir, zip), 'zip-payload-bytes');

    const res = spawnSync(
      'bash',
      [
        '-c',
        'aws() { if [[ "$1" == "s3" && "$2" == "cp" && "$3" == s3://*/release-metadata.json ]]; then return 1; fi; if [[ "$1" == "s3api" && "$2" == "head-object" ]]; then return 1; fi; printf "%s\\n" "$*"; }; export -f aws; exec bash "$@"',
        'publish-electron-release-s3',
        publishScript,
        dir,
        'true',
      ],
      {
        encoding: 'utf8',
        env: {
          ...process.env,
          APP_SLUG: 'studio',
          CHANNEL: 'stable',
          RELEASE_VERSION: '1.2.3',
          RELEASE_TAG: 'v1.2.3',
          RELEASE_PRERELEASE: 'false',
          RELEASE_BUCKET: bucket,
          RELEASE_DISTRIBUTION: 'E2SR9R68HFPE5E',
          RELEASE_PUB_DATE: '2027-01-01T00:00:00Z',
        },
      },
    );
    assert.equal(res.status, 0, res.stderr);

    const base = `s3://${bucket}/studio/stable/darwin-arm64`;
    const immutable = '--cache-control public, max-age=31536000, immutable';
    const shortCache = '--cache-control public, max-age=60';
    const dmgType = '--content-type application/x-apple-diskimage';

    assert.deepEqual(res.stdout.trim().split('\n'), [
      `s3 cp ${dir}/${dmg} ${base}/1.2.3/${dmg} ${immutable} ${dmgType} --only-show-errors`,
      `s3 cp ${dir}/${zip} ${base}/1.2.3/${zip} ${immutable} --content-type application/zip --only-show-errors`,
      `s3 cp ${dir}/SHA256SUMS.txt ${base}/1.2.3/SHA256SUMS.txt ${immutable} --content-type text/plain; charset=utf-8 --only-show-errors`,
      `s3 cp ${dir}/release-metadata.json ${base}/1.2.3/release-metadata.json ${immutable} --content-type application/json --only-show-errors`,
      `s3 cp ${dir}/${dmg} ${base}/latest/studio-latest.dmg ${shortCache} ${dmgType} --content-disposition attachment; filename="${dmg}" --only-show-errors`,
      `s3 cp ${dir}/latest.json ${base}/latest/latest.json ${shortCache} --content-type application/json --only-show-errors`,
      `s3 cp ${dir}/RELEASES.json ${base}/latest/RELEASES.json ${shortCache} --content-type application/json --only-show-errors`,
      'cloudfront create-invalidation --distribution-id E2SR9R68HFPE5E --paths /studio/stable/darwin-arm64/latest/*',
    ]);

    const sha256 = (name) =>
      createHash('sha256').update(readFileSync(path.join(dir, name))).digest('hex');

    const latest = JSON.parse(readFileSync(path.join(dir, 'latest.json'), 'utf8'));
    assert.equal(latest.app_slug, 'studio');
    assert.equal(latest.channel, 'stable');
    assert.equal(latest.version, '1.2.3');
    assert.equal(
      latest.assets['darwin-arm64-dmg'].latest_url,
      `https://${bucket}/studio/stable/darwin-arm64/latest/studio-latest.dmg`,
    );
    assert.equal(latest.assets['darwin-arm64-dmg'].sha256, sha256(dmg));
    assert.equal(latest.assets['darwin-arm64-zip'].sha256, sha256(zip));

    const feed = JSON.parse(readFileSync(path.join(dir, 'RELEASES.json'), 'utf8'));
    assert.equal(feed.currentRelease, '1.2.3');
    assert.equal(
      feed.releases[0].updateTo.url,
      `https://${bucket}/studio/stable/darwin-arm64/1.2.3/${zip}`,
    );
    assert.equal(feed.releases[0].updateTo.sha256, sha256(zip));
    assert.equal(feed.releases[0].updateTo.size, readFileSync(path.join(dir, zip)).length);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('publish-electron-release-s3.sh backfills without touching latest/ and rejects path traversal', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'electron-s3-backfill-'));
  try {
    writeFileSync(path.join(dir, 'App-1.0.0.dmg'), 'dmg');
    writeFileSync(path.join(dir, 'App-1.0.0.zip'), 'zip');

    const backfill = spawnSync(
      'bash',
      [
        '-c',
        'aws() { if [[ "$1" == "s3" && "$2" == "cp" && "$3" == s3://*/release-metadata.json ]]; then return 1; fi; if [[ "$1" == "s3api" && "$2" == "head-object" ]]; then return 1; fi; printf "%s\\n" "$*"; }; export -f aws; exec bash "$@"',
        'publish-electron-release-s3',
        publishScript,
        dir,
        'false',
      ],
      {
        encoding: 'utf8',
        env: {
          ...process.env,
          APP_SLUG: 'desktop',
          CHANNEL: 'beta',
          RELEASE_VERSION: '1.0.0-beta.1',
          RELEASE_TAG: 'v1.0.0-beta.1',
          RELEASE_PRERELEASE: 'true',
          RELEASE_BUCKET: 'releases.constructive.zone',
          RELEASE_DISTRIBUTION: 'E2SR9R68HFPE5E',
        },
      },
    );
    assert.equal(backfill.status, 0, backfill.stderr);
    assert.equal(backfill.stdout.trim().split('\n').length, 4);
    assert.doesNotMatch(backfill.stdout, /\/latest\/|cloudfront/);

    const traversal = spawnSync('bash', [publishScript, dir, 'true'], {
      encoding: 'utf8',
      env: {
        ...process.env,
        APP_SLUG: '../desktop',
        CHANNEL: 'stable',
        RELEASE_VERSION: '1.0.0',
        RELEASE_TAG: 'v1.0.0',
        RELEASE_PRERELEASE: 'false',
        RELEASE_BUCKET: 'releases.constructive.zone',
        RELEASE_DISTRIBUTION: 'E2SR9R68HFPE5E',
      },
    });
    assert.notEqual(traversal.status, 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('rollback-electron-release-s3.sh repoints latest/ to an earlier immutable version and invalidates only its prefix', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'electron-s3-rollback-'));
  const bin = path.join(dir, 'bin');
  const log = path.join(dir, 'aws.log');
  const capturedDir = path.join(dir, 'captured');
  mkdirSync(bin);
  mkdirSync(capturedDir);

  const meta = {
    app_slug: 'decryption',
    channel: 'stable',
    tag: 'app-v0.1.0',
    version: '0.1.0',
    prerelease: false,
    pub_date: '2026-12-01T12:00:00Z',
    dmg: { filename: 'Decryption-0.1.0-arm64.dmg', sha256: 'a'.repeat(64) },
    zip: { filename: 'Decryption-darwin-arm64-0.1.0.zip', sha256: 'b'.repeat(64), size: 4242 },
  };
  const metaSrc = path.join(dir, 'remote-meta.json');
  writeFileSync(metaSrc, JSON.stringify(meta));

  writeFileSync(
    path.join(bin, 'aws'),
    `#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$AWS_LOG"
if [[ "$1" == "s3" && "$2" == "cp" && "$3" == *"/release-metadata.json" ]]; then
  cp "$REMOTE_META" "$4"
  exit 0
fi
if [[ "$1" == "s3" && "$2" == "cp" && "$4" == *"/latest/RELEASES.json" ]]; then
  cp "$3" "$CAPTURED_DIR/RELEASES.json"
  exit 0
fi
if [[ "$1" == "s3" && "$2" == "cp" && "$4" == *"/latest/latest.json" ]]; then
  cp "$3" "$CAPTURED_DIR/latest.json"
  exit 0
fi
exit 0
`,
  );
  chmodSync(path.join(bin, 'aws'), 0o755);

  try {
    const res = spawnSync('bash', [rollbackScript], {
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        AWS_LOG: log,
        REMOTE_META: metaSrc,
        CAPTURED_DIR: capturedDir,
        APP_SLUG: 'decryption',
        CHANNEL: 'stable',
        TARGET_VERSION: '0.1.0',
        RELEASE_BUCKET: 'releases.constructive.zone',
        RELEASE_DISTRIBUTION: 'E2SR9R68HFPE5E',
      },
    });
    assert.equal(res.status, 0, res.stderr);

    const calls = readFileSync(log, 'utf8').trim().split('\n');
    assert.ok(
      calls.includes(
        'cloudfront create-invalidation --distribution-id E2SR9R68HFPE5E --paths /decryption/stable/darwin-arm64/latest/*',
      ),
    );
    assert.ok(
      calls.some((line) =>
        line.startsWith(
          's3 cp s3://releases.constructive.zone/decryption/stable/darwin-arm64/0.1.0/Decryption-0.1.0-arm64.dmg s3://releases.constructive.zone/decryption/stable/darwin-arm64/latest/decryption-latest.dmg --metadata-directive REPLACE',
        ),
      ),
    );

    const feed = JSON.parse(readFileSync(path.join(capturedDir, 'RELEASES.json'), 'utf8'));
    assert.equal(feed.currentRelease, '0.1.0');
    assert.equal(
      feed.releases[0].updateTo.url,
      'https://releases.constructive.zone/decryption/stable/darwin-arm64/0.1.0/Decryption-darwin-arm64-0.1.0.zip',
    );
    assert.equal(feed.releases[0].updateTo.sha256, 'b'.repeat(64));
    assert.equal(feed.releases[0].updateTo.size, 4242);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('macos-release-signing.sh prepare sets keychain search list and cleanup restores it', () => {
  const root = mkdtempSync(path.join(tmpdir(), 'macos-signing-test-'));
  const bin = path.join(root, 'bin');
  const runnerTemp = path.join(root, 'runner');
  const githubEnv = path.join(root, 'github.env');
  const securityLog = path.join(root, 'security.log');
  const team = 'M7943GY5UL';
  const identity = 'A'.repeat(40);
  mkdirSync(bin);
  mkdirSync(runnerTemp);
  writeFileSync(githubEnv, '');

  writeFileSync(
    path.join(bin, 'security'),
    `#!/bin/sh
echo "$*" >> "$SECURITY_LOG"
if [ "$1" = list-keychains ] && ! printf '%s\\n' "$@" | grep -qx -- -s; then
  printf '    "/Users/runner/Library/Keychains/login.keychain-db"\\n'
elif [ "$1" = create-keychain ]; then
  last=
  for arg in "$@"; do last=$arg; done
  : > "$last"
elif [ "$1" = find-identity ]; then
  printf '  1) ${identity} "Developer ID Application: Interweb, Inc. (${team})"\\n'
fi
`,
  );
  writeFileSync(path.join(bin, 'openssl'), '#!/bin/sh\necho 0123456789abcdef\n');
  writeFileSync(path.join(bin, 'base64'), '#!/bin/sh\ncat >/dev/null\n');
  for (const name of ['security', 'openssl', 'base64']) chmodSync(path.join(bin, name), 0o755);

  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    SECURITY_LOG: securityLog,
    RUNNER_TEMP: runnerTemp,
    GITHUB_ENV: githubEnv,
    MACOS_CERTIFICATE_P12_BASE64: 'YQ==',
    MACOS_CERTIFICATE_PASSWORD: 'secret',
    APPLE_API_KEY_P8_BASE64: 'YQ==',
    APPLE_API_KEY_ID: 'KEYID',
    APPLE_API_ISSUER_ID: 'ISSUER',
    APPLE_TEAM_ID: team,
  };

  try {
    execFileSync('bash', [signingScript, 'prepare'], { env, encoding: 'utf8' });
    const prepared = readFileSync(githubEnv, 'utf8');
    const signingDir = prepared.match(/^MACOS_SIGNING_DIR=(.*)$/m)?.[1];
    assert.ok(signingDir);
    assert.match(prepared, new RegExp(`^MACOS_SIGNING_IDENTITY=${identity}$`, 'm'));

    execFileSync('bash', [signingScript, 'cleanup'], {
      env: { ...env, MACOS_SIGNING_DIR: signingDir },
      encoding: 'utf8',
    });
    assert.throws(() => readFileSync(signingDir));
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test('selectLatestReleaseTag isolates channels and ranks by semver instead of published_at', () => {
  const assets = [{ name: 'App.dmg' }, { name: 'App.zip' }];
  const releases = [
    // Equal-precedence newer build arrives first (GitHub API returns newest-first)
    { tag_name: 'v1.0.0+ci-build.2', id: 20, draft: false, prerelease: false, published_at: '2026-12-02T00:00:00Z', assets },
    { tag_name: 'v1.0.0+ci-build.1', id: 10, draft: false, prerelease: false, published_at: '2026-12-01T00:00:00Z', assets },
    // Backfilled older version published more recently than v1.0.0
    { tag_name: 'v0.9.0', id: 30, draft: false, prerelease: false, published_at: '2027-01-01T00:00:00Z', assets },
    // Unmarked prerelease must still be excluded from stable
    { tag_name: 'v2.0.0-beta.1', id: 40, draft: false, prerelease: false, published_at: '2027-01-03T00:00:00Z', assets },
    // Newer beta prereleases
    { tag_name: 'v1.1.0-beta.2', id: 50, draft: false, prerelease: true, published_at: '2027-01-02T00:00:00Z', assets },
    { tag_name: 'v1.1.0-beta.10', id: 60, draft: false, prerelease: true, published_at: '2027-01-01T12:00:00Z', assets },
  ];
  assert.equal(selectLatestReleaseTag(releases, { tagPrefix: 'v', channel: 'stable' }), 'v1.0.0+ci-build.2');
  assert.equal(selectLatestReleaseTag(releases, { tagPrefix: 'v', channel: 'beta' }), 'v2.0.0-beta.1');
});

test('publish-electron-release-s3.sh refuses to overwrite an existing immutable version with different bytes', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'electron-s3-immutable-'));
  try {
    writeFileSync(path.join(dir, 'App-1.0.0.dmg'), 'new-dmg-bytes');
    writeFileSync(path.join(dir, 'App-1.0.0.zip'), 'new-zip-bytes');
    const existing = path.join(dir, 'existing.json');
    writeFileSync(
      existing,
      JSON.stringify({
        dmg: { filename: 'App-1.0.0.dmg', sha256: '0'.repeat(64) },
        zip: { filename: 'App-1.0.0.zip', sha256: '1'.repeat(64) },
      }),
    );

    const res = spawnSync(
      'bash',
      [
        '-c',
        'aws() { if [[ "$1" == "s3" && "$2" == "cp" && "$3" == s3://*/release-metadata.json ]]; then cp "$EXISTING_META" "$4"; return 0; fi; printf "%s\\n" "$*"; }; export -f aws; exec bash "$@"',
        'publish-electron-release-s3',
        publishScript,
        dir,
        'true',
      ],
      {
        encoding: 'utf8',
        env: {
          ...process.env,
          EXISTING_META: existing,
          APP_SLUG: 'studio',
          CHANNEL: 'stable',
          RELEASE_VERSION: '1.0.0',
          RELEASE_TAG: 'v1.0.0',
          RELEASE_PRERELEASE: 'false',
          RELEASE_BUCKET: 'releases.constructive.zone',
          RELEASE_DISTRIBUTION: 'E2SR9R68HFPE5E',
        },
      },
    );
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Immutable release 1\.0\.0 already exists/);
    assert.equal(res.stdout, '');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
