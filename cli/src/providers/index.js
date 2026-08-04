import { fetchStatus as openai } from './openai.js';
import { fetchStatus as anthropic } from './anthropic.js';
import { fetchStatus as kimi } from './kimi.js';

export const PROVIDERS = {
  openai: { fetchStatus: openai },
  anthropic: { fetchStatus: anthropic },
  kimi: { fetchStatus: kimi },
};

export const PROVIDER_NAMES = Object.keys(PROVIDERS);

export function isProvider(name) {
  return Object.hasOwn(PROVIDERS, name);
}
