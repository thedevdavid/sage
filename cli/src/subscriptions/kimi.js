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
  if (!Number.isFinite(duration)) return 'Rate limit';
  const minutes = unit.includes('SECOND') ? duration / 60 : duration;
  if (minutes >= 60 * 24 * 7) return `Weekly rate limit`;
  if (minutes >= 60) return `${Math.round(minutes / 60)}h rate limit`;
  return `${Math.round(minutes)}m rate limit`;
}

const EXPIRED_ERROR = 'Kimi Code session expired (tokens last ~1h) — run any kimi command once to refresh it';

export async function available() {
  return (await readKimiCodeCredentials()) !== null;
}

async function fetchUsage(creds) {
  const headers = { Authorization: `Bearer ${creds.token}`, Accept: 'application/json' };
  const windows = [];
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

  const weekly = percent(usage?.usage?.used, usage?.usage?.limit);
  if (weekly !== null) {
    windows.push({
      label: usage.usage.name ?? 'Weekly',
      usedPercent: weekly,
      resetsAt: usage.usage.resetTime ?? usage.usage.reset_at ?? null,
    });
  }
  for (const entry of usage?.limits ?? []) {
    const used = percent(entry?.detail?.used, entry?.detail?.limit);
    if (used !== null) {
      windows.push({
        label: windowLabel(entry?.window),
        usedPercent: used,
        resetsAt: entry?.detail?.resetTime ?? entry?.detail?.reset_at ?? null,
      });
    }
  }

  return { kind: 'subscription', ok: true, plan: me?.user_level_name ?? null, windows, credits: null, note: null };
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
