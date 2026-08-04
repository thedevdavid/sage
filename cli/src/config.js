import { existsSync, mkdirSync, readFileSync, writeFileSync, chmodSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const SAGE_DIR = join(homedir(), '.sage');
const CONFIG_PATH = join(SAGE_DIR, 'config.json');
const CACHE_PATH = join(SAGE_DIR, 'cache.json');

const DEFAULTS = { cycleResetDay: 1, providers: {} };

export function loadConfig() {
  if (!existsSync(CONFIG_PATH)) return structuredClone(DEFAULTS);
  try {
    return { ...structuredClone(DEFAULTS), ...JSON.parse(readFileSync(CONFIG_PATH, 'utf8')) };
  } catch {
    return structuredClone(DEFAULTS);
  }
}

export function saveConfig(config) {
  mkdirSync(SAGE_DIR, { recursive: true, mode: 0o700 });
  writeFileSync(CONFIG_PATH, JSON.stringify(config, null, 2) + '\n', { mode: 0o600 });
  chmodSync(CONFIG_PATH, 0o600);
}

export function loadCache() {
  if (!existsSync(CACHE_PATH)) return { api: {}, subscriptions: {} };
  try {
    const raw = JSON.parse(readFileSync(CACHE_PATH, 'utf8'));
    if (raw && (raw.api || raw.subscriptions)) {
      return { api: raw.api ?? {}, subscriptions: raw.subscriptions ?? {} };
    }
    // migrate the pre-subscriptions flat shape ({ openai: ..., kimi: ... })
    return { api: raw ?? {}, subscriptions: {} };
  } catch {
    return { api: {}, subscriptions: {} };
  }
}

export function saveCache(cache) {
  mkdirSync(SAGE_DIR, { recursive: true, mode: 0o700 });
  writeFileSync(CACHE_PATH, JSON.stringify(cache, null, 2) + '\n', { mode: 0o600 });
}
