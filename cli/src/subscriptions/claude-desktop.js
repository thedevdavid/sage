import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { homedir, platform } from 'node:os';
import { join } from 'node:path';
import { createDecipheriv, pbkdf2Sync } from 'node:crypto';
import { httpJson } from '../http.js';
import { canonicalBucketKey, toFiniteNumber } from '../util.js';

const execFileP = promisify(execFile);
const CLAUDE_DATA_DIR = join(homedir(), 'Library', 'Application Support', 'Claude');
const COOKIE_DB = join(CLAUDE_DATA_DIR, 'Cookies');
const COOKIE_QUERY = `
  SELECT name, hex(encrypted_value), value
  FROM cookies
  WHERE host_key LIKE '%claude.ai'
    AND (length(encrypted_value) > 0 OR length(value) > 0);
`;
const SESSION_COOKIE_NAMES = new Set(['sessionKey', 'sessionKeyV3', 'sessionKeyLC', 'sessionKeyV3LC']);
const COOKIE_USER_AGENT =
  'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/139.0.0.0 Safari/537.36';

function printable(buffer) {
  return [...buffer].every((byte) => byte >= 0x20 && byte <= 0x7e);
}

function toEncryptedBuffer(value) {
  if (Buffer.isBuffer(value)) return value;
  if (typeof value !== 'string') return null;
  try {
    return Buffer.from(value, 'hex');
  } catch {
    return null;
  }
}

// Claude Desktop uses Chromium's macOS cookie format: PBKDF2-HMAC-SHA1 and
// AES-128-CBC with the v10 prefix. Newer Chromium builds prepend a 32-byte
// metadata block to the decrypted value; support both generations.
export function decryptChromiumCookie(encryptedValue, safeStoragePassword) {
  const encrypted = toEncryptedBuffer(encryptedValue);
  if (!encrypted || encrypted.subarray(0, 3).toString() !== 'v10') return null;
  const key = pbkdf2Sync(safeStoragePassword, 'saltysalt', 1003, 16, 'sha1');
  try {
    const decipher = createDecipheriv('aes-128-cbc', key, Buffer.alloc(16, 0x20));
    const plaintext = Buffer.concat([
      decipher.update(encrypted.subarray(3)),
      decipher.final(),
    ]);
    if (printable(plaintext)) return plaintext.toString('utf8');
    const withoutMetadata = plaintext.subarray(32);
    return printable(withoutMetadata) ? withoutMetadata.toString('utf8') : null;
  } catch {
    return null;
  }
}

async function readClaudeSafeStoragePassword() {
  const { stdout } = await execFileP(
    '/usr/bin/security',
    ['find-generic-password', '-s', 'Claude Safe Storage', '-a', 'Claude Key', '-w'],
    { timeout: 5000, maxBuffer: 64 * 1024 },
  );
  return stdout.trim();
}

export async function readClaudeDesktopCookies() {
  if (platform() !== 'darwin') return null;
  try {
    const safeStoragePassword = await readClaudeSafeStoragePassword();
    if (!safeStoragePassword) return null;
    const { stdout } = await execFileP(
      '/usr/bin/sqlite3',
      ['-readonly', '-separator', '\t', COOKIE_DB, COOKIE_QUERY],
      { timeout: 5000, maxBuffer: 2 * 1024 * 1024 },
    );
    const cookies = new Map();
    for (const line of stdout.split('\n')) {
      if (!line) continue;
      const [name, encryptedHex, plaintext] = line.split('\t');
      if (!name) continue;
      const value = encryptedHex
        ? decryptChromiumCookie(encryptedHex, safeStoragePassword)
        : plaintext;
      if (value) cookies.set(name, value);
    }
    return [...SESSION_COOKIE_NAMES].some((name) => cookies.has(name)) ? cookies : null;
  } catch {
    return null;
  }
}

function desktopHeaders(cookies) {
  return {
    Cookie: [...cookies].map(([name, value]) => `${name}=${value}`).join('; '),
    Accept: 'application/json',
    'Accept-Language': 'en-US,en;q=0.9',
    Referer: 'https://claude.ai/',
    'User-Agent': COOKIE_USER_AGENT,
  };
}

function planName(organization) {
  const tier = String(organization?.rate_limit_tier ?? '').trim();
  const multiplier = tier.match(/(\d+x)/i)?.[1];
  if (/max/i.test(tier)) return multiplier ? `Max (${multiplier})` : 'Max';
  if (/pro/i.test(tier)) return multiplier ? `Pro (${multiplier})` : 'Pro';
  if (/team/i.test(tier)) return 'Team';
  if (/enterprise/i.test(tier)) return 'Enterprise';
  const billing = String(organization?.billing_type ?? '').trim();
  return billing ? billing.charAt(0).toUpperCase() + billing.slice(1) : null;
}

function modelLabelFromKey(key) {
  const raw = String(key ?? '')
    .replace(/^seven_day_/, '')
    .replace(/^model_limit_/, '');
  const label = raw.replace(/[_-]+/g, ' ').replace(/\b\w/g, (part) => part.toUpperCase()).trim();
  return label || 'Model';
}

function extractModelLabel(value) {
  return (
    value?.scope?.model?.display_name ??
    value?.model?.display_name ??
    value?.model_name ??
    (typeof value?.model === 'string' ? value.model : null) ??
    null
  );
}

function parseRateLimitEntry(value, fallbackLabel = null) {
  const detail = value?.detail && typeof value.detail === 'object' ? value.detail : value;
  const limit = toFiniteNumber(detail?.limit ?? value?.capacity);
  const remaining = toFiniteNumber(detail?.remaining);
  const directUsed = toFiniteNumber(detail?.utilization ?? detail?.used_percent ?? detail?.percent);
  const hasLimit = limit !== null;
  const hasRemaining = remaining !== null;
  const usedPercent = directUsed !== null
    ? directUsed
    : hasLimit && hasRemaining && limit > 0
      ? Math.round(((limit - remaining) / limit) * 1000) / 10
      : null;
  if (usedPercent === null && !hasLimit && !hasRemaining) return null;
  return {
    label: value?.name ?? value?.label ?? value?.kind ?? fallbackLabel ?? 'Rate limit',
    usedPercent,
    resetsAt: detail?.resets_at ?? detail?.reset_at ?? null,
    category: 'rate',
    ...(hasLimit ? { limit } : {}),
    ...(hasRemaining ? { remaining } : {}),
    unit: value?.unit ?? detail?.unit ?? 'requests',
  };
}

export function parseClaudeUsage(data, organization) {
  const windows = [];
  const modelNames = new Map([
    ['seven_day_opus', 'Opus'],
    ['seven_day_sonnet', 'Sonnet'],
  ]);
  for (const [key, label] of [['five_hour', 'Session (5h)'], ['seven_day', 'Weekly (all models)'], ...modelNames]) {
    const value = data?.[key];
    const used = toFiniteNumber(value?.utilization);
    if (used === null) continue;
    windows.push({ label: label ?? key, usedPercent: used, resetsAt: value?.resets_at ?? null, ...(modelNames.has(key) ? { category: 'model' } : {}) });
  }
  for (const [key, value] of Object.entries(data ?? {})) {
    if (!key.startsWith('seven_day_') || modelNames.has(key) || !value || typeof value !== 'object') continue;
    const used = toFiniteNumber(value.utilization);
    if (used !== null) {
      windows.push({ label: modelLabelFromKey(key), usedPercent: used, resetsAt: value.resets_at ?? null, category: 'model' });
    }
  }
  for (const value of data?.model_limits ?? []) {
    const model = extractModelLabel(value);
    const used = toFiniteNumber(value?.utilization ?? value?.used_percent ?? value?.percent);
    if (model && used !== null) {
      windows.push({ label: model, usedPercent: used, resetsAt: value?.resets_at ?? value?.reset_at ?? null, category: 'model' });
    }
  }
  if (Array.isArray(data?.rate_limits)) {
    for (const value of data.rate_limits) {
      const parsed = parseRateLimitEntry(value);
      if (parsed) windows.push(parsed);
    }
  } else if (data?.rate_limits && typeof data.rate_limits === 'object') {
    for (const [key, value] of Object.entries(data.rate_limits)) {
      if (!value || typeof value !== 'object') continue;
      const parsed = parseRateLimitEntry(value, modelLabelFromKey(key));
      if (parsed) windows.push(parsed);
    }
  }
  for (const limit of data?.limits ?? []) {
    const model = extractModelLabel(limit);
    const label = model ?? limit?.kind ?? 'Limit';
    const used = toFiniteNumber(limit?.percent ?? limit?.utilization);
    if (used === null) continue;
    const duplicate = windows.some((existing) => {
      if (model) {
        return existing.category === 'model' && existing.label.toLowerCase() === model.toLowerCase();
      }
      return !existing.category && canonicalBucketKey(existing.label) === canonicalBucketKey(label);
    });
    if (duplicate) continue;
    windows.push({
      label,
      usedPercent: used,
      resetsAt: limit?.resets_at ?? limit?.reset_at ?? null,
      ...(model ? { category: 'model' } : {}),
    });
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
    plan: planName(organization),
    windows,
    credits,
    note: null,
  };
}

function organizationId(organization) {
  return organization?.uuid ?? organization?.organization_uuid ?? organization?.id ?? null;
}

async function fetchOrganizations(headers) {
  const data = await httpJson('https://claude.ai/api/organizations', { headers });
  return Array.isArray(data) ? data : [];
}

export async function fetchClaudeDesktopStatus() {
  const cookies = await readClaudeDesktopCookies();
  if (!cookies) throw new Error('no active Claude Desktop session found');
  const headers = desktopHeaders(cookies);
  const activeId = cookies.get('lastActiveOrg');

  let organizations = [];
  let activeOrganization = null;
  if (activeId) {
    // Usage works with the active-org cookie even when the organization list is
    // briefly challenged by Cloudflare. Plan metadata is best-effort.
    const [usage, listed] = await Promise.all([
      httpJson(`https://claude.ai/api/organizations/${encodeURIComponent(activeId)}/usage`, { headers }),
      fetchOrganizations(headers).catch(() => []),
    ]);
    organizations = listed;
    activeOrganization = organizations.find((organization) => organizationId(organization) === activeId) ?? null;
    return parseClaudeUsage(usage, activeOrganization);
  }

  organizations = await fetchOrganizations(headers);
  activeOrganization = organizations[0] ?? null;
  const id = organizationId(activeOrganization);
  if (!id) throw new Error('Claude Desktop session has no active organization');
  const usage = await httpJson(`https://claude.ai/api/organizations/${encodeURIComponent(id)}/usage`, { headers });
  return parseClaudeUsage(usage, activeOrganization);
}
