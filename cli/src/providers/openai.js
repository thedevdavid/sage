import { httpJson } from '../http.js';
import { sumBuckets } from '../util.js';

const BASE = 'https://api.openai.com';
const MAX_PAGES = 20;

// OpenAI only exposes cost/usage data through organization endpoints that
// require an Admin key. A regular key can only be validated.
export async function fetchStatus({ apiKey, adminKey }, cycle, { fetchImpl = fetch } = {}) {
  if (!apiKey && !adminKey) throw new Error('no OpenAI API or admin key configured');
  const auth = (key) => ({ Authorization: `Bearer ${key}` });

  if (apiKey) {
    await httpJson(`${BASE}/v1/models`, { headers: auth(apiKey), fetchImpl });
  }

  if (!adminKey) {
    return {
      ok: true,
      usageAvailable: false,
      usage: null,
      note: 'key valid · add an admin key to see spend (platform.openai.com → settings → admin keys)',
    };
  }

  const start = Math.floor(new Date(cycle.start).getTime() / 1000);
  const end = Math.floor(new Date(cycle.end).getTime() / 1000);
  const allBuckets = [];
  const seenPages = new Set();
  let page = null;

  for (let i = 0; i < MAX_PAGES; i++) {
    const pageParam = page ? `&page=${encodeURIComponent(page)}` : '';
    const data = await httpJson(
      `${BASE}/v1/organization/costs?start_time=${start}&end_time=${end}&bucket_width=1d&limit=31${pageParam}`,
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

  const spent = sumBuckets({ data: allBuckets }, (r) => r?.amount?.value);
  let currency = 'USD';
  for (const bucket of allBuckets) {
    const found = bucket?.results?.find((r) => typeof r?.amount?.currency === 'string' && r.amount.currency);
    if (found) {
      currency = found.amount.currency;
      break;
    }
  }

  return {
    ok: true,
    usageAvailable: true,
    usage: { spent, currency },
    note: null,
  };
}
