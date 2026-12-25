const TTY = process.stdout.isTTY;
const ANSI = { reset: '\x1b[0m', bold: '\x1b[1m', dim: '\x1b[2m', green: '\x1b[32m', yellow: '\x1b[33m', red: '\x1b[31m' };
const BRAND = { claude: 208, codex: 35, antigravity: 45, 'gemini-cli': 39, 'kimi-code': 63, cursor: 250 };

const paint = (color, text) => (TTY ? ANSI[color] + text + ANSI.reset : text);
const paint256 = (n, text) => (TTY ? `\x1b[38;5;${n}m${text}\x1b[0m` : text);
const bold = (text) => paint('bold', text);
export const dim = (text) => paint('dim', text);
export const staleTag = (status) => (status?.stale ? ` ${paint('yellow', '· cached')}` : '');

// What matters at a glance: how much room is LEFT.
function usageBar(usedPercent, width = 16) {
  const used = Math.min(100, Math.max(0, Number(usedPercent)));
  const left = 100 - used;
  const filled = Math.round((used / 100) * width);
  const color = left <= 10 ? 'red' : left <= 35 ? 'yellow' : 'green';
  return paint(color, '█'.repeat(filled) + '░'.repeat(width - filled));
}

export function formatUsage(status) {
  if (!status) return 'no data yet — run `sage status` online once';
  const u = status.usage;
  // When offline with cached data (`stale: true`), display the last known usage
  // rather than hiding it behind the transient network error.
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
  if (status.stale && status.ok && status.note) return status.note;
  if (status.error) return paint('red', `error: ${status.error}`);
  if (!status.ok) return 'invalid key';
  return status.note ?? 'no usage data';
}

export function formatUsageWarning(status) {
  if (!status || !status.ok || status.error || status.usageAvailable !== false || !status.note) {
    return null;
  }
  const u = status.usage;
  const renderedUsageMetrics = Boolean(u && (u.spent != null || u.balance != null || u.requests != null));
  return renderedUsageMetrics ? status.note : null;
}

export function formatReset(resetsAt, nowMs = Date.now()) {
  if (!resetsAt) return '';
  const date = new Date(resetsAt);
  const diffMs = date.getTime() - nowMs;
  if (!Number.isFinite(diffMs)) return '';
  if (diffMs <= 0) return 'resets soon';
  const totalMinutes = Math.round(diffMs / 60_000);
  if (totalMinutes <= 0) return 'resets soon';
  const totalHours = Math.floor(totalMinutes / 60);
  const minutes = totalMinutes % 60;
  if (totalHours >= 24 * 7) return date.toISOString().slice(0, 10);
  if (totalHours >= 24) {
    const days = Math.floor(totalHours / 24);
    const hours = totalHours % 24;
    return hours > 0 ? `${days}d ${hours}h` : `${days}d`;
  }
  if (totalHours >= 1) return `${totalHours}h ${minutes}m`;
  return `${minutes}m`;
}

export function cleanLabel(label) {
  return String(label).replace('(all models)', '').trim();
}

function formatLimitNumber(value) {
  if (value == null) return null;
  const number = Number(value);
  if (!Number.isFinite(number)) return null;
  return Number.isInteger(number) ? String(number) : number.toFixed(1).replace(/\.0$/, '');
}

function formatCountValue(row) {
  const remaining = formatLimitNumber(row.remaining);
  const limit = formatLimitNumber(row.limit);
  const unit = row.unit ?? 'requests';
  if (remaining !== null && limit !== null) return `${remaining}/${limit} ${unit}`;
  if (remaining !== null) return `${remaining} ${unit}`;
  if (limit !== null) return `${limit} ${unit}`;
  return null;
}

export function formatUsageWindowRow(w, labelWidth, indent = '  ', nowMs = Date.now()) {
  const reset = formatReset(w.resetsAt, nowMs);
  const suffix = reset ? dim(` · ${reset}`) : '';
  const hasPercent = w.usedPercent != null && Number.isFinite(Number(w.usedPercent));
  if (hasPercent) {
    const used = Number(w.usedPercent);
    const left = Math.max(0, Math.round(100 - used));
    return `${indent}${cleanLabel(w.label).padEnd(labelWidth)} ${usageBar(used)} ${String(left + '% left').padStart(8)}${suffix}`;
  }
  const count = formatCountValue(w);
  if (count) {
    return `${indent}${cleanLabel(w.label).padEnd(labelWidth)} ${count}${suffix}`;
  }
  return null;
}

function printUsageWindowRow(w, labelWidth, indent = '  ') {
  const line = formatUsageWindowRow(w, labelWidth, indent);
  if (line) console.log(line);
}

export function printRateLimitRows(rows, labelWidth) {
  if (!rows.length) return;
  console.log(`  ${dim('Rate limits')}`);
  for (const row of rows) {
    const label = cleanLabel(row.label).padEnd(labelWidth);
    let value = formatCountValue(row);
    if (!value && row.usedPercent != null && Number.isFinite(Number(row.usedPercent))) {
      value = `${Math.max(0, Math.round(100 - Number(row.usedPercent)))}% left`;
    }
    if (!value) continue;
    const reset = formatReset(row.resetsAt);
    console.log(`    ${label} ${value}${reset ? dim(` · ${reset}`) : ''}`);
  }
}

export function printSubscription(name, status, labelWidth) {
  const brand = BRAND[name] ?? 15;
  const windows = status?.windows ?? [];
  const hasCachedData = Boolean(status?.stale && status?.ok && (windows.length > 0 || status?.credits != null));
  console.log(
    `${paint256(brand, '●')} ${paint256(brand, bold(name))}${status?.plan ? dim(` · ${status.plan}`) : ''}${hasCachedData ? staleTag(status) : ''}`,
  );
  if (!status) {
    console.log(`  ${dim('no data yet')}`);
    return;
  }
  // Auth/session failures hide stale numbers so recovery instructions win.
  // Offline/transient errors with cached data still render the last known windows.
  if (status.error && !hasCachedData) {
    console.log(`  ${paint('red', status.error)}`);
    return;
  }
  const quotaWindows = windows.filter((window) => window.category !== 'model' && window.category !== 'rate');
  for (const w of quotaWindows) {
    printUsageWindowRow(w, labelWidth, '  ');
  }
  const modelLimits = windows.filter((window) => window.category === 'model');
  if (modelLimits.length) {
    console.log(`  ${dim('Model limits')}`);
    for (const w of modelLimits) {
      printUsageWindowRow(w, labelWidth, '    ');
    }
  }
  printRateLimitRows(windows.filter((window) => window.category === 'rate'), labelWidth);
  if (status.credits?.balance != null) console.log(`  ${'credits'.padEnd(12)} $${status.credits.balance}`);
  if (status.credits?.used != null) {
    console.log(`  ${'extra usage'.padEnd(12)} $${status.credits.used}${status.credits.limit != null ? `/$${status.credits.limit}` : ''}`);
  }
  if (status.error && hasCachedData) {
    console.log(`  ${dim(`refresh failed: ${status.error}`)}`);
  }
}

export function printStatus({ cycle, api, subscriptions, configured, detected }) {
  if (configured.length === 0 && detected.length === 0) {
    console.log('No API keys configured and no subscriptions detected.');
    console.log('Add a key:  sage add openai   (or anthropic, gemini, kimi)');
    console.log('Subscriptions appear automatically once Claude Desktop, Claude Code, Codex, Antigravity (`sage hook install antigravity`), Gemini CLI, Kimi Code, or Cursor is signed in.');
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
      const warning = formatUsageWarning(status);
      if (warning) {
        console.log(`  ${''.padEnd(10)} ${paint('yellow', warning)}`);
      }
      if ((!status?.error || status?.stale) && status?.quotas?.length) {
        printRateLimitRows(status.quotas.slice(0, 5), labelWidth);
      }
    }
    const endDate = cycle.endDate ?? cycle.end.slice(0, 10);
    console.log(dim(`  cycle: day ${cycle.dayOfCycle}/${cycle.daysInCycle} · resets ${endDate} (${cycle.daysLeft}d left)`));
  }
}

// Minimal spinner so live fetches feel instant (TTY only).
export function startSpinner(text = 'fetching usage') {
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

export function printJson(payload) {
  console.log(JSON.stringify(payload, null, 2));
}
