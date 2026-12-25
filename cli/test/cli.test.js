import { describe, expect, test } from 'bun:test';
import { parseFlags } from '../bin/sage.js';
import { formatReset, formatUsage, formatUsageWarning, formatUsageWindowRow, printStatus } from '../src/format.js';

describe('CLI flag parsing & formatting invariants', () => {
  test('parses boolean flags without swallowing positionals and rejects missing flag values', () => {
    expect(parseFlags(['--json', '--force', 'gemini'], 'usage')).toEqual({
      flags: { json: true, force: true },
      positional: ['gemini'],
    });
    expect(parseFlags(['install', '--project'], 'skill')).toEqual({
      flags: { project: true },
      positional: ['install'],
    });
    expect(parseFlags(['gemini', '--project', 'my-gcp-proj', '--adc'], 'add')).toEqual({
      flags: { project: 'my-gcp-proj', adc: true },
      positional: ['gemini'],
    });

    // Valueless value-taking flags must throw rather than storing `true`.
    expect(() => parseFlags(['--set-reset-day'], 'cycle')).toThrow('requires a value');
    expect(() => parseFlags(['--set-reset-day='], 'cycle')).toThrow('requires a value');
    expect(() => parseFlags(['openai', '--key', '--admin-key', 'sk-admin'], 'add')).toThrow('requires a value');
  });

  test('displays cached API spend/balance when offline instead of hiding it behind the error', () => {
    expect(
      formatUsage({
        ok: true,
        stale: true,
        error: 'fetch failed',
        usage: { spent: 12.5, currency: 'USD' },
      }),
    ).toBe('$12.50 spent this cycle');
  });

  test('formats reset durations without 1h 60m rollover and renders multi-day windows', () => {
    const base = Date.parse('2026-11-29T12:00:00.000Z');
    // 1h 59m 50s rounds cleanly to 2h 0m (never 1h 60m).
    expect(formatReset(new Date(base + (119 * 60 + 50) * 1000).toISOString(), base)).toBe('2h 0m');
    expect(formatReset(new Date(base + (3 * 24 + 4) * 3_600_000).toISOString(), base)).toBe('3d 4h');
    expect(formatReset('2026-12-20T00:00:00.000Z', base)).toBe('2026-12-20');
  });

  test('never invents 100% left when a window has null usedPercent', () => {
    const line = formatUsageWindowRow({
      label: 'Model quota',
      usedPercent: null,
      remaining: 42,
      limit: 100,
      unit: 'requests',
    }, 12);
    expect(line).toContain('42/100 requests');
    expect(line).not.toContain('% left');
  });

  test('surfaces quota unavailability warning in status output even when requests or spend are present', () => {
    const degraded = {
      ok: true,
      usageAvailable: false,
      usage: { requests: 1220 },
      quotas: [],
      note: 'quota limits unavailable: HTTP 403: quota limit permission denied',
    };
    expect(formatUsage(degraded)).toBe('1,220 reqs this cycle');
    expect(formatUsageWarning(degraded)).toBe(degraded.note);

    // Do not duplicate note when usage is null (formatUsage already prints note),
    // and do not emit warnings on healthy statuses.
    expect(formatUsageWarning({ ...degraded, usage: null })).toBeNull();
    expect(formatUsageWarning({ ...degraded, usageAvailable: true })).toBeNull();

    const lines = [];
    const origLog = console.log;
    console.log = (...args) => lines.push(args.join(' '));
    try {
      printStatus({
        cycle: { dayOfCycle: 15, daysInCycle: 30, daysLeft: 15, endDate: '2026-12-01', end: '2026-12-01T00:00:00Z' },
        api: { gemini: degraded },
        subscriptions: {},
        configured: ['gemini'],
        detected: [],
      });
    } finally {
      console.log = origLog;
    }
    const output = lines.join('\n');
    expect(output).toContain('1,220 reqs this cycle');
    expect(output).toContain('quota limits unavailable: HTTP 403: quota limit permission denied');
  });
});
