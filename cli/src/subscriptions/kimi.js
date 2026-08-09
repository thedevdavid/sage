import { httpJson } from '../http.js';
import { readKimiCodeCredentials, readKimiIdentity, refreshKimiCodeCredentials } from './kimi-auth.js';

const BASE = 'https://api.kimi.com/coding/v1';

function percent(used, limit) {
  const u = Number(used);
  const l = Number(limit);
  if (!Number.isFinite(u) || !Number.isFinite(l) || l <= 0) return null;
  return Math.round((u / l) * 1000) / 10;
}

function windowLabel(window) {
  const duration = Number(window?.duration);
  const unit = window?.timeUnit ?? '';
  if (!Number.isFinite(duration)) return 'Limit';
  const minutes = unit.includes('SECOND') ? duration / 60 : duration;
  if (minutes >= 60 * 24 * 7) return 'Weekly';
  if (minutes >= 60) return `${Math.round(minutes / 60)}h`;
  return `${Math.round(minutes)}m`;
}

const EXPIRED_ERROR = 'Kimi Code session expired (tokens last ~1h) — run any kimi command once to refresh it';

export async function available() {
  return (await readKimiCodeCredentials()) !== null;
}

function parseKimiUsage(usage, me) {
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
    const limit = Number(entry?.detail?.limit);
    const remaining = Number(entry?.detail?.remaining);
    const directUsed = Number(entry?.detail?.used);
    const used = Number.isFinite(directUsed)
      ? directUsed
      : Number.isFinite(limit) && Number.isFinite(remaining)
        ? limit - remaining
        : null;
    const usedPercent = used !== null ? percent(used, limit) : null;
    if (usedPercent === null && !Number.isFinite(limit) && !Number.isFinite(remaining)) continue;
    const row = {
      label: model ?? windowLabel(entry?.window),
      usedPercent: usedPercent ?? 0,
      resetsAt: entry?.detail?.resetTime ?? entry?.detail?.reset_at ?? null,
      category: model ? 'model' : 'rate',
    };
    if (Number.isFinite(limit)) row.limit = limit;
    if (Number.isFinite(remaining)) row.remaining = remaining;
    row.unit = entry?.detail?.unit ?? 'requests';
    windows.push(row);
  }

  const parallelLimit = Number(usage?.parallel?.limit);
  if (Number.isFinite(parallelLimit)) {
    const parallelRemaining = Number(usage?.parallel?.remaining);
    const remaining = Number.isFinite(parallelRemaining) ? parallelRemaining : parallelLimit;
    windows.push({
      label: 'Concurrency',
      usedPercent: percent(parallelLimit - remaining, parallelLimit) ?? 0,
      resetsAt: null,
      category: 'rate',
      limit: parallelLimit,
      remaining,
      unit: 'concurrent requests',
    });
  }

  return { kind: 'subscription', ok: true, plan: me?.user_level_name ?? null, windows, credits: null, note: null };
}

async function fetchUsage(creds) {
  const headers = { Authorization: `Bearer ${creds.token}`, Accept: 'application/json' };
  let usage;
  let me = null;
  try {
    [usage, me] = await Promise.all([
      httpJson(`${BASE}/usages`, { headers }),
      httpJson(`${BASE}/me`, { headers }).catch(() => null),
    ]);
  } catch (err) {
    if (err.status === 401) throw err;
    throw err;
  }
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
