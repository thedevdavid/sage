import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { httpJson } from '../http.js';
import { throwIfExpired, rethrowIfUnauthorized, toFiniteNumber } from '../util.js';

// Codex CLI stores ChatGPT OAuth tokens in ~/.codex/auth.json.
// We only ever READ the access token — never refresh (tokens rotate).
async function readAuth() {
  const dir = process.env.CODEX_HOME ?? join(homedir(), '.codex');
  try {
    const auth = JSON.parse(await readFile(join(dir, 'auth.json'), 'utf8'));
    if (auth?.tokens?.access_token) return auth.tokens;
  } catch {
    // not installed / not signed in
  }
  return null;
}

// Window labels come from the window's own duration — OpenAI has used both
// 5-hour and weekly windows in the primary slot.
function windowLabel(seconds) {
  const s = toFiniteNumber(seconds);
  if (s === null) return 'Limit';
  if (s >= 604800) return 'Weekly';
  if (s >= 86400) return `${Math.round(s / 86400)}d window`;
  if (s >= 3600) return `Session (${Math.round(s / 3600)}h)`;
  return `${Math.round(s / 60)}m window`;
}

function windowFrom(w, labelOverride) {
  const used = toFiniteNumber(w?.used_percent);
  if (!w || used === null) return null;
  const resetAt = toFiniteNumber(w.reset_at);
  return {
    label: labelOverride ?? windowLabel(w.limit_window_seconds),
    usedPercent: used,
    resetsAt: resetAt !== null ? new Date(resetAt * 1000).toISOString() : null,
  };
}

const EXPIRED_ERROR = 'Codex session expired — run any codex command once to refresh it';

function jwtExpMs(token) {
  try {
    const payload = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString());
    const exp = toFiniteNumber(payload?.exp);
    return exp !== null ? exp * 1000 : null;
  } catch {
    return null;
  }
}

export async function available() {
  return (await readAuth()) !== null;
}

export async function fetchStatus() {
  const tokens = await readAuth();
  if (!tokens) throw new Error('no Codex credentials found (is Codex CLI installed and signed in?)');
  const exp = jwtExpMs(tokens.access_token);
  throwIfExpired(exp, EXPIRED_ERROR);

  let data;
  try {
    data = await httpJson('https://chatgpt.com/backend-api/wham/usage', {
      headers: {
        Authorization: `Bearer ${tokens.access_token}`,
        ...(tokens.account_id ? { 'ChatGPT-Account-Id': tokens.account_id } : {}),
        'User-Agent': 'codex_cli_rs/0.50.0 (sage)',
        Accept: 'application/json',
      },
    });
  } catch (err) {
    rethrowIfUnauthorized(err, EXPIRED_ERROR);
  }

  const windows = [];
  const primary = windowFrom(data?.rate_limit?.primary_window, null);
  const secondary = windowFrom(data?.rate_limit?.secondary_window, null);
  if (primary) windows.push(primary);
  if (secondary) windows.push(secondary);
  for (const extra of data?.additional_rate_limits ?? []) {
    const w = windowFrom(extra?.rate_limit?.secondary_window ?? extra?.rate_limit?.primary_window, extra?.limit_name);
    if (!w) continue;
    const model = extra?.model_name ?? extra?.model?.display_name ?? extra?.limit_name ?? null;
    if (model) w.category = 'model';
    else w.category = 'rate';
    windows.push(w);
  }

  return {
    kind: 'subscription',
    ok: true,
    plan: data?.plan_type ? data.plan_type.charAt(0).toUpperCase() + data.plan_type.slice(1) : null,
    windows,
    credits: data?.credits?.has_credits ? { balance: data.credits.balance ?? null, currency: 'USD' } : null,
    note: null,
  };
}
