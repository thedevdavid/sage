const TIMEOUT_MS = 10_000;

export async function httpJson(
  url,
  { headers = {}, method = 'GET', body = undefined, contentType = 'application/json', fetchImpl = fetch } = {},
) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const encodedBody =
      body === undefined
        ? undefined
        : typeof body === 'string' || body instanceof URLSearchParams
          ? body.toString()
          : JSON.stringify(body);
    const requestHeaders =
      encodedBody !== undefined ? { 'Content-Type': contentType, ...headers } : headers;
    const res = await fetchImpl(url, {
      method,
      headers: requestHeaders,
      body: encodedBody,
      signal: controller.signal,
    });
    let json = null;
    try {
      json = await res.json();
    } catch {
      // non-JSON body; leave null
    }
    if (!res.ok) {
      const message =
        json?.error_description ?? json?.error?.message ?? json?.error ?? json?.message ?? `${res.status} ${res.statusText}`;
      const err = new Error(typeof message === 'string' ? message : JSON.stringify(message));
      err.status = res.status;
      throw err;
    }
    return json;
  } finally {
    clearTimeout(timer);
  }
}
