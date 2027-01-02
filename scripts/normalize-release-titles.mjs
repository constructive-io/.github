#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SEMVER_RE = /^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$/;

export function planReleaseTitleUpdates(releases, { appName, tagPrefix = 'v' }) {
  const updates = [];
  for (const rel of releases) {
    if (!rel || typeof rel.tag_name !== 'string') continue;
    if (!rel.tag_name.startsWith(tagPrefix)) continue;
    const version = rel.tag_name.slice(tagPrefix.length);
    if (!SEMVER_RE.test(version)) continue;
    const expectedTitle = `${appName} v${version}`;
    const currentTitle = typeof rel.name === 'string' ? rel.name : '';
    if (currentTitle !== expectedTitle) {
      updates.push({
        tag: rel.tag_name,
        version,
        draft: Boolean(rel.draft),
        currentTitle,
        expectedTitle,
      });
    }
  }
  return updates;
}

function parseArgs(argv) {
  let appSlug = '';
  let manifestPath = path.resolve(fileURLToPath(new URL('../electron-apps.json', import.meta.url)));
  let apply = false;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--app-slug') appSlug = argv[++i];
    else if (argv[i] === '--manifest') manifestPath = argv[++i];
    else if (argv[i] === '--apply') apply = true;
    else throw new Error(`Unknown argument: ${argv[i]}`);
  }
  if (!appSlug) {
    throw new Error('Usage: normalize-release-titles.mjs --app-slug <slug> [--manifest <path>] [--apply]');
  }
  return { appSlug, manifestPath, apply };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { appSlug, manifestPath, apply } = parseArgs(process.argv.slice(2));
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  const app = manifest.apps?.[appSlug];
  if (!app) {
    throw new Error(`Unknown app_slug '${appSlug}'. Known: ${Object.keys(manifest.apps ?? {}).join(', ')}`);
  }
  const raw = execFileSync(
    'gh',
    ['api', `repos/${app.repository}/releases?per_page=100`, '--paginate', '--slurp'],
    { encoding: 'utf8' },
  );
  const releases = JSON.parse(raw).flat(Infinity);
  const updates = planReleaseTitleUpdates(releases, {
    appName: app.app_name,
    tagPrefix: app.tag_prefix ?? 'v',
  });
  if (updates.length === 0) {
    console.log(`${app.repository}: all releases already match "<App Name> v<version>".`);
    process.exit(0);
  }
  for (const u of updates) {
    const mode = apply ? 'APPLY' : 'DRY-RUN';
    console.log(`[${mode}] ${app.repository} ${u.tag}: ${JSON.stringify(u.currentTitle)} -> ${JSON.stringify(u.expectedTitle)}`);
    if (apply) {
      execFileSync(
        'gh',
        ['release', 'edit', u.tag, '--repo', app.repository, '--title', u.expectedTitle],
        { stdio: 'inherit' },
      );
    }
  }
  if (!apply) {
    console.log(`\n${updates.length} release(s) would be renamed. Re-run with --apply to update them.`);
  }
}
