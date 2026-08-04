const TIMEOUT_MS = 10_000;

export async function httpJson(url, { headers = {}, method = 'GET', body = undefined } = {}) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const res = await fetch(url, {
      method,
      headers: body !== undefined ? { 'Content-Type': 'application/json', ...headers } : headers,
      body: body !== undefined ? JSON.stringify(body) : undefined,
      signal: controller.signal,
    });
    let json = null;
    try {
      json = await res.json();
    } catch {
      // non-JSON body; leave null
    }
    if (!res.ok) {
      const message = json?.error?.message ?? json?.error ?? `${res.status} ${res.statusText}`;
      const err = new Error(typeof message === 'string' ? message : JSON.stringify(message));
      err.status = res.status;
      throw err;
    }
    return json;
  } finally {
    clearTimeout(timer);
  }
}
