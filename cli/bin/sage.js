#!/usr/bin/env node
import { readFileSync, copyFileSync, mkdirSync, existsSync } from 'node:fs';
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
import { promptSecret, promptText } from '../src/prompt.js';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const VERSION = JSON.parse(readFileSync(join(ROOT, 'package.json'), 'utf8')).version;

const HELP = `sage — local-only usage & billing-cycle tracker for LLM API keys and subscriptions

Usage: sage <command> [options]

Commands:
  status [--json]               Cycle + usage for API keys and subscriptions (default)
  add <provider>                Add an API provider (${PROVIDER_NAMES.join(', ')})
      [--key K] [--admin-key K]   (prompts securely when flags are omitted)
      [--project P] [--billing-table P.D.T] [--service-account PATH] [--adc]
                                  (Google Cloud spend & quota options for gemini)
  remove <provider>             Remove an API-key provider
  usage [name] [--json]         Detailed usage for one source or all of them
                                (names: ${PROVIDER_NAMES.join(', ')}, ${SUBSCRIPTION_NAMES.join(', ')})
  cycle [--set-reset-day N]     Show billing cycle, or set the monthly reset day
  hook install antigravity      Wire Antigravity CLI's statusLine hook to sage
      [--force]                   (replaces an existing statusLine command)
  hook antigravity              Read Antigravity statusLine JSON from stdin (hook target)
  skill install [--project]     Install the sage agent skill (~/.agents/skills,
                                or ./.agents/skills with --project)
  help                          Show this help
  version                       Show version

API keys live in ~/.sage/config.json (chmod 600).
Subscriptions (Claude Max, ChatGPT/Codex, Antigravity, Gemini CLI, Kimi Code,
Cursor) are auto-detected from the desktop apps and CLIs installed on this
machine. No account, no telemetry, no cloud.
`;

function fail(message) {
  console.error(`error: ${message}`);
  process.exit(1);
}

function parseFlags(args) {
  const flags = {};
  const positional = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg.startsWith('--')) {
      const name = arg.slice(2);
      const next = args[i + 1];
      if (next !== undefined && !next.startsWith('--')) {
        flags[name] = next;
        i++;
      } else {
        flags[name] = true;
      }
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
        results[name] = cached
          ? { ...cached, stale: true, error: err.message }
          : { ok: false, usageAvailable: false, usage: null, note: null, error: err.message };
      }
    }),
  );
  return { results, configured: names };
}

// --- Subscriptions (auto-detected from local CLI credentials) ---

async function collectSubscriptionStatus(cache) {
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
      if (cached && age < sub.minIntervalMs) {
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
        results[name] = cached
          ? { ...cached, windows: sortWindows(cached.windows), stale: true, error: err.message }
          : { kind: 'subscription', ok: false, plan: null, windows: [], credits: null, note: null, error: err.message };
      }
    }),
  );
  return { results, detected };
}

async function collectStatus() {
  const config = loadConfig();
  const cycle = currentCycle(config.cycleResetDay);
  const cache = loadCache();
  const [api, subs] = await Promise.all([
    collectApiStatus(config, cycle, cache),
    collectSubscriptionStatus(cache),
  ]);
  saveCache(cache);
  return { cycle, api: api.results, subscriptions: subs.results, configured: api.configured, detected: subs.detected };
}

// --- formatting ---

const TTY = process.stdout.isTTY;
const ANSI = { reset: '\x1b[0m', bold: '\x1b[1m', dim: '\x1b[2m', green: '\x1b[32m', yellow: '\x1b[33m', red: '\x1b[31m' };
const BRAND = { claude: 208, codex: 35, antigravity: 45, 'gemini-cli': 39, 'kimi-code': 63, cursor: 250 };
const paint = (color, text) => (TTY ? ANSI[color] + text + ANSI.reset : text);
const paint256 = (n, text) => (TTY ? `\x1b[38;5;${n}m${text}\x1b[0m` : text);
const bold = (text) => paint('bold', text);
const dim = (text) => paint('dim', text);
const staleTag = (status) => (status?.stale ? ` ${paint('yellow', '· cached')}` : '');

// What matters at a glance: how much room is LEFT.
function usageBar(usedPercent, width = 16) {
  const used = Math.min(100, Math.max(0, Number(usedPercent) || 0));
  const left = 100 - used;
  const filled = Math.round((used / 100) * width);
  const color = left <= 10 ? 'red' : left <= 35 ? 'yellow' : 'green';
  return paint(color, '█'.repeat(filled) + '░'.repeat(width - filled));
}

function formatUsage(status) {
  if (!status) return 'no data yet — run `sage status` online once';
  if (status.error) return paint('red', `error: ${status.error}`);
  if (!status.ok) return 'invalid key';
  const u = status.usage;
  if (u && u.spent != null) {
    const amount = u.currency && u.currency !== 'USD'
      ? `${u.spent.toFixed(2)} ${u.currency}`
      : `$${u.spent.toFixed(2)}`;
    const reqs = u.requests != null ? ` · ${Number(u.requests).toLocaleString('en-US')} reqs` : '';
    return `${amount} spent this cycle${reqs}`;
  }
  if (u && u.balance != null) return `${u.balance} ${u.currency} balance`;
  if (u && u.requests != null) {
    return `${Number(u.requests).toLocaleString('en-US')} reqs this cycle`;
  }
  return status.note ?? 'no usage data';
}

function formatReset(resetsAt) {
  if (!resetsAt) return '';
  const date = new Date(resetsAt);
  const diffMs = date.getTime() - Date.now();
  if (diffMs <= 0) return 'resets soon';
  const hours = Math.floor(diffMs / 3_600_000);
  const minutes = Math.round((diffMs % 3_600_000) / 60_000);
  if (hours >= 48) return date.toISOString().slice(0, 10);
  if (hours >= 1) return `${hours}h ${minutes}m`;
  return `${minutes}m`;
}

function cleanLabel(label) {
  return String(label).replace('(all models)', '').trim();
}

function formatLimitNumber(value) {
  const number = Number(value);
  if (!Number.isFinite(number)) return null;
  return Number.isInteger(number) ? String(number) : number.toFixed(1).replace(/\.0$/, '');
}

function printRateLimitRows(rows, labelWidth) {
  if (!rows.length) return;
  console.log(`  ${dim('Rate limits')}`);
  for (const row of rows) {
    const label = cleanLabel(row.label).padEnd(labelWidth);
    const remaining = formatLimitNumber(row.remaining);
    const limit = formatLimitNumber(row.limit);
    const unit = row.unit ?? 'requests';
    const value = remaining !== null && limit !== null
      ? `${remaining}/${limit} ${unit}`
      : limit !== null
        ? `${limit} ${unit}`
        : `${Math.max(0, Math.round(100 - (Number(row.usedPercent) || 0)))}% left`;
    const reset = formatReset(row.resetsAt);
    console.log(`    ${label} ${value}${reset ? dim(` · ${reset}`) : ''}`);
  }
}

function printSubscription(name, status, labelWidth) {
  const brand = BRAND[name] ?? 15;
  const cached = status?.stale ? ` ${paint('yellow', '· cached')}` : '';
  console.log(`${paint256(brand, '●')} ${paint256(brand, bold(name))}${status?.plan ? dim(` · ${status.plan}`) : ''}${cached}`);
  if (!status) {
    console.log(`  ${dim('no data yet')}`);
    return;
  }
  // An error (e.g. expired session) always wins over stale cached numbers —
  // showing old percentages reads as live data.
  if (status.error) {
    console.log(`  ${paint('red', status.error)}`);
    return;
  }
  const windows = status.windows ?? [];
  const quotaWindows = windows.filter((window) => window.category !== 'model' && window.category !== 'rate');
  for (const w of quotaWindows) {
    const left = Math.max(0, Math.round(100 - (Number(w.usedPercent) || 0)));
    const reset = formatReset(w.resetsAt);
    console.log(
      `  ${cleanLabel(w.label).padEnd(labelWidth)} ${usageBar(w.usedPercent)} ${String(left + '% left').padStart(8)}${reset ? dim(` · ${reset}`) : ''}`,
    );
  }
  const modelLimits = windows.filter((window) => window.category === 'model');
  if (modelLimits.length) {
    console.log(`  ${dim('Model limits')}`);
    for (const w of modelLimits) {
      const left = Math.max(0, Math.round(100 - (Number(w.usedPercent) || 0)));
      const reset = formatReset(w.resetsAt);
      console.log(
        `    ${cleanLabel(w.label).padEnd(labelWidth)} ${usageBar(w.usedPercent)} ${String(left + '% left').padStart(8)}${reset ? dim(` · ${reset}`) : ''}`,
      );
    }
  }
  printRateLimitRows(windows.filter((window) => window.category === 'rate'), labelWidth);
  if (status.credits?.balance != null) console.log(`  ${'credits'.padEnd(12)} $${status.credits.balance}`);
  if (status.credits?.used != null) {
    console.log(`  ${'extra usage'.padEnd(12)} $${status.credits.used}${status.credits.limit != null ? `/$${status.credits.limit}` : ''}`);
  }
}

function printStatus({ cycle, api, subscriptions, configured, detected }) {
  if (configured.length === 0 && detected.length === 0) {
    console.log('No API keys configured and no subscriptions detected.');
    console.log('Add a key:  sage add openai   (or anthropic, gemini, kimi)');
    console.log('Subscriptions appear automatically once Claude Desktop, Claude Code, Codex, Gemini CLI, Kimi Code, or Cursor is signed in.');
    return;
  }
  // One global label column so bars and dates align across providers.
  const labelWidth = Math.max(
    8,
    ...detected.flatMap((name) => (subscriptions[name]?.windows ?? []).map((w) => cleanLabel(w.label).length)),
    ...configured.flatMap((name) => (api[name]?.quotas ?? []).map((q) => cleanLabel(q.label).length)),
  );
  for (const name of detected) {
    printSubscription(name, subscriptions[name], labelWidth);
  }
  if (configured.length > 0) {
    if (detected.length > 0) console.log();
    console.log(bold('API keys'));
    for (const name of configured) {
      const status = api[name];
      console.log(`  ${name.padEnd(10)} ${formatUsage(status)}${staleTag(status)}`);
      if (!status?.error && status?.quotas?.length) {
        printRateLimitRows(status.quotas.slice(0, 5), labelWidth);
      }
    }
    console.log(dim(`  cycle: day ${cycle.dayOfCycle}/${cycle.daysInCycle} · resets ${cycle.end.slice(0, 10)} (${cycle.daysLeft}d left)`));
  }
}

// Minimal spinner so live fetches feel instant (TTY only).
function startSpinner(text = 'fetching usage') {
  if (!TTY) return () => {};
  const frames = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
  let i = 0;
  const id = setInterval(() => {
    process.stderr.write(`\r${dim(frames[i++ % frames.length] + ' ' + text + '…')}`);
  }, 80);
  return () => {
    clearInterval(id);
    process.stderr.write(`\r${' '.repeat(text.length + 6)}\r`);
  };
}

function printJson(payload) {
  console.log(JSON.stringify(payload, null, 2));
}

const ALL_NAMES = [...PROVIDER_NAMES, ...SUBSCRIPTION_NAMES];

const COMMANDS = {
  async status({ flags }) {
    const stop = flags.json ? () => {} : startSpinner();
    const data = await collectStatus();
    stop();
    if (flags.json) printJson({ cycle: data.cycle, api: data.api, subscriptions: data.subscriptions });
    else printStatus(data);
  },

  async add({ positional, flags }) {
    const [name] = positional;
    if (!name || !isProvider(name)) fail(`unknown provider "${name ?? ''}" — use one of: ${PROVIDER_NAMES.join(', ')}`);

    const providerConfig = {};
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
      }
      if (apiKey) providerConfig.apiKey = apiKey;
      if (projectId) providerConfig.projectId = String(projectId).trim();
      if (useAdc) providerConfig.useAdc = true;
    } else {
      const hasFlagInput = Boolean(flags.key || flags['admin-key']);
      const apiKey = flags.key ?? (await promptSecret(`API key for ${name}: `));
      if (!apiKey) fail('no API key provided');
      providerConfig.apiKey = apiKey;

      const adminKey = flags['admin-key'] ?? (hasFlagInput ? '' : await promptSecret(`Admin key for ${name} (optional, Enter to skip): `));
      if (adminKey) providerConfig.adminKey = adminKey;
    }

    const config = loadConfig();
    config.providers[name] = { ...config.providers[name], ...providerConfig };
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
    const data = await collectStatus();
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
        console.log(`${name}: ${formatUsage(status)}`);
        if (!status?.error && status?.quotas?.length) {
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
      const day = Number(flags['set-reset-day']);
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
    console.log(`cycle start: ${cycle.start.slice(0, 10)}`);
    console.log(`cycle end:   ${cycle.end.slice(0, 10)}`);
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

  const [command = 'status', ...rest] = args;
  const handler = COMMANDS[command];
  if (!handler) {
    process.stdout.write(HELP);
    if (command !== 'status') process.exitCode = 1;
    return;
  }
  await handler(parseFlags(rest));
}

main().catch((err) => fail(err.message));
