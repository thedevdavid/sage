import { describe, expect, test } from 'bun:test';
import { createCipheriv, pbkdf2Sync } from 'node:crypto';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { parseClaudeDesktopUsage, decryptChromiumCookie } from '../src/subscriptions/claude-desktop.js';
import { buildKimiRefreshRequest, refreshKimiCodeCredentials } from '../src/subscriptions/kimi-auth.js';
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

  test('maps Claude Desktop usage windows and extra usage into Sage status', () => {
    const status = parseClaudeDesktopUsage({
      five_hour: { utilization: 12.5, resets_at: '2026-08-09T12:00:00Z' },
      seven_day: { utilization: 44, resets_at: '2026-08-14T12:00:00Z' },
      extra_usage: { is_enabled: true, used_credits: 2.5, monthly_limit: 10, currency: 'USD' },
    }, { rate_limit_tier: 'max_20x' });

    expect(status.plan).toBe('Max (20x)');
    expect(status.windows).toEqual([
      { label: 'Session (5h)', usedPercent: 12.5, resetsAt: '2026-08-09T12:00:00Z' },
      { label: 'Weekly (all models)', usedPercent: 44, resetsAt: '2026-08-14T12:00:00Z' },
    ]);
    expect(status.credits).toEqual({ used: 2.5, limit: 10, currency: 'USD' });
  });
});

describe('Kimi Code refresh helpers', () => {
  test('builds the same device-aware refresh request as Kimi Code', () => {
    const request = buildKimiRefreshRequest({
      refreshToken: 'fixture-refresh-token',
      version: '0.34.0',
      deviceId: 'fixture-device-id',
    });

    expect(request.url).toBe('https://auth.kimi.com/api/oauth/token');
    expect(request.options.method).toBe('POST');
    expect(request.options.headers['X-Msh-Platform']).toBe('kimi_code_cli');
    expect(request.options.headers['X-Msh-Version']).toBe('0.34.0');
    expect(request.options.headers['X-Msh-Device-Id']).toBe('fixture-device-id');
    expect(new URLSearchParams(request.options.body).get('grant_type')).toBe('refresh_token');
    expect(new URLSearchParams(request.options.body).get('refresh_token')).toBe('fixture-refresh-token');
  });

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
