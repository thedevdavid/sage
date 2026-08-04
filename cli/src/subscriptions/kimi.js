import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { httpJson } from '../http.js';
import { throwIfExpired, rethrowIfUnauthorized } from '../util.js';

const BASE = 'https://api.kimi.com/coding/v1';

// Kimi Code CLI stores OAuth tokens in ~/.kimi-code/credentials/kimi-code.json
// (legacy: ~/.kimi/credentials/kimi-code.json). A Kimi Code API key from the
// console also works. Read-only: we never refresh the rotating token.
// Note: access tokens expire ~hourly; the CLI refreshes its own on use.
async function readCredentials() {
  if (process.env.KIMI_CODE_API_KEY) return { token: process.env.KIMI_CODE_API_KEY, expiresAt: null };
  for (const dir of ['.kimi-code', '.kimi']) {
    try {
      const creds = JSON.parse(
        await readFile(join(homedir(), dir, 'credentials', 'kimi-code.json'), 'utf8'),
      );
      if (creds?.access_token) {
        return { token: creds.access_token, expiresAt: creds.expires_at ? Number(creds.expires_at) * 1000 : null };
      }
    } catch {
      // try next location
    }
  }
  return null;
}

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
  return (await readCredentials()) !== null;
}

export async function fetchStatus() {
  const creds = await readCredentials();
  if (!creds) throw new Error('no Kimi Code credentials found (is Kimi Code CLI installed and signed in?)');
  throwIfExpired(creds.expiresAt, EXPIRED_ERROR);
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
    rethrowIfUnauthorized(err, EXPIRED_ERROR);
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
