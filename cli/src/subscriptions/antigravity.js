import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync, chmodSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

export const HOOK_COMMAND = 'sage hook antigravity';

export function snapshotPath({ env = process.env, home = homedir() } = {}) {
  if (env.SAGE_ANTIGRAVITY_SNAPSHOT) return env.SAGE_ANTIGRAVITY_SNAPSHOT;
  return join(home, '.sage', 'antigravity.json');
}

export function antigravitySettingsPath({ env = process.env, home = homedir() } = {}) {
  if (env.ANTIGRAVITY_CLI_SETTINGS) return env.ANTIGRAVITY_CLI_SETTINGS;
  return join(home, '.gemini', 'antigravity-cli', 'settings.json');
}

const UPPER_TOKENS = new Set(['gpt', 'ai', '3p', 'pro', 'oss']);

export function formatAntigravityBucketLabel(bucketId) {
  const tokens = String(bucketId ?? '')
    .trim()
    .split(/[_-]+/)
    .filter(Boolean);
  if (tokens.length === 0) return 'Quota';

  const formatted = [];
  for (let i = 0; i < tokens.length; i++) {
    const raw = tokens[i];
    const lower = raw.toLowerCase();
    if (lower === 'five' && tokens[i + 1]?.toLowerCase() === 'hour') {
      formatted.push('(5h)');
      i++;
      continue;
    }
    if (/^\d+[hm]$/.test(lower)) {
      formatted.push(`(${lower})`);
      continue;
    }
    if (UPPER_TOKENS.has(lower)) {
      formatted.push(lower === 'pro' ? 'Pro' : lower.toUpperCase());
      continue;
    }
    formatted.push(raw.charAt(0).toUpperCase() + raw.slice(1));
  }
  return formatted.join(' ');
}

function sanitizeQuota(rawQuota) {
  if (!rawQuota || typeof rawQuota !== 'object' || Array.isArray(rawQuota)) return {};
  const clean = {};
  for (const [id, value] of Object.entries(rawQuota)) {
    if (!value || typeof value !== 'object') continue;
    const entry = {};
    if (Number.isFinite(Number(value.remaining_fraction))) {
      entry.remaining_fraction = Number(value.remaining_fraction);
    }
    if (Number.isFinite(Number(value.remaining_amount))) {
      entry.remaining_amount = Number(value.remaining_amount);
    }
    if (typeof value.reset_time === 'string' && value.reset_time) {
      entry.reset_time = value.reset_time;
    }
    if (Number.isFinite(Number(value.reset_in_seconds))) {
      entry.reset_in_seconds = Number(value.reset_in_seconds);
    }
    if (value.disabled === true) {
      entry.disabled = true;
    }
    if (Object.keys(entry).length > 0) clean[id] = entry;
  }
  return clean;
}

// Persist only sanitized plan_tier + quota fields from Antigravity CLI's
// documented statusLine stdin payload — never email, cwd, or transcript paths.
export function recordAntigravitySnapshot(
  payload,
  { env = process.env, home = homedir(), now = () => new Date().toISOString() } = {},
) {
  if (!payload || typeof payload !== 'object') return null;

  const incomingTier = typeof payload.plan_tier === 'string' && payload.plan_tier.trim()
    ? payload.plan_tier.trim()
    : null;
  const incomingQuota = sanitizeQuota(payload.quota);
  const hasQuota = Object.keys(incomingQuota).length > 0;

  if (!incomingTier && !hasQuota) return null;

  const path = snapshotPath({ env, home });
  let previous = null;
  if (existsSync(path)) {
    try {
      previous = JSON.parse(readFileSync(path, 'utf8'));
    } catch {
      previous = null;
    }
  }

  const next = {
    planTier: incomingTier ?? previous?.planTier ?? null,
    quota: hasQuota ? incomingQuota : (previous?.quota ?? {}),
    updatedAt: now(),
  };

  const dir = dirname(path);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(next, null, 2) + '\n', { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, path);
  return next;
}

export function installAntigravityHook({
  force = false,
  command = HOOK_COMMAND,
  env = process.env,
  home = homedir(),
} = {}) {
  const path = antigravitySettingsPath({ env, home });
  let settings = {};
  if (existsSync(path)) {
    const raw = readFileSync(path, 'utf8').trim();
    if (raw) {
      try {
        settings = JSON.parse(raw);
      } catch {
        throw new Error(`could not parse existing Antigravity settings JSON: ${path}`);
      }
      if (!settings || typeof settings !== 'object' || Array.isArray(settings)) {
        throw new Error(`unexpected Antigravity settings format in ${path}`);
      }
    }
  }

  const existing = settings.statusLine;
  if (
    existing &&
    typeof existing === 'object' &&
    existing.command &&
    existing.command !== command &&
    !force
  ) {
    throw new Error(
      `Antigravity statusLine is already set to "${existing.command}" — re-run with --force to replace it`,
    );
  }

  settings.statusLine = {
    type: 'command',
    command,
    enabled: true,
    stack_with_default: true,
  };

  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, JSON.stringify(settings, null, 2) + '\n');
  return { path, statusLine: settings.statusLine };
}

export function parseAntigravitySnapshot(snapshot) {
  const updatedMs = snapshot?.updatedAt ? new Date(snapshot.updatedAt).getTime() : NaN;
  const windows = [];

  for (const [bucketId, entry] of Object.entries(snapshot?.quota ?? {})) {
    if (!entry || typeof entry !== 'object' || entry.disabled === true) continue;

    let resetsAt = typeof entry.reset_time === 'string' && entry.reset_time ? entry.reset_time : null;
    if (!resetsAt && Number.isFinite(Number(entry.reset_in_seconds)) && Number.isFinite(updatedMs)) {
      const secs = Number(entry.reset_in_seconds);
      if (secs > 0) resetsAt = new Date(updatedMs + secs * 1000).toISOString();
    }

    const label = formatAntigravityBucketLabel(bucketId);
    const frac = Number(entry.remaining_fraction);
    if (Number.isFinite(frac)) {
      const clamped = Math.min(1, Math.max(0, frac));
      windows.push({
        label,
        usedPercent: Math.round((1 - clamped) * 1000) / 10,
        resetsAt,
      });
      continue;
    }

    const amount = Number(entry.remaining_amount);
    if (Number.isFinite(amount)) {
      windows.push({
        label,
        usedPercent: 0,
        resetsAt,
        category: 'rate',
        remaining: amount,
        unit: 'remaining',
      });
    }
  }

  return {
    kind: 'subscription',
    ok: true,
    plan: snapshot?.planTier ?? null,
    windows,
    credits: null,
    note: snapshot?.updatedAt ? `from agy statusLine (${snapshot.updatedAt})` : null,
  };
}

export async function available(options) {
  return existsSync(snapshotPath(options));
}

export async function fetchStatus(options) {
  const path = snapshotPath(options);
  if (!existsSync(path)) {
    throw new Error('no Antigravity quota snapshot yet — run `sage hook install antigravity` and open `agy` once');
  }
  let snapshot;
  try {
    snapshot = JSON.parse(await readFile(path, 'utf8'));
  } catch {
    throw new Error(`could not read Antigravity snapshot at ${path}`);
  }
  return parseAntigravitySnapshot(snapshot);
}
