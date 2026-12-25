import { describe, expect, test } from 'bun:test';
import { generateKeyPairSync, createVerify } from 'node:crypto';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  DEFAULT_SCOPES,
  GOOGLE_TOKEN_URL,
  createServiceAccountJwt,
} from '../src/google-auth.js';
import { discoverProviders } from '../src/providers/index.js';
import {
  buildBigQuerySpendRequest,
  fetchMonitoringSummary,
  fetchStatus,
  parseBigQuerySpend,
  parseMonitoringQuotas,
  validateBillingTable,
} from '../src/providers/gemini.js';
import { parseGeminiCliQuota } from '../src/subscriptions/gemini.js';

const CYCLE = {
  start: '2026-11-01T00:00:00.000Z',
  end: '2026-12-01T00:00:00.000Z',
};

describe('google-auth', () => {
  test('signs a verifiable RS256 service account JWT', () => {
    const { privateKey, publicKey } = generateKeyPairSync('rsa', {
      modulusLength: 2048,
      publicKeyEncoding: { type: 'spki', format: 'pem' },
      privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
    });
    const sa = {
      type: 'service_account',
      private_key_id: 'key-123',
      private_key: privateKey,
      client_email: 'sage@demo-project.iam.gserviceaccount.com',
    };

    const jwt = createServiceAccountJwt(sa, DEFAULT_SCOPES, 1_700_000_000);
    const [h, p, sig] = jwt.split('.');
    const verifier = createVerify('RSA-SHA256');
    verifier.update(`${h}.${p}`);
    expect(verifier.verify(publicKey, Buffer.from(sig, 'base64url'))).toBe(true);
    expect(JSON.parse(Buffer.from(h, 'base64url').toString())).toEqual({
      alg: 'RS256',
      typ: 'JWT',
      kid: 'key-123',
    });
    expect(JSON.parse(Buffer.from(p, 'base64url').toString())).toEqual({
      iss: sa.client_email,
      scope: DEFAULT_SCOPES.join(' '),
      aud: GOOGLE_TOKEN_URL,
      iat: 1_700_000_000,
      exp: 1_700_003_600,
    });
  });
});

describe('provider auto-discovery', () => {
  test('auto-discovers API keys from env and active gcloud project while letting config.json override', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-discover-'));
    const gcloudDir = join(dir, '.config', 'gcloud');
    await mkdir(join(gcloudDir, 'configurations'), { recursive: true });
    await writeFile(join(gcloudDir, 'credentials.db'), 'sqlite-stub');
    await writeFile(
      join(gcloudDir, 'configurations', 'config_default'),
      '[core]\nproject = gcloud-proj\n',
    );

    try {
      const discovered = discoverProviders(
        { openai: { apiKey: 'explicit-openai-key' } },
        {
          home: dir,
          env: {
            OPENAI_API_KEY: 'env-openai-key',
            OPENAI_ADMIN_KEY: 'env-openai-admin',
            ANTHROPIC_API_KEY: 'env-anthropic-key',
            GEMINI_API_KEY: 'env-gemini-key',
            MOONSHOT_API_KEY: 'env-kimi-key',
          },
        },
      );
      expect(discovered).toEqual({
        openai: { apiKey: 'explicit-openai-key', adminKey: 'env-openai-admin' },
        anthropic: { apiKey: 'env-anthropic-key' },
        gemini: { apiKey: 'env-gemini-key', projectId: 'gcloud-proj', useAdc: true },
        kimi: { apiKey: 'env-kimi-key' },
      });

      // Explicit --service-account must NOT inherit ambient gcloud projectId or useAdc.
      const saPath = join(dir, 'sa.json');
      await writeFile(saPath, JSON.stringify({ type: 'service_account', project_id: 'sa-proj' }));
      const explicitSa = discoverProviders(
        { gemini: { serviceAccountPath: saPath } },
        { home: dir, env: {} },
      );
      expect(explicitSa).toEqual({ gemini: { serviceAccountPath: saPath } });

      // GOOGLE_APPLICATION_CREDENTIALS alone discovers Gemini using the SA file's project_id.
      const emptyHome = await mkdtemp(join(tmpdir(), 'sage-empty-home-'));
      try {
        const envSa = discoverProviders(
          {},
          { home: emptyHome, env: { GOOGLE_APPLICATION_CREDENTIALS: saPath } },
        );
        expect(envSa).toEqual({ gemini: { projectId: 'sa-proj', useAdc: true } });
      } finally {
        await rm(emptyHome, { recursive: true, force: true });
      }
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});

describe('Gemini API provider', () => {
  test('rejects unsafe BigQuery table identifiers and builds parameterized spend requests', () => {
    expect(() => validateBillingTable('proj.ds.tbl; DROP TABLE x')).toThrow('invalid BigQuery billing table');
    expect(() => validateBillingTable('only_two.parts')).toThrow('invalid BigQuery billing table');

    const req = buildBigQuerySpendRequest('bill-proj.ds.tbl', CYCLE, 'app-proj');
    expect(req.url).toBe('https://bigquery.googleapis.com/bigquery/v2/projects/bill-proj/queries');
    expect(req.body.useLegacySql).toBe(false);
    expect(req.body.queryParameters.map((p) => p.name)).toEqual([
      'serviceId',
      'cycleStart',
      'cycleEnd',
      'projectId',
    ]);
  });

  test('parses BigQuery spend rows and Cloud Monitoring quotas/requests', () => {
    expect(
      parseBigQuerySpend({
        jobComplete: true,
        rows: [{ f: [{ v: '14.376' }, { v: 'USD' }] }],
      }),
    ).toEqual({ spent: 14.38, currency: 'USD' });

    expect(parseBigQuerySpend({ jobComplete: true, rows: [] })).toEqual({ spent: 0, currency: 'USD' });
    expect(() => parseBigQuerySpend({ jobComplete: false })).toThrow('did not complete');

    const monitoring = parseMonitoringQuotas(
      {
        timeSeries: [
          {
            metric: {
              labels: {
                quota_metric: 'generativelanguage.googleapis.com/generate_content_requests',
                limit_name: 'GenerateContentRequestsPerMinutePerProjectPerBaseModel',
                base_model: 'gemini-4-hydrogen',
              },
            },
            points: [{ value: { int64Value: '15' } }, { value: { int64Value: '24' } }],
          },
        ],
      },
      {
        timeSeries: [
          {
            metric: {
              labels: {
                quota_metric: 'generativelanguage.googleapis.com/generate_content_requests',
                limit_name: 'GenerateContentRequestsPerMinutePerProjectPerBaseModel',
                base_model: 'gemini-4-hydrogen',
              },
            },
            points: [{ value: { int64Value: '60' } }],
          },
        ],
      },
      {
        timeSeries: [
          {
            points: [{ value: { int64Value: '800' } }, { value: { int64Value: '420' } }],
          },
        ],
      },
    );

    expect(monitoring.requests).toBe(1220);
    expect(monitoring.quotas).toEqual([
      {
        label: 'gemini-4-hydrogen (RPM)',
        usedPercent: 40,
        resetsAt: null,
        category: 'rate',
        limit: 60,
        remaining: 36,
        unit: 'RPM',
      },
    ]);
  });

  test('does not report 0% used / 100% remaining when net_usage fetch fails', async () => {
    const summary = await fetchMonitoringSummary(
      'demo-proj',
      CYCLE,
      { Authorization: 'Bearer tok' },
      {
        fetchImpl: async (url) => {
          const filter = new URL(String(url)).searchParams.get('filter') ?? '';
          if (filter.includes('net_usage')) {
            return new Response(JSON.stringify({ error: { message: 'monitoring permission denied' } }), {
              status: 403,
              headers: { 'content-type': 'application/json' },
            });
          }
          if (filter.includes('quota/limit')) {
            return new Response(
              JSON.stringify({
                timeSeries: [
                  {
                    metric: {
                      labels: {
                        quota_metric: 'generativelanguage.googleapis.com/generate_content_requests',
                        limit_name: 'GenerateContentRequestsPerMinutePerProjectPerBaseModel',
                        base_model: 'gemini-4-hydrogen',
                      },
                    },
                    points: [{ value: { int64Value: '60' } }],
                  },
                ],
              }),
              { status: 200, headers: { 'content-type': 'application/json' } },
            );
          }
          return new Response(JSON.stringify({ timeSeries: [] }), {
            status: 200,
            headers: { 'content-type': 'application/json' },
          });
        },
      },
    );

    expect(summary.usageAvailable).toBe(false);
    expect(summary.usageError).toContain('monitoring permission denied');
    expect(summary.limitError).toBeNull();
    expect(summary.quotas).toEqual([
      {
        label: 'gemini-4-hydrogen (RPM)',
        usedPercent: null,
        resetsAt: null,
        category: 'rate',
        limit: 60,
        unit: 'RPM',
      },
    ]);
  });

  test('marks usageAvailable=false when parseMonitoringQuotas receives null limitData', () => {
    const monitoring = parseMonitoringQuotas({ timeSeries: [] }, null, { timeSeries: [] });
    expect(monitoring.usageAvailable).toBe(false);
    expect(monitoring.quotas).toEqual([]);
  });

  test('surfaces quota/limit fetch errors instead of returning silent empty quotas', async () => {
    const mockFetch = async (url) => {
      const filter = new URL(String(url)).searchParams.get('filter') ?? '';
      if (filter.includes('quota/limit')) {
        return new Response(JSON.stringify({ error: { message: 'quota limit permission denied' } }), {
          status: 403,
          headers: { 'content-type': 'application/json' },
        });
      }
      if (filter.includes('net_usage')) {
        return new Response(
          JSON.stringify({
            timeSeries: [
              {
                metric: {
                  labels: {
                    quota_metric: 'generativelanguage.googleapis.com/generate_content_requests',
                    limit_name: 'GenerateContentRequestsPerMinutePerProjectPerBaseModel',
                    base_model: 'gemini-4-hydrogen',
                  },
                },
                points: [{ value: { int64Value: '15' } }],
              },
            ],
          }),
          { status: 200, headers: { 'content-type': 'application/json' } },
        );
      }
      return new Response(
        JSON.stringify({
          timeSeries: [{ points: [{ value: { int64Value: '1220' } }] }],
        }),
        {
          status: 200,
          headers: { 'content-type': 'application/json' },
        },
      );
    };

    const summary = await fetchMonitoringSummary(
      'demo-proj',
      CYCLE,
      { Authorization: 'Bearer tok' },
      { fetchImpl: mockFetch },
    );

    expect(summary.requests).toBe(1220);
    expect(summary.usageAvailable).toBe(false);
    expect(summary.usageError).toBeNull();
    expect(summary.limitError).toContain('quota limit permission denied');
    expect(summary.quotas).toEqual([]);

    const status = await fetchStatus(
      { projectId: 'demo-proj', useAdc: true },
      CYCLE,
      {
        fetchImpl: mockFetch,
        getAccessToken: async () => ({ accessToken: 'tok', projectId: 'demo-proj' }),
      },
    );

    expect(status.ok).toBe(true);
    expect(status.usage).toEqual({ requests: 1220 });
    expect(status.usageAvailable).toBe(false);
    expect(status.quotas).toEqual([]);
    expect(status.note).toContain('quota limits unavailable:');
    expect(status.note).toContain('quota limit permission denied');
  });

  test('surfaces both usageError and limitError when both quota fetches fail', async () => {
    const status = await fetchStatus(
      { projectId: 'demo-proj', useAdc: true },
      CYCLE,
      {
        fetchImpl: async (url) => {
          const filter = new URL(String(url)).searchParams.get('filter') ?? '';
          if (filter.includes('net_usage')) {
            return new Response(JSON.stringify({ error: { message: 'net_usage denied' } }), {
              status: 403,
              headers: { 'content-type': 'application/json' },
            });
          }
          if (filter.includes('quota/limit')) {
            return new Response(JSON.stringify({ error: { message: 'quota/limit denied' } }), {
              status: 403,
              headers: { 'content-type': 'application/json' },
            });
          }
          return new Response(JSON.stringify({ timeSeries: [] }), {
            status: 200,
            headers: { 'content-type': 'application/json' },
          });
        },
        getAccessToken: async () => ({ accessToken: 'tok', projectId: 'demo-proj' }),
      },
    );

    expect(status.usageAvailable).toBe(false);
    expect(status.quotas).toEqual([]);
    expect(status.note).toContain('quota usage unavailable:');
    expect(status.note).toContain('net_usage denied');
    expect(status.note).toContain('quota limits unavailable:');
    expect(status.note).toContain('quota/limit denied');
  });
});

describe('Gemini CLI subscription adapter', () => {
  test('prefers paidTier over currentTier and keeps tightest per-model quota bucket', () => {
    const status = parseGeminiCliQuota(
      { paidTier: { id: 'g1-pro-tier' }, currentTier: { id: 'free-tier' } },
      {
        buckets: [
          { modelId: 'gemini-4-hydrogen', remainingFraction: 0.75, resetTime: '2026-11-30T00:00:00Z' },
          { modelId: 'gemini-4-hydrogen', remainingFraction: 0.6, resetTime: '2026-11-30T00:00:00Z' },
          { modelId: 'gemini-4-neon', remainingFraction: 0.9, resetTime: '2026-11-30T00:00:00Z' },
          { modelId: 'ignored-null', remainingFraction: null },
          { modelId: 'ignored-empty', remainingFraction: '' },
          { modelId: 'ignored-bool', remainingFraction: false },
        ],
      },
    );

    expect(status).toEqual({
      kind: 'subscription',
      ok: true,
      plan: 'Google AI Pro',
      windows: [
        { label: 'gemini-4-hydrogen', usedPercent: 40, resetsAt: '2026-11-30T00:00:00Z', category: 'model' },
        { label: 'gemini-4-neon', usedPercent: 10, resetsAt: '2026-11-30T00:00:00Z', category: 'model' },
      ],
      credits: null,
      note: null,
    });
  });
});
