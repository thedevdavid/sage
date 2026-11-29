import { httpJson } from '../http.js';
import { sumBuckets } from '../util.js';

const BASE = 'https://api.anthropic.com';
const VERSION = '2023-06-01';

// Anthropic exposes cost data via the Admin API (/v1/organizations/*), which
// requires an admin key (sk-ant-admin...). A regular key can only be validated.
export async function fetchStatus({ apiKey, adminKey }, cycle) {
  if (!apiKey && !adminKey) throw new Error('no Anthropic API or admin key configured');
  const auth = (key) => ({ 'x-api-key': key, 'anthropic-version': VERSION });

  if (apiKey) {
    await httpJson(`${BASE}/v1/models`, { headers: auth(apiKey) });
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
  const data = await httpJson(
    `${BASE}/v1/organizations/cost_report?starting_at=${startingAt}&ending_at=${endingAt}`,
    { headers: auth(adminKey) },
  );

  return {
    ok: true,
    usageAvailable: true,
    usage: { spent: sumBuckets(data, (r) => r?.cost_usd), currency: 'USD' },
    note: null,
  };
}
