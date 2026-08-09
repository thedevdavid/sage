// Shared helpers for provider fetchers.

// Sum numeric values out of time-bucketed cost responses
// (OpenAI /organization/costs, Anthropic /organizations/cost_report).
export function sumBuckets(data, pick) {
  let total = 0;
  for (const bucket of data?.data ?? []) {
    for (const result of bucket?.results ?? []) {
      const value = Number(pick(result));
      if (Number.isFinite(value)) total += value;
    }
  }
  return Math.round(total * 100) / 100;
}

// Subscription providers may rotate tokens. Provider modules decide whether
// a refresh is safe for their own local credential store before surfacing an
// actionable re-auth instruction.
export function throwIfExpired(expiresAtMs, message) {
  if (expiresAtMs && expiresAtMs < Date.now()) throw new Error(message);
}

// Map a 401 from a subscription endpoint to the same re-auth instruction.
export function rethrowIfUnauthorized(err, message) {
  if (err.status === 401) throw new Error(message);
  throw err;
}
