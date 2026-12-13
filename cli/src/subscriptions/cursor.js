import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { existsSync } from 'node:fs';
import { homedir, platform } from 'node:os';
import { join } from 'node:path';
import { httpJson } from '../http.js';
import { rethrowIfUnauthorized, toFiniteNumber } from '../util.js';

const execFileP = promisify(execFile);

// Cursor stores its session in the editor's state DB. Read-only: we query
// the token and call the same dashboard endpoint cursor.com uses.
function dbPath() {
  if (platform() === 'darwin') {
    return join(homedir(), 'Library', 'Application Support', 'Cursor', 'User', 'globalStorage', 'state.vscdb');
  }
  return join(homedir(), '.config', 'Cursor', 'User', 'globalStorage', 'state.vscdb');
}

async function readCursorAuth(key) {
  try {
    const { stdout } = await execFileP(
      'sqlite3',
      ['-readonly', dbPath(), `SELECT value FROM ItemTable WHERE key='cursorAuth/${key}';`],
      { timeout: 5000, maxBuffer: 1024 * 1024 },
    );
    return stdout.trim() || null;
  } catch {
    return null;
  }
}

export async function available() {
  return existsSync(dbPath()) && (await readCursorAuth('accessToken')) !== null;
}

export async function fetchStatus() {
  const token = await readCursorAuth('accessToken');
  if (!token) throw new Error('no Cursor credentials found (is Cursor installed and signed in?)');
  const membership = await readCursorAuth('stripeMembershipType');

  let data;
  try {
    data = await httpJson('https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage', {
      method: 'POST',
      body: {},
      headers: { Authorization: `Bearer ${token}`, Accept: 'application/json' },
    });
  } catch (err) {
    rethrowIfUnauthorized(err, 'Cursor session expired — open Cursor once to refresh it');
  }

  const windows = [];
  const used = toFiniteNumber(data?.planUsage?.totalPercentUsed);
  if (used !== null) {
    const billingCycleEnd = toFiniteNumber(data?.billingCycleEnd);
    windows.push({
      label: 'Monthly',
      usedPercent: Math.round(used * 10) / 10,
      resetsAt: billingCycleEnd !== null ? new Date(billingCycleEnd).toISOString() : null,
    });
  }

  return {
    kind: 'subscription',
    ok: true,
    plan: membership ? membership.charAt(0).toUpperCase() + membership.slice(1) : null,
    windows,
    credits: null,
    note: null,
  };
}
