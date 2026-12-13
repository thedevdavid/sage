import { describe, expect, test } from 'bun:test';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  fetchStatus,
  installAntigravityHook,
  parseAntigravitySnapshot,
  recordAntigravitySnapshot,
} from '../src/subscriptions/antigravity.js';

describe('Antigravity statusLine hook & subscription', () => {
  test('records sanitized snapshot without leaking email/cwd and preserves quota on empty startup payloads', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-agy-'));
    try {
      recordAntigravitySnapshot(
        {
          cwd: '/secret/workspace',
          email: 'dev@example.com',
          transcript_path: '/tmp/transcript.jsonl',
          plan_tier: 'Pro',
          quota: {
            'gemini-weekly': {
              remaining_fraction: 0.9378,
              reset_time: '2026-12-06T07:50:32Z',
              reset_in_seconds: 560580,
            },
          },
        },
        { home: dir, env: {}, now: () => '2026-11-29T14:25:00.000Z' },
      );

      const savedRaw = await readFile(join(dir, '.sage', 'antigravity.json'), 'utf8');
      expect(savedRaw.includes('dev@example.com')).toBe(false);
      expect(savedRaw.includes('/secret/workspace')).toBe(false);
      expect(savedRaw.includes('transcript.jsonl')).toBe(false);

      // Empty startup payload must leave previous snapshot untouched; tier-only update keeps quota.
      expect(recordAntigravitySnapshot({ agent_state: 'initializing', quota: {} }, { home: dir, env: {} })).toBeNull();
      recordAntigravitySnapshot(
        { plan_tier: 'Ultra', quota: {} },
        { home: dir, env: {}, now: () => '2026-11-29T14:30:00.000Z' },
      );

      const status = await fetchStatus({ home: dir, env: {} });
      expect(status.plan).toBe('Ultra');
      expect(status.windows).toEqual([
        {
          label: 'Gemini Weekly',
          usedPercent: 6.2,
          resetsAt: '2026-12-06T07:50:32Z',
        },
      ]);
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test('parses reset_in_seconds fallback, remaining_amount rows, and skips disabled buckets', () => {
    const status = parseAntigravitySnapshot({
      planTier: 'Pro',
      updatedAt: '2026-11-29T12:00:00.000Z',
      quota: {
        'gemini-5h': { remaining_fraction: 0.75, reset_in_seconds: 3600 },
        'ai-credits': { remaining_amount: 42 },
        'disabled-bucket': { remaining_fraction: 0.1, disabled: true },
      },
    });
    expect(status.windows).toEqual([
      {
        label: 'Gemini (5h)',
        usedPercent: 25,
        resetsAt: '2026-11-29T13:00:00.000Z',
      },
      {
        label: 'AI Credits',
        usedPercent: null,
        resetsAt: null,
        category: 'rate',
        remaining: 42,
        unit: 'remaining',
      },
    ]);
  });

  test('does not coerce null/empty/boolean remaining_fraction into 0 (100% used) when remaining_amount is present', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-agy-null-'));
    try {
      const recorded = recordAntigravitySnapshot(
        {
          plan_tier: 'Pro',
          quota: {
            'ai-credits': {
              remaining_fraction: null,
              remaining_amount: 450,
              reset_in_seconds: null,
            },
            'rate-empty': {
              remaining_fraction: '',
              remaining_amount: 120,
              reset_in_seconds: false,
            },
          },
        },
        { home: dir, env: {}, now: () => '2026-11-29T12:00:00.000Z' },
      );

      expect(recorded.quota['ai-credits']).toEqual({ remaining_amount: 450 });
      expect(recorded.quota['rate-empty']).toEqual({ remaining_amount: 120 });

      // Also verify parseAntigravitySnapshot directly against raw null/empty/boolean fields.
      const parsed = parseAntigravitySnapshot({
        planTier: 'Pro',
        updatedAt: '2026-11-29T12:00:00.000Z',
        quota: {
          'ai-credits': {
            remaining_fraction: null,
            remaining_amount: 450,
            reset_in_seconds: null,
          },
        },
      });
      expect(parsed.windows).toEqual([
        {
          label: 'AI Credits',
          usedPercent: null,
          resetsAt: null,
          category: 'rate',
          remaining: 450,
          unit: 'remaining',
        },
      ]);
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test('installs statusLine into settings.json without clobbering other keys or custom hooks unless forced', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-agy-settings-'));
    const settingsFile = join(dir, 'settings.json');
    await writeFile(settingsFile, JSON.stringify({ verbosity: 'low', useG1Credits: true }));

    try {
      const res = installAntigravityHook({ env: { ANTIGRAVITY_CLI_SETTINGS: settingsFile } });
      expect(res.path).toBe(settingsFile);
      const saved = JSON.parse(await readFile(settingsFile, 'utf8'));
      expect(saved.verbosity).toBe('low');
      expect(saved.useG1Credits).toBe(true);
      expect(saved.statusLine).toEqual({
        type: 'command',
        command: 'sage hook antigravity',
        enabled: true,
        stack_with_default: true,
      });

      // Custom command should not be overwritten without --force.
      await writeFile(
        settingsFile,
        JSON.stringify({ statusLine: { type: 'command', command: 'my-custom.sh' } }),
      );
      expect(() => installAntigravityHook({ env: { ANTIGRAVITY_CLI_SETTINGS: settingsFile } })).toThrow(
        '--force',
      );
      installAntigravityHook({ force: true, env: { ANTIGRAVITY_CLI_SETTINGS: settingsFile } });
      const forced = JSON.parse(await readFile(settingsFile, 'utf8'));
      expect(forced.statusLine.command).toBe('sage hook antigravity');
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});
