import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { fetchStatus as openai } from './openai.js';
import { fetchStatus as anthropic } from './anthropic.js';
import { fetchStatus as gemini } from './gemini.js';
import { fetchStatus as kimi } from './kimi.js';
import {
  defaultAdcPath,
  expandHome,
  hasGcloudCliCredentials,
  readCredentialProject,
  readEnvGcpProject,
  readGcloudDefaultProject,
} from '../google-auth.js';

export const PROVIDERS = {
  openai: { fetchStatus: openai },
  anthropic: { fetchStatus: anthropic },
  gemini: { fetchStatus: gemini },
  kimi: { fetchStatus: kimi },
};

export const PROVIDER_NAMES = Object.keys(PROVIDERS);

export function isProvider(name) {
  return Object.hasOwn(PROVIDERS, name);
}

// Merge explicitly configured providers (~/.sage/config.json) with standard
// environment variables and active gcloud project config (read-only; never persisted).
export function discoverProviders(configured = {}, { env = process.env, home = homedir() } = {}) {
  const ctx = { home, env };
  const merged = {};

  const envOpenai = {
    ...(env.OPENAI_API_KEY ? { apiKey: env.OPENAI_API_KEY } : {}),
    ...(env.OPENAI_ADMIN_KEY ? { adminKey: env.OPENAI_ADMIN_KEY } : {}),
  };
  if (configured.openai || Object.keys(envOpenai).length > 0) {
    merged.openai = { ...envOpenai, ...configured.openai };
  }

  const envAnthropic = {
    ...(env.ANTHROPIC_API_KEY ? { apiKey: env.ANTHROPIC_API_KEY } : {}),
    ...(env.ANTHROPIC_ADMIN_KEY ? { adminKey: env.ANTHROPIC_ADMIN_KEY } : {}),
  };
  if (configured.anthropic || Object.keys(envAnthropic).length > 0) {
    merged.anthropic = { ...envAnthropic, ...configured.anthropic };
  }

  const envGeminiKey = env.GEMINI_API_KEY || env.GOOGLE_API_KEY || null;
  const gcpBillingTable = env.SAGE_GEMINI_BILLING_TABLE || null;
  const explicitServiceAccount = Boolean(configured.gemini?.serviceAccountPath);
  const envCredPath = env.GOOGLE_APPLICATION_CREDENTIALS
    ? expandHome(env.GOOGLE_APPLICATION_CREDENTIALS, home)
    : null;
  const hasEnvSa = Boolean(envCredPath && existsSync(envCredPath));
  const hasGcloudAuth = existsSync(defaultAdcPath(ctx)) || hasGcloudCliCredentials(ctx);

  const envGemini = {
    ...(envGeminiKey ? { apiKey: envGeminiKey } : {}),
  };

  // Explicit --service-account configs own their own project; never merge ambient
  // gcloud defaults over them.
  if (explicitServiceAccount) {
    if (gcpBillingTable) envGemini.billingTable = gcpBillingTable;
  } else if (hasEnvSa) {
    const project = readEnvGcpProject(env) ?? readCredentialProject(envCredPath, ctx);
    if (project) envGemini.projectId = project;
    if (gcpBillingTable) envGemini.billingTable = gcpBillingTable;
    envGemini.useAdc = true;
  } else if (hasGcloudAuth) {
    const gcpProject = readGcloudDefaultProject(ctx);
    if (gcpProject) envGemini.projectId = gcpProject;
    if (gcpBillingTable) envGemini.billingTable = gcpBillingTable;
    if (gcpProject || gcpBillingTable) envGemini.useAdc = true;
  }

  if (configured.gemini || Object.keys(envGemini).length > 0) {
    merged.gemini = { ...envGemini, ...configured.gemini };
  }

  const envKimiKey = env.MOONSHOT_API_KEY || env.KIMI_API_KEY || null;
  if (configured.kimi || envKimiKey) {
    merged.kimi = { ...(envKimiKey ? { apiKey: envKimiKey } : {}), ...configured.kimi };
  }

  return merged;
}
