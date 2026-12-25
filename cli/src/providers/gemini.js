import { httpJson } from '../http.js';
import { getGoogleAccessToken } from '../google-auth.js';

const GEMINI_API_BASE = 'https://generativelanguage.googleapis.com';
const BIGQUERY_BASE = 'https://bigquery.googleapis.com/bigquery/v2';
const MONITORING_BASE = 'https://monitoring.googleapis.com/v3';
const SERVICE_NAME = 'generativelanguage.googleapis.com';

// Strict project.dataset.table validation to prevent SQL injection in BigQuery FROM clauses.
const BILLING_TABLE_RE = /^[A-Za-z0-9_-]+\.[A-Za-z0-9_]+\.[A-Za-z0-9_-]+$/;

export function validateBillingTable(table) {
  const trimmed = String(table ?? '').trim();
  if (!BILLING_TABLE_RE.test(trimmed)) {
    throw new Error(
      `invalid BigQuery billing table "${table ?? ''}" — expected project.dataset.table`,
    );
  }
  const [billingProject, dataset, tableName] = trimmed.split('.');
  return { table: trimmed, billingProject, dataset, tableName };
}

export function buildBigQuerySpendRequest(billingTable, cycle, filterProjectId = null) {
  const { table, billingProject } = validateBillingTable(billingTable);
  const queryParameters = [
    {
      name: 'serviceId',
      parameterType: { type: 'STRING' },
      parameterValue: { value: SERVICE_NAME },
    },
    {
      name: 'cycleStart',
      parameterType: { type: 'TIMESTAMP' },
      parameterValue: { value: cycle.start },
    },
    {
      name: 'cycleEnd',
      parameterType: { type: 'TIMESTAMP' },
      parameterValue: { value: cycle.end },
    },
  ];
  const projectClause = filterProjectId ? ' AND project.id = @projectId' : '';
  if (filterProjectId) {
    queryParameters.push({
      name: 'projectId',
      parameterType: { type: 'STRING' },
      parameterValue: { value: filterProjectId },
    });
  }
  const query = [
    'SELECT',
    '  SUM(cost) + SUM(IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)) AS net_cost,',
    '  ANY_VALUE(currency) AS currency',
    `FROM \`${table}\``,
    "WHERE (service.id = @serviceId OR service.description LIKE '%Generative Language%' OR service.description LIKE '%Gemini API%')",
    '  AND usage_start_time >= @cycleStart',
    '  AND usage_start_time < @cycleEnd' + projectClause,
  ].join('\n');

  return {
    url: `${BIGQUERY_BASE}/projects/${encodeURIComponent(billingProject)}/queries`,
    body: {
      query,
      useLegacySql: false,
      parameterMode: 'NAMED',
      queryParameters,
      timeoutMs: 10_000,
    },
  };
}

export function parseBigQuerySpend(data) {
  if (data?.jobComplete === false) {
    throw new Error('BigQuery billing query did not complete before timeout');
  }
  const row = data?.rows?.[0]?.f;
  const rawCost = row?.[0]?.v;
  const rawCurrency = row?.[1]?.v;
  const cost = rawCost == null ? 0 : Number(rawCost);
  if (!Number.isFinite(cost)) {
    throw new Error(`unexpected BigQuery spend value "${rawCost}"`);
  }
  return {
    spent: Math.round(cost * 100) / 100,
    currency: typeof rawCurrency === 'string' && rawCurrency ? rawCurrency : 'USD',
  };
}

function pointNumber(point) {
  const v = point?.value;
  if (!v) return null;
  if (v.int64Value !== undefined) {
    const n = Number(v.int64Value);
    return Number.isFinite(n) ? n : null;
  }
  if (v.doubleValue !== undefined) {
    const n = Number(v.doubleValue);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

function seriesMaxValue(series) {
  let max = null;
  for (const point of series?.points ?? []) {
    const n = pointNumber(point);
    if (n !== null && (max === null || n > max)) max = n;
  }
  return max;
}

function quotaKey(series) {
  const metric = series?.metric?.labels?.quota_metric ?? '';
  const limitName = series?.metric?.labels?.limit_name ?? '';
  const model = series?.metric?.labels?.base_model ?? series?.resource?.labels?.base_model ?? '';
  return `${metric}|${limitName}|${model}`;
}

function inferQuotaUnit(metricName, limitName) {
  const combined = `${metricName} ${limitName}`.toLowerCase();
  if (combined.includes('token') && combined.includes('minute')) return 'TPM';
  if (combined.includes('token') && combined.includes('day')) return 'TPD';
  if (combined.includes('token')) return 'tokens';
  if (combined.includes('day')) return 'RPD';
  if (combined.includes('minute')) return 'RPM';
  return 'requests';
}

function formatQuotaLabel(metricName, limitName, model) {
  const unit = inferQuotaUnit(metricName, limitName);
  if (model) return `${model} (${unit})`;
  const shortMetric = String(metricName)
    .replace(/^generativelanguage\.googleapis\.com\//, '')
    .replace(/^generate_content_/, '')
    .replace(/[_-]+/g, ' ')
    .trim();
  const base = shortMetric
    ? shortMetric.charAt(0).toUpperCase() + shortMetric.slice(1)
    : 'Gemini API';
  return `${base} (${unit})`;
}

export function parseMonitoringQuotas(
  usageData,
  limitData,
  requestData,
  { usageError = null, limitError = null } = {},
) {
  let requests = null;
  for (const series of requestData?.timeSeries ?? []) {
    for (const point of series?.points ?? []) {
      const n = pointNumber(point);
      if (n !== null) requests = (requests ?? 0) + n;
    }
  }
  if (requests !== null) requests = Math.round(requests);

  const usageByKey = new Map();
  for (const series of usageData?.timeSeries ?? []) {
    const max = seriesMaxValue(series);
    if (max === null) continue;
    const key = quotaKey(series);
    const prev = usageByKey.get(key);
    if (prev === undefined || max > prev) usageByKey.set(key, max);
  }

  const limitsByKey = new Map();
  for (const series of limitData?.timeSeries ?? []) {
    const max = seriesMaxValue(series);
    if (max === null || max <= 0) continue;
    const key = quotaKey(series);
    const prev = limitsByKey.get(key);
    if (!prev || max > prev.limit) {
      limitsByKey.set(key, {
        limit: max,
        metricName: series?.metric?.labels?.quota_metric ?? '',
        limitName: series?.metric?.labels?.limit_name ?? '',
        model: series?.metric?.labels?.base_model ?? series?.resource?.labels?.base_model ?? '',
      });
    }
  }

  const usageAvailable =
    usageData !== null &&
    usageData !== undefined &&
    limitData !== null &&
    limitData !== undefined &&
    !usageError &&
    !limitError;
  const quotas = [];
  for (const [key, entry] of limitsByKey) {
    const label = formatQuotaLabel(entry.metricName, entry.limitName, entry.model);
    const unit = inferQuotaUnit(entry.metricName, entry.limitName);
    if (!usageAvailable) {
      quotas.push({
        label,
        usedPercent: null,
        resetsAt: null,
        category: 'rate',
        limit: entry.limit,
        unit,
      });
      continue;
    }
    const used = usageByKey.get(key) ?? 0;
    const usedPercent = Math.min(100, Math.round((used / entry.limit) * 1000) / 10);
    quotas.push({
      label,
      usedPercent,
      resetsAt: null,
      category: 'rate',
      limit: entry.limit,
      remaining: Math.max(0, Math.round((entry.limit - used) * 10) / 10),
      unit,
    });
  }

  // Prefer actively used quotas first, then highest utilization, then alphabetical.
  quotas.sort((a, b) => {
    const aPct = a.usedPercent ?? -1;
    const bPct = b.usedPercent ?? -1;
    if (bPct !== aPct) return bPct - aPct;
    return a.label.localeCompare(b.label);
  });

  return { requests, quotas, usageAvailable, usageError, limitError };
}

const MAX_MONITORING_PAGES = 20;

function monitoringUrl(projectId, params) {
  const qs = new URLSearchParams(params);
  return `${MONITORING_BASE}/projects/${encodeURIComponent(projectId)}/timeSeries?${qs.toString()}`;
}

export async function fetchAllMonitoringTimeSeries(projectId, params, headers, { fetchImpl = fetch } = {}) {
  const timeSeries = [];
  const seenTokens = new Set();
  let pageToken = null;

  for (let i = 0; i < MAX_MONITORING_PAGES; i++) {
    const query = pageToken ? { ...params, pageToken } : params;
    const data = await httpJson(monitoringUrl(projectId, query), { headers, fetchImpl });
    if (Array.isArray(data?.timeSeries)) {
      timeSeries.push(...data.timeSeries);
    }
    if (typeof data?.nextPageToken !== 'string' || !data.nextPageToken) {
      break;
    }
    if (seenTokens.has(data.nextPageToken)) break;
    seenTokens.add(data.nextPageToken);
    pageToken = data.nextPageToken;
  }

  return { timeSeries };
}

export async function fetchMonitoringSummary(projectId, cycle, headers, { fetchImpl = fetch } = {}) {
  const nowMs = Date.now();
  const cycleEndMs = Math.min(nowMs, new Date(cycle.end).getTime());
  const nowIso = new Date(nowMs).toISOString();
  const tenMinAgoIso = new Date(nowMs - 10 * 60_000).toISOString();
  const oneDayAgoIso = new Date(nowMs - 24 * 3_600_000).toISOString();

  const requestParams = {
    filter: `metric.type="serviceruntime.googleapis.com/api/request_count" AND resource.labels.service="${SERVICE_NAME}"`,
    'interval.startTime': cycle.start,
    'interval.endTime': new Date(Math.max(cycleEndMs, new Date(cycle.start).getTime() + 1000)).toISOString(),
    'aggregation.alignmentPeriod': '86400s',
    'aggregation.perSeriesAligner': 'ALIGN_SUM',
    'aggregation.crossSeriesReducer': 'REDUCE_SUM',
  };
  const usageParams = {
    filter: `metric.type="serviceruntime.googleapis.com/quota/rate/net_usage" AND resource.type="consumer_quota" AND resource.labels.service="${SERVICE_NAME}"`,
    'interval.startTime': tenMinAgoIso,
    'interval.endTime': nowIso,
    'aggregation.alignmentPeriod': '60s',
    'aggregation.perSeriesAligner': 'ALIGN_MAX',
  };
  const limitParams = {
    filter: `metric.type="serviceruntime.googleapis.com/quota/limit" AND resource.type="consumer_quota" AND resource.labels.service="${SERVICE_NAME}"`,
    'interval.startTime': oneDayAgoIso,
    'interval.endTime': nowIso,
    'aggregation.alignmentPeriod': '3600s',
    'aggregation.perSeriesAligner': 'ALIGN_MAX',
  };

  let usageError = null;
  let limitError = null;
  const [usageData, limitData, requestData] = await Promise.all([
    fetchAllMonitoringTimeSeries(projectId, usageParams, headers, { fetchImpl }).catch((err) => {
      usageError = err?.message || String(err || 'unknown error');
      return null;
    }),
    fetchAllMonitoringTimeSeries(projectId, limitParams, headers, { fetchImpl }).catch((err) => {
      limitError = err?.message || String(err || 'unknown error');
      return null;
    }),
    fetchAllMonitoringTimeSeries(projectId, requestParams, headers, { fetchImpl }),
  ]);
  return parseMonitoringQuotas(usageData, limitData, requestData, { usageError, limitError });
}

// Google Gemini API keys validate via /v1/models (x-goog-api-key header) but
// expose no spend or guaranteed rate-limit headers. Authoritative cycle spend
// comes from GCP Cloud Billing BigQuery export, and project-level RPM/TPM/RPD
// quotas & request counts come from Cloud Monitoring via ADC or a service account.
export async function fetchStatus(
  { apiKey, projectId, billingTable, serviceAccountPath, useAdc },
  cycle,
  { fetchImpl = fetch, getAccessToken = getGoogleAccessToken } = {},
) {
  if (apiKey) {
    await httpJson(`${GEMINI_API_BASE}/v1/models`, {
      headers: { 'x-goog-api-key': apiKey },
      fetchImpl,
    });
  }

  const wantsGcp = Boolean(billingTable || projectId || serviceAccountPath || useAdc);
  if (!wantsGcp) {
    if (!apiKey) {
      throw new Error('no Gemini API key or Google Cloud configuration found');
    }
    return {
      ok: true,
      usageAvailable: false,
      usage: null,
      quotas: [],
      note: 'key valid · add --project + --adc/--service-account for quotas, or --billing-table for cycle spend',
    };
  }

  const token = await getAccessToken({ serviceAccountPath, useAdc });
  const effectiveProject = projectId || token.projectId || null;
  const gcpHeaders = {
    Authorization: `Bearer ${token.accessToken}`,
    Accept: 'application/json',
    ...(token.quotaProjectId || effectiveProject
      ? { 'x-goog-user-project': token.quotaProjectId ?? effectiveProject }
      : {}),
  };

  if (!billingTable && !effectiveProject) {
    throw new Error('GCP project ID is required for Cloud Monitoring — pass --project PROJECT_ID');
  }

  let spend = null;
  let monitoring = {
    requests: null,
    quotas: [],
    usageAvailable: true,
    usageError: null,
    limitError: null,
  };

  const tasks = [];
  if (billingTable) {
    const req = buildBigQuerySpendRequest(billingTable, cycle, projectId || null);
    tasks.push(
      httpJson(req.url, { method: 'POST', headers: gcpHeaders, body: req.body, fetchImpl }).then((data) => {
        spend = parseBigQuerySpend(data);
      }),
    );
  }
  if (effectiveProject) {
    tasks.push(
      fetchMonitoringSummary(effectiveProject, cycle, gcpHeaders, { fetchImpl }).then((res) => {
        monitoring = res;
      }),
    );
  }
  await Promise.all(tasks);

  const usage = {};
  if (spend) {
    usage.spent = spend.spent;
    usage.currency = spend.currency;
  }
  if (monitoring.requests !== null) {
    usage.requests = monitoring.requests;
  }
  const hasUsage =
    Boolean(spend) ||
    monitoring.requests !== null ||
    (monitoring.usageAvailable && monitoring.quotas.length > 0);
  const notes = [];
  if (monitoring.usageError) {
    notes.push(`quota usage unavailable: ${monitoring.usageError}`);
  }
  if (monitoring.limitError) {
    notes.push(`quota limits unavailable: ${monitoring.limitError}`);
  }
  if (!spend) {
    notes.push('Cloud Monitoring quotas/requests · add --billing-table project.dataset.table for cycle spend');
  }

  const hasMonitoringError = Boolean(monitoring.usageError || monitoring.limitError);
  return {
    ok: true,
    usageAvailable: hasMonitoringError ? false : hasUsage,
    usage: Object.keys(usage).length > 0 ? usage : null,
    quotas: monitoring.quotas,
    note: notes.length > 0 ? notes.join(' · ') : null,
  };
}
