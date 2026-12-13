import { describe, expect, test } from 'bun:test';
import { chmod, mkdir, mkdtemp, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import { fetchStatus as fetchAnthropicStatus, parseAnthropicResultUsd } from '../src/providers/anthropic.js';
import { fetchStatus as fetchOpenAIStatus } from '../src/providers/openai.js';
import { fetchAllMonitoringTimeSeries } from '../src/providers/gemini.js';
import { httpJson } from '../src/http.js';
import { writePrivateJson } from '../src/util.js';

const CYCLE = {
  start: '2026-11-01T00:00:00.000Z',
  end: '2026-12-01T00:00:00.000Z',
};

function jsonResponse(body) {
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { 'content-type': 'application/json' },
  });
}

describe('Anthropic cost_report parsing & pagination', () => {
  test('parses decimal cents strings in amount to USD and falls back to cost_usd only when amount is absent', () => {
    expect(parseAnthropicResultUsd({ amount: '41280.000000' })).toBeCloseTo(412.8, 6);
    expect(parseAnthropicResultUsd({ amount: '0.000000', cost_usd: '99.99' })).toBe(0);
    expect(parseAnthropicResultUsd({ cost_usd: '12.34' })).toBeCloseTo(12.34, 6);
    expect(parseAnthropicResultUsd({ amount: null, cost_usd: '5.5' })).toBeCloseTo(5.5, 6);
    expect(parseAnthropicResultUsd({ amount: '   ', cost_usd: '5.5' })).toBeCloseTo(5.5, 6);
    expect(parseAnthropicResultUsd({ amount: [], cost_usd: '5.5' })).toBeCloseTo(5.5, 6);
    expect(parseAnthropicResultUsd({ amount: false, cost_usd: '5.5' })).toBeCloseTo(5.5, 6);
    expect(parseAnthropicResultUsd({ amount: '', cost_usd: null })).toBe(0);
  });

  test('requests limit=31 and follows 2-page has_more/next_page pagination', async () => {
    const requestedUrls = [];
    const fetchImpl = async (url) => {
      requestedUrls.push(String(url));
      const parsed = new URL(String(url));
      if (!parsed.searchParams.get('page')) {
        return jsonResponse({
          data: [
            { results: [{ amount: '41280.000000' }, { amount: '150.500000' }] },
          ],
          has_more: true,
          next_page: 'page_2_cursor',
        });
      }
      return jsonResponse({
        data: [
          { results: [{ amount: '249.500000' }] },
        ],
        has_more: false,
        next_page: null,
      });
    };

    const status = await fetchAnthropicStatus({ adminKey: 'sk-ant-admin-test' }, CYCLE, { fetchImpl });
    expect(status.ok).toBe(true);
    expect(status.usage).toEqual({ spent: 416.8, currency: 'USD' });
    expect(requestedUrls).toHaveLength(2);
    expect(new URL(requestedUrls[0]).searchParams.get('limit')).toBe('31');
    expect(new URL(requestedUrls[0]).searchParams.get('page')).toBeNull();
    expect(new URL(requestedUrls[1]).searchParams.get('page')).toBe('page_2_cursor');
  });
});

describe('OpenAI & GCP Monitoring pagination', () => {
  test('follows 2-page OpenAI organization/costs pagination', async () => {
    const requestedUrls = [];
    const fetchImpl = async (url) => {
      requestedUrls.push(String(url));
      const parsed = new URL(String(url));
      if (!parsed.searchParams.get('page')) {
        return jsonResponse({
          data: [{ results: [{ amount: { value: 12.345, currency: 'USD' } }] }],
          has_more: true,
          next_page: 'oai_p2',
        });
      }
      return jsonResponse({
        data: [{ results: [{ amount: { value: 7.655, currency: 'USD' } }] }],
        has_more: false,
        next_page: null,
      });
    };

    const status = await fetchOpenAIStatus({ adminKey: 'sk-admin-test' }, CYCLE, { fetchImpl });
    expect(status.usage).toEqual({ spent: 20, currency: 'USD' });
    expect(requestedUrls).toHaveLength(2);
    expect(new URL(requestedUrls[1]).searchParams.get('page')).toBe('oai_p2');
  });

  test('follows GCP Cloud Monitoring nextPageToken pagination', async () => {
    const requestedUrls = [];
    const fetchImpl = async (url) => {
      requestedUrls.push(String(url));
      const parsed = new URL(String(url));
      if (!parsed.searchParams.get('pageToken')) {
        return jsonResponse({
          timeSeries: [{ points: [{ value: { int64Value: '100' } }] }],
          nextPageToken: 'tok-2',
        });
      }
      return jsonResponse({
        timeSeries: [{ points: [{ value: { int64Value: '250' } }] }],
      });
    };

    const result = await fetchAllMonitoringTimeSeries(
      'demo-proj',
      { filter: 'metric.type="test"' },
      { Authorization: 'Bearer tok' },
      { fetchImpl },
    );
    expect(result.timeSeries).toHaveLength(2);
    expect(requestedUrls).toHaveLength(2);
    expect(new URL(requestedUrls[1]).searchParams.get('pageToken')).toBe('tok-2');
  });
});

describe('writePrivateJson directory permissions', () => {
  test('does not mutate existing non-.sage parent directory permissions while enforcing 0600 on file and 0700 on new/.sage dirs', async () => {
    const base = await mkdtemp(join(tmpdir(), 'sage-priv-'));
    try {
      // Pre-existing shared-style directory (0755) must keep its mode.
      const sharedDir = join(base, 'shared');
      await mkdir(sharedDir, { mode: 0o755 });
      await chmod(sharedDir, 0o755);
      const sharedFile = join(sharedDir, 'snapshot.json');
      writePrivateJson(sharedFile, { ok: true });
      expect((await stat(sharedDir)).mode & 0o777).toBe(0o755);
      expect((await stat(sharedFile)).mode & 0o777).toBe(0o600);

      // Newly created nested directory gets 0700.
      const newDir = join(base, 'fresh-dir');
      const newFile = join(newDir, 'data.json');
      writePrivateJson(newFile, { ok: true });
      expect((await stat(newDir)).mode & 0o777).toBe(0o700);
      expect((await stat(newFile)).mode & 0o777).toBe(0o600);

      // Pre-existing .sage directory is tightened to 0700.
      const sageDir = join(base, '.sage');
      await mkdir(sageDir, { mode: 0o755 });
      await chmod(sageDir, 0o755);
      writePrivateJson(join(sageDir, 'config.json'), { ok: true });
      expect((await stat(sageDir)).mode & 0o777).toBe(0o700);
    } finally {
      await rm(base, { recursive: true, force: true });
    }
  });
});

describe('httpJson strict JSON parsing', () => {
  test('rejects non-empty non-JSON HTTP 200 bodies instead of collapsing to null', async () => {
    await expect(
      httpJson('https://example.test/api', {
        fetchImpl: async () =>
          new Response('<html><body>Sign in</body></html>', {
            status: 200,
            headers: { 'content-type': 'text/html' },
          }),
      }),
    ).rejects.toThrow('invalid JSON response (200)');

    expect(
      await httpJson('https://example.test/empty', {
        fetchImpl: async () => new Response('', { status: 204 }),
      }),
    ).toBeNull();
  });
});
