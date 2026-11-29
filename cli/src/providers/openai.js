import { httpJson } from '../http.js';
import { sumBuckets } from '../util.js';

const BASE = 'https://api.openai.com';

// OpenAI only exposes cost/usage data through organization endpoints that
// require an Admin key. A regular key can only be validated.
export async function fetchStatus({ apiKey, adminKey }, cycle) {
  if (!apiKey && !adminKey) throw new Error('no OpenAI API or admin key configured');
  const auth = (key) => ({ Authorization: `Bearer ${key}` });

  if (apiKey) {
    await httpJson(`${BASE}/v1/models`, { headers: auth(apiKey) });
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
  const data = await httpJson(
    `${BASE}/v1/organization/costs?start_time=${start}&end_time=${end}&bucket_width=1d&limit=31`,
    { headers: auth(adminKey) },
  );

  const spent = sumBuckets(data, (r) => r?.amount?.value);
  const currency = data?.data?.[0]?.results?.[0]?.amount?.currency ?? 'USD';

  return {
    ok: true,
    usageAvailable: true,
    usage: { spent, currency },
    note: null,
  };
}
