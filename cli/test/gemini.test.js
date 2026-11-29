import { describe, expect, test } from 'bun:test';
import { generateKeyPairSync, createVerify } from 'node:crypto';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  DEFAULT_SCOPES,
  GOOGLE_TOKEN_URL,
  createServiceAccountJwt,
  getGoogleAccessToken,
  parseCredentialJson,
  readGcloudDefaultProject,
  resolveCredentialPath,
} from '../src/google-auth.js';
import { discoverProviders } from '../src/providers/index.js';
import {
  buildBigQuerySpendRequest,
  fetchStatus as fetchGeminiStatus,
  parseBigQuerySpend,
  parseMonitoringQuotas,
  validateBillingTable,
} from '../src/providers/gemini.js';
import {
  available as geminiCliAvailable,
  fetchStatus as fetchGeminiCliStatus,
  formatGeminiPlan,
  parseGeminiCliQuota,
} from '../src/subscriptions/gemini.js';

const CYCLE = {
  start: '2026-11-01T00:00:00.000Z',
  end: '2026-12-01T00:00:00.000Z',
};

describe('google-auth', () => {
  test('signs a verifiable RS256 service account JWT and exchanges it for a token', async () => {
    const { privateKey, publicKey } = generateKeyPairSync('rsa', {
      modulusLength: 2048,
      publicKeyEncoding: { type: 'spki', format: 'pem' },
      privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
    });
    const dir = await mkdtemp(join(tmpdir(), 'sage-sa-'));
    const saPath = join(dir, 'sa.json');
    const sa = {
      type: 'service_account',
      project_id: 'demo-project',
      private_key_id: 'key-123',
      private_key: privateKey,
      client_email: 'sage@demo-project.iam.gserviceaccount.com',
    };
    await writeFile(saPath, JSON.stringify(sa), { mode: 0o600 });

    try {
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

      let receivedBody = null;
      const result = await getGoogleAccessToken({
        serviceAccountPath: saPath,
        nowSec: 1_700_000_000,
        fetchImpl: async (url, opts) => {
          expect(url).toBe(GOOGLE_TOKEN_URL);
          receivedBody = new URLSearchParams(opts.body);
          return new Response(JSON.stringify({ access_token: 'sa-access-token' }), {
            status: 200,
            headers: { 'content-type': 'application/json' },
          });
        },
      });

      expect(receivedBody.get('grant_type')).toBe('urn:ietf:params:oauth:grant-type:jwt-bearer');
      expect(receivedBody.get('assertion')).toBe(jwt);
      expect(result).toEqual({
        accessToken: 'sa-access-token',
        quotaProjectId: null,
        projectId: 'demo-project',
        credentialType: 'service_account',
      });
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test('exchanges gcloud authorized_user ADC refresh token', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-adc-'));
    const gcloudDir = join(dir, '.config', 'gcloud');
    await mkdir(gcloudDir, { recursive: true });
    await writeFile(
      join(gcloudDir, 'application_default_credentials.json'),
      JSON.stringify({
        type: 'authorized_user',
        client_id: 'cid',
        client_secret: 'csec',
        refresh_token: 'rtok',
        quota_project_id: 'quota-proj',
      }),
    );

    try {
      let receivedBody = null;
      const result = await getGoogleAccessToken({
        useAdc: true,
        home: dir,
        env: {},
        fetchImpl: async (_url, opts) => {
          receivedBody = new URLSearchParams(opts.body);
          return new Response(JSON.stringify({ access_token: 'adc-access-token' }), {
            status: 200,
            headers: { 'content-type': 'application/json' },
          });
        },
      });
      expect(receivedBody.get('grant_type')).toBe('refresh_token');
      expect(receivedBody.get('refresh_token')).toBe('rtok');
      expect(result).toEqual({
        accessToken: 'adc-access-token',
        quotaProjectId: 'quota-proj',
        projectId: 'quota-proj',
        credentialType: 'authorized_user',
      });
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test('enforces credential precedence and rejects missing or unsupported files', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-cred-'));
    const envPath = join(dir, 'env.json');
    await writeFile(envPath, '{}');
    try {
      expect(resolveCredentialPath({}, { GOOGLE_APPLICATION_CREDENTIALS: envPath }, dir)).toEqual({
        path: envPath,
        source: 'env',
      });
      expect(() => resolveCredentialPath({ useAdc: true }, {}, dir)).toThrow(
        'gcloud auth application-default login',
      );
      expect(() => parseCredentialJson({ type: 'external_account' })).toThrow(
        'unsupported Google credential type',
      );
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test('falls back to active gcloud CLI session when ADC file is absent', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-gcloud-cli-'));
    const gcloudDir = join(dir, '.config', 'gcloud');
    await mkdir(join(gcloudDir, 'configurations'), { recursive: true });
    await writeFile(join(gcloudDir, 'credentials.db'), 'sqlite-stub');
    await writeFile(join(gcloudDir, 'active_config'), 'default\n');
    await writeFile(
      join(gcloudDir, 'configurations', 'config_default'),
      '[core]\naccount = dev@example.com\nproject = active-gcp-proj\n',
    );

    try {
      expect(readGcloudDefaultProject(dir, {})).toBe('active-gcp-proj');
      const token = await getGoogleAccessToken({
        home: dir,
        env: {},
        execFileImpl: async (cmd, args) => {
          expect(cmd).toBe('gcloud');
          expect(args).toEqual(['auth', 'print-access-token']);
          return { stdout: 'gcloud-cli-token\n' };
        },
      });
      expect(token).toEqual({
        accessToken: 'gcloud-cli-token',
        quotaProjectId: 'active-gcp-proj',
        projectId: 'active-gcp-proj',
        credentialType: 'gcloud_cli',
      });
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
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
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});

describe('Gemini API provider', () => {
  test('validates AI Studio API key via x-goog-api-key header without leaking key in URL', async () => {
    const calls = [];
    const status = await fetchGeminiStatus(
      { apiKey: 'AIza-fake-key' },
      CYCLE,
      {
        httpJsonImpl: async (url, opts) => {
          calls.push({ url, opts });
          return { models: [{ name: 'models/gemini-4-hydrogen' }] };
        },
      },
    );

    expect(calls).toHaveLength(1);
    expect(calls[0].url).toBe('https://generativelanguage.googleapis.com/v1/models');
    expect(calls[0].url.includes('AIza')).toBe(false);
    expect(calls[0].opts.headers['x-goog-api-key']).toBe('AIza-fake-key');
    expect(status.ok).toBe(true);
    expect(status.usageAvailable).toBe(false);
    expect(status.usage).toBeNull();
    expect(status.note).toContain('key valid');
  });

  test('validates BigQuery table identifiers and builds parameterized spend requests', () => {
    expect(validateBillingTable('my-bill-proj.billing_ds.gcp_billing_export_v1_01AB_CD')).toEqual({
      table: 'my-bill-proj.billing_ds.gcp_billing_export_v1_01AB_CD',
      billingProject: 'my-bill-proj',
      dataset: 'billing_ds',
      tableName: 'gcp_billing_export_v1_01AB_CD',
    });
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

  test('combines BigQuery spend and Cloud Monitoring telemetry in fetchStatus', async () => {
    const status = await fetchGeminiStatus(
      {
        projectId: 'my-ai-proj',
        billingTable: 'bill-proj.billing.gcp_billing_export_v1_123',
        useAdc: true,
      },
      CYCLE,
      {
        now: () => Date.parse('2026-11-15T12:00:00Z'),
        getTokenImpl: async () => ({
          accessToken: 'fake-gcp-token',
          quotaProjectId: 'my-ai-proj',
          projectId: 'my-ai-proj',
          credentialType: 'authorized_user',
        }),
        httpJsonImpl: async (url) => {
          if (url.includes('bigquery.googleapis.com')) {
            return { jobComplete: true, rows: [{ f: [{ v: '9.50' }, { v: 'USD' }] }] };
          }
          if (url.includes('api%2Frequest_count')) {
            return { timeSeries: [{ points: [{ value: { int64Value: '512' } }] }] };
          }
          if (url.includes('quota%2Frate%2Fnet_usage')) {
            return {
              timeSeries: [
                {
                  metric: {
                    labels: {
                      quota_metric: 'generativelanguage.googleapis.com/generate_content_input_tokens',
                      limit_name: 'TokensPerMinutePerProject',
                    },
                  },
                  points: [{ value: { int64Value: '250000' } }],
                },
              ],
            };
          }
          if (url.includes('quota%2Flimit')) {
            return {
              timeSeries: [
                {
                  metric: {
                    labels: {
                      quota_metric: 'generativelanguage.googleapis.com/generate_content_input_tokens',
                      limit_name: 'TokensPerMinutePerProject',
                    },
                  },
                  points: [{ value: { int64Value: '1000000' } }],
                },
              ],
            };
          }
          throw new Error(`unexpected URL: ${url}`);
        },
      },
    );

    expect(status.ok).toBe(true);
    expect(status.usageAvailable).toBe(true);
    expect(status.usage).toEqual({ spent: 9.5, currency: 'USD', requests: 512 });
    expect(status.note).toBeNull();
    expect(status.quotas).toHaveLength(1);
    expect(status.quotas[0]).toMatchObject({
      usedPercent: 25,
      limit: 1000000,
      remaining: 750000,
      unit: 'TPM',
    });
  });
});

describe('Gemini CLI subscription adapter', () => {
  test('prefers paidTier over currentTier and maps per-model quota buckets', () => {
    expect(formatGeminiPlan({ paidTier: { id: 'g1-ultra-tier' }, currentTier: { id: 'free-tier' } })).toBe(
      'Google AI Ultra',
    );
    expect(formatGeminiPlan({ paidTier: { id: 'g1-pro-tier' } })).toBe('Google AI Pro');
    expect(formatGeminiPlan({ currentTier: { id: 'free-tier' } })).toBe('Free');

    const status = parseGeminiCliQuota(
      { paidTier: { id: 'g1-pro-tier' }, currentTier: { id: 'free-tier' } },
      {
        buckets: [
          { modelId: 'gemini-4-hydrogen', remainingFraction: 0.75, resetTime: '2026-11-30T00:00:00Z' },
          { modelId: 'gemini-4-hydrogen', remainingFraction: 0.6, resetTime: '2026-11-30T00:00:00Z' },
          { modelId: 'gemini-4-neon', remainingFraction: 0.9, resetTime: '2026-11-30T00:00:00Z' },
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

  test('detects local oauth_creds.json, rejects expired tokens, and surfaces 401 recovery copy', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'sage-geminicli-'));
    const geminiDir = join(dir, '.gemini');
    await mkdir(geminiDir, { recursive: true });
    await writeFile(
      join(geminiDir, 'oauth_creds.json'),
      JSON.stringify({ access_token: 'tok-expired', expiry_date: 1_000 }),
    );

    try {
      expect(await geminiCliAvailable({ env: {}, home: dir })).toBe(true);
      await expect(fetchGeminiCliStatus({ env: {}, home: dir })).rejects.toThrow(
        'Gemini CLI session expired',
      );

      await writeFile(
        join(geminiDir, 'oauth_creds.json'),
        JSON.stringify({ access_token: 'tok-live', expiry_date: Date.now() + 60_000 }),
      );
      await expect(
        fetchGeminiCliStatus({
          env: {},
          home: dir,
          httpJsonImpl: async () => {
            const err = new Error('Unauthorized');
            err.status = 401;
            throw err;
          },
        }),
      ).rejects.toThrow('Gemini CLI session expired');
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});
