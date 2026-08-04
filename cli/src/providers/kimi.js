import { httpJson } from '../http.js';

const BASE = 'https://api.moonshot.ai';

// Kimi/Moonshot exposes balance directly with a regular API key.
export async function fetchStatus({ apiKey }) {
  const data = await httpJson(`${BASE}/v1/users/me/balance`, {
    headers: { Authorization: `Bearer ${apiKey}` },
  });

  const inner = data?.data ?? data;
  const available = Number(inner?.available_balance);
  const voucher = Number(inner?.voucher_balance);
  const cash = Number(inner?.cash_balance);

  return {
    ok: true,
    usageAvailable: true,
    usage: {
      balance: Number.isFinite(available) ? Math.round(available * 100) / 100 : null,
      voucherBalance: Number.isFinite(voucher) ? Math.round(voucher * 100) / 100 : null,
      cashBalance: Number.isFinite(cash) ? Math.round(cash * 100) / 100 : null,
      currency: inner?.currency ?? 'CNY',
    },
    note: 'balance-based · no per-cycle spend API',
  };
}
