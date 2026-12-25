#!/usr/bin/env node
import { readFileSync, copyFileSync, mkdirSync, existsSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { homedir } from 'node:os';

import { loadConfig, saveConfig, loadCache, saveCache } from '../src/config.js';
import { currentCycle } from '../src/cycle.js';
import { PROVIDERS, PROVIDER_NAMES, discoverProviders, isProvider } from '../src/providers/index.js';
import { validateBillingTable } from '../src/providers/gemini.js';
import { expandHome } from '../src/google-auth.js';
import { SUBSCRIPTIONS, SUBSCRIPTION_NAMES, sortWindows } from '../src/subscriptions/index.js';
import { installAntigravityHook, recordAntigravitySnapshot } from '../src/subscriptions/antigravity.js';
import { isAuthFailure } from '../src/util.js';
import { promptSecret, promptText } from '../src/prompt.js';
import {
  cleanLabel,
  dim,
  formatUsage,
  formatUsageWarning,
  printJson,
  printRateLimitRows,
  printStatus,
  printSubscription,
  staleTag,
  startSpinner,
} from '../src/format.js';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const VERSION = JSON.parse(readFileSync(join(ROOT, 'package.json'), 'utf8')).version;

const HELP = `sage — local-only usage & billing-cycle tracker for LLM API keys and subscriptions

Usage: sage <command> [options]

Commands:
  status [--json] [--force]     Cycle + usage for API keys and subscriptions (default)
  add <provider>                Add an API provider (${PROVIDER_NAMES.join(', ')})
      [--key K] [--admin-key K]   (prompts securely when flags are omitted; admin-key-only works for openai/anthropic)
      [--project P] [--billing-table P.D.T] [--service-account PATH] [--adc]
                                  (Google Cloud spend & quota options for gemini)
  remove <provider>             Remove an API-key provider
  usage [name] [--json] [--force]
                                Detailed usage for one source or all of them
                                (names: ${PROVIDER_NAMES.join(', ')}, ${SUBSCRIPTION_NAMES.join(', ')})
  cycle [--set-reset-day N] [--json]
                                Show billing cycle, or set the monthly reset day
  hook install antigravity [--force]
                                Wire Antigravity CLI's statusLine hook to sage
  hook antigravity              Read Antigravity statusLine JSON from stdin (hook target)
  skill install [--project]     Install the sage agent skill (~/.agents/skills,
                                or ./.agents/skills with --project)
  help                          Show this help
  version                       Show version

API keys live in ~/.sage/config.json (chmod 600).
Subscriptions (Claude Max, ChatGPT/Codex, Antigravity, Gemini CLI, Kimi Code,
Cursor) are auto-detected from the desktop apps and CLIs installed on this
machine. Pass --force to bypass the 1-5m per-source subscription cache.
No account, no telemetry, no cloud.
`;

const BOOLEAN_FLAGS = new Set(['json', 'adc', 'force', 'help', 'version']);

function fail(message) {
  console.error(`error: ${message}`);
  process.exit(1);
}

export function parseFlags(args, command = 'status') {
  const flags = {};
  const positional = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg.startsWith('--')) {
      const eq = arg.indexOf('=');
      if (eq !== -1) {
        const name = arg.slice(2, eq);
        const value = arg.slice(eq + 1);
        const isBool = BOOLEAN_FLAGS.has(name) || (command === 'skill' && name === 'project');
        if (!isBool && !value) throw new Error(`flag --${name} requires a value`);
        flags[name] = value;
        continue;
      }
      const name = arg.slice(2);
      const isBool = BOOLEAN_FLAGS.has(name) || (command === 'skill' && name === 'project');
      if (isBool) {
        flags[name] = true;
        continue;
      }
      const next = args[i + 1];
      if (next === undefined || next.startsWith('--')) {
        throw new Error(`flag --${name} requires a value`);
      }
      flags[name] = next;
      i++;
    } else {
      positional.push(arg);
    }
  }
  return { flags, positional };
}

// --- API-key providers ---

async function collectApiStatus(config, cycle, cache) {
  const effective = discoverProviders(config.providers);
  const names = PROVIDER_NAMES.filter((n) => effective[n]);
  const results = {};
  await Promise.all(
    names.map(async (name) => {
      try {
        const status = await PROVIDERS[name].fetchStatus(effective[name], cycle);
        status.fetchedAt = new Date().toISOString();
        cache.api[name] = status;
        results[name] = status;
      } catch (err) {
        const cached = cache.api[name];
        const useCache = cached && !isAuthFailure(err);
        results[name] = useCache
          ? { ...cached, stale: true, error: err.message }
          : { ok: false, usageAvailable: false, usage: null, note: null, error: err.message };
      }
    }),
  );
  return { results, configured: names };
}

// --- Subscriptions (auto-detected from local CLI credentials) ---

async function collectSubscriptionStatus(cache, { force = false } = {}) {
  const detected = [];
  for (const name of SUBSCRIPTION_NAMES) {
    try {
      if (await SUBSCRIPTIONS[name].available()) detected.push(name);
    } catch {
      // detection failure = not available
    }
  }

  const results = {};
  await Promise.all(
    detected.map(async (name) => {
      const sub = SUBSCRIPTIONS[name];
      const cached = cache.subscriptions[name];
      const age = cached?.fetchedAt ? Date.now() - new Date(cached.fetchedAt).getTime() : Infinity;
      if (!force && cached && cached.ok === true && !cached.error && age < sub.minIntervalMs) {
        results[name] = { ...cached, windows: sortWindows(cached.windows) };
        return;
      }
      try {
        const status = await sub.fetchStatus();
        status.fetchedAt = new Date().toISOString();
        status.windows = sortWindows(status.windows);
        cache.subscriptions[name] = status;
        results[name] = status;
      } catch (err) {
        const useCache = cached && cached.ok === true && !cached.error && !isAuthFailure(err);
        results[name] = useCache
          ? { ...cached, windows: sortWindows(cached.windows), stale: true, error: err.message }
          : { kind: 'subscription', ok: false, plan: null, windows: [], credits: null, note: null, error: err.message };
      }
    }),
  );
  return { results, detected };
}

async function collectStatus({ force = false } = {}) {
  const config = loadConfig();
  const cycle = currentCycle(config.cycleResetDay);
  const cache = loadCache();
  const [api, subs] = await Promise.all([
    collectApiStatus(config, cycle, cache),
    collectSubscriptionStatus(cache, { force }),
  ]);
  saveCache(cache);
  return { cycle, api: api.results, subscriptions: subs.results, configured: api.configured, detected: subs.detected };
}

const ALL_NAMES = [...PROVIDER_NAMES, ...SUBSCRIPTION_NAMES];

const COMMANDS = {
  async status({ flags }) {
    const stop = flags.json ? () => {} : startSpinner();
    const data = await collectStatus({ force: Boolean(flags.force) });
    stop();
    if (flags.json) printJson({ cycle: data.cycle, api: data.api, subscriptions: data.subscriptions });
    else printStatus(data);
  },

  async add({ positional, flags }) {
    const [name] = positional;
    if (!name || !isProvider(name)) fail(`unknown provider "${name ?? ''}" — use one of: ${PROVIDER_NAMES.join(', ')}`);

    const providerConfig = {};
    let clearKeys = [];
    if (name === 'gemini') {
      const hasFlagInput = Boolean(
        flags.key || flags.project || flags['billing-table'] || flags['service-account'] || flags.adc,
      );
      const apiKey = flags.key ?? (hasFlagInput ? '' : await promptSecret('API key for gemini (optional if using GCP ADC/service account, Enter to skip): '));
      const projectId = flags.project ?? (hasFlagInput ? '' : await promptText('GCP project ID for Cloud Monitoring/BigQuery (optional, Enter to skip): '));
      const billingTable = flags['billing-table'] ?? (hasFlagInput ? '' : await promptText('BigQuery billing export table project.dataset.table (optional, Enter to skip): '));
      const serviceAccountPath = flags['service-account'] ?? (hasFlagInput ? '' : await promptText('Service account JSON path (optional, Enter for ADC/skip): '));
      const useAdc = Boolean(flags.adc);

      if (!apiKey && !projectId && !billingTable && !serviceAccountPath && !useAdc) {
        fail('provide at least one of --key, --project, --billing-table, --service-account, or --adc');
      }
      if (billingTable) {
        try {
          validateBillingTable(billingTable);
        } catch (err) {
          fail(err.message);
        }
        providerConfig.billingTable = String(billingTable).trim();
      }
      if (serviceAccountPath) {
        const resolved = expandHome(serviceAccountPath);
        if (!existsSync(resolved)) fail(`service account JSON file not found: ${resolved}`);
        providerConfig.serviceAccountPath = serviceAccountPath;
        if (!useAdc) clearKeys.push('useAdc');
      }
      if (apiKey) providerConfig.apiKey = apiKey;
      if (projectId) providerConfig.projectId = String(projectId).trim();
      if (useAdc) {
        providerConfig.useAdc = true;
        if (!serviceAccountPath) clearKeys.push('serviceAccountPath');
      }
    } else if (name === 'kimi') {
      const apiKey = flags.key ?? (await promptSecret('API key for kimi: '));
      if (!apiKey) fail('no API key provided');
      providerConfig.apiKey = apiKey;
    } else {
      const hasFlagInput = Boolean(flags.key || flags['admin-key']);
      const apiKey = flags.key ?? (hasFlagInput ? '' : await promptSecret(`API key for ${name} (optional if providing admin key, Enter to skip): `));
      const adminKey = flags['admin-key'] ?? (hasFlagInput ? '' : await promptSecret(`Admin key for ${name} (optional, enables spend, Enter to skip): `));
      if (!apiKey && !adminKey) fail(`provide at least --key or --admin-key for ${name}`);
      if (apiKey) providerConfig.apiKey = apiKey;
      if (adminKey) providerConfig.adminKey = adminKey;
    }

    const config = loadConfig();
    const merged = { ...config.providers[name], ...providerConfig };
    for (const k of clearKeys) delete merged[k];
    config.providers[name] = merged;
    saveConfig(config);

    console.log(`validating ${name}...`);
    try {
      const cycle = currentCycle(config.cycleResetDay);
      const status = await PROVIDERS[name].fetchStatus(config.providers[name], cycle);
      const cache = loadCache();
      status.fetchedAt = new Date().toISOString();
      cache.api[name] = status;
      saveCache(cache);
      console.log(`${name} added · ${formatUsage(status)}`);
      const warning = formatUsageWarning(status);
      if (warning) console.log(dim(`note: ${warning}`));
    } catch (err) {
      console.log(`${name} saved, but validation failed: ${err.message}`);
      console.log('The configuration is stored; `sage status` will retry.');
    }
  },

  async remove({ positional }) {
    const [name] = positional;
    if (!name || !isProvider(name)) fail(`unknown provider "${name ?? ''}" — use one of: ${PROVIDER_NAMES.join(', ')}`);
    const config = loadConfig();
    if (!config.providers[name]) fail(`${name} is not configured`);
    delete config.providers[name];
    saveConfig(config);
    const cache = loadCache();
    delete cache.api[name];
    saveCache(cache);
    console.log(`${name} removed`);
  },

  async usage({ positional, flags }) {
    const [name] = positional;
    if (name && !ALL_NAMES.includes(name)) {
      fail(`unknown source "${name}" — use one of: ${ALL_NAMES.join(', ')}`);
    }
    const stop = flags.json ? () => {} : startSpinner();
    const data = await collectStatus({ force: Boolean(flags.force) });
    stop();
    if (flags.json) {
      if (!name) {
        printJson({ cycle: data.cycle, api: data.api, subscriptions: data.subscriptions });
        return;
      }
      const status = data.api[name] ?? data.subscriptions[name] ?? null;
      printJson({ cycle: data.cycle, [name]: status });
      return;
    }
    if (name) {
      const isApi = isProvider(name);
      const status = data.api[name] ?? data.subscriptions[name];
      if (isApi && !data.configured.includes(name)) fail(`${name} is not configured — run: sage add ${name}`);
      if (!isApi && !data.detected.includes(name)) fail(`${name} was not detected on this machine`);
      if (isApi) {
        console.log(`${name}: ${formatUsage(status)}${staleTag(status)}`);
        if ((!status?.error || status?.stale) && status?.quotas?.length) {
          const width = Math.max(8, ...status.quotas.map((q) => cleanLabel(q.label).length));
          printRateLimitRows(status.quotas, width);
        }
        if (status?.note) console.log(dim(`note: ${status.note}`));
      } else {
        const width = Math.max(8, ...(status?.windows ?? []).map((w) => cleanLabel(w.label).length));
        printSubscription(name, status, width);
      }
      return;
    }
    printStatus(data);
  },

  async cycle({ flags }) {
    const config = loadConfig();
    if (flags['set-reset-day'] !== undefined) {
      const raw = flags['set-reset-day'];
      const day = typeof raw === 'string' && /^\d+$/.test(raw.trim()) ? Number(raw.trim()) : NaN;
      if (!Number.isInteger(day) || day < 1 || day > 31) fail('reset day must be an integer between 1 and 31');
      config.cycleResetDay = day;
      saveConfig(config);
      console.log(`cycle reset day set to ${day}`);
      return;
    }
    const cycle = currentCycle(config.cycleResetDay);
    if (flags.json) {
      printJson(cycle);
      return;
    }
    console.log(`reset day:   ${cycle.resetDay} of each month`);
    console.log(`cycle start: ${cycle.startDate}`);
    console.log(`cycle end:   ${cycle.endDate}`);
    console.log(`today:       day ${cycle.dayOfCycle} of ${cycle.daysInCycle} (${cycle.daysLeft} days left)`);
  },

  async hook({ positional, flags }) {
    const [action, target] = positional;
    if (action === 'install') {
      if (target !== 'antigravity') fail('usage: sage hook install antigravity [--force]');
      const { path } = installAntigravityHook({ force: Boolean(flags.force) });
      console.log(`Antigravity statusLine hook installed in ${path}`);
      console.log('Quota and plan tier will update in ~/.sage/antigravity.json whenever `agy` runs.');
      return;
    }
    if (action === 'antigravity') {
      if (process.stdin.isTTY) return;
      const chunks = [];
      for await (const chunk of process.stdin) chunks.push(chunk);
      const raw = Buffer.concat(chunks).toString('utf8').trim();
      if (!raw) return;
      try {
        recordAntigravitySnapshot(JSON.parse(raw));
      } catch {
        // Never fail or print output from a statusLine hook so agy keeps running cleanly.
      }
      return;
    }
    fail('usage: sage hook <install antigravity | antigravity>');
  },

  async skill({ positional, flags }) {
    if (positional[0] !== 'install') fail('usage: sage skill install [--project]');
    // Check npm bundle (cli/skill/), Homebrew Formula (libexec/skills/), and repo checkout (../skills/).
    const candidates = [
      join(ROOT, 'skill', 'sage', 'SKILL.md'),
      join(ROOT, 'skills', 'sage', 'SKILL.md'),
      join(ROOT, '..', 'skills', 'sage', 'SKILL.md'),
    ];
    const source = candidates.find((p) => existsSync(p));
    if (!source) fail(`bundled skill not found (looked in ${candidates.join(', ')})`);
    const targetDir = flags.project
      ? join(process.cwd(), '.agents', 'skills', 'sage')
      : join(homedir(), '.agents', 'skills', 'sage');
    mkdirSync(targetDir, { recursive: true });
    copyFileSync(source, join(targetDir, 'SKILL.md'));
    console.log(`agent skill installed to ${join(targetDir, 'SKILL.md')}`);
  },

  async help() {
    process.stdout.write(HELP);
  },

  async version() {
    console.log(VERSION);
  },
};

async function main() {
  const args = process.argv.slice(2);
  if (args.includes('--help') || args.includes('-h')) {
    process.stdout.write(HELP);
    return;
  }
  if (args.includes('--version') || args.includes('-v')) {
    console.log(VERSION);
    return;
  }

  // Treat bare flags like `sage --json` as arguments to the default `status` command.
  const first = args[0];
  const command = !first || first.startsWith('--') ? 'status' : first;
  const rest = !first || first.startsWith('--') ? args : args.slice(1);
  const handler = COMMANDS[command];
  if (!handler) {
    process.stdout.write(HELP);
    process.exitCode = 1;
    return;
  }
  await handler(parseFlags(rest, command));
}

function isMainEntry() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return process.argv[1] === fileURLToPath(import.meta.url);
  }
}

if (isMainEntry()) {
  main().catch((err) => fail(err.message));
}
