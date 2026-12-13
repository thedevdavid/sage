import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { writePrivateJson } from '../util.js';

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

function toFiniteNumber(value) {
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  if (typeof value === 'string') {
    const trimmed = value.trim();
    if (!trimmed) return null;
    const parsed = Number(trimmed);
    return Number.isFinite(parsed) ? parsed : null;
  }
  return null;
}

function sanitizeQuota(rawQuota) {
  if (!rawQuota || typeof rawQuota !== 'object' || Array.isArray(rawQuota)) return {};
  const clean = {};
  for (const [id, value] of Object.entries(rawQuota)) {
    if (!value || typeof value !== 'object') continue;
    const entry = {};
    const remainingFraction = toFiniteNumber(value.remaining_fraction);
    if (remainingFraction !== null) {
      entry.remaining_fraction = remainingFraction;
    }
    const remainingAmount = toFiniteNumber(value.remaining_amount);
    if (remainingAmount !== null) {
      entry.remaining_amount = remainingAmount;
    }
    if (typeof value.reset_time === 'string' && value.reset_time) {
      entry.reset_time = value.reset_time;
    }
    const resetInSeconds = toFiniteNumber(value.reset_in_seconds);
    if (resetInSeconds !== null) {
      entry.reset_in_seconds = resetInSeconds;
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

  writePrivateJson(path, next);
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
    const resetInSeconds = toFiniteNumber(entry.reset_in_seconds);
    if (!resetsAt && resetInSeconds !== null && Number.isFinite(updatedMs)) {
      if (resetInSeconds > 0) resetsAt = new Date(updatedMs + resetInSeconds * 1000).toISOString();
    }

    const label = formatAntigravityBucketLabel(bucketId);
    const frac = toFiniteNumber(entry.remaining_fraction);
    if (frac !== null) {
      const clamped = Math.min(1, Math.max(0, frac));
      windows.push({
        label,
        usedPercent: Math.round((1 - clamped) * 1000) / 10,
        resetsAt,
      });
      continue;
    }

    const amount = toFiniteNumber(entry.remaining_amount);
    if (amount !== null) {
      windows.push({
        label,
        usedPercent: null,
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
