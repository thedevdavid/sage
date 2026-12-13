import { httpJson } from '../http.js';
import { sumBuckets } from '../util.js';

const BASE = 'https://api.anthropic.com';
const VERSION = '2023-06-01';
const COST_REPORT_LIMIT = 31;
const MAX_PAGES = 20;

export function parseAnthropicResultUsd(result) {
  if (result?.amount != null && result.amount !== '' && typeof result.amount !== 'boolean') {
    const cents = Number(result.amount);
    if (Number.isFinite(cents)) return cents / 100;
  }
  if (result?.cost_usd != null && result.cost_usd !== '' && typeof result.cost_usd !== 'boolean') {
    const usd = Number(result.cost_usd);
    if (Number.isFinite(usd)) return usd;
  }
  return 0;
}

// Anthropic exposes cost data via the Admin API (/v1/organizations/*), which
// requires an admin key (sk-ant-admin...). A regular key can only be validated.
export async function fetchStatus({ apiKey, adminKey }, cycle, { fetchImpl = fetch } = {}) {
  if (!apiKey && !adminKey) throw new Error('no Anthropic API or admin key configured');
  const auth = (key) => ({ 'x-api-key': key, 'anthropic-version': VERSION });

  if (apiKey) {
    await httpJson(`${BASE}/v1/models`, { headers: auth(apiKey), fetchImpl });
  }

  if (!adminKey) {
    return {
      ok: true,
      usageAvailable: false,
      usage: null,
      note: 'key valid · add an admin key to see spend (console.anthropic.com → settings → admin keys)',
    };
  }

  const startingAt = encodeURIComponent(cycle.start);
  const endingAt = encodeURIComponent(cycle.end);
  const allBuckets = [];
  const seenPages = new Set();
  let page = null;

  for (let i = 0; i < MAX_PAGES; i++) {
    const pageParam = page ? `&page=${encodeURIComponent(page)}` : '';
    const data = await httpJson(
      `${BASE}/v1/organizations/cost_report?starting_at=${startingAt}&ending_at=${endingAt}&limit=${COST_REPORT_LIMIT}${pageParam}`,
      { headers: auth(adminKey), fetchImpl },
    );
    if (Array.isArray(data?.data)) {
      allBuckets.push(...data.data);
    }
    if (!data?.has_more || typeof data?.next_page !== 'string' || !data.next_page) {
      break;
    }
    if (seenPages.has(data.next_page)) break;
    seenPages.add(data.next_page);
    page = data.next_page;
  }

  return {
    ok: true,
    usageAvailable: true,
    usage: { spent: sumBuckets({ data: allBuckets }, parseAnthropicResultUsd), currency: 'USD' },
    note: null,
  };
}
