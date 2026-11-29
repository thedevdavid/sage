import { describe, expect, test } from 'bun:test';
import { createCipheriv, pbkdf2Sync } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { decryptChromiumCookie, parseClaudeUsage } from '../src/subscriptions/claude-desktop.js';
import { refreshKimiCodeCredentials } from '../src/subscriptions/kimi-auth.js';
import { parseKimiUsage } from '../src/subscriptions/kimi.js';
import { sortWindows } from '../src/subscriptions/index.js';

describe('Claude Desktop session helpers', () => {
  test('decrypts the Chromium v10 cookie payload used by Claude Desktop', () => {
    const safeStoragePassword = 'fixture-safe-storage';
    const key = pbkdf2Sync(safeStoragePassword, 'saltysalt', 1003, 16, 'sha1');
    const iv = Buffer.alloc(16, 0x20);
    const plaintext = Buffer.concat([Buffer.alloc(32, 0xab), Buffer.from('active-session')]);
    const cipher = createCipheriv('aes-128-cbc', key, iv);
    const encrypted = Buffer.concat([Buffer.from('v10'), cipher.update(plaintext), cipher.final()]);

    expect(decryptChromiumCookie(encrypted, safeStoragePassword)).toBe('active-session');
  });

  test('parses Claude rate_limits maps, limits[] dedup, and preserves null usedPercent', () => {
    const parsed = parseClaudeUsage({
      five_hour: { utilization: 12 },
      rate_limits: {
        requests_per_min: { detail: { remaining: 50 }, unit: 'RPM' },
      },
      limits: [
        { kind: 'session', percent: 12 },
        { model: { display_name: 'Fable' }, percent: 45 },
      ],
    }, null);
    expect(parsed.windows).toEqual([
      { label: 'Session (5h)', usedPercent: 12, resetsAt: null },
      { label: 'Requests Per Min', usedPercent: null, resetsAt: null, category: 'rate', remaining: 50, unit: 'RPM' },
      { label: 'Fable', usedPercent: 45, resetsAt: null, category: 'model' },
    ]);
  });

  test('preserves null usedPercent in Kimi limits when only remaining or limit is present', () => {
    const parsed = parseKimiUsage({
      limits: [{ model: 'kimi-k2', detail: { remaining: 12 } }],
    }, null);
    expect(parsed.windows).toEqual([
      { label: 'kimi-k2', usedPercent: null, resetsAt: null, category: 'model', remaining: 12, unit: 'requests' },
    ]);
  });
});

describe('Kimi Code refresh helpers', () => {
  test('persists rotated Kimi credentials without losing the refresh token', async () => {
    const directory = await mkdtemp(join(tmpdir(), 'sage-kimi-'));
    const path = join(directory, 'kimi-code.json');
    const raw = {
      access_token: 'old-access-token',
      refresh_token: 'old-refresh-token',
      expires_at: 1,
      scope: 'kimi-code',
      token_type: 'Bearer',
    };
    await writeFile(path, `${JSON.stringify(raw)}\n`, { mode: 0o600 });
    try {
      const credentials = await refreshKimiCodeCredentials({
        token: raw.access_token,
        refreshToken: raw.refresh_token,
        expiresAt: 1,
        path,
        raw,
      }, {
        now: 1_000_000,
        identity: { version: '0.34.0', deviceId: 'fixture-device-id' },
        fetchImpl: async () => new Response(JSON.stringify({
          access_token: 'new-access-token',
          refresh_token: 'new-refresh-token',
          expires_in: 900,
          token_type: 'Bearer',
          scope: 'kimi-code',
        }), { status: 200, headers: { 'content-type': 'application/json' } }),
      });

      expect(credentials.token).toBe('new-access-token');
      expect(credentials.refreshToken).toBe('new-refresh-token');
      const saved = JSON.parse(await readFile(path, 'utf8'));
      expect(saved.access_token).toBe('new-access-token');
      expect(saved.refresh_token).toBe('new-refresh-token');
      expect(saved.expires_at).toBe(1900);
    } finally {
      await rm(directory, { recursive: true, force: true });
    }
  });
});

describe('sortWindows', () => {
  test('collapses the Claude API bucket aliases written by older app versions', () => {
    // Shape of a poisoned shared cache: primary buckets plus their limits[]
    // aliases (session, weekly_all), each reported twice.
    const windows = sortWindows([
      { label: 'Weekly (all models)', usedPercent: 89 },
      { label: 'weekly_all', usedPercent: 89 },
      { label: 'Session (5h)', usedPercent: 2 },
      { label: 'session', usedPercent: 2 },
      { label: 'Fable', usedPercent: 100, category: 'model' },
    ]);
    expect(windows.map((w) => w.label)).toEqual(['Weekly (all models)', 'Session (5h)', 'Fable']);
  });

  test('keeps distinct windows with the same rank', () => {
    const windows = sortWindows([
      { label: '5h', category: 'rate' },
      { label: 'Concurrency', category: 'rate' },
      { label: 'Weekly' },
    ]);
    expect(windows.map((w) => w.label)).toEqual(['Weekly', '5h', 'Concurrency']);
  });
});
