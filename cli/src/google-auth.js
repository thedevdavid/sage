import { execFile } from 'node:child_process';
import { createSign } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { httpJson } from './http.js';

const execFileP = promisify(execFile);

export const GOOGLE_TOKEN_URL = 'https://oauth2.googleapis.com/token';
export const DEFAULT_SCOPES = [
  'https://www.googleapis.com/auth/bigquery.readonly',
  'https://www.googleapis.com/auth/monitoring.read',
];

export function expandHome(filePath, home = homedir()) {
  if (!filePath) return filePath;
  if (filePath === '~') return home;
  if (filePath.startsWith('~/')) return join(home, filePath.slice(2));
  return filePath;
}

export function gcloudConfigDir({ home = homedir(), env = process.env } = {}) {
  return env.CLOUDSDK_CONFIG
    ? expandHome(env.CLOUDSDK_CONFIG, home)
    : join(home, '.config', 'gcloud');
}

export function defaultAdcPath(ctx = {}) {
  return join(gcloudConfigDir(ctx), 'application_default_credentials.json');
}

export function readEnvGcpProject(env = process.env) {
  if (env.GOOGLE_CLOUD_PROJECT) return env.GOOGLE_CLOUD_PROJECT.trim() || null;
  if (env.GCLOUD_PROJECT) return env.GCLOUD_PROJECT.trim() || null;
  if (env.CLOUDSDK_CORE_PROJECT) return env.CLOUDSDK_CORE_PROJECT.trim() || null;
  return null;
}

export function readCredentialProject(filePath, { home = homedir() } = {}) {
  if (!filePath) return null;
  try {
    const creds = JSON.parse(readFileSync(expandHome(filePath, home), 'utf8'));
    const project = creds?.project_id ?? creds?.quota_project_id ?? null;
    return typeof project === 'string' && project.trim() ? project.trim() : null;
  } catch {
    return null;
  }
}

export function readGcloudDefaultProject({ home = homedir(), env = process.env } = {}) {
  const envProject = readEnvGcpProject(env);
  if (envProject) return envProject;
  const dir = gcloudConfigDir({ home, env });
  try {
    const activePath = join(dir, 'active_config');
    const active = existsSync(activePath) ? readFileSync(activePath, 'utf8').trim() || 'default' : 'default';
    const configPath = join(dir, 'configurations', `config_${active}`);
    if (!existsSync(configPath)) return null;
    const raw = readFileSync(configPath, 'utf8');
    let inCore = false;
    for (const line of raw.split('\n')) {
      const trimmed = line.trim();
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        inCore = trimmed.toLowerCase() === '[core]';
        continue;
      }
      if (!inCore) continue;
      const match = trimmed.match(/^project\s*=\s*(.+)$/);
      if (match) return match[1].trim() || null;
    }
  } catch {
    // unreadable gcloud config
  }
  return null;
}

export function hasGcloudCliCredentials(ctx = {}) {
  return existsSync(join(gcloudConfigDir(ctx), 'credentials.db'));
}

async function fetchGcloudCliToken({ home = homedir(), env = process.env } = {}) {
  const { stdout } = await execFileP('gcloud', ['auth', 'print-access-token'], {
    timeout: 5000,
    env,
  });
  const accessToken = stdout.trim();
  if (!accessToken) {
    throw new Error('gcloud auth print-access-token returned an empty token');
  }
  const projectId = readGcloudDefaultProject({ home, env });
  return {
    accessToken,
    quotaProjectId: projectId,
    projectId,
    credentialType: 'gcloud_cli',
  };
}

function resolveCredentialPath({ serviceAccountPath, useAdc, home = homedir(), env = process.env } = {}) {
  if (serviceAccountPath) {
    const resolved = expandHome(serviceAccountPath, home);
    if (!existsSync(resolved)) {
      throw new Error(`Google credential file not found: ${resolved}`);
    }
    return { path: resolved, source: 'config' };
  }
  if (env.GOOGLE_APPLICATION_CREDENTIALS) {
    const resolved = expandHome(env.GOOGLE_APPLICATION_CREDENTIALS, home);
    if (!existsSync(resolved)) {
      throw new Error(`GOOGLE_APPLICATION_CREDENTIALS file not found: ${resolved}`);
    }
    return { path: resolved, source: 'env' };
  }
  const adc = defaultAdcPath({ home, env });
  if (existsSync(adc)) {
    return { path: adc, source: 'adc' };
  }
  if (useAdc) {
    throw new Error(`Google ADC file not found (${adc}) — run: gcloud auth application-default login`);
  }
  throw new Error(
    'no Google Cloud credentials found — run `gcloud auth application-default login` or configure `--service-account PATH`',
  );
}

function parseCredentialJson(raw) {
  let creds;
  try {
    creds = typeof raw === 'string' ? JSON.parse(raw) : raw;
  } catch {
    throw new Error('invalid Google credential JSON file');
  }
  if (!creds || typeof creds !== 'object') {
    throw new Error('invalid Google credential JSON file');
  }
  if (creds.type === 'service_account') {
    if (!creds.client_email || !creds.private_key) {
      throw new Error('service account JSON is missing client_email or private_key');
    }
    return creds;
  }
  if (creds.type === 'authorized_user') {
    if (!creds.client_id || !creds.client_secret || !creds.refresh_token) {
      throw new Error('ADC authorized_user JSON is missing client_id, client_secret, or refresh_token');
    }
    return creds;
  }
  throw new Error(`unsupported Google credential type "${creds.type ?? 'unknown'}"`);
}

function base64urlJson(obj) {
  return Buffer.from(JSON.stringify(obj), 'utf8').toString('base64url');
}

export function createServiceAccountJwt(creds, scopes = DEFAULT_SCOPES, nowSec = Math.floor(Date.now() / 1000)) {
  const header = {
    alg: 'RS256',
    typ: 'JWT',
    ...(creds.private_key_id ? { kid: creds.private_key_id } : {}),
  };
  const payload = {
    iss: creds.client_email,
    scope: scopes.join(' '),
    aud: GOOGLE_TOKEN_URL,
    iat: nowSec,
    exp: nowSec + 3600,
  };
  const unsigned = `${base64urlJson(header)}.${base64urlJson(payload)}`;
  const signer = createSign('RSA-SHA256');
  signer.update(unsigned);
  signer.end();
  const signature = signer.sign(creds.private_key).toString('base64url');
  return `${unsigned}.${signature}`;
}

function buildTokenExchangeBody(creds, scopes = DEFAULT_SCOPES, nowSec = Math.floor(Date.now() / 1000)) {
  if (creds.type === 'service_account') {
    return new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion: createServiceAccountJwt(creds, scopes, nowSec),
    });
  }
  return new URLSearchParams({
    grant_type: 'refresh_token',
    client_id: creds.client_id,
    client_secret: creds.client_secret,
    refresh_token: creds.refresh_token,
  });
}

export async function getGoogleAccessToken({
  serviceAccountPath,
  useAdc,
  scopes = DEFAULT_SCOPES,
  env = process.env,
  home = homedir(),
  nowSec = Math.floor(Date.now() / 1000),
} = {}) {
  let resolved;
  try {
    resolved = resolveCredentialPath({ serviceAccountPath, useAdc, home, env });
  } catch (err) {
    // If no explicit service account or ADC file exists, fall back to an active
    // `gcloud auth login` session when credentials.db is present.
    if (!serviceAccountPath && !env.GOOGLE_APPLICATION_CREDENTIALS && hasGcloudCliCredentials({ home, env })) {
      try {
        return await fetchGcloudCliToken({ home, env });
      } catch {
        // fall through to original ADC guidance
      }
    }
    throw err;
  }
  const { path } = resolved;
  const raw = await readFile(path, 'utf8');
  const creds = parseCredentialJson(raw);
  const body = buildTokenExchangeBody(creds, scopes, nowSec);

  let json;
  try {
    json = await httpJson(GOOGLE_TOKEN_URL, {
      method: 'POST',
      headers: { Accept: 'application/json' },
      contentType: 'application/x-www-form-urlencoded',
      body,
    });
  } catch (err) {
    const wrapped = new Error(`Google OAuth token exchange failed: ${err.message}`);
    wrapped.status = err.status;
    throw wrapped;
  }
  if (!json?.access_token) {
    throw new Error('Google OAuth token response did not include access_token');
  }
  return {
    accessToken: json.access_token,
    quotaProjectId: creds.quota_project_id ?? null,
    projectId: creds.project_id ?? creds.quota_project_id ?? null,
    credentialType: creds.type,
  };
}
