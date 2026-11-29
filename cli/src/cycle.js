// Billing-cycle math anchored on a monthly reset day (1-31).
// No provider exposes the billing cycle via API, so the user picks the reset
// day (default: 1st of the month) and everything is computed locally.

function startOfDay(d) {
  return new Date(d.getFullYear(), d.getMonth(), d.getDate());
}

function localDateString(d) {
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

function daysInMonth(year, month) {
  return new Date(year, month + 1, 0).getDate();
}

// The reset date within a given month; clamps e.g. resetDay 31 to Feb 28/29.
function resetDate(year, month, resetDay) {
  return new Date(year, month, Math.min(resetDay, daysInMonth(year, month)));
}

const DAY_MS = 86_400_000;

export function currentCycle(resetDay = 1, now = new Date()) {
  const today = startOfDay(now);
  let start = resetDate(today.getFullYear(), today.getMonth(), resetDay);
  if (today < start) {
    const prevMonth = new Date(today.getFullYear(), today.getMonth() - 1, 1);
    start = resetDate(prevMonth.getFullYear(), prevMonth.getMonth(), resetDay);
  }
  const nextMonth = new Date(start.getFullYear(), start.getMonth() + 1, 1);
  const end = resetDate(nextMonth.getFullYear(), nextMonth.getMonth(), resetDay);

  const daysInCycle = Math.round((end - start) / DAY_MS);
  const dayOfCycle = Math.round((today - start) / DAY_MS) + 1;

  return {
    resetDay,
    start: start.toISOString(),
    end: end.toISOString(),
    startDate: localDateString(start),
    endDate: localDateString(end),
    daysInCycle,
    dayOfCycle,
    daysLeft: daysInCycle - dayOfCycle,
  };
}
