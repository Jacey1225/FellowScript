// Ask AI free allowance (task 20261209-ask-ai-free-usage-limit, step 5).
// The server meters Ask AI per user and, for free users with the
// ask_ai_free_usage_limit flag on, rejects a message before it is saved with a
// coded error frame:
//   {role:'error', code:'ask_ai_limit', content, resource:'ask_ai', allowed:false,
//    unlimited:false, used, limit, remaining, resets_at:<ISO>, period:'day'|'month'}
// Two more gate codes mean "not saved, keep the draft": ask_ai_input_too_long
// (free persisted turn over the input cap) and ask_ai_usage_unavailable (the
// gate failed closed). Usage is shown as a percentage, never raw tokens.

export const ASK_AI_LIMIT_CODE = 'ask_ai_limit';
export const ASK_AI_INPUT_TOO_LONG_CODE = 'ask_ai_input_too_long';
export const ASK_AI_UNAVAILABLE_CODE = 'ask_ai_usage_unavailable';
// Every code the pre-flight gate sends. The message was never saved.
export const ASK_AI_GATE_CODES = [ASK_AI_LIMIT_CODE, ASK_AI_INPUT_TOO_LONG_CODE, ASK_AI_UNAVAILABLE_CODE];

const num = (v) => (typeof v === 'number' && Number.isFinite(v) ? v : null);

function parseDate(iso) {
  if (typeof iso !== 'string' || !iso) return null;
  const d = new Date(iso);
  return Number.isNaN(d.getTime()) ? null : d;
}

// Upgrade-prompt info from an ask_ai_limit frame, or null for anything else.
export function askAiLimitFromFrame(data) {
  if (!data || data.role !== 'error' || data.code !== ASK_AI_LIMIT_CODE) return null;
  return {
    resource: 'ask_ai',
    paidOnly: false,
    used: num(data.used),
    limit: num(data.limit),
    period: data.period === 'month' ? 'month' : 'day',
    resetsAt: parseDate(data.resets_at),
    content: typeof data.content === 'string' ? data.content : '',
  };
}

// Reset moment in the browser's local time: "12:00 AM" for the daily window,
// "January 1" for the monthly ceiling. null when the server sent no time.
export function formatAskAiReset(resetsAt, period = 'day') {
  const d = resetsAt instanceof Date ? resetsAt : parseDate(resetsAt);
  if (!d) return null;
  const time = d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  if (period !== 'month') return time;
  const day = d.toLocaleDateString([], { month: 'long', day: 'numeric' });
  // The server resets at midnight in the account's timezone; if this browser
  // is elsewhere, say the local time too so the date isn't misleading.
  return d.getHours() === 0 && d.getMinutes() === 0 ? day : `${day} at ${time}`;
}

// Limit copy with the reset time in local time. Never contains "too many",
// "slow down" or "rate" (verseAsk/iOS map those to generic rate-limit copy).
export function askAiLimitMessage(info) {
  const when = formatAskAiReset(info?.resetsAt, info?.period);
  if (info?.period === 'month') {
    return when
      ? `You've used this month's free Ask AI allowance. It resets on ${when}.`
      : "You've used this month's free Ask AI allowance.";
  }
  return when
    ? `You've used today's free Ask AI allowance. It resets at ${when}.`
    : "You've used today's free Ask AI allowance.";
}

// The Account "Plan Usage" line from GET /subscriptions/user/{id}/usage `ask_ai`.
// null (render nothing) for subscribers (unlimited), when enforcement is off
// for this user, or when an older server sent no `ask_ai` key.
export function askAiUsageLine(askAi) {
  if (!askAi || typeof askAi !== 'object' || askAi.unlimited) return null;
  if (askAi.enforced === false) return null;
  const pct = num(askAi.percent_used);
  if (pct == null) return null;
  const percent = Math.max(0, Math.min(100, Math.round(pct)));
  const month = askAi.period === 'month';
  const when = formatAskAiReset(askAi.resets_at, askAi.period);
  const what = month ? "of this month's Ask AI used" : "of today's Ask AI used";
  const reset = when ? (month ? `, resets on ${when}` : `, resets at ${when}`) : '';
  return { percent, text: `${percent}% ${what}${reset}`, maxed: percent >= 100 };
}
