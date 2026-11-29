import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { writePrivateJson } from './util.js';

const SAGE_DIR = join(homedir(), '.sage');
const CONFIG_PATH = join(SAGE_DIR, 'config.json');
const CACHE_PATH = join(SAGE_DIR, 'cache.json');

const DEFAULTS = { cycleResetDay: 1, providers: {} };

function cleanCacheBucket(bucket) {
  const clean = {};
  for (const [key, entry] of Object.entries(bucket ?? {})) {
    if (entry && typeof entry === 'object' && entry.ok === true && !entry.error) {
      clean[key] = entry;
    }
  }
  return clean;
}

export function loadConfig() {
  if (!existsSync(CONFIG_PATH)) return structuredClone(DEFAULTS);
  try {
    return { ...structuredClone(DEFAULTS), ...JSON.parse(readFileSync(CONFIG_PATH, 'utf8')) };
  } catch {
    return structuredClone(DEFAULTS);
  }
}

export function saveConfig(config) {
  writePrivateJson(CONFIG_PATH, config);
}

export function loadCache() {
  if (!existsSync(CACHE_PATH)) return { api: {}, subscriptions: {} };
  try {
    const raw = JSON.parse(readFileSync(CACHE_PATH, 'utf8'));
    if (raw && (raw.api || raw.subscriptions)) {
      return {
        api: cleanCacheBucket(raw.api),
        subscriptions: cleanCacheBucket(raw.subscriptions),
      };
    }
    return { api: cleanCacheBucket(raw), subscriptions: {} };
  } catch {
    return { api: {}, subscriptions: {} };
  }
}

export function saveCache(cache) {
  writePrivateJson(CACHE_PATH, {
    api: cleanCacheBucket(cache?.api),
    subscriptions: cleanCacheBucket(cache?.subscriptions),
  });
}
