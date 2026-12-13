// Shared helpers for provider fetchers and private local persistence.
import { chmodSync, existsSync, mkdirSync, renameSync, writeFileSync } from 'node:fs';
import { basename, dirname } from 'node:path';

// Atomically write sensitive JSON with 0600 file permissions. Only chmod parent
// directories we just created or ~/.sage itself — never mutate /tmp or $HOME.
export function writePrivateJson(filePath, value) {
  const dir = dirname(filePath);
  const existed = existsSync(dir);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  if (!existed || basename(dir) === '.sage') {
    chmodSync(dir, 0o700);
  }
  const tmp = `${filePath}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, filePath);
}

// Parse a strict finite number, rejecting null, undefined, booleans, arrays,
// objects, and empty/whitespace-only strings.
export function toFiniteNumber(value) {
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  if (typeof value === 'string') {
    const trimmed = value.trim();
    if (!trimmed) return null;
    const parsed = Number(trimmed);
    return Number.isFinite(parsed) ? parsed : null;
  }
  return null;
}

// Sum numeric values out of time-bucketed cost responses
// (OpenAI /organization/costs, Anthropic /organizations/cost_report).
export function sumBuckets(data, pick) {
  let total = 0;
  for (const bucket of data?.data ?? []) {
    for (const result of bucket?.results ?? []) {
      const value = toFiniteNumber(pick(result));
      if (value !== null) total += value;
    }
  }
  return Math.round(total * 100) / 100;
}

// Subscription providers may rotate tokens. Provider modules decide whether
// a refresh is safe for their own local credential store before surfacing an
// actionable re-auth instruction.
export function throwIfExpired(expiresAtMs, message) {
  if (expiresAtMs && expiresAtMs < Date.now()) {
    const err = new Error(message);
    err.status = 401;
    throw err;
  }
}

// Map a 401 from a subscription endpoint to the same re-auth instruction.
export function rethrowIfUnauthorized(err, message) {
  if (err.status === 401) {
    const wrapped = new Error(message);
    wrapped.status = 401;
    throw wrapped;
  }
  throw err;
}

export function isAuthFailure(err) {
  if (err?.status === 401 || err?.status === 403) return true;
  const msg = String(err?.message ?? '').toLowerCase();
  return (
    msg.includes('expired') ||
    msg.includes('blocked') ||
    msg.includes('access denied') ||
    msg.includes('credentials found') ||
    msg.includes('invalid api key') ||
    msg.includes('unauthorized')
  );
}

// Collapse Claude API bucket aliases (five_hour / session, seven_day / weekly_all)
// to one canonical key for deduplication across parser & shared cache.
const BUCKET_ALIASES = new Map([
  ['session', 'session'],
  ['five_hour', 'session'],
  ['session (5h)', 'session'],
  ['weekly', 'weekly'],
  ['weekly_all', 'weekly'],
  ['seven_day', 'weekly'],
  ['weekly (all models)', 'weekly'],
]);

export function canonicalBucketKey(label) {
  const lower = String(label ?? '').toLowerCase();
  return BUCKET_ALIASES.get(lower) ?? lower;
}
