import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { readFile } from 'node:fs/promises';
import { homedir, platform } from 'node:os';
import { join } from 'node:path';
import { httpJson } from '../http.js';
import { throwIfExpired, rethrowIfUnauthorized } from '../util.js';
import { fetchClaudeDesktopStatus, readClaudeDesktopCookies } from './claude-desktop.js';

const execFileP = promisify(execFile);
const EXPIRED_ERROR = 'Claude Code session expired — open Claude Code once to refresh it';

// Claude Code stores OAuth credentials in the macOS Keychain (service
// "Claude Code-credentials") or ~/.claude/.credentials.json on Linux.
async function readCredentials() {
  if (process.env.CLAUDE_CODE_OAUTH_TOKEN) {
    return { accessToken: process.env.CLAUDE_CODE_OAUTH_TOKEN };
  }
  if (platform() === 'darwin') {
    try {
      const { stdout } = await execFileP(
        'security',
        ['find-generic-password', '-s', 'Claude Code-credentials', '-w'],
        { timeout: 5000 },
      );
      const oauth = JSON.parse(stdout.trim())?.claudeAiOauth;
      if (oauth?.accessToken) return oauth;
    } catch {
      // keychain item missing or unreadable — fall through to file
    }
  }
  try {
    const raw = await readFile(join(homedir(), '.claude', '.credentials.json'), 'utf8');
    const oauth = JSON.parse(raw)?.claudeAiOauth;
    if (oauth?.accessToken) return oauth;
  } catch {
    // no file
  }
  return null;
}

function planName(oauth) {
  const type = oauth.subscriptionType;
  const tier = oauth.rateLimitTier ?? '';
  const multiplier = tier.match(/(\d+x)/)?.[1];
  if (!type) return null;
  const name = type.charAt(0).toUpperCase() + type.slice(1);
  return multiplier ? `${name} (${multiplier})` : name;
}

export async function available() {
  return (await readClaudeDesktopCookies()) !== null || (await readCredentials()) !== null;
}

async function fetchClaudeCodeStatus() {
  const oauth = await readCredentials();
  if (!oauth) throw new Error('no Claude Code credentials found (is Claude Code installed and signed in?)');
  throwIfExpired(Number(oauth.expiresAt) || null, EXPIRED_ERROR);

  let data;
  try {
    data = await httpJson('https://api.anthropic.com/api/oauth/usage', {
      headers: {
        Authorization: `Bearer ${oauth.accessToken}`,
        'anthropic-beta': 'oauth-2025-04-20',
        Accept: 'application/json',
        'User-Agent': 'claude-code/2.1.0 (external, cli)',
      },
    });
  } catch (err) {
    rethrowIfUnauthorized(err, EXPIRED_ERROR);
  }

  const windows = [];
  const windowMap = [
    ['five_hour', 'Session (5h)'],
    ['seven_day', 'Weekly (all models)'],
    ['seven_day_opus', 'Weekly (Opus)'],
    ['seven_day_sonnet', 'Weekly (Sonnet)'],
  ];
  for (const [key, label] of windowMap) {
    const w = data?.[key];
    const used = Number(w?.utilization);
    if (w && Number.isFinite(used)) {
      windows.push({ label, usedPercent: used, resetsAt: w.resets_at ?? null });
    }
  }
  // Newer flat list supersedes the fixed fields when present.
  if (Array.isArray(data?.limits) && windows.length === 0) {
    for (const limit of data.limits) {
      const used = Number(limit?.percent);
      if (Number.isFinite(used)) {
        windows.push({
          label: limit?.scope?.model?.display_name ?? limit?.kind ?? 'limit',
          usedPercent: used,
          resetsAt: limit?.resets_at ?? null,
        });
      }
    }
  }

  let credits = null;
  if (data?.extra_usage?.is_enabled) {
    credits = {
      used: data.extra_usage.used_credits ?? null,
      limit: data.extra_usage.monthly_limit ?? null,
      currency: data.extra_usage.currency ?? 'USD',
    };
  }

  return {
    kind: 'subscription',
    ok: true,
    plan: planName(oauth),
    windows,
    credits,
    note: null,
  };
}

export async function fetchStatus() {
  if (await readClaudeDesktopCookies()) {
    try {
      return await fetchClaudeDesktopStatus();
    } catch (err) {
      if (err.status === 401 || err.status === 403) {
        if (err.status === 403) {
          throw new Error('Claude Desktop request was blocked — try Refresh now');
        }
        throw new Error('Claude Desktop session expired — open Claude Desktop once to refresh it');
      }
      throw err;
    }
  }
  return fetchClaudeCodeStatus();
}
