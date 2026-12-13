import { httpJson } from '../http.js';
import { toFiniteNumber } from '../util.js';

const BASE = 'https://api.moonshot.ai';

// Kimi/Moonshot exposes balance directly with a regular API key.
export async function fetchStatus({ apiKey }) {
  const data = await httpJson(`${BASE}/v1/users/me/balance`, {
    headers: { Authorization: `Bearer ${apiKey}` },
  });

  const inner = data?.data ?? data;
  const available = toFiniteNumber(inner?.available_balance);
  const voucher = toFiniteNumber(inner?.voucher_balance);
  const cash = toFiniteNumber(inner?.cash_balance);

  return {
    ok: true,
    usageAvailable: true,
    usage: {
      balance: available !== null ? Math.round(available * 100) / 100 : null,
      voucherBalance: voucher !== null ? Math.round(voucher * 100) / 100 : null,
      cashBalance: cash !== null ? Math.round(cash * 100) / 100 : null,
      currency: inner?.currency ?? 'CNY',
    },
    note: 'balance-based · no per-cycle spend API',
  };
}
