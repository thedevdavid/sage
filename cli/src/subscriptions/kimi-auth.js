import { chmod, mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { homedir, hostname, platform, release, arch } from 'node:os';
import { basename, dirname, join } from 'node:path';

const DEFAULT_OAUTH_HOST = 'https://auth.kimi.com';
const CLIENT_ID = '17e5f671-d194-4dfb-9706-5516cb48c098';
const KIMI_CODE_HOME = join(homedir(), '.kimi-code');

export async function readKimiCodeCredentials() {
  if (process.env.KIMI_CODE_API_KEY) {
    return { token: process.env.KIMI_CODE_API_KEY, refreshToken: null, expiresAt: null, path: null, raw: null };
  }
  for (const dir of ['.kimi-code', '.kimi']) {
    const path = join(homedir(), dir, 'credentials', 'kimi-code.json');
    try {
      const raw = JSON.parse(await readFile(path, 'utf8'));
      if (raw?.access_token) {
        return {
          token: raw.access_token,
          refreshToken: raw.refresh_token ?? null,
          expiresAt: raw.expires_at ? Number(raw.expires_at) * 1000 : null,
          path,
          raw,
        };
      }
    } catch {
      // Try the legacy location.
    }
  }
  return null;
}

export async function readKimiIdentity(home = KIMI_CODE_HOME) {
  let version = 'unknown';
  try {
    const install = JSON.parse(await readFile(join(home, 'updates', 'install.json'), 'utf8'));
    version = install?.lastSuccess?.version ?? version;
  } catch {
    // The version header is informational; the auth endpoint still works on a
    // fresh installation before the update metadata exists.
  }
  let deviceId = null;
  try {
    deviceId = (await readFile(join(home, 'device_id'), 'utf8')).trim() || null;
  } catch {
    // Older installations did not persist a device id.
  }
  return { version, deviceId };
}

function deviceModel() {
  return `${platform()} ${release()} ${arch()}`;
}

export function buildKimiRefreshRequest({
  refreshToken,
  version = 'unknown',
  deviceId = null,
  oauthHost = process.env.KIMI_CODE_OAUTH_HOST ?? process.env.KIMI_OAUTH_HOST ?? DEFAULT_OAUTH_HOST,
  deviceName = hostname(),
  osVersion = release(),
  model = deviceModel(),
}) {
  const headers = {
    'Content-Type': 'application/x-www-form-urlencoded',
    Accept: 'application/json',
    'User-Agent': `Kimi Code CLI/${version}`,
    'X-Msh-Platform': 'kimi_code_cli',
    'X-Msh-Version': version,
    'X-Msh-Device-Name': deviceName,
    'X-Msh-Device-Model': model,
    'X-Msh-Os-Version': osVersion,
  };
  if (deviceId) headers['X-Msh-Device-Id'] = deviceId;
  return {
    url: `${oauthHost.replace(/\/+$/, '')}/api/oauth/token`,
    options: {
      method: 'POST',
      headers,
      body: new URLSearchParams({
        client_id: CLIENT_ID,
        grant_type: 'refresh_token',
        refresh_token: refreshToken,
      }).toString(),
    },
  };
}

async function saveKimiCredentials(credentials, raw) {
  if (!credentials.path) return;
  const directory = dirname(credentials.path);
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const temporary = `${credentials.path}.tmp.${process.pid}`;
  await writeFile(temporary, `${JSON.stringify(raw, null, 2)}\n`, { mode: 0o600 });
  await chmod(temporary, 0o600);
  await rename(temporary, credentials.path);
}

async function withKimiRefreshLock(path, work) {
  const credentialDirectory = dirname(path);
  const home = basename(credentialDirectory) === 'credentials' ? dirname(credentialDirectory) : credentialDirectory;
  const lockPath = join(home, 'oauth', 'kimi-code.lock');
  await mkdir(dirname(lockPath), { recursive: true, mode: 0o700 });
  const deadline = Date.now() + 5000;
  while (true) {
    try {
      await mkdir(lockPath);
      break;
    } catch (error) {
      if (error.code !== 'EEXIST' || Date.now() >= deadline) throw new Error('Kimi Code refresh is already in progress');
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
  }
  try {
    return await work();
  } finally {
    await rm(lockPath, { recursive: true, force: true });
  }
}

export async function refreshKimiCodeCredentials(credentials, {
  fetchImpl = fetch,
  now = Date.now(),
  identity = undefined,
} = {}) {
  if (!credentials?.refreshToken || !credentials.path) {
    throw new Error('Kimi Code has no refresh token');
  }
  return withKimiRefreshLock(credentials.path, async () => {
    let current = credentials;
    try {
      const latestRaw = JSON.parse(await readFile(credentials.path, 'utf8'));
      const latestExpiresAt = latestRaw?.expires_at ? Number(latestRaw.expires_at) * 1000 : null;
      if (latestRaw?.access_token && latestExpiresAt && latestExpiresAt > now + 30_000) {
        return { ...credentials, token: latestRaw.access_token, refreshToken: latestRaw.refresh_token ?? null, expiresAt: latestExpiresAt, raw: latestRaw };
      }
      if (latestRaw?.access_token) {
        current = { ...credentials, token: latestRaw.access_token, refreshToken: latestRaw.refresh_token ?? credentials.refreshToken, raw: latestRaw };
      }
    } catch {
      // Use the credential snapshot supplied by the caller.
    }
    const request = buildKimiRefreshRequest({
      refreshToken: current.refreshToken,
      version: identity?.version,
      deviceId: identity?.deviceId,
    });
    const response = await fetchImpl(request.url, request.options);
    let data = null;
    try {
      data = await response.json();
    } catch {
      // The status below is enough to explain the failure without echoing a
      // potentially sensitive provider response.
    }
    if (!response.ok) {
      const error = new Error(data?.error_description ?? data?.message ?? `Kimi token refresh failed (${response.status})`);
      error.status = response.status;
      throw error;
    }
    if (typeof data?.access_token !== 'string' || !data.access_token) {
      throw new Error('Kimi token refresh response did not include an access token');
    }
    const expiresIn = Number(data.expires_in);
    if (!Number.isFinite(expiresIn) || expiresIn <= 0) {
      throw new Error('Kimi token refresh response did not include a valid expiry');
    }
    const refreshToken = data.refresh_token || current.refreshToken;
    const raw = {
      ...(current.raw ?? {}),
      access_token: data.access_token,
      refresh_token: refreshToken,
      expires_at: Math.floor(now / 1000) + expiresIn,
      expires_in: expiresIn,
      scope: data.scope ?? current.raw?.scope ?? 'kimi-code',
      token_type: data.token_type ?? current.raw?.token_type ?? 'Bearer',
    };
    await saveKimiCredentials(current, raw);
    return {
      ...current,
      token: data.access_token,
      refreshToken,
      expiresAt: (Math.floor(now / 1000) + expiresIn) * 1000,
      raw,
    };
  });
}
