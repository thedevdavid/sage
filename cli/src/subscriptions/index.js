import * as claude from './claude.js';
import * as codex from './codex.js';
import * as antigravity from './antigravity.js';
import * as gemini from './gemini.js';
import * as kimi from './kimi.js';
import * as cursor from './cursor.js';

// Subscription sources are auto-detected from local app/CLI credentials —
// nothing to configure. Anthropic rate-limits its usage endpoint hard,
// so each source declares a minimum fetch interval served from cache.
export const SUBSCRIPTIONS = {
  claude: { fetchStatus: claude.fetchStatus, available: claude.available, minIntervalMs: 5 * 60_000 },
  codex: { fetchStatus: codex.fetchStatus, available: codex.available, minIntervalMs: 60_000 },
  antigravity: { fetchStatus: antigravity.fetchStatus, available: antigravity.available, minIntervalMs: 0 },
  'gemini-cli': { fetchStatus: gemini.fetchStatus, available: gemini.available, minIntervalMs: 5 * 60_000 },
  'kimi-code': { fetchStatus: kimi.fetchStatus, available: kimi.available, minIntervalMs: 60_000 },
  cursor: { fetchStatus: cursor.fetchStatus, available: cursor.available, minIntervalMs: 60_000 },
};

export const SUBSCRIPTION_NAMES = Object.keys(SUBSCRIPTIONS);

// Consistent window ordering across providers: the main quota first
// (weekly/monthly), then short session/rate-limit windows, then the rest.
export function windowRank(label) {
  const l = String(label).toLowerCase();
  if (l.includes('week') || l.includes('month') || l.includes('billing')) return 0;
  if (l.includes('session') || /^\d+h /.test(l) || l.includes('rate limit')) return 1;
  return 2;
}

// The Claude usage API reports its primary buckets twice — as five_hour /
// seven_day and again in a limits list under raw kinds (session, weekly_all) —
// and older app versions wrote those aliases into the shared cache. Collapse
// the aliases so each limit displays once, whatever the source.
const BUCKET_ALIASES = new Map([
  ['session', 'session'],
  ['five_hour', 'session'],
  ['session (5h)', 'session'],
  ['weekly', 'weekly'],
  ['weekly_all', 'weekly'],
  ['seven_day', 'weekly'],
  ['weekly (all models)', 'weekly'],
]);

function bucketKey(label) {
  const l = String(label).toLowerCase();
  return BUCKET_ALIASES.get(l) ?? l;
}

export function sortWindows(windows) {
  const seen = new Set();
  return [...(windows ?? [])]
    .filter((w) => {
      const key = `${w?.category ?? ''}:${bucketKey(w?.label)}`;
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    })
    .sort((a, b) => windowRank(a.label) - windowRank(b.label));
}
