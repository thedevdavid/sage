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
    const text = await res.text();
    let json = null;
    let parseError = null;
    if (text.trim().length > 0) {
      try {
        json = JSON.parse(text);
      } catch (err) {
        parseError = err;
      }
    }
    if (!res.ok) {
      const message =
        json?.error_description ?? json?.error?.message ?? json?.error ?? json?.message ?? `${res.status} ${res.statusText}`;
      const err = new Error(typeof message === 'string' ? message : JSON.stringify(message));
      err.status = res.status;
      throw err;
    }
    if (parseError) {
      const err = new Error(`invalid JSON response (${res.status}): ${parseError.message}`);
      err.status = res.status;
      throw err;
    }
    return json;
  } finally {
    clearTimeout(timer);
  }
}
