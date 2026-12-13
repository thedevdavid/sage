import { httpJson } from '../http.js';
import { toFiniteNumber } from '../util.js';
import { readKimiCodeCredentials, readKimiIdentity, refreshKimiCodeCredentials } from './kimi-auth.js';

const BASE = 'https://api.kimi.com/coding/v1';

function percent(used, limit) {
  const u = toFiniteNumber(used);
  const l = toFiniteNumber(limit);
  if (u === null || l === null || l <= 0) return null;
  return Math.round((u / l) * 1000) / 10;
}

function windowLabel(window) {
  const duration = toFiniteNumber(window?.duration);
  const unit = window?.timeUnit ?? '';
  if (duration === null) return 'Limit';
  const minutes = unit.includes('SECOND') ? duration / 60 : duration;
  if (minutes >= 60 * 24 * 7) return 'Weekly';
  if (minutes >= 60) return `${Math.round(minutes / 60)}h`;
  return `${Math.round(minutes)}m`;
}

const EXPIRED_ERROR = 'Kimi Code session expired (tokens last ~1h) — run any kimi command once to refresh it';

export async function available() {
  return (await readKimiCodeCredentials()) !== null;
}

export function parseKimiUsage(usage, me) {
  const windows = [];

  const weekly = percent(usage?.usage?.used, usage?.usage?.limit);
  if (weekly !== null) {
    windows.push({
      label: usage.usage.name ?? 'Weekly',
      usedPercent: weekly,
      resetsAt: usage.usage.resetTime ?? usage.usage.reset_at ?? null,
    });
  }
  for (const entry of usage?.limits ?? []) {
    const model = entry?.model?.display_name ?? entry?.model_name ?? entry?.model ?? null;
    const limit = toFiniteNumber(entry?.detail?.limit);
    const remaining = toFiniteNumber(entry?.detail?.remaining);
    const directUsed = toFiniteNumber(entry?.detail?.used);
    const used = directUsed !== null
      ? directUsed
      : limit !== null && remaining !== null
        ? limit - remaining
        : null;
    const usedPercent = used !== null ? percent(used, limit) : null;
    if (usedPercent === null && limit === null && remaining === null) continue;
    const row = {
      label: model ?? windowLabel(entry?.window),
      usedPercent,
      resetsAt: entry?.detail?.resetTime ?? entry?.detail?.reset_at ?? null,
      category: model ? 'model' : 'rate',
    };
    if (limit !== null) row.limit = limit;
    if (remaining !== null) row.remaining = remaining;
    row.unit = entry?.detail?.unit ?? 'requests';
    windows.push(row);
  }

  const parallelLimit = toFiniteNumber(usage?.parallel?.limit);
  if (parallelLimit !== null) {
    const parallelRemaining = toFiniteNumber(usage?.parallel?.remaining);
    const hasRemaining = parallelRemaining !== null;
    windows.push({
      label: 'Concurrency',
      usedPercent: hasRemaining ? percent(parallelLimit - parallelRemaining, parallelLimit) : null,
      resetsAt: null,
      category: 'rate',
      limit: parallelLimit,
      ...(hasRemaining ? { remaining: parallelRemaining } : {}),
      unit: 'concurrent requests',
    });
  }

  return { kind: 'subscription', ok: true, plan: me?.user_level_name ?? null, windows, credits: null, note: null };
}

async function fetchUsage(creds) {
  const headers = { Authorization: `Bearer ${creds.token}`, Accept: 'application/json' };
  const [usage, me] = await Promise.all([
    httpJson(`${BASE}/usages`, { headers }),
    httpJson(`${BASE}/me`, { headers }).catch(() => null),
  ]);
  return parseKimiUsage(usage, me);
}

async function refreshOrExplain(creds) {
  if (!creds.refreshToken || !creds.path) throw new Error(EXPIRED_ERROR);
  try {
    return await refreshKimiCodeCredentials(creds, { identity: await readKimiIdentity() });
  } catch (err) {
    throw new Error(`Kimi Code session expired — Sage refresh failed: ${err.message}`);
  }
}

export async function fetchStatus() {
  let creds = await readKimiCodeCredentials();
  if (!creds) throw new Error('no Kimi Code credentials found (is Kimi Code CLI installed and signed in?)');
  if (creds.expiresAt && creds.expiresAt < Date.now()) creds = await refreshOrExplain(creds);
  try {
    return await fetchUsage(creds);
  } catch (err) {
    if (err.status !== 401) throw err;
    creds = await refreshOrExplain(creds);
    return fetchUsage(creds);
  }
}
