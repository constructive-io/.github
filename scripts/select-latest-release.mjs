#!/usr/bin/env node
import { readFileSync } from 'node:fs';

function parseArgs(argv) {
  let tagPrefix = 'v';
  let channel = 'stable';
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--tag-prefix') tagPrefix = argv[++i];
    else if (argv[i] === '--channel') channel = argv[++i];
    else throw new Error(`Unknown argument: ${argv[i]}`);
  }
  return { tagPrefix, channel };
}

function parseSemver(version) {
  const m = /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(version);
  if (!m) return null;
  return {
    major: Number(m[1]),
    minor: Number(m[2]),
    patch: Number(m[3]),
    pre: m[4] ? m[4].split('.') : [],
  };
}

export function compareSemver(aStr, bStr) {
  const a = parseSemver(aStr);
  const b = parseSemver(bStr);
  if (!a || !b) return 0;
  for (const k of ['major', 'minor', 'patch']) {
    if (a[k] !== b[k]) return a[k] - b[k];
  }
  if (a.pre.length === 0 && b.pre.length === 0) return 0;
  if (a.pre.length === 0) return 1;
  if (b.pre.length === 0) return -1;
  const len = Math.max(a.pre.length, b.pre.length);
  for (let i = 0; i < len; i += 1) {
    if (i >= a.pre.length) return -1;
    if (i >= b.pre.length) return 1;
    const ai = a.pre[i];
    const bi = b.pre[i];
    if (ai === bi) continue;
    const aNum = /^\d+$/.test(ai);
    const bNum = /^\d+$/.test(bi);
    if (aNum && bNum) return Number(ai) - Number(bi);
    if (aNum) return -1;
    if (bNum) return 1;
    return ai < bi ? -1 : 1;
  }
  return 0;
}

export function selectLatestReleaseTag(releases, { tagPrefix, channel }) {
  const candidates = [];
  for (const rel of releases) {
    if (!rel || rel.draft) continue;
    if (typeof rel.tag_name !== 'string' || !rel.tag_name.startsWith(tagPrefix)) continue;
    const version = rel.tag_name.slice(tagPrefix.length);
    const parsed = parseSemver(version);
    if (!parsed) continue;
    const isPre = Boolean(rel.prerelease) || parsed.pre.length > 0;
    if (channel === 'beta' ? !isPre : isPre) continue;
    const assets = Array.isArray(rel.assets) ? rel.assets : [];
    const hasDmg = assets.some((a) => typeof a?.name === 'string' && a.name.endsWith('.dmg'));
    const hasZip = assets.some((a) => typeof a?.name === 'string' && a.name.endsWith('.zip'));
    if (!hasDmg || !hasZip) continue;
    candidates.push({
      tag: rel.tag_name,
      version,
      publishedAt: typeof rel.published_at === 'string' ? rel.published_at : '',
      id: typeof rel.id === 'number' ? rel.id : 0,
    });
  }
  if (candidates.length === 0) return '';
  candidates.sort((a, b) => {
    const cmp = compareSemver(a.version, b.version);
    if (cmp !== 0) return cmp;
    if (a.publishedAt !== b.publishedAt) return a.publishedAt < b.publishedAt ? -1 : 1;
    return a.id - b.id;
  });
  return candidates[candidates.length - 1].tag;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { tagPrefix, channel } = parseArgs(process.argv.slice(2));
  const raw = readFileSync(0, 'utf8').trim();
  const parsed = raw ? JSON.parse(raw) : [];
  const flat = Array.isArray(parsed) ? parsed.flat(Infinity) : [];
  const latest = selectLatestReleaseTag(flat, { tagPrefix, channel });
  if (latest) process.stdout.write(`${latest}\n`);
}
