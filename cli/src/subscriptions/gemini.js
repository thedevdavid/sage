import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { httpJson } from '../http.js';
import { throwIfExpired, rethrowIfUnauthorized, toFiniteNumber } from '../util.js';

const BASE = 'https://cloudcode-pa.googleapis.com';
const EXPIRED_ERROR = 'Gemini CLI session expired — run `gemini` once to refresh it';

const TIER_LABELS = new Map([
  ['g1-ultra-tier', 'Google AI Ultra'],
  ['google-ai-ultra', 'Google AI Ultra'],
  ['ultra-tier', 'Google AI Ultra'],
  ['g1-pro-tier', 'Google AI Pro'],
  ['google-ai-pro', 'Google AI Pro'],
  ['pro-tier', 'Google AI Pro'],
  ['standard-tier', 'Standard'],
  ['free-tier', 'Free'],
]);

function normalizeExpiryMs(raw) {
  const value = toFiniteNumber(raw);
  if (value === null || value <= 0) return null;
  // Gemini CLI writes expiry_date in ms; tolerate seconds too.
  return value < 1e12 ? value * 1000 : value;
}

function geminiCliDirs({ env = process.env, home = homedir() } = {}) {
  if (env.GEMINI_CLI_HOME) return [env.GEMINI_CLI_HOME];
  return [join(home, '.gemini'), join(home, '.config', 'gemini')];
}

// Gemini CLI stores OAuth credentials in ~/.gemini/oauth_creds.json (or ~/.config/gemini/).
// Read-only: we never mutate Gemini CLI's refresh tokens.
async function readGeminiCliCredentials({ env = process.env, home = homedir() } = {}) {
  if (env.GEMINI_CLI_OAUTH_TOKEN) {
    return { accessToken: env.GEMINI_CLI_OAUTH_TOKEN, expiresAt: null };
  }
  for (const dir of geminiCliDirs({ env, home })) {
    try {
      const raw = JSON.parse(await readFile(join(dir, 'oauth_creds.json'), 'utf8'));
      if (raw?.access_token) {
        return {
          accessToken: raw.access_token,
          expiresAt: normalizeExpiryMs(raw.expiry_date ?? raw.expires_at),
        };
      }
    } catch {
      // not present in this dir
    }
  }
  return null;
}

async function readConfiguredProject({ env = process.env, home = homedir() } = {}) {
  if (env.GOOGLE_CLOUD_PROJECT) return env.GOOGLE_CLOUD_PROJECT;
  for (const dir of geminiCliDirs({ env, home })) {
    try {
      const settings = JSON.parse(await readFile(join(dir, 'settings.json'), 'utf8'));
      const project = settings?.googleCloudProject ?? settings?.project ?? null;
      if (project) return project;
    } catch {
      // ignore missing settings
    }
  }
  return null;
}

function formatGeminiPlan(loadData) {
  const tier = loadData?.paidTier ?? loadData?.currentTier ?? null;
  const id = String(tier?.id ?? '').trim().toLowerCase();
  if (id && TIER_LABELS.has(id)) return TIER_LABELS.get(id);
  const name = String(tier?.name ?? '').trim();
  if (name) return name;
  if (!id) return null;
  return id
    .replace(/-tier$/, '')
    .replace(/[_-]+/g, ' ')
    .replace(/\b\w/g, (c) => c.toUpperCase());
}

export function parseGeminiCliQuota(loadData, quotaData) {
  const buckets = quotaData?.buckets ?? [];
  const byModel = new Map();

  for (const bucket of buckets) {
    const remaining = toFiniteNumber(bucket?.remainingFraction);
    if (remaining === null) continue;
    const clamped = Math.min(1, Math.max(0, remaining));
    const usedPercent = Math.round((1 - clamped) * 1000) / 10;
    const model = String(bucket?.modelId ?? bucket?.model ?? 'Gemini').trim();
    const resetsAt = bucket?.resetTime ?? bucket?.reset_time ?? null;
    const existing = byModel.get(model);
    // If multiple buckets exist for the same model (e.g. input/output token types),
    // show the tightest (highest utilization) bucket.
    if (!existing || usedPercent > existing.usedPercent) {
      byModel.set(model, {
        label: model,
        usedPercent,
        resetsAt,
        category: 'model',
      });
    }
  }

  return {
    kind: 'subscription',
    ok: true,
    plan: formatGeminiPlan(loadData),
    windows: [...byModel.values()],
    credits: null,
    note: null,
  };
}

export async function available(options) {
  return (await readGeminiCliCredentials(options)) !== null;
}

export async function fetchStatus({ env = process.env, home = homedir() } = {}) {
  const creds = await readGeminiCliCredentials({ env, home });
  if (!creds) throw new Error('no Gemini CLI credentials found (is Gemini CLI installed and signed in?)');
  throwIfExpired(creds.expiresAt, EXPIRED_ERROR);

  const configuredProject = await readConfiguredProject({ env, home });
  const baseHeaders = {
    Authorization: `Bearer ${creds.accessToken}`,
    Accept: 'application/json',
  };

  let loadData = null;
  try {
    loadData = await httpJson(`${BASE}/v1internal:loadCodeAssist`, {
      method: 'POST',
      headers: {
        ...baseHeaders,
        ...(configuredProject ? { 'x-goog-user-project': configuredProject } : {}),
      },
      body: {
        ...(configuredProject ? { cloudaicompanionProject: configuredProject } : {}),
        metadata: { ideType: 'IDE_UNSPECIFIED', platform: 'PLATFORM_UNSPECIFIED', pluginType: 'GEMINI' },
      },
    });
  } catch (err) {
    rethrowIfUnauthorized(err, EXPIRED_ERROR);
    if (err.status === 403) {
      const wrapped = new Error(
        'Gemini CLI project access denied — set GOOGLE_CLOUD_PROJECT or run `gemini` once to refresh',
      );
      wrapped.status = 403;
      throw wrapped;
    }
    // Plan/project metadata is best-effort if retrieveUserQuota still works.
    loadData = null;
  }

  const projectId =
    loadData?.cloudaicompanionProject?.id ??
    (typeof loadData?.cloudaicompanionProject === 'string' ? loadData.cloudaicompanionProject : null) ??
    configuredProject;

  let quotaData;
  try {
    quotaData = await httpJson(`${BASE}/v1internal:retrieveUserQuota`, {
      method: 'POST',
      headers: {
        ...baseHeaders,
        ...(projectId ? { 'x-goog-user-project': projectId } : {}),
      },
      body: projectId ? { project: projectId } : {},
    });
  } catch (err) {
    rethrowIfUnauthorized(err, EXPIRED_ERROR);
    if (err.status === 403) {
      const wrapped = new Error(
        'Gemini CLI quota access denied — set GOOGLE_CLOUD_PROJECT or ensure cloudaicompanion.googleapis.com is enabled',
      );
      wrapped.status = 403;
      throw wrapped;
    }
    throw err;
  }

  return parseGeminiCliQuota(loadData, quotaData);
}
